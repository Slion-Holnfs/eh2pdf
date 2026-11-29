import 'vault_fixture.dart';
import 'dart:async';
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
      this.shortRange = false,
      this.reloadKey});

  final bool originalQuota;
  final bool shortRange;
  final String? reloadKey;
  final nlValues = <String?>[];
  String? imageRange;

  int handshakeFailures;
  int imageRequests = 0;
  int originalRequests = 0;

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
      nlValues.add(uri.queryParameters['nl']);
      return ResponseBody.fromString('''
        <img id="img" src="https://ehgt.org/r/resampled.png" />
        ${originalQuota ? '<div id="i6"><div><a id="x">info</a></div><div><a href="https://ehgt.org/original">original</a></div></div>' : ''}
        ${reloadKey == null ? '' : '<a id="loadfail" onclick="return nl(\'$reloadKey\')">Retry</a>'}
      ''', 200);
    }
    if (originalQuota && uri.path == '/original') {
      originalRequests++;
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

  test('重采样换节点时保持降级并用完原有重试预算', () async {
    final adapter = _SizeAndTlsAdapter(
      originalQuota: true,
      handshakeFailures: 99,
      reloadKey: 'local',
    );
    final token = CancelToken();
    addTearDown(() => token.cancel());
    final client = EhClient(
      session: EhSession(),
      limiter: RateLimiter(minInterval: Duration.zero),
      dio: Dio()..httpClientAdapter = adapter,
    );
    await expectLater(
      DirectDownloader(
        client: client,
        concurrency: 1,
        retries: 2,
        pageDelayMs: 0,
      )
          .downloadAll(
            _url,
            _meta,
            Config.dirOverride!,
            imageSize: 'original',
            cancelToken: token,
          )
          .timeout(const Duration(seconds: 8)),
      throwsStateError,
    );
    expect(adapter.originalRequests, 1);
    expect(adapter.imageRequests, 2);
    expect(adapter.nlValues, [null, 'local']);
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

  test('直下多图并发不因账号 3 秒限速器退化为串行', () async {
    final tmp = await Directory.systemTemp.createTemp('eh2pdf_direct_par_');
    addTearDown(() => tmp.delete(recursive: true));
    final adapter = _ConcurrentDirectAdapter(pageCount: 4);
    final client = EhClient(
      session: EhSession(),
      // 模拟真实账号默认的 3 秒限速器：此前会强制所有直下 worker 串行等待 3 秒。
      limiter: RateLimiter(minInterval: const Duration(seconds: 3)),
      dio: Dio()..httpClientAdapter = adapter,
    );
    const meta = GalleryMeta(
      gid: 200001,
      token: 'token12345',
      site: EhSite.ehentai,
      title: 'parallel',
      filecount: 4,
    );
    final url =
        ParsedUrl(site: EhSite.ehentai, gid: 200001, token: 'token12345');
    final watch = Stopwatch()..start();
    final paths = await DirectDownloader(
      client: client,
      concurrency: 4,
      retries: 1,
      pageDelayMinMs: 50,
      pageDelayMaxMs: 50,
    ).downloadAll(url, meta, tmp.path);
    watch.stop();
    expect(paths, hasLength(4));
    expect(adapter.maxActiveImages, greaterThanOrEqualTo(3),
        reason: '多路并发直下应同时下载多张图片');
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)),
        reason: '不应被 3 秒账号串行限速器拉长到 10 秒以上');
  });

  test('四路直下图页请求遵守固定的最短间隔', () async {
    // Replay the review's full 12-second interval on demand.
    final replay = Platform.environment['EH2PDF_REPLAY_REVIEW'] == '1';
    final intervalMs = replay ? 12000 : 250;
    final adapter = _ConcurrentDirectAdapter(
      pageCount: 4,
      gid: 123456,
      imageDelay: Duration.zero,
    );
    final client = EhClient(
      session: EhSession(),
      limiter: RateLimiter(minInterval: const Duration(seconds: 3)),
      dio: Dio()..httpClientAdapter = adapter,
    );
    final paths = await DirectDownloader(
      client: client,
      concurrency: 4,
      retries: 1,
      pageDelayMinMs: intervalMs,
      pageDelayMaxMs: intervalMs,
    ).downloadAll(
      _url,
      const GalleryMeta(
        gid: 123456,
        token: 'token12345',
        site: EhSite.ehentai,
        title: 'test',
        filecount: 4,
      ),
      Config.dirOverride!,
    );
    expect(paths, hasLength(4));
    final times = adapter.pageRequests;
    expect(times, hasLength(4));
    for (var i = 1; i < times.length; i++) {
      expect(times[i] - times[i - 1],
          greaterThanOrEqualTo(Duration(milliseconds: intervalMs - 2)));
    }
    if (replay) {
      print('Four image page requests spanned ${times.last - times.first}');
    }
  }, timeout: Timeout(const Duration(seconds: 70)));

  test('直下节点异常(reParse)时携带 nl reloadKey 切换节点并成功', () async {
    final tmp = await Directory.systemTemp.createTemp('eh2pdf_direct_nl_');
    addTearDown(() => tmp.delete(recursive: true));
    final adapter = _ReloadKeyAdapter();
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
    expect(paths, hasLength(1));
    expect(await File(paths.single).readAsBytes(), _SizeAndTlsAdapter.image);
    expect(adapter.nlValues, [null, '26515-496555']);
  });

  test('单 worker 致命失败立即取消同组其余 worker 并抛出首个真实错误', () async {
    final tmp = await Directory.systemTemp.createTemp('eh2pdf_direct_abort_');
    addTearDown(() => tmp.delete(recursive: true));
    final adapter = _SiblingAbortAdapter();
    final client = EhClient(
      session: EhSession(),
      limiter: RateLimiter(minInterval: Duration.zero),
      dio: Dio()..httpClientAdapter = adapter,
    );
    const meta = GalleryMeta(
      gid: 200002,
      token: 'token12345',
      site: EhSite.ehentai,
      title: 'abort',
      filecount: 3,
    );
    final url =
        ParsedUrl(site: EhSite.ehentai, gid: 200002, token: 'token12345');
    await expectLater(
      DirectDownloader(
        client: client,
        concurrency: 3,
        retries: 1,
        pageDelayMs: 0,
      ).downloadAll(url, meta, tmp.path).timeout(const Duration(seconds: 2)),
      throwsA(isA<EHParseException>()),
    );
    expect(adapter.siblingCancelled, greaterThanOrEqualTo(1));
  });

  test('超大图片响应立即中止底层流，不耗尽带宽读完响应体', () async {
    final tmp = await Directory.systemTemp.createTemp('eh2pdf_direct_huge_');
    addTearDown(() => tmp.delete(recursive: true));
    final adapter = _OversizedImageAdapter();
    final client = EhClient(
      session: EhSession(),
      limiter: RateLimiter(minInterval: Duration.zero),
      dio: Dio()..httpClientAdapter = adapter,
    );
    await expectLater(
      DirectDownloader(
        client: client,
        concurrency: 1,
        retries: 1,
        pageDelayMs: 0,
      ).downloadAll(_url, _meta, tmp.path).timeout(const Duration(seconds: 2)),
      throwsStateError,
    );
    await Future<void>.delayed(const Duration(milliseconds: 30));
    expect(adapter.delivered, lessThan(8));
  });

  test('直下图页收集或解析被取消时统一抛出 DownloadInterrupt', () async {
    final tmp = await Directory.systemTemp.createTemp('eh2pdf_direct_cancel_');
    addTearDown(() => tmp.delete(recursive: true));
    final token = CancelToken();
    final adapter = _CancelDuringCollectAdapter(token);
    final client = EhClient(
      session: EhSession(),
      limiter: RateLimiter(minInterval: Duration.zero),
      cancelToken: token,
      dio: Dio()..httpClientAdapter = adapter,
    );
    await expectLater(
      DirectDownloader(
        client: client,
        concurrency: 1,
        retries: 1,
        pageDelayMs: 0,
        cancelToken: token,
      ).downloadAll(_url, _meta, tmp.path),
      throwsA(isA<DownloadInterrupt>()),
    );
  });
}

class _ConcurrentDirectAdapter implements HttpClientAdapter {
  _ConcurrentDirectAdapter({
    required this.pageCount,
    this.gid = 200001,
    this.imageDelay = const Duration(milliseconds: 400),
  });

  final int pageCount;
  final int gid;
  final Duration imageDelay;
  final _watch = Stopwatch()..start();
  final pageRequests = <Duration>[];
  int activeImages = 0;
  int maxActiveImages = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final uri = options.uri;
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/g/')) {
      final links = [
        for (var i = 1; i <= pageCount; i++)
          '<a href="https://e-hentai.org/s/aaaaaaaaaa/$gid-$i">p$i</a>',
      ].join('\n');
      return ResponseBody.fromString(links, 200);
    }
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/s/')) {
      pageRequests.add(_watch.elapsed);
      final page = uri.path.split('-').last;
      return ResponseBody.fromString(
          '<img id="img" src="https://ehgt.org/r/p$page.png" />', 200);
    }
    if (uri.host == 'ehgt.org') {
      activeImages++;
      if (activeImages > maxActiveImages) maxActiveImages = activeImages;
      try {
        if (imageDelay > Duration.zero) await Future<void>.delayed(imageDelay);
        return ResponseBody.fromBytes(_SizeAndTlsAdapter.image, 200);
      } finally {
        activeImages--;
      }
    }
    return ResponseBody.fromString('not found', 404);
  }

  @override
  void close({bool force = false}) {}
}

class _ReloadKeyAdapter implements HttpClientAdapter {
  final nlValues = <String?>[];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final uri = options.uri;
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/g/')) {
      return ResponseBody.fromString(
          '<a href="https://e-hentai.org/s/aaaaaaaaaa/123456-1">p1</a>', 200);
    }
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/s/')) {
      final nl = uri.queryParameters['nl'];
      nlValues.add(nl);
      final imgUrl = nl == null
          ? 'https://ehgt.org/r/bad-node.png'
          : 'https://ehgt.org/r/good-node.png';
      return ResponseBody.fromString('''
        <img id="img" src="$imgUrl" />
        <a id="loadfail" onclick="return nl('26515-496555')">reload</a>
      ''', 200);
    }
    if (uri.path == '/r/bad-node.png') {
      return ResponseBody.fromString(
          'Downloading original files or invalid key: Invalid token', 200);
    }
    if (uri.path == '/r/good-node.png') {
      return ResponseBody.fromBytes(_SizeAndTlsAdapter.image, 200);
    }
    return ResponseBody.fromString('not found', 404);
  }

  @override
  void close({bool force = false}) {}
}

class _SiblingAbortAdapter implements HttpClientAdapter {
  int siblingCancelled = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final uri = options.uri;
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/g/')) {
      return ResponseBody.fromString('''
        <a href="https://e-hentai.org/s/aaaaaaaaaa/200002-1">p1</a>
        <a href="https://e-hentai.org/s/aaaaaaaaaa/200002-2">p2</a>
        <a href="https://e-hentai.org/s/aaaaaaaaaa/200002-3">p3</a>
      ''', 200);
    }
    if (uri.host == 'e-hentai.org' && uri.path.endsWith('-1')) {
      await Future<void>.delayed(const Duration(milliseconds: 20));
      return ResponseBody.fromString(
          '<img id="img" src="https://ehgt.org/g/509.gif" />', 200);
    }
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/s/')) {
      final gate = Completer<void>();
      cancelFuture?.then((_) {
        siblingCancelled++;
        if (!gate.isCompleted) gate.complete();
      });
      await gate.future.timeout(const Duration(seconds: 5), onTimeout: () {});
      throw DioException.requestCancelled(
          requestOptions: options, reason: 'sibling aborted');
    }
    return ResponseBody.fromString('not found', 404);
  }

  @override
  void close({bool force = false}) {}
}

class _OversizedImageAdapter implements HttpClientAdapter {
  int delivered = 0;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    final uri = options.uri;
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/g/')) {
      return ResponseBody.fromString(
          '<a href="https://e-hentai.org/s/aaaaaaaaaa/123456-1">p1</a>', 200);
    }
    if (uri.host == 'e-hentai.org' && uri.path.startsWith('/s/')) {
      return ResponseBody.fromString(
          '<img id="img" src="https://ehgt.org/r/huge.png" />', 200);
    }
    return ResponseBody(
      (() async* {
        for (var i = 0; i < 1000; i++) {
          await Future<void>.delayed(const Duration(milliseconds: 2));
          delivered++;
          yield Uint8List.fromList(_SizeAndTlsAdapter.image);
        }
      })(),
      200,
      headers: {
        'content-length': ['${(2 << 30) + 1}'],
      },
    );
  }

  @override
  void close({bool force = false}) {}
}

class _CancelDuringCollectAdapter implements HttpClientAdapter {
  _CancelDuringCollectAdapter(this.token);

  final CancelToken token;

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    token.cancel('user cancelled');
    throw DioException.requestCancelled(
        requestOptions: options, reason: 'user cancelled');
  }

  @override
  void close({bool force = false}) {}
}
