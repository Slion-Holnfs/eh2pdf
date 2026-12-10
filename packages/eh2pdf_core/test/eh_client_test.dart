import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:test/test.dart';

class _CancelAwareAdapter implements HttpClientAdapter {
  _CancelAwareAdapter({this.holdUntilCancel = false, this.throwHttpOnCancel = false});

  final bool holdUntilCancel;
  final bool throwHttpOnCancel;
  int requests = 0;
  final started = Completer<void>();

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    requests++;
    if (!started.isCompleted) started.complete();
    if (holdUntilCancel) {
      final gate = Completer<void>();
      cancelFuture?.then((_) {
        if (!gate.isCompleted) gate.complete();
      });
      await gate.future;
      if (throwHttpOnCancel) {
        throw const HttpException('Connection cancelled');
      }
      throw DioException.requestCancelled(
        requestOptions: options,
        reason: 'paused',
      );
    }
    return ResponseBody.fromString('', 200);
  }

  @override
  void close({bool force = false}) {}
}

/// 夹具按真实 EH 图页结构:#i6 内 4 个 div 锚点(f_shash/#/loadfail/原图),
/// 原图 = loadfail 锚点父节点下一个兄弟里的 <a>(JHenTai 选择器语义)。
String _pageHtml({
  String imgUrl = 'https://ehgt.org/g/1000/abcdef.jpg',
}) =>
    '''
<html><body>
<img id="img" src="$imgUrl" style="height:1737px;width:1280px" onload="update_window_extents()"/>
<div id="i6">
<div><img class="mr"/><a href="https://e-hentai.org/?f_shash=464449c71df205fac1423f1c7e67d25eba84abc7&amp;fs_fr=1"></a></div>
<div><img class="mr"/><a href="#" onclick="prompt('Copy the URL below.', 'https://e-hentai.org/r/152e3ad23e4e1d83667b32aa49319815c03665a7')"></a></div>
<div><img class="mr"/><a href="#" id="loadfail" onclick="return nl('26515-496555')"></a></div>
<div><img class="mr"/><a href="https://e-hentai.org/fullimg/4143087/1/aaaa/01.webp"></a></div>
</div>
</body></html>
''';

void main() {
  final client = EhClient(session: EhSession(), limiter: RateLimiter());

  group('extractImagePage(移植自 JHenTai imagePage2GalleryImage)', () {
    test('提取显示图/原图/哈希/尺寸/重载 key', () {
      final info = client.extractImagePage(_pageHtml());
      expect(info.url, 'https://ehgt.org/g/1000/abcdef.jpg');
      expect(info.width, 1280);
      expect(info.height, 1737);
      expect(info.originalUrl,
          'https://e-hentai.org/fullimg/4143087/1/aaaa/01.webp');
      // f_shash = 原图 SHA-1;r/ token = 重采样 SHA-1(实抓页面实证)
      expect(info.originalHash, '464449c71df205fac1423f1c7e67d25eba84abc7');
      expect(info.resampleHash, '152e3ad23e4e1d83667b32aa49319815c03665a7');
      expect(info.expectedHashFor(info.originalUrl!), info.originalHash);
      expect(info.expectedHashFor(info.url), info.resampleHash);
      expect(info.reloadKey, '26515-496555');
      expect(info.downloadUrl, info.originalUrl);
    });

    test('H@H 自定义端口直连图页(回归:端口被 HTTPS 白名单误杀)', () {
      final info = client.extractImagePage(_pageHtml(
        imgUrl:
            'https://eqqjkwj.snjzqvlmaymm.hath.network:54538/h/f285be213fbcf1d78958ddee1b250c3a463ffeed-84932-1280-1871-wbp/keystamp=1787661600-f23b16ecaa;fileindex=259910540;xres=1280/1.webp',
      ));
      expect(info.url, contains('hath.network:54538/h/'));
      expect(info.url, contains('xres=1280'));
    });

    test('509 配额页 → EHParseException(exceedLimit)', () {
      expect(
        () => client
            .extractImagePage(_pageHtml(imgUrl: 'https://ehgt.org/g/509.gif')),
        throwsA(isA<EHParseException>()
            .having((e) => e.type, 'type', EHParseExceptionType.exceedLimit)),
      );
    });

    test('无 #img → EHParseException', () {
      expect(() => client.extractImagePage('<html></html>'),
          throwsA(isA<EHParseException>()));
    });

    test('无原图锚点时 downloadUrl 回退显示图', () {
      final html = _pageHtml().replaceAll(
          '<div><img class="mr"/><a href="https://e-hentai.org/fullimg/4143087/1/aaaa/01.webp"></a></div>',
          '');
      final info = client.extractImagePage(html);
      expect(info.originalUrl, isNull);
      expect(info.downloadUrl, info.url);
    });
  });

  group('classifySiteError(移植自 JHenTai _emitEHExceptionIfFailed)', () {
    test('空响应 → blankBody', () {
      final e = EhClient.classifySiteError('');
      expect(e?.type, EHSiteExceptionType.blankBody);
    });

    test('封禁文案 → banned', () {
      final e = EhClient.classifySiteError(
          'Your IP address has been temporarily banned...');
      expect(e?.type, EHSiteExceptionType.banned);
      final e2 = EhClient.classifySiteError(
          'This IP address has been permanently banned...');
      expect(e2?.type, EHSiteExceptionType.banned);
    });

    test('配额文案 → exceedLimit(默认暂停全部)', () {
      final e = EhClient.classifySiteError(
          'You have exceeded your image viewing limits.');
      expect(e?.type, EHSiteExceptionType.exceedLimit);
      expect(e?.shouldPauseAllDownloadTasks, isTrue);
    });

    test('fatal error → ehServerError(不暂停全部)', () {
      final e = EhClient.classifySiteError(
          'Page load has been aborted due to a fatal error');
      expect(e?.type, EHSiteExceptionType.ehServerError);
      expect(e?.shouldPauseAllDownloadTasks, isFalse);
    });

    test('正常页面 → null', () {
      expect(EhClient.classifySiteError('<html>gallery page</html>'), isNull);
    });
  });

  group('a404Hint(移植自 JHenTai a404Page2GalleryDeletedHint)', () {
    test('移除画廊', () {
      final hint = EhClient.a404Hint(
          '<div class="d"><p>This gallery has been removed, and is unavailable for viewing.</p></div>');
      expect(hint, '该图廊已被移除');
    });

    test('版权申诉', () {
      final hint = EhClient.a404Hint(
          '<div class="d"><p>This gallery is unavailable due to a copyright claim by Wani Magazine.</p></div>');
      expect(hint, contains('版权申诉'));
    });

    test('无提示 → null', () {
      expect(EhClient.a404Hint('<html></html>'), isNull);
    });
  });

  group('proxyDirective(对齐 JHenTai ProxyConfig 语义)', () {
    test('http/socks5/direct/缺省端口', () {
      expect(EhClient.proxyDirective('http://127.0.0.1:7890'),
          'PROXY 127.0.0.1:7890');
      expect(EhClient.proxyDirective('socks5://127.0.0.1:1080'),
          'SOCKS5 127.0.0.1:1080');
      expect(EhClient.proxyDirective('socks5://127.0.0.1'),
          'SOCKS5 127.0.0.1:1080');
      expect(EhClient.proxyDirective('direct'), 'DIRECT');
      expect(EhClient.proxyDirective(null), 'DIRECT');
      expect(EhClient.proxyDirective('localhost:8080'), 'PROXY localhost:8080');
      expect(EhClient.proxyDirective('http://'), isNull);
    });
  });

  group('extractCoverUrl(移植自 JHenTai #gd1 解析)', () {
    test('img[data-src] 标记', () {
      final url = EhClient.extractCoverUrl(
          '<div id="gd1"><div><img id="gd1" data-src="https://ehgt.org/g/100/cover.jpg"/></div></div>');
      expect(url, 'https://ehgt.org/g/100/cover.jpg');
    });

    test('// 前缀补 https', () {
      final url = EhClient.extractCoverUrl(
          '<div id="gd1"><img src="//ehgt.org/g/100/cover.jpg"/></div>');
      expect(url, 'https://ehgt.org/g/100/cover.jpg');
    });

    test('回退 #gd1 > div style url()(JHenTai 同款正则)', () {
      final url = EhClient.extractCoverUrl(
          '<div id="gd1"><div style="position:relative; width:250px;height:356px;background:transparent url(https://ehgt.org/g/100/cover.jpg) 0 0 no-repeat"></div></div>');
      expect(url, 'https://ehgt.org/g/100/cover.jpg');
    });

    test('无封面 → null', () {
      expect(EhClient.extractCoverUrl('<html></html>'), isNull);
    });
  });

  group('parseGalleryPage 日语标题', () {
    test('#gj 提取 titleJpn', () {
      final client = EhClient(session: EhSession(), limiter: RateLimiter());
      final meta = client.parseGalleryPage(
        '<html><head><title>Romanized Title - E-Hentai Galleries</title></head>'
            '<body><h1 id="gn">Romanized Title</h1><h1 id="gj">日本語タイトル</h1></body></html>',
        parseUrl('https://e-hentai.org/g/123456/abcdef1234/')!,
        'abcdef1234',
      );
      expect(meta.title, 'Romanized Title');
      expect(meta.titleJpn, '日本語タイトル');
    });

    test('无 #gj → titleJpn null', () {
      final client = EhClient(session: EhSession(), limiter: RateLimiter());
      final meta = client.parseGalleryPage(
        '<html><head><title>T - E-Hentai Galleries</title></head></html>',
        parseUrl('https://e-hentai.org/g/123456/abcdef1234/')!,
        'abcdef1234',
      );
      expect(meta.titleJpn, isNull);
    });
  });

  test('重定向 host 白名单(回归:\$ 字面美元符号 bug)', () {
    expect(isEhSiteHost('e-hentai.org'), isTrue);
    expect(isEhSiteHost('www.e-hentai.org'), isTrue);
    expect(isEhSiteHost('forums.e-hentai.org'), isTrue);
    expect(isEhSiteHost('exhentai.org'), isTrue);
    expect(isEhSiteHost('ehgt.org'), isFalse);
    expect(isEhSiteHost('evil.com'), isFalse);
    expect(isEhSiteHost('e-hentai.org.evil.com'), isFalse);
    expect(isEhSiteHost('e-hentai.org:443'), isFalse);
  });

  test('图片 URL 只允许 HTTPS 官方图片域名(端口不设限:H@H 直连)', () {
    expect(isAllowedImageUri(Uri.parse('https://ehgt.org/g/1/a.jpg')), isTrue);
    expect(isAllowedImageUri(Uri.parse('https://hath.network/a.jpg')), isTrue);
    expect(isAllowedImageUri(Uri.parse('http://ehgt.org/g/1/a.jpg')), isFalse);
    expect(isAllowedImageUri(Uri.parse('https://evil.example/a.jpg')), isFalse);
    expect(isAllowedImageUri(Uri.parse('https://ehgt.org.evil.example/a.jpg')),
        isFalse);
    // 回归:2025+ H@H 节点在自定义端口直连出图(实测 :1064/:8686/:18000/
    // :50123/:51212/:52431/:54538/:58008),此前强制 443 整批误杀
    expect(
        isAllowedImageUri(Uri.parse(
            'https://eqqjkwj.snjzqvlmaymm.hath.network:54538/h/f285be213fbcf1d78958ddee1b250c3a463ffeed-84932-1280-1871-wbp/keystamp=1787661600-f23b16ecaa;fileindex=259910540;xres=1280/1.webp')),
        isTrue);
    expect(
        isAllowedImageUri(Uri.parse(
            'https://cyelmie.sglanhoqbmpn.hath.network:1064/h/x.webp')),
        isTrue);
    // 页面/API 域名仍要求 443(带端口的页面地址视为异常)
    expect(isAllowedEhSiteUri(Uri.parse('https://exhentai.org:8443/s/xxx')),
        isFalse);
  });

  test('图页链接提取会丢弃外部主机', () {
    final doc = html_parser.parse('''
      <a href="https://e-hentai.org/s/aaaaaaaaaa/123456-1">ok</a>
      <a href="https://evil.example/s/bbbbbbbbbb/123456-2">bad</a>
    ''');
    final links = client.extractImagePageLinks(doc, 123456);
    expect(links, [("https://e-hentai.org/s/aaaaaaaaaa/123456-1", 1)]);
  });

  group('元数据解析取消语义', () {
    test('已取消的 CancelToken 不会触发 metadata 或 fetchMyTags 网络请求，直接抛出 DownloadInterrupt',
        () async {
      final adapter = _CancelAwareAdapter();
      final cancelToken = CancelToken()..cancel('paused');
      final cancelledClient = EhClient(
        session: EhSession(),
        limiter: RateLimiter(minInterval: Duration.zero),
        cancelToken: cancelToken,
        retryAttempts: 1,
        dio: Dio()..httpClientAdapter = adapter,
      );
      final parsed = parseUrl('https://e-hentai.org/g/123456/abcdef1234/')!;

      await expectLater(
        cancelledClient.metadata(parsed),
        throwsA(isA<DownloadInterrupt>()),
      );
      await expectLater(
        cancelledClient.fetchMyTags(),
        throwsA(isA<DownloadInterrupt>()),
      );
      expect(adapter.requests, 0);
    });

    test('metadata 在途取消（含底层连接取消异常）会立即抛 DownloadInterrupt 且不触发重试',
        () async {
      final adapter = _CancelAwareAdapter(
        holdUntilCancel: true,
        throwHttpOnCancel: true,
      );
      final cancelToken = CancelToken();
      final client = EhClient(
        session: EhSession(),
        limiter: RateLimiter(minInterval: Duration.zero),
        cancelToken: cancelToken,
        retryAttempts: 3,
        dio: Dio()..httpClientAdapter = adapter,
      );
      final parsed = parseUrl('https://e-hentai.org/g/123456/abcdef1234/')!;

      final future = client.metadata(parsed);
      await adapter.started.future.timeout(const Duration(seconds: 2));
      cancelToken.cancel('paused');

      await expectLater(future, throwsA(isA<DownloadInterrupt>()));
      expect(adapter.requests, 1);
    });
  });
}
