import 'dart:io';
import 'dart:typed_data';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

class _AahAdapter implements HttpClientAdapter {
  int requests = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests++;
    if (options.path.endsWith('/start')) {
      return ResponseBody.fromBytes(const [1], 302,
          headers: {
            'location': ['https://127.0.0.1/final.zip'],
          });
    }
    return ResponseBody.fromBytes(const [0x50, 0x4B, 0x03, 0x04], 200,
        headers: {
          'content-length': ['4'],
        });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  for (final boundedOnly in [true, false]) {
    test('续传收到 200：${boundedOnly ? '改用闭合 Range 接续' : '保留断点且立即停止整包流量'}',
        () async {
      final dir = await Directory.systemTemp.createTemp('aah_range_policy_');
      addTearDown(() => dir.delete(recursive: true));
      final part = File('${dir.path}/a.part');
      await part.writeAsBytes([80, 75]);
      final adapter = _ResumePolicyAdapter(boundedOnly: boundedOnly);
      final client = AahClient(dio: Dio()..httpClientAdapter = adapter);
      final future = client
          .downloadArchive('https://archive.example/a.zip', partPath: part.path)
          .timeout(const Duration(seconds: 2));
      if (boundedOnly) {
        expect(await future, [80, 75, 3, 4, 5, 6, 7, 8]);
      } else {
        await expectLater(future, throwsA(isA<ArchiveResumeException>()));
        expect(await part.readAsBytes(), [80, 75]);
      }
      expect(adapter.ranges, ['bytes=2-', 'bytes=2-7']);
      // 两次被拒绝的响应各可能已有一块在取消前到达；验证停止增长，
      // 而非依赖并行测试负载下不稳定的调度时序。
      await Future<void>.delayed(const Duration(milliseconds: 40));
      final stoppedAt = adapter.fullChunks;
      await Future<void>.delayed(const Duration(milliseconds: 40));
      expect(adapter.fullChunks, stoppedAt);
      expect(stoppedAt, lessThan(8));
    });
  }
  test('连接中途断流后从实际落盘偏移重试', () async {
    final dir = await Directory.systemTemp.createTemp('aah_interrupted_');
    addTearDown(() => dir.delete(recursive: true));
    final adapter = _InterruptedAdapter();
    final client = AahClient(dio: Dio()..httpClientAdapter = adapter);
    final result = await client.downloadArchive('https://archive.example/a.zip',
        partPath: '${dir.path}/a.part');
    expect(adapter.ranges, [null, 'bytes=4-']);
    expect(result, [80, 75, 3, 4, 5, 6, 7, 8]);
  });
  final aah = AahClient();

  test('归档 URL 拒绝非 https(SSRF 防御)', () {
    expect(
      aah.downloadArchive('http://attacker.com/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('file:///etc/passwd'),
      throwsA(isA<AahException>()),
    );
  });

  test('归档 URL 拒绝本机/私网地址', () {
    expect(
      aah.downloadArchive('https://localhost/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('https://127.0.0.1/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('https://192.168.1.1/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('https://10.0.0.1/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('https://172.20.0.1/x.zip'),
      throwsA(isA<AahException>()),
    );
    // RFC2544 基准段(假 DNS 环境常见):字面 IP 仍拒绝
    expect(
      aah.downloadArchive('https://198.18.0.136/x.zip'),
      throwsA(isA<AahException>()),
    );
  });

  test('合法 https 公网地址通过校验(不抛 AahException)', () async {
    final aah = AahClient(dio: Dio()..httpClientAdapter = _AahAdapter());
    // 域名不做 DNS 校验(参考 JHenTai;198.18/15 假 DNS 段误杀真实节点的
    // 事故回归):保留域名(mock 返回 ZIP)应直接通过并返回到字节
    await expectLater(
      aah.downloadArchive('https://example-archive-at-home.org/x.zip'),
      completion(isA<Uint8List>()),
    );
  });

  test('重定向再次校验公网地址,禁止跳入环回地址', () async {
    final adapter = _AahAdapter();
    final aah = AahClient(dio: Dio()..httpClientAdapter = adapter);
    // 重定向目标为字面环回 IP → 仍拒绝(字面 IP 私网检查保留)
    await expectLater(
      aah.downloadArchive('https://archive.example/start'),
      throwsA(isA<AahException>()),
    );
    expect(adapter.requests, 1);
  });

  test('取消令牌已取消 → DownloadInterrupt(立即中止,不重试)', () async {
    final aah = AahClient(dio: Dio()..httpClientAdapter = _AahAdapter());
    final token = CancelToken()..cancel('test');
    await expectLater(
      aah.downloadArchive('https://archive.example/x.zip', cancelToken: token),
      throwsA(isA<DownloadInterrupt>()),
    );
  });

  test('断点续传:已有分片 → 带 Range 续传并拼接完整(回归:偏移恒 0 整包重下)', () async {
    final part = File(
        '${Directory.systemTemp.path}/aah_resume_${DateTime.now().microsecondsSinceEpoch}.part');
    addTearDown(() {
      if (part.existsSync()) part.deleteSync();
    });
    part.writeAsBytesSync(Uint8List.fromList([0x50, 0x4B])); // 已下载 2 字节
    final tail = Uint8List.fromList([0x03, 0x04, 1, 2, 3, 4]);
    final ad = _RangeAahAdapter(partTail: tail, totalBytes: 8);
    final aah = AahClient(dio: Dio()..httpClientAdapter = ad);
    final bytes = await aah.downloadArchive('https://archive.example/x.zip',
        partPath: part.path);
    expect(ad.sentRanges, ['bytes=2-'], reason: '必须从既有分片偏移续传');
    expect(bytes, Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 1, 2, 3, 4]));
  });

  test('字节进度回调:收到总大小一致的完成上报', () async {
    final aah = AahClient(dio: Dio()..httpClientAdapter = _AahAdapter());
    final reports = <(int, int?)>[];
    await aah.downloadArchive('https://archive.example/x.zip',
        onBytes: (r, t) => reports.add((r, t)));
    expect(reports, isNotEmpty);
    expect(reports.last.$1, greaterThan(0));
    expect(reports.last.$2, reports.last.$1);
  });
}

class _ResumePolicyAdapter implements HttpClientAdapter {
  _ResumePolicyAdapter({required this.boundedOnly});
  final bool boundedOnly;
  final ranges = <String?>[];
  var fullChunks = 0;
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final range = options.headers['Range'] as String?;
    ranges.add(range);
    if (boundedOnly && range == 'bytes=2-7') {
      return ResponseBody.fromBytes([3, 4, 5, 6, 7, 8], 206,
          headers: {
            'content-range': ['bytes 2-7/8'],
            'content-length': ['6'],
          });
    }
    return ResponseBody((() async* {
      for (var i = 0; i < 1000; i++) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
        fullChunks++;
        yield Uint8List.fromList([80, 75, 3, 4, 5, 6, 7, 8]);
      }
    })(), 200, headers: {
      'content-length': ['8']
    });
  }

  @override
  void close({bool force = false}) {}
}

class _InterruptedAdapter implements HttpClientAdapter {
  final ranges = <String?>[];
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    ranges.add(options.headers['Range'] as String?);
    if (ranges.length == 1) {
      return ResponseBody((() async* {
        yield Uint8List.fromList([80, 75, 3, 4]);
        throw const SocketException('connection lost');
      })(), 200, headers: {
        'content-length': ['8']
      });
    }
    return ResponseBody.fromBytes([5, 6, 7, 8], 206,
        headers: {
          'content-length': ['4'],
          'content-range': ['bytes 4-7/8'],
        });
  }

  @override
  void close({bool force = false}) {}
}

/// 支持 Range/Content-Range 的 AAH 归档下载模拟器。
class _RangeAahAdapter implements HttpClientAdapter {
  _RangeAahAdapter({required this.partTail, required this.totalBytes});

  /// 续传返回的尾段字节(206 响应的 body)。
  final Uint8List partTail;
  final int totalBytes;
  final List<String> sentRanges = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final range = options.headers['Range'] as String?;
    if (range != null) sentRanges.add(range);
    final m = RegExp(r'bytes=(\d+)-').firstMatch(range ?? '');
    final start = m == null ? 0 : int.parse(m.group(1)!);
    return ResponseBody.fromBytes(partTail, 206, headers: {
      'content-length': [partTail.length.toString()],
      'content-range': ['bytes $start-${totalBytes - 1}/$totalBytes'],
    });
  }

  @override
  void close({bool force = false}) {}
}
