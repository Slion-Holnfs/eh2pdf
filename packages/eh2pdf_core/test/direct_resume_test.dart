import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _ResumeAdapter implements HttpClientAdapter {
  String? range;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final uri = options.uri;
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/g/')) {
      return ResponseBody.fromString('''
        <a href="https://e-hentai.org/s/aaaaaaaaaa/123456-1">page</a>
      ''', 200);
    }
    if (uri.host == 'ehgt.org' && uri.path.startsWith('/r/')) {
      range = options.headers['Range'] as String?;
      return ResponseBody.fromBytes(
        const [0xff, 0xd9],
        206,
        headers: {
          'content-range': ['bytes 2-3/4'],
        },
      );
    }
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/s/')) {
      return ResponseBody.fromString('''
        <img id="img" src="https://ehgt.org/r/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.jpg" />
      ''', 200);
    }
    return ResponseBody.fromString('not found', 404);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  test('已有 .part 时使用 Range 续传并合并为完整图片', () async {
    final tmp = await Directory.systemTemp.createTemp('eh2pdf_resume');
    try {
      final adapter = _ResumeAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      final client = EhClient(
        session: EhSession(),
        limiter: RateLimiter(minInterval: Duration.zero),
        dio: dio,
      );
      final dir = Directory(p.join(tmp.path, '123456'))
        ..createSync(recursive: true);
      await File(p.join(dir.path, '001.part')).writeAsBytes([0xff, 0xd8]);
      final meta = const GalleryMeta(
        gid: 123456,
        token: 'token12345',
        site: EhSite.ehentai,
        title: 'test',
        filecount: 1,
      );
      final paths = await DirectDownloader(
        client: client,
        concurrency: 1,
        retries: 1,
        pageDelayMs: 0,
      ).downloadAll(
        ParsedUrl(site: EhSite.ehentai, gid: 123456, token: 'token12345'),
        meta,
        tmp.path,
      );
      expect(adapter.range, 'bytes=2-');
      expect(paths.single, endsWith('001.jpg'));
      expect(await File(paths.single).readAsBytes(), [0xff, 0xd8, 0xff, 0xd9]);
    } finally {
      await tmp.delete(recursive: true);
    }
  });
}
