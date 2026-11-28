import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'fixtures/grayscale_archive.dart';

class _RangeArchiveAdapter implements HttpClientAdapter {
  _RangeArchiveAdapter(this.bytes, {this.ignoreRange = false});

  final bool ignoreRange;
  int delivered = 0;

  final Uint8List bytes;
  final List<String> ranges = [];
  int active = 0;
  int maxActive = 0;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.method == 'HEAD') {
      return ResponseBody(Stream<Uint8List>.empty(), 200, headers: {
        'accept-ranges': ['bytes'],
        'content-length': ['${bytes.length}'],
      });
    }
    final range = options.headers['Range'] as String?;
    if (range == null) return ResponseBody.fromString('range required', 400);
    ranges.add(range);
    if (ignoreRange) {
      return ResponseBody((() async* {
        for (var i = 0; i < 1000; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
          delivered++;
          yield bytes;
        }
      })(), 200);
    }
    final match = RegExp(r'^bytes=(\d+)-(\d+)$').firstMatch(range)!;
    final start = int.parse(match.group(1)!);
    final end = int.parse(match.group(2)!);
    final slice = bytes.sublist(start, end + 1);
    late final Stream<Uint8List> stream;
    stream = (() async* {
      active++;
      if (active > maxActive) maxActive = active;
      try {
        for (var offset = 0; offset < slice.length; offset += 32) {
          await Future<void>.delayed(const Duration(milliseconds: 1));
          final next = (offset + 32).clamp(0, slice.length);
          yield Uint8List.fromList(slice.sublist(offset, next));
        }
      } finally {
        active--;
      }
    })();
    return ResponseBody(stream, 206, headers: {
      'content-length': ['${slice.length}'],
      'content-range': ['bytes $start-$end/${bytes.length}'],
    });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test('8 线程恢复优先补齐较新的连续分片，不被旧分段倒退进度', () async {
    final bytes = await readGrayscaleArchive();
    final dir = await Directory.systemTemp.createTemp('archive_mixed_resume_');
    addTearDown(() => dir.delete(recursive: true));
    final part = File('${dir.path}/archive.part');
    final prefix = (bytes.length ~/ 2 ~/ 128) * 128;
    expect(prefix, greaterThan(128));
    await part.writeAsBytes(bytes.sublist(0, prefix));
    await File('${part.path}.segments.json')
        .writeAsString('{"total":${bytes.length}}');
    await File('${part.path}.segment.0').writeAsBytes(bytes.sublist(0, 32));
    await File('${part.path}.segment.1').writeAsBytes(bytes.sublist(128, 144));
    final adapter = _RangeArchiveAdapter(bytes);
    final dio = Dio()..httpClientAdapter = adapter;
    addTearDown(() => dio.close(force: true));
    final progress = <int>[];
    final result = await downloadParallelArchive(
      dio: dio,
      initial: Uri.parse('https://archive.example/a.zip'),
      part: part,
      concurrency: 8,
      maxBytes: 1 << 20,
      headersFor: (_) => const {},
      isAllowed: (_) => true,
      segmentBytes: 128,
      onBytes: (received, _) => progress.add(received),
    );
    expect(result, bytes);
    expect(progress.first, prefix);
    for (final range in adapter.ranges) {
      final start =
          int.parse(RegExp(r'bytes=(\d+)').firstMatch(range)!.group(1)!);
      expect(start, greaterThanOrEqualTo(prefix), reason: '不得重下连续缓存已有的字节');
    }
  });
  test('切回单连接复用连续分段前缀，不拼接有缺口的后续段', () async {
    final dir = await Directory.systemTemp.createTemp('archive_prefix_');
    addTearDown(() => dir.delete(recursive: true));
    final part = File(p.join(dir.path, 'archive.part'));
    const segmentSize = 8 * 1024 * 1024;
    await File('${part.path}.segments.json')
        .writeAsString('{"total":25165824}');
    await part.writeAsBytes([7, 7]);
    await File('${part.path}.segment.0')
        .writeAsBytes(Uint8List(segmentSize)..fillRange(0, segmentSize, 7));
    await File('${part.path}.segment.1').writeAsBytes([8, 9, 10]);
    await File('${part.path}.segment.2').writeAsBytes([11, 12]);
    await restoreArchivePrefix(part);
    expect(await part.length(), segmentSize + 3);
    expect(await part.openRead(segmentSize - 1).expand((c) => c).toList(),
        [7, 8, 9, 10]);
    await restoreArchivePrefix(part);
    expect(await part.length(), segmentSize + 3);
    expect(await File('${part.path}.segment.2').readAsBytes(), [11, 12]);
  });

  test('服务器忽略 Range 时取消完整响应，不空耗下载流量', () async {
    final adapter = _RangeArchiveAdapter(await readGrayscaleArchive(),
        ignoreRange: true);
    final dio = Dio()..httpClientAdapter = adapter;
    final dir = await Directory.systemTemp.createTemp('ignored_range_');
    addTearDown(() async {
      dio.close(force: true);
      await dir.delete(recursive: true);
    });
    await expectLater(
        downloadParallelArchive(
          dio: dio,
          initial: Uri.parse('https://archive.example/a.zip'),
          part: File('${dir.path}/a.part'),
          concurrency: 4,
          maxBytes: 1 << 20,
          headersFor: (_) => const {},
          isAllowed: (_) => true,
          segmentBytes: 128,
        ).timeout(const Duration(seconds: 2)),
        throwsA(isA<ParallelArchiveUnsupported>()));
    expect(adapter.delivered, lessThan(8));
  });
  test('8 线程暂停后从分段文件恢复并校验完整 ZIP', () async {
    final bytes = await readGrayscaleArchive();
    final adapter = _RangeArchiveAdapter(bytes);
    final dio = Dio()..httpClientAdapter = adapter;
    final dir = await Directory.systemTemp.createTemp('parallel_archive_');
    addTearDown(() async {
      dio.close(force: true);
      await dir.delete(recursive: true);
    });
    final part = File('${dir.path}/archive.part');
    final firstToken = CancelToken();

    await expectLater(
      downloadParallelArchive(
        dio: dio,
        initial: Uri.parse('https://archive.example/file.zip'),
        part: part,
        concurrency: 8,
        maxBytes: 1 << 20,
        headersFor: (_) => const {},
        isAllowed: (_) => true,
        cancelToken: firstToken,
        segmentBytes: 128,
        onBytes: (received, _) {
          if (received >= 128) firstToken.cancel();
        },
      ),
      throwsA(isA<DownloadInterrupt>()),
    );
    final firstRanges = adapter.ranges.length;
    expect(firstRanges, greaterThan(1));

    final restored = await downloadParallelArchive(
      dio: dio,
      initial: Uri.parse('https://archive.example/file.zip'),
      part: part,
      concurrency: 8,
      maxBytes: 1 << 20,
      headersFor: (_) => const {},
      isAllowed: (_) => true,
      segmentBytes: 128,
    );

    expect(restored, bytes);
    expect(adapter.maxActive, greaterThan(1));
    final resumedRanges = adapter.ranges.skip(firstRanges);
    expect(
      resumedRanges.any((range) {
        final start =
            int.parse(RegExp(r'bytes=(\d+)').firstMatch(range)!.group(1)!);
        return start % 128 != 0;
      }),
      isTrue,
      reason: '恢复请求应从已写入的分段偏移继续',
    );
    expect(
      dir.listSync().whereType<File>().map((file) => file.path),
      isNot(contains(predicate<String>((path) => path.contains('.segment.')))),
    );
  });

  test('并发归档遇到 404/410 立即抛 ParallelArchiveGoneException 不退避重试', () async {
    final dir = await Directory.systemTemp.createTemp('parallel_gone_');
    addTearDown(() => dir.delete(recursive: true));
    var rangeRequests = 0;
    final dio = Dio()
      ..httpClientAdapter = _GoneParallelAdapter(onRange: () => rangeRequests++);
    addTearDown(() => dio.close(force: true));
    await expectLater(
      downloadParallelArchive(
        dio: dio,
        initial: Uri.parse('https://archive.example/expired.zip'),
        part: File('${dir.path}/archive.part'),
        concurrency: 2,
        maxBytes: 1 << 20,
        headersFor: (_) => const {},
        isAllowed: (_) => true,
        segmentBytes: 128,
      ).timeout(const Duration(seconds: 2)),
      throwsA(isA<ParallelArchiveGoneException>()),
    );
    expect(rangeRequests, lessThanOrEqualTo(2));
  });
}

class _GoneParallelAdapter implements HttpClientAdapter {
  _GoneParallelAdapter({required this.onRange});

  final void Function() onRange;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (options.method == 'HEAD') {
      return ResponseBody(Stream<Uint8List>.empty(), 200, headers: {
        'accept-ranges': ['bytes'],
        'content-length': ['512'],
      });
    }
    onRange();
    return ResponseBody.fromString('gone', 410);
  }

  @override
  void close({bool force = false}) {}
}
