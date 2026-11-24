import 'vault_fixture.dart';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

class _ResumeAdapter implements HttpClientAdapter {
  String? range;
  bool galleryAuthenticated = false;
  bool imageAuthenticated = false;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final uri = options.uri;
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/g/')) {
      galleryAuthenticated = options.headers.containsKey('Cookie');
      return ResponseBody.fromString('''
        <a href="https://e-hentai.org/s/aaaaaaaaaa/123456-1">page</a>
      ''', 200);
    }
    if (uri.host == 'ehgt.org' && uri.path.startsWith('/r/')) {
      imageAuthenticated = options.headers.containsKey('Cookie');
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

class _SizeAndTlsAdapter implements HttpClientAdapter {
  _SizeAndTlsAdapter(
      {this.handshakeFailures = 0,
      this.originalQuota = false,
      this.shortRange = false});

  final bool originalQuota;
  final bool shortRange;
  String? imageRange;

  int handshakeFailures;
  int imageRequests = 0;

  static const image = <int>[0x89, 0x50, 0x4e, 0x47, 0x0d, 0x0a, 0x1a, 0x0a];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final uri = options.uri;
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/g/')) {
      return ResponseBody.fromString('''
        <a href="https://e-hentai.org/s/aaaaaaaaaa/123456-1">page</a>
      ''', 200);
    }
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/s/')) {
      return ResponseBody.fromString('''
        <img id="img" src="https://ehgt.org/r/resampled.png" />
        ${originalQuota ? '<div id="i6"><div><a id="x">info</a></div><div><a href="https://ehgt.org/original">original</a></div></div>' : ''}
      ''', 200);
    }
    if (originalQuota && uri.path == '/original') {
      return ResponseBody.fromString(
          'Downloading original files of this gallery requires GP, and you do not have enough.',
          200);
    }
    if (uri.host == 'ehgt.org') {
      imageRange = options.headers['Range'] as String?;
      if (shortRange)
        return ResponseBody.fromBytes([1, 2], 206,
            headers: {
              'content-range': ['bytes 2-7/8']
            });
      imageRequests++;
      if (imageRequests <= handshakeFailures) {
        throw const HandshakeException(
            'Connection terminated during handshake');
      }
      return ResponseBody.fromBytes(image, 200);
    }
    return ResponseBody.fromString('not found', 404);
  }

  @override
  void close({bool force = false}) {}
}

GalleryMeta get _meta => const GalleryMeta(
      gid: 123456,
      token: 'token12345',
      site: EhSite.ehentai,
      title: 'test',
      filecount: 1,
    );

ParsedUrl get _url =>
    ParsedUrl(site: EhSite.ehentai, gid: 123456, token: 'token12345');

void main() {
  useTestVault();
  test('原图配额回退会从头下载显示图，单次尝试也能完成', () async {
    final tmp = await Directory.systemTemp.createTemp('eh2pdf_fallback_');
    addTearDown(() => tmp.delete(recursive: true));
    final adapter = _SizeAndTlsAdapter(originalQuota: true);
    final client = EhClient(
        session: EhSession(),
        limiter: RateLimiter(minInterval: Duration.zero),
        dio: Dio()..httpClientAdapter = adapter);
    final paths = await DirectDownloader(client: client, retries: 1)
        .downloadAll(_url, _meta, tmp.path, imageSize: 'original');
    expect(await File(paths.single).readAsBytes(), _SizeAndTlsAdapter.image);
    expect(adapter.imageRange, isNull);
    final entry = GalleryManifest.load(tmp.path, _meta.gid).pages[1]!;
    expect(entry.requestedSize, 'original');
    expect(entry.size, 'resample');
  });

  test('不完整的 206 响应保留断点且不进入完成清单', () async {
    final tmp = await Directory.systemTemp.createTemp('eh2pdf_short_range_');
    addTearDown(() => tmp.delete(recursive: true));
    final part = File(p.join(tmp.path, '${_meta.gid}', '001.part'))
      ..createSync(recursive: true)
      ..writeAsBytesSync([0xff, 0xd8]);
    final client = EhClient(
        session: EhSession(),
        limiter: RateLimiter(minInterval: Duration.zero),
        dio: Dio()..httpClientAdapter = _SizeAndTlsAdapter(shortRange: true));
    await expectLater(
        DirectDownloader(client: client, retries: 1)
            .downloadAll(_url, _meta, tmp.path),
        throwsStateError);
    expect(await part.readAsBytes(), [0xff, 0xd8, 1, 2]);
    expect(GalleryManifest.load(tmp.path, _meta.gid).pages, isEmpty);
  });

  test('已有 .part 时使用 Range 续传并合并为完整图片', () async {
    final tmp = await Directory.systemTemp.createTemp('eh2pdf_resume');
    try {
      final adapter = _ResumeAdapter();
      final dio = Dio()..httpClientAdapter = adapter;
      final client = EhClient(
        session: EhSession(
            account: const Account(
                id: 'local',
                name: 'local',
                ipbMemberId: 'test',
                ipbPassHash: 'test')),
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
      expect(adapter.galleryAuthenticated, isTrue);
      expect(adapter.imageAuthenticated, isFalse);
      expect(paths.single, endsWith('001.jpg'));
      expect(await File(paths.single).readAsBytes(), [0xff, 0xd8, 0xff, 0xd9]);
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('TLS 握手中断会在图片层自动重试并保留任务', () async {
    final tmp = await Directory.systemTemp.createTemp('eh2pdf_tls_retry');
    try {
      final adapter = _SizeAndTlsAdapter(handshakeFailures: 1);
      final client = EhClient(
        session: EhSession(),
        limiter: RateLimiter(minInterval: Duration.zero),
        dio: Dio()..httpClientAdapter = adapter,
      );
      final paths = await DirectDownloader(
        client: client,
        concurrency: 1,
        retries: 2,
        pageDelayMs: 0,
      ).downloadAll(_url, _meta, tmp.path);
      expect(adapter.imageRequests, 2);
      expect(paths.single, endsWith('001.png'));
    } finally {
      await tmp.delete(recursive: true);
    }
  });

  test('从原图切换重采样后只输出新文件并清理旧扩展名', () async {
    final tmp = await Directory.systemTemp.createTemp('eh2pdf_size_switch');
    try {
      final dir = Directory(p.join(tmp.path, '123456'))
        ..createSync(recursive: true);
      final old = File(p.join(dir.path, '001.jpg'))
        ..writeAsBytesSync(const [0xff, 0xd8, 0xff, 0xd9]);
      GalleryManifest(
        gid: 123456,
        token: 'token12345',
        pages: {
          1: ManifestPage(
            page: 1,
            sha1: sha1Hex(old.readAsBytesSync()),
            file: '001.jpg',
            size: 'original',
            requestedSize: 'original',
            url: 'https://e-hentai.org/s/aaaaaaaaaa/123456-1',
          ),
        },
      ).save(tmp.path);

      final adapter = _SizeAndTlsAdapter();
      final client = EhClient(
        session: EhSession(),
        limiter: RateLimiter(minInterval: Duration.zero),
        dio: Dio()..httpClientAdapter = adapter,
      );
      final paths = await DirectDownloader(
        client: client,
        concurrency: 1,
        retries: 1,
        pageDelayMs: 0,
      ).downloadAll(_url, _meta, tmp.path, imageSize: 'resample');

      expect(paths.single, endsWith('001.png'));
      expect(await File(paths.single).readAsBytes(), _SizeAndTlsAdapter.image);
      expect(old.existsSync(), isFalse);
      final entry = GalleryManifest.load(tmp.path, 123456).pages[1]!;
      expect(entry.requestedSize, 'resample');
      expect(entry.size, 'resample');
      expect(entry.file, '001.png');
    } finally {
      await tmp.delete(recursive: true);
    }
  });
}
