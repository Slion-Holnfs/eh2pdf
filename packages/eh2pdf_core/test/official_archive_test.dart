import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

/// 模拟归档重定向链的 Dio adapter。
class _RedirectAdapter implements HttpClientAdapter {
  _RedirectAdapter(this.routes);

  /// path 前缀 → (status, body, location)
  final List<(String, int, String, Uint8List?)> routes;
  int getCalls = 0;
  final List<String> paths = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    getCalls++;
    paths.add(options.path);
    final path = options.path;
    for (final (prefix, status, loc, body) in routes) {
      if (path.startsWith(prefix) || path.contains(prefix)) {
        return ResponseBody.fromBytes(
          body ?? Uint8List(0),
          status,
          headers: {
            if (loc.isNotEmpty) 'location': [loc],
          },
        );
      }
    }
    return ResponseBody.fromString('not found', 404);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final session = EhSession(account: null);
  final limiter = RateLimiter(minInterval: Duration.zero);

  OfficialArchiver makeArchiver(HttpClientAdapter ad) =>
      OfficialArchiver(dio: Dio()..httpClientAdapter = ad);

  test('官方归档收到部分正文后暂停，抛出控制信号并保留实际落盘字节', () async {
    final dir = await Directory.systemTemp.createTemp('official_body_pause_');
    addTearDown(() => dir.delete(recursive: true));
    final part = File('${dir.path}/a.part');
    final cancel = CancelToken();
    await expectLater(
        makeArchiver(_BoundedAdapter(false, chunked: true)).download(
          session: session,
          limiter: limiter,
          gid: 1,
          token: 'aaaaaaaaaa',
          dltype: 'org',
          partPath: part.path,
          cancelToken: cancel,
          onBytes: (received, total) {
            if (received >= 4) cancel.cancel();
          },
        ),
        throwsA(isA<DownloadInterrupt>()));
    expect(await part.readAsBytes(), [80, 75, 3, 4]);
  });

  for (final supported in [true, false]) {
    test('官方续传收到 200：闭合 Range ${supported ? '成功接续' : '拒绝后保留缓存'}', () async {
      final dir =
          await Directory.systemTemp.createTemp('official_range_policy_');
      addTearDown(() => dir.delete(recursive: true));
      final part = File('${dir.path}/a.part');
      await part.writeAsBytes([80, 75]);
      final adapter = _BoundedAdapter(supported);
      final future = makeArchiver(adapter).download(
          session: session,
          limiter: limiter,
          gid: 1,
          token: 'aaaaaaaaaa',
          dltype: 'org',
          partPath: part.path);
      if (supported) {
        expect(await future, [80, 75, 3, 4, 5, 6, 7, 8]);
      } else {
        await expectLater(future, throwsA(isA<ArchiveResumeException>()));
        expect(await part.readAsBytes(), [80, 75]);
      }
      expect(adapter.ranges, ['bytes=2-', 'bytes=2-7']);
    });
  }

  test('单跳 302 → zip:只跟随一次,不重复下载', () async {
    final zip = Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 1, 2, 3, 4]);
    final ad = _RedirectAdapter([
      (
        '/archiver.php',
        302,
        'https://taopjgvkhp.hath.network/archive/3917062/abc/token/dl.zip',
        null
      ),
      ('/archive/3917062/abc/token/dl.zip', 200, '', zip),
    ]);
    final bytes = await makeArchiver(ad).download(
      session: session,
      limiter: limiter,
      gid: 1,
      token: 'aaaaaaaaaa',
      dltype: 'org',
    );
    expect(bytes, zip);
    expect(ad.getCalls, 2, reason: 'POST + 1 次 GET,修复前会对同一 zip GET 5 次');
  });

  test('多跳 302 → 302 → zip:修复前永远失败,现在成功', () async {
    final zip = Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 9, 9, 9, 9]);
    final ad = _RedirectAdapter([
      (
        '/archiver.php',
        302,
        'https://taopjgvkhp.hath.network/archive/2/abc/signed',
        null
      ),
      // 第二跳为 H@H 自定义端口直连(回归:端口不再被 HTTPS 政策误杀)
      (
        '/signed',
        302,
        'https://osobeyt.oweynbpvqcek.hath.network:54538/archive/2/def/final.zip',
        null
      ),
      ('/archive/2/def/final.zip', 200, '', zip),
    ]);
    final bytes = await makeArchiver(ad).download(
      session: session,
      limiter: limiter,
      gid: 2,
      token: 'bbbbbbbbbb',
      dltype: 'res',
    );
    expect(bytes, zip);
    expect(ad.getCalls, 3);
  });

  test('最终响应仍非 zip → 抛 OfficialArchiveException', () async {
    final ad = _RedirectAdapter([
      ('/archiver.php', 302, 'https://e-hentai.org/error', null),
      ('/error', 200, '', Uint8List.fromList('页面没有找到'.codeUnits)),
    ]);
    expect(
      makeArchiver(ad).download(
        session: session,
        limiter: limiter,
        gid: 3,
        token: 'cccccccccc',
        dltype: 'org',
      ),
      throwsA(isA<OfficialArchiveException>()),
    );
  });

  test('重定向到非 EH 域名 → 拒绝跟随(SSRF 防线)', () async {
    final ad = _RedirectAdapter([
      ('/archiver.php', 302, 'https://evil.example/dl.zip', null),
    ]);
    await expectLater(
      makeArchiver(ad).download(
        session: session,
        limiter: limiter,
        gid: 4,
        token: 'dddddddddd',
        dltype: 'org',
      ),
      throwsA(isA<OfficialArchiveException>()),
    );
    expect(ad.getCalls, 1, reason: '篡改目标不被跟随');
  });

  test('准备页轮询 → continue 下载页 → 带 start=1 的归档文件', () async {
    final zip = Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 7, 8, 9, 0]);
    final ad = _SequenceAdapter([
      ResponseBody.fromString(
        '<div id="db">Locating archive server and preparing file for download...</div>',
        200,
      ),
      ResponseBody.fromString(
        '<div id="continue"><a href="/archiver.php?gid=9&token=x&continue=1">Continue</a></div>',
        200,
      ),
      ResponseBody.fromString(
        '<div id="db"><p><a href="/archive/9/final.zip?autostart=1">Download</a></p></div>',
        200,
      ),
      ResponseBody.fromBytes(zip, 200),
    ]);

    final bytes = await OfficialArchiver(
      dio: Dio()..httpClientAdapter = ad,
      preparePollInterval: Duration.zero,
    ).download(
      session: session,
      limiter: limiter,
      gid: 9,
      token: 'iiiiiiiiii',
      dltype: 'res',
    );

    expect(bytes, zip);
    expect(ad.requests.map((r) => r.method), ['POST', 'POST', 'GET', 'GET']);
    final download = ad.requests.last.uri;
    expect(download.queryParameters['start'], '1');
    expect(download.queryParameters.containsKey('autostart'), isFalse);
  });

  group('断点续传/取消(立即生效)', () {
    test('已取消令牌 → DownloadInterrupt(立即中止,不重试)', () async {
      final token = CancelToken()..cancel('test');
      final ad = _RedirectAdapter([]);
      await expectLater(
        makeArchiver(ad).download(
          session: session,
          limiter: limiter,
          gid: 5,
          token: 'eeeeeeeeee',
          dltype: 'org',
          cancelToken: token,
        ),
        throwsA(isA<DownloadInterrupt>()),
      );
    });

    test('206 续传:带 Range 请求,追加 .part 后完整返回', () async {
      final part = File(
          '${Directory.systemTemp.path}/offic_${DateTime.now().microsecondsSinceEpoch}.part');
      addTearDown(() {
        if (part.existsSync()) part.deleteSync();
      });
      part.writeAsBytesSync(Uint8List.fromList([0x50, 0x4B]));
      final tail = Uint8List.fromList([0x03, 0x04, 1, 2, 3, 4]);
      final zip8 = Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 1, 2, 3, 4]);
      final ad = _RangeAdapter([
        (
          '/archiver.php',
          302,
          'https://taopjgvkhp.hath.network/archive/5/abc/dl.zip',
          null,
          null,
          false
        ),
        (
          '/archive/5/abc/dl.zip',
          206,
          '',
          tail,
          {
            'content-range': ['bytes 2-7/8']
          },
          false
        ),
      ]);
      final bytes = await makeArchiver(ad).download(
        session: session,
        limiter: limiter,
        gid: 5,
        token: 'eeeeeeeeee',
        dltype: 'org',
        partPath: part.path,
      );
      expect(bytes, zip8);
      expect(ad.sentRanges, ['bytes=2-']);
    });

    test('旧准备页污染的 .part 会清空，新任务不携带错误 Range', () async {
      final part = File(
          '${Directory.systemTemp.path}/offic_${DateTime.now().microsecondsSinceEpoch}.part');
      addTearDown(() {
        if (part.existsSync()) part.deleteSync();
      });
      part.writeAsStringSync(
        '<div id="db">Locating archive server and preparing file for download...</div>',
      );
      final zip = Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 4, 3, 2, 1]);
      final ad = _RangeAdapter([
        (
          '/archiver.php',
          302,
          'https://taopjgvkhp.hath.network/archive/10/abc/dl.zip',
          null,
          null,
          false
        ),
        ('/archive/10/abc/dl.zip', 200, '', zip, null, false),
      ]);

      final bytes = await makeArchiver(ad).download(
        session: session,
        limiter: limiter,
        gid: 10,
        token: 'jjjjjjjjjj',
        dltype: 'org',
        partPath: part.path,
      );

      expect(bytes, zip);
      expect(ad.sentRanges, isEmpty);
    });

    test('416 且分片恰好完整 → 直接采用 .part(不重传)', () async {
      final part = File(
          '${Directory.systemTemp.path}/offic_${DateTime.now().microsecondsSinceEpoch}.part');
      addTearDown(() {
        if (part.existsSync()) part.deleteSync();
      });
      final zip = Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 1, 2, 3, 4]);
      part.writeAsBytesSync(zip);
      final ad = _RangeAdapter([
        (
          '/archiver.php',
          302,
          'https://taopjgvkhp.hath.network/archive/6/abc/dl.zip',
          null,
          null,
          false
        ),
        (
          '/archive/6/abc/dl.zip',
          416,
          '',
          Uint8List(0),
          {
            'content-range': ['bytes */8']
          },
          false
        ),
      ]);
      final bytes = await makeArchiver(ad).download(
        session: session,
        limiter: limiter,
        gid: 6,
        token: 'ffffffffff',
        dltype: 'org',
        partPath: part.path,
      );
      expect(bytes, zip);
      expect(ad.getCalls, 2, reason: 'POST + GET 各一次,分片已完整不重传');
    });

    test('416 且大小不匹配时保留断点，不静默重下', () async {
      final part = File(
          '${Directory.systemTemp.path}/offic_${DateTime.now().microsecondsSinceEpoch}.part');
      addTearDown(() {
        if (part.existsSync()) part.deleteSync();
      });
      part.writeAsBytesSync(Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 1, 2]));
      final zip10 =
          Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 1, 2, 3, 4, 5, 6]);
      final ad = _RangeAdapter([
        (
          '/archiver.php',
          302,
          'https://taopjgvkhp.hath.network/archive/7/abc/dl.zip',
          null,
          null,
          false
        ),
        // 带 Range → 416/新大小 10;不带 Range → 200 完整文件
        (
          '/archive/7/abc/dl.zip',
          416,
          '',
          Uint8List(0),
          {
            'content-range': ['bytes */10']
          },
          true
        ),
        ('/archive/7/abc/dl.zip', 200, '', zip10, null, false),
      ]);
      await expectLater(
          makeArchiver(ad).download(
            session: session,
            limiter: limiter,
            gid: 7,
            token: 'gggggggggg',
            dltype: 'org',
            partPath: part.path,
          ),
          throwsA(isA<ArchiveResumeException>()));
      expect(await part.readAsBytes(), [0x50, 0x4B, 0x03, 0x04, 1, 2]);
      expect(ad.sentRanges, ['bytes=6-'], reason: '不能发起从头下载');
    });

    test('字节进度回调 onBytes', () async {
      final zip = Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 9, 9]);
      final ad = _RedirectAdapter([
        (
          '/archiver.php',
          302,
          'https://taopjgvkhp.hath.network/archive/8/abc/dl.zip',
          null
        ),
        ('/archive/8/abc/dl.zip', 200, '', zip),
      ]);
      final reports = <(int, int?)>[];
      await makeArchiver(ad).download(
        session: session,
        limiter: limiter,
        gid: 8,
        token: 'hhhhhhhhhh',
        dltype: 'org',
        onBytes: (r, t) => reports.add((r, t)),
      );
      expect(reports, isNotEmpty);
      expect(reports.last.$1, zip.length);
    });
  });
}

class _BoundedAdapter implements HttpClientAdapter {
  _BoundedAdapter(this.supported, {this.chunked = false});
  final bool supported;
  final bool chunked;
  final ranges = <String?>[];
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    if (options.path.contains('archiver.php')) {
      return ResponseBody.fromString('', 302, headers: {
        'location': ['https://a.hath.network/archive/a.zip'],
      });
    }
    final range = options.headers['Range'] as String?;
    ranges.add(range);
    if (chunked) {
      return ResponseBody((() async* {
        yield Uint8List.fromList([80, 75, 3, 4]);
        await Future<void>.delayed(const Duration(milliseconds: 100));
        yield Uint8List.fromList([5, 6, 7, 8]);
      })(), 200, headers: {
        'content-length': ['8']
      });
    }
    if (supported && range == 'bytes=2-7') {
      return ResponseBody.fromBytes([3, 4, 5, 6, 7, 8], 206,
          headers: {
            'content-range': ['bytes 2-7/8'],
            'content-length': ['6'],
          });
    }
    return ResponseBody.fromBytes([80, 75, 3, 4, 5, 6, 7, 8], 200,
        headers: {
          'content-length': ['8']
        });
  }

  @override
  void close({bool force = false}) {}
}

class _SequenceAdapter implements HttpClientAdapter {
  _SequenceAdapter(this.responses);

  final List<ResponseBody> responses;
  final List<RequestOptions> requests = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    requests.add(options);
    if (responses.isEmpty) return ResponseBody.fromString('not found', 404);
    return responses.removeAt(0);
  }

  @override
  void close({bool force = false}) {}
}

/// 支持 Range/自定义响应头/按是否带 Range 分流的路由模拟器。
class _RangeAdapter implements HttpClientAdapter {
  _RangeAdapter(this.routes);

  /// path 前缀 → (status, location, body, extraHeaders, 是否仅对带 Range 的请求生效);
  /// 后一个为 false 且带 Range 的请求会继续匹配下一条。
  final List<
          (String, int, String, Uint8List?, Map<String, List<String>>?, bool)>
      routes;
  int getCalls = 0;
  final List<String> sentRanges = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    getCalls++;
    final range = options.headers['Range'] as String?;
    if (range != null) sentRanges.add(range);
    final path = options.path;
    for (final (prefix, status, loc, body, extra, onlyWithRange) in routes) {
      if (!path.contains(prefix)) continue;
      if (onlyWithRange && range == null) continue;
      return ResponseBody.fromBytes(
        body ?? Uint8List(0),
        status,
        headers: {
          if (loc.isNotEmpty) 'location': [loc],
          ...?extra,
        },
      );
    }
    return ResponseBody.fromString('not found', 404);
  }

  @override
  void close({bool force = false}) {}
}
