/// E-Hentai 客户端:gdata/gtoken API + 画廊页 HTML 解析兜底。
///
/// 网络栈对齐 JHenTai(eh_request.dart):connectTimeout/receiveTimeout、
/// 代理、使用原域名验证证书的固定地址直连、站点错误/错误页分类。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import '../download/interrupt.dart';
import '../exceptions.dart';
import '../models.dart';
import '../parser.dart';
import 'fronting.dart';
import 'limiter.dart';
import 'mytags.dart';
import 'retry.dart';
import 'request_cancellation.dart';
import 'session.dart';
import 'adaptive_source.dart';
import 'source_dio.dart';
import 'source_dns.dart' show directTls;
import 'source_redirects.dart';
import 'source_transport.dart';
import 'url_policy.dart';

class EhApiException implements Exception {
  EhApiException(this.message);
  final String message;
  @override
  String toString() => 'EhApiException: $message';
}

/// The address pool selects the TCP peer. The URL, TLS identity and HTTP Host
/// remain bound to the requested origin, including when following a redirect.
class _FrontingTransport extends IOHttpClientAdapter {
  _FrontingTransport(this.provider, Duration timeout)
    : super(
        createHttpClient: () => HttpClient()
          ..findProxy = ((_) => 'DIRECT')
          ..connectionFactory = (uri, _, _) async {
            final ip = provider.nextIp(uri.host);
            final task = await directTls(
              uri,
              [InternetAddress(ip)],
              timeout: timeout,
            );
            return ConnectionTask.fromSocket(
              task.socket.onError((Object error, StackTrace stack) {
                provider.addUnavailableIp(uri.host, ip);
                Error.throwWithStackTrace(error, stack);
              }),
              task.cancel,
            );
          },
      );

  final HostIpProvider provider;
  final HttpClientAdapter other = sourceHttpTransport('direct');

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancel,
  ) => followSourceRedirects(options, body, cancel, (hop, stream, stop) {
    if (hop.uri.isScheme('https') && provider.supports(hop.uri.host)) {
      return super.fetch(hop, stream, stop);
    }
    return other.fetch(hop, stream, stop);
  });

  @override
  void close({bool force = false}) {
    other.close(force: force);
    super.close(force: force);
  }
}

/// 图页解析结果(移植自 JHenTai 的 GalleryImage / imagePage2GalleryImage)。
class ImagePageInfo {
  const ImagePageInfo({
    required this.url,
    this.width,
    this.height,
    this.originalUrl,
    this.originalHash,
    this.resampleHash,
    this.reloadKey,
  });

  /// #img 的显示图 URL(通常为 1280px 重采样)。
  final String url;
  final int? width;
  final int? height;

  /// 「Download original」原图链接(存在时优先用于下载)。
  final String? originalUrl;

  /// 原图文件的 SHA-1 = 站点 f_shash(实测与 fullimg 下载字节的 sha1
  /// 完全一致;EH 的图片查询哈希即原图 SHA-1)→ 原图下载完整性校验依据。
  final String? originalHash;

  /// 重采样图(1280px)的 SHA-1 = 图页「复制图片地址」的 /r/<sha1> token
  /// (实测与 img#img 下载字节的 sha1 完全一致)→ 重采样下载校验依据。
  final String? resampleHash;

  /// 加载失败时的重载 key(return nl('...'))。
  final String? reloadKey;

  /// 实际用于下载的 URL:优先原图,缺省回退显示图。
  String get downloadUrl => originalUrl ?? url;

  /// 指定下载 URL 对应的期望 SHA-1(原图/重采样各自校验)。
  String? expectedHashFor(String url) => url == originalUrl
      ? originalHash
      : (url == this.url ? resampleHash : null);
}

class EhClient {
  EhClient({
    required this.session,
    required this.limiter,
    this.connectTimeout = const Duration(seconds: 6),
    this.receiveTimeout = const Duration(seconds: 6),
    this.retryAttempts = 3,
    this.cancelToken,
    this.domainFronting = false,
    this.directDns,
    this.ehViewerDirect = false,
    HostIpProvider? ipProvider,
    Dio? dio,
  }) : ipProvider = ipProvider ?? HostIpProvider(ehHostIps) {
    _dio =
        dio ??
        SourceDioClient(
          BaseOptions(
            connectTimeout: connectTimeout,
            receiveTimeout: receiveTimeout,
          ),
        );
    if (dio == null) {
      _dio.httpClientAdapter = _adapter(
        proxy: session.proxy,
        directDns: directDns,
        ehViewerDirect: ehViewerDirect,
        domainFronting: domainFronting,
        provider: this.ipProvider,
        timeout: connectTimeout,
      );
    }
  }

  static HttpClientAdapter _adapter({
    required String? proxy,
    required DirectDnsProvider? directDns,
    required bool ehViewerDirect,
    required bool domainFronting,
    required Duration timeout,
    HostIpProvider? provider,
  }) {
    final setting = proxy?.trim() ?? '';
    if (domainFronting &&
        (setting.isEmpty || setting == 'direct') &&
        !ehViewerDirect &&
        directDns == null) {
      return _FrontingTransport(provider ?? HostIpProvider(ehHostIps), timeout);
    }
    return sourceRouteAdapter(
      proxy ?? 'direct',
      directDns,
      ehViewerDirect: ehViewerDirect,
    );
  }

  final EhSession session;
  final RateLimiter limiter;

  /// 域名前置开关(设置项 domain_fronting)。
  final bool domainFronting;
  final DirectDnsProvider? directDns;
  final bool ehViewerDirect;
  final HostIpProvider ipProvider;
  final Duration connectTimeout;
  final Duration receiveTimeout;
  final int retryAttempts;
  final CancelToken? cancelToken;

  late final Dio _dio;

  /// 共享 dio(直下等复用同一代理/前置/拦截器栈)。
  Dio get dio => _dio;

  /// 会话内动态收集的 cookie(nw/sk/event 等),静态账号 cookie 不在此列。
  final Map<String, String> _dynamicCookies = {};

  // ------------------------------------------------------------ 网络栈

  /// 代理配置解析:'http://h:p' → 'PROXY h:p';'socks5://h:p' → 'SOCKS5 h:p';
  /// 'direct'/空 → 'DIRECT'。未识别返回 null(不设置 findProxy)。
  static String? proxyDirective(String? raw) {
    return baseProxyDirective(raw);
  }

  /// 构造与 [EhClient] 相同网络栈的独立 dio(代理/直连/
  /// UA),供封面缩略图等轻量抓取复用(CoverFetcher 等)。
  ///
  /// Cookie 不再放入 BaseOptions 全局头部。调用方必须在确认 URL 通过
  /// [isAllowedImageUri] 后，按请求添加 Cookie，避免重定向跨源泄露。
  static Dio buildDio({
    String? proxy,
    String? userAgent,
    bool domainFronting = false,
    DirectDnsProvider? directDns,
    bool ehViewerDirect = false,
    Duration connectTimeout = const Duration(seconds: 10),
    Duration receiveTimeout = const Duration(seconds: 15),
  }) {
    final dio = SourceDioClient(
      BaseOptions(
        connectTimeout: connectTimeout,
        receiveTimeout: receiveTimeout,
        headers: {'User-Agent': userAgent ?? EhSession.defaultUserAgent},
      ),
    );
    dio.httpClientAdapter = _adapter(
      proxy: proxy,
      directDns: directDns,
      ehViewerDirect: ehViewerDirect,
      domainFronting: domainFronting,
      timeout: connectTimeout,
    );
    return dio;
  }

  // ------------------------------------------------------------ 请求头/工具

  Map<String, String> _headers() {
    final base = session.headers();
    final static = base.remove('Cookie');
    final parts = <String>[];
    if (static != null && static.isNotEmpty) parts.add(static);
    for (final e in _dynamicCookies.entries) {
      parts.add('${e.key}=${e.value}');
    }
    if (parts.isNotEmpty) base['Cookie'] = parts.join('; ');
    return base;
  }

  /// 解析 API JSON;失败时抛出带原始文本的 EhApiException(供上层回退)。
  Map<String, dynamic> _decodeJson(Response resp, String method) {
    final raw = resp.data as String? ?? '';
    try {
      return jsonDecode(raw) as Map<String, dynamic>;
    } catch (_) {
      throw EhApiException(
          '$method 响应非 JSON: ${raw.length > 120 ? raw.substring(0, 120) : raw}');
    }
  }

  void _absorbCookies(Response resp) {
    final setCookies = resp.headers['set-cookie'];
    if (setCookies == null) return;
    for (final raw in setCookies) {
      final semi = raw.indexOf(';');
      final pair = (semi < 0 ? raw : raw.substring(0, semi)).trim();
      final eq = pair.indexOf('=');
      if (eq > 0) {
        _dynamicCookies[pair.substring(0, eq).trim()] =
            pair.substring(eq + 1).trim();
      }
    }
  }

  Options _opts({ResponseType? type}) => Options(
        headers: _headers(),
        responseType: type,
        // 手动跟随重定向(见 _get):dio 自动跳转会丢失中间响应的 Set-Cookie
        followRedirects: false,
        validateStatus: (s) => s != null && s >= 200 && s < 400,
      );

  /// 瞬态网络错误判定(供重试的 retryIf 使用)。
  static bool isTransientError(Object e) {
    if (e is HandshakeException || e is SocketException || e is HttpException) {
      return true;
    }
    if (e is! DioException) return false;
    if (e.type == DioExceptionType.connectionTimeout ||
        e.type == DioExceptionType.connectionError ||
        e.type == DioExceptionType.receiveTimeout ||
        e.type == DioExceptionType.sendTimeout) {
      return true;
    }
    // dart:io 的 TLS 握手中断经 Dio 包装后通常表现为 unknown，真正原因
    // 位于 error。此前遗漏该分支，导致配置的重试次数完全没有生效。
    return e.type == DioExceptionType.unknown &&
        (e.error is HandshakeException ||
            e.error is SocketException ||
            e.error is HttpException);
  }

  static bool isHandshakeError(Object e) =>
      e is HandshakeException ||
      (e is DioException && e.error is HandshakeException);

  /// 是否命中 EH 域名(用于 403/404 的站点错误分类)。
  bool _isEhEndpoint(String host) =>
      ehHostIps.containsKey(host) || ipProvider.supports(host);

  /// 站点错误分类(移植自 JHenTai _emitEHExceptionIfFailed)。
  static EHSiteException? classifySiteError(String data) {
    if (data.isEmpty) {
      return EHSiteException(
        type: EHSiteExceptionType.blankBody,
        message: '站点响应为空(疑似 sad panda 或网络问题)',
      );
    }
    if (data.startsWith('Your IP address') ||
        data.startsWith('This IP address')) {
      return EHSiteException(
        type: EHSiteExceptionType.banned,
        message: 'IP 已被站点封禁,请更换网络或使用代理',
      );
    }
    if (data.startsWith('You have exceeded your image')) {
      return EHSiteException(
        type: EHSiteExceptionType.exceedLimit,
        message: '图片配额已用尽(You have exceeded your image limits),请等待配额重置',
      );
    }
    if (data.contains('Page load has been aborted due to a fatal error')) {
      return EHSiteException(
        type: EHSiteExceptionType.ehServerError,
        message: '站点服务器错误(Page load has been aborted)',
        shouldPauseAllDownloadTasks: false,
      );
    }
    return null;
  }

  /// 403/404 的站点错误转换(移植自 JHenTai _convertExceptionIfGalleryDeleted)。
  Exception? convertHttpError(DioException e) {
    final host = e.requestOptions.uri.host;
    if (!_isEhEndpoint(host)) return null;
    final status = e.response?.statusCode;
    if (status == 404) {
      final hint = a404Hint(e.response?.data as String? ?? '');
      if (hint != null) {
        return EHSiteException(
          type: EHSiteExceptionType.galleryDeleted,
          message: hint,
          shouldPauseAllDownloadTasks: false,
        );
      }
    }
    if (status == 403) {
      return EHSiteException(
        type: EHSiteExceptionType.cloudflare,
        message: '被站点安全防护拦截(403 Cloudflare),请稍后重试或使用代理',
        shouldPauseAllDownloadTasks: false,
      );
    }
    return null;
  }

  /// 404 页画廊删除提示解析(移植自 JHenTai a404Page2GalleryDeletedHint)。
  static String? a404Hint(String data) {
    final doc = html_parser.parse(data);
    final text = doc.querySelector('.d > p')?.text.trim() ?? '';
    if (text.isEmpty) return null;
    if (text.contains('This gallery has been removed')) return '该图廊已被移除';
    final m = RegExp(
            r'This gallery is unavailable due to a copyright claim by (.*)\.')
        .firstMatch(text);
    if (m != null) return '该图廊因版权申诉不可用(申诉方:${m.group(1)})';
    return null;
  }

  // ------------------------------------------------------------ 元数据

  /// 获取图廊元数据:优先 gdata API,失败回退画廊页解析。
  Future<GalleryMeta> metadata(ParsedUrl u) async {
    if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
    final galleryToken = await resolveGalleryToken(u);
    if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
    try {
      return await _metadataViaGdata(u.gid, galleryToken, u.site);
    } on EhApiException {
      if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
      final html = await galleryPageHtml(u, galleryToken, page: 0);
      if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
      return parseGalleryPage(html, u, galleryToken);
    }
  }

  Future<Response<dynamic>> _postApi(
      EhSite site, Map<String, dynamic> data) async {
    if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
    try {
      final resp = await withRequestCancellation(
        cancelToken,
        (token) => _dio.post(
          session.apiUri(site).toString(),
          data: data,
          cancelToken: token,
          options: _opts(type: ResponseType.plain),
        ),
      );
      if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
      return resp;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel ||
          (cancelToken?.isCancelled ?? false)) {
        throw const DownloadInterrupt();
      }
      rethrow;
    }
  }

  /// gtoken:由 /s/ 图页链接换回画廊 token。
  Future<String> resolveGalleryToken(ParsedUrl u) async {
    if (!u.isImagePage) return u.token;
    if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
    final Response<dynamic> resp;
    try {
      resp = await retry(
        () async {
          await limiter.acquire(cancelToken: cancelToken);
          return _postApi(u.site, {
            'method': 'gtoken',
            // 官方格式:[gid, page_token, page_num](gid 在前)
            'pagelist': [
              [u.gid, u.token, u.pageNum ?? 1],
            ],
          });
        },
        maxAttempts: retryAttempts.clamp(1, 10),
        retryIf: isTransientError,
        cancelToken: cancelToken,
      );
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel ||
          (cancelToken?.isCancelled ?? false)) {
        throw const DownloadInterrupt();
      }
      rethrow;
    }
    if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
    _absorbCookies(resp);
    final body = _decodeJson(resp, 'gtoken');
    final list = body['tokenlist'] as List?;
    if (list == null || list.isEmpty) {
      throw EhApiException('gtoken 失败:响应中无 tokenlist');
    }
    final entry = list.first as Map;
    if (entry['error'] != null) {
      throw EhApiException('gtoken 失败: ${entry['error']}');
    }
    final token = entry['token'];
    if (token is! String || token.isEmpty) {
      throw EhApiException('gtoken 失败:token 无效');
    }
    return token;
  }

  /// gdata 元数据请求。
  Future<GalleryMeta> _metadataViaGdata(
      int gid, String token, EhSite site) async {
    if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
    final Response<dynamic> resp;
    try {
      resp = await retry(
        () async {
          await limiter.acquire(cancelToken: cancelToken);
          return _postApi(site, {
            'method': 'gdata',
            'gidlist': [
              [gid, token],
            ],
            'namespace': 1,
          });
        },
        maxAttempts: retryAttempts.clamp(1, 10),
        retryIf: isTransientError,
        cancelToken: cancelToken,
      );
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel ||
          (cancelToken?.isCancelled ?? false)) {
        throw const DownloadInterrupt();
      }
      rethrow;
    }
    if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
    _absorbCookies(resp);
    final body = _decodeJson(resp, 'gdata');
    final list = body['gmetadata'] as List? ?? const [];
    Map<String, dynamic>? entry;
    for (final e in list) {
      if (e is Map && e['gid'] == gid) {
        entry = e.cast<String, dynamic>();
        break;
      }
    }
    if (entry == null) throw EhApiException('gdata 响应中无该图廊条目');
    if (entry['error'] != null) {
      throw EhApiException('gdata 错误: ${entry['error']}');
    }
    return GalleryMeta.fromGdata(entry, site);
  }

  /// 批量取得列表条目的 gdata 元数据。搜索列表 HTML 只包含站点当前
  /// 显示语言的标题，而 gdata 同时提供 title/title_jpn；每批最多 25 条。
  Future<Map<int, GalleryMeta>> metadataBatch(
      Iterable<GalleryEntry> entries, EhSite site) async {
    final source = entries.toList(growable: false);
    final out = <int, GalleryMeta>{};
    for (var offset = 0; offset < source.length; offset += 25) {
      final end = offset + 25 < source.length ? offset + 25 : source.length;
      final batch = source.sublist(offset, end);
      final resp = await retry(
        () async {
          await limiter.acquire(cancelToken: cancelToken);
          return _postApi(site, {
            'method': 'gdata',
            'gidlist': [
              for (final e in batch) [e.gid, e.token]
            ],
            'namespace': 1,
          });
        },
        maxAttempts: retryAttempts.clamp(1, 10),
        retryIf: isTransientError,
        cancelToken: cancelToken,
      );
      _absorbCookies(resp);
      final body = _decodeJson(resp, 'gdata');
      for (final raw in body['gmetadata'] as List? ?? const []) {
        if (raw is! Map || raw['error'] != null) continue;
        try {
          final json = raw.cast<String, dynamic>();
          final meta = GalleryMeta.fromGdata(json, site);
          out[meta.gid] = meta;
        } catch (_) {
          // 单条损坏不影响本页其他搜索结果。
        }
      }
    }
    return out;
  }

  /// 拉取画廊页 HTML。
  ///
  /// 画廊可能带内容警告插页(Offensive For Everyone),此时页面不含图片列表;
  /// 按站点机制携带 nw=session(必要时 nw=always)重新请求以获得真实页面。
  Future<String> galleryPageHtml(
    ParsedUrl u,
    String galleryToken, {
    required int page,
    CancelToken? cancelToken,
    bool throttled = true,
    RateLimiter? requestLimiter,
  }) async {
    final uri = session.galleryPageUri(u, galleryToken, page: page);
    var body = await _get(
      uri.toString(),
      cancelToken: cancelToken,
      throttled: throttled,
      requestLimiter: requestLimiter,
    );
    if (body.contains('Content Warning')) {
      body = await _get(
        '${uri.toString()}${uri.query.isEmpty ? '?' : '&'}nw=session',
        cancelToken: cancelToken,
        throttled: throttled,
        requestLimiter: requestLimiter,
      );
      if (body.contains('Content Warning')) {
        body = await _get(
          '${uri.toString()}${uri.query.isEmpty ? '?' : '&'}nw=always',
          cancelToken: cancelToken,
          throttled: throttled,
          requestLimiter: requestLimiter,
        );
      }
    }
    return body;
  }

  /// GET 并返回文本;手动跟随 3xx 重定向(最多 5 跳),每跳吸收 Set-Cookie。
  /// 例:内容警告的 nw=session → 302 + Set-Cookie: nw=1 → 真实图廊页。
  /// 403/404 与响应正文按 JHenTai 规则分类为 EHSiteException。
  Future<String> _get(
    String url, {
    CancelToken? cancelToken,
    bool throttled = true,
    RateLimiter? requestLimiter,
  }) async {
    final effectiveCancel = cancelToken ?? this.cancelToken;
    final rate = requestLimiter ?? (throttled ? limiter : null);
    var current = url;
    for (var hop = 0; hop < 6; hop++) {
      final currentUri = Uri.tryParse(current);
      if (currentUri == null || !isAllowedEhSiteUri(currentUri)) {
        throw EhApiException('请求地址不在 EH/EX HTTPS 白名单内: $current');
      }
      if (effectiveCancel?.isCancelled ?? false) {
        throw const DownloadInterrupt();
      }
      final Response resp;
      try {
        if (rate != null) await rate.acquire(cancelToken: effectiveCancel);
        resp = await withRequestCancellation(
          effectiveCancel,
          (token) => _dio.get(
            current,
            cancelToken: token,
            options: _opts(type: ResponseType.plain),
          ),
        );
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel ||
            (effectiveCancel?.isCancelled ?? false)) {
          throw const DownloadInterrupt();
        }
        final converted = convertHttpError(e);
        if (converted != null) throw converted;
        rethrow;
      }
      if (effectiveCancel?.isCancelled ?? false) {
        throw const DownloadInterrupt();
      }
      _absorbCookies(resp);
      final status = resp.statusCode ?? 0;
      if (status >= 300 && status < 400) {
        final loc = resp.headers.value('location');
        if (loc == null || loc.isEmpty) return (resp.data as String?) ?? '';
        final next = Uri.parse(current).resolve(loc);
        // 重定向目标限定在 EH/EX 本体(含子域):
        // 开放重定向会把登录 Cookie 发往任意主机,必须中止
        if (!isAllowedEhSiteUri(next)) {
          throw EhApiException('重定向到了非预期主机(${next.host}),请求已中止');
        }
        current = next.toString();
        continue;
      }
      final body = resp.data as String? ?? '';
      final siteError = classifySiteError(body);
      if (siteError != null) throw siteError;
      return body;
    }
    throw EhApiException('重定向次数过多: $current');
  }

  /// 拉取图页 HTML(/s/ 链接)。
  Future<String> imagePageHtml(
    String pagePath, {
    String? reloadKey,
    CancelToken? cancelToken,
    bool throttled = true,
    RateLimiter? requestLimiter,
  }) =>
      _get(
        session.imagePageUri(pagePath, reloadKey: reloadKey).toString(),
        cancelToken: cancelToken,
        throttled: throttled,
        requestLimiter: requestLimiter,
      );

  /// 收藏夹列表 HTML。后续页传上一页解析出的 [cursor]。
  Future<String> favoritesPageHtml({required EhSite site, String? cursor}) =>
      _get(session.favoritesPageUri(site, cursor: cursor).toString());

  /// 搜索结果 HTML。后续页传上一页解析出的 [cursor]。
  Future<String> searchPageHtml(String term,
          {required EhSite site, String? cursor}) =>
      _get(session.searchPageUri(site, term, cursor: cursor).toString());

  /// 解析图页 HTML(移植自 JHenTai EHSpiderParser.imagePage2GalleryImage):
  /// 显示图 + 原图链接 + 图片哈希 + 重载 key + 509 配额检测。
  ImagePageInfo extractImagePage(String html) {
    final doc = html_parser.parse(html);
    final img = doc.querySelector('#img');
    if (img == null) {
      if (doc.querySelector('#pane_images') != null) {
        throw EHParseException(
          type: EHParseExceptionType.unsupportedImagePageStyle,
          message: '不支持的图页样式(多页查看器视图),请稍后重试',
        );
      }
      throw EHParseException(
        type: EHParseExceptionType.getMetaDataFailed,
        message: '图页中未找到图片元素',
      );
    }
    final style = img.attributes['style'] ?? '';
    final url = img.attributes['src'] ?? '';
    final imageUri = Uri.tryParse(url);
    if (imageUri == null || !isAllowedImageUri(imageUri)) {
      throw EHParseException(
        type: EHParseExceptionType.getMetaDataFailed,
        message: '图页图片地址不在 HTTPS 图片服务白名单内',
      );
    }
    if (url == 'https://ehgt.org/g/509.gif' ||
        url == 'https://exhentai.org/img/509.gif') {
      throw EHParseException(
        type: EHParseExceptionType.exceedLimit,
        message: '图片配额已用尽(509),请等待配额重置或改用归档模式',
      );
    }
    int? width, height;
    final wm = RegExp(r'width:\s*(\d+)px').firstMatch(style);
    final hm = RegExp(r'height:\s*(\d+)px').firstMatch(style);
    width = wm == null ? null : int.tryParse(wm.group(1)!);
    height = hm == null ? null : int.tryParse(hm.group(1)!);

    // 原图 SHA-1 = f_shash(图片查询哈希)
    String? originalHash;
    final hashHref = doc.querySelector('#i6 div a')?.attributes['href'] ?? '';
    final hm2 = RegExp(r'f_shash=(\w+)').firstMatch(hashHref);
    originalHash = hm2?.group(1);

    String? originalUrl;
    final originalAnchor = doc
        .querySelector('#i6 a[id]')
        ?.parent
        ?.nextElementSibling
        ?.querySelector('a');
    final rawOriginalUrl = originalAnchor?.attributes['href'];
    final originalUri =
        rawOriginalUrl == null ? null : Uri.tryParse(rawOriginalUrl);
    originalUrl = originalUri != null && isAllowedImageUri(originalUri)
        ? originalUri.toString()
        : null;

    // 重采样 SHA-1 = 「复制图片地址」的 /r/<sha1> token(仅取 #i6 内
    // onclick 提示里的 token,避免误取页面其他链接)
    String? resampleHash;
    for (final a in doc.querySelectorAll('#i6 a')) {
      final oc = a.attributes['onclick'] ?? '';
      final rm2 = RegExp(r'/r/([0-9a-f]{40})').firstMatch(oc);
      if (rm2 != null) {
        resampleHash = rm2.group(1);
        break;
      }
    }

    String? reloadKey;
    final onclick = doc.querySelector('#loadfail')?.attributes['onclick'] ?? '';
    final rm = RegExp(r"return nl\('(.*)'\)").firstMatch(onclick);
    reloadKey = rm?.group(1);

    return ImagePageInfo(
      url: url,
      width: width,
      height: height,
      originalUrl: originalUrl,
      originalHash: originalHash,
      resampleHash: resampleHash,
      reloadKey: reloadKey,
    );
  }

  /// 解析列表页(收藏夹/搜索结果)中的图廊条目。
  ///
  /// 兼容 gld(缩略图)/itg 表格两种布局:向上找条目容器(.gtr/.gl*),
  /// 提取标题(.glink/.glt)、分类(.cn/.cs)、页数(.gpc)、缩略图(data-src)、
  /// 标签(.gt,含 My Tags 内联样式,移植自 JHenTai
  /// _parseCompactGalleryTags/_parseExtendedGalleryTags)。
  List<GalleryEntry> parseGalleryEntries(String html, EhSite site) =>
      galleryEntriesFromDocument(html_parser.parse(html), site);

  static List<GalleryEntry> galleryEntriesFromDocument(
      dom.Document doc, EhSite site) {
    final re = RegExp('https?://[^"\']+/g/(\\d+)/([0-9a-f]{10})');
    final seen = <int>{};
    final out = <GalleryEntry>[];
    for (final link in doc.querySelectorAll('a[href*="/g/"]')) {
      final href = link.attributes['href'] ?? '';
      final m = re.firstMatch(href);
      if (m == null) continue;
      final gid = int.parse(m.group(1)!);
      if (!seen.add(gid)) continue;

      final container = _listItemContainer(link);
      var title = '';
      String? category;
      int? pages;
      String? thumbUrl;
      final tags = <String>[];
      final tagStyles = <String, GalleryTagStyle>{};
      if (container != null) {
        title = container.querySelector('.glink')?.text.trim() ??
            container.querySelector('.glt')?.text.trim() ??
            '';
        final cn = container.querySelector('.cn')?.text.trim();
        final cs = container.querySelector('.cs')?.text.trim();
        category = (cn != null && cn.isNotEmpty)
            ? cn
            : (cs != null && cs.isNotEmpty)
                ? cs
                : null;
        final gpc = container.querySelector('.gpc')?.text.trim() ?? '';
        final count = RegExp(r'^([\d,]+)(?:\s*pages?)?$', caseSensitive: false)
            .firstMatch(gpc)?[1];
        pages = int.tryParse(count?.replaceAll(',', '') ?? '');
        final img = container.querySelector('img');
        thumbUrl = img?.attributes['data-src'] ?? img?.attributes['src'];
        if (thumbUrl != null && thumbUrl.startsWith('//')) {
          thumbUrl = 'https:$thumbUrl'; // 协议相对 URL 归一化
        }
        // 标签:紧凑布局 .gt(title=ns:key + style);扩展布局深链选择器
        // (JHenTai _parseExtendedGalleryTags 同款路径)
        var tagDivs = container.querySelectorAll('.gt, .gtl, .gtw');
        if (tagDivs.isEmpty) {
          tagDivs = container.querySelectorAll(
              '.gl2e > div > a > div > div:nth-child(1) > table > tbody > tr > td > div');
        }
        for (final div in tagDivs) {
          final pair = div.attributes['title'] ?? '';
          if (pair.isEmpty) continue;
          final tag = _tagFromPair(pair);
          if (tag == null || tags.contains(tag)) continue;
          tags.add(tag);
          final st = _tagStyleFrom(div);
          if (st.color != null || st.background != null || st.vote != null) {
            tagStyles[tag] = st;
          }
        }
      }
      out.add(GalleryEntry(
        gid: gid,
        token: m.group(2)!,
        site: site,
        title: title.isEmpty ? 'Gallery $gid' : title,
        category: category,
        pages: pages,
        thumbUrl: thumbUrl,
        tags: tags,
        tagStyles: tagStyles,
      ));
    }
    return out;
  }

  /// 从当前列表页读取站点给出的下一页游标。上下两组分页按钮会重复
  /// `#unext/#dnext`，优先取上方按钮；只接受数字 gid，避免把任意 URL
  /// 重新送入带登录 Cookie 的请求栈。
  String? parseNextGalleryCursor(String html) {
    final doc = html_parser.parse(html);
    final anchor = doc.querySelector('#unext') ?? doc.querySelector('#dnext');
    final href = anchor?.attributes['href'];
    if (href == null || href.isEmpty) return null;
    final next = Uri.tryParse(href)?.queryParameters['next'];
    return next != null && RegExp(r'^\d+$').hasMatch(next) ? next : null;
  }

  /// 「我的标签」(My Tags)配置:拉取 mytags.php 并解析
  /// (移植自 JHenTai requestMyTagsPage + myTagsPage2TagSetNamesAndTagSetsAndApikey)。
  /// 固定 e-hentai.org 域名、复用当前会话 cookie 与限速器;
  /// 未登录/风控等失败返回 null(高亮为非必需功能)。
  Future<MyTags?> fetchMyTags() async {
    if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
    try {
      final html = await _get('https://e-hentai.org/mytags');
      return MyTags.parse(html);
    } on DownloadInterrupt {
      rethrow;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel ||
          (cancelToken?.isCancelled ?? false)) {
        throw const DownloadInterrupt();
      }
      return null;
    } on Exception {
      if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
      return null;
    }
  }

  /// `ns:key` 或裸 key → 规范 'ns:key'(无命名空间按 JHenTai 归入 temp)。
  static String? _tagFromPair(String pair) {
    final idx = pair.indexOf(':');
    if (idx < 0) return pair.isEmpty ? null : 'temp:$pair';
    final ns = pair.substring(0, idx);
    final key = pair.substring(idx + 1);
    if (ns.isEmpty || key.isEmpty) return null;
    return '$ns:$key';
  }

  /// 标签 div 的内联样式 → GalleryTagStyle(移植自 JHenTai
  /// `color:#(.*?);` 与 `background:radial-gradient(#.*,#(.*))` 正则
  /// + 锚点 class tup/tdn 投票状态)。
  static GalleryTagStyle _tagStyleFrom(dom.Element div) {
    final style = div.attributes['style'] ?? '';
    final color = RegExp(r'(?:^|;)\s*color\s*:\s*#([0-9a-fA-F]{3,8})',
            caseSensitive: false)
        .firstMatch(style)
        ?.group(1);
    final bg =
        RegExp(r'radial-gradient\(\s*#[0-9a-fA-F]{3,8}\s*,\s*#([0-9a-fA-F]{3,8})')
                .firstMatch(style)
                ?.group(1) ??
            RegExp(r'(?:^|;)\s*background(?:-color)?\s*:\s*#([0-9a-fA-F]{3,8})',
                    caseSensitive: false)
                .firstMatch(style)
                ?.group(1);
    final classes = div.querySelector('a')?.classes;
    String? vote;
    if (classes?.contains('tup') == true) {
      vote = 'up';
    } else if (classes?.contains('tdn') == true) {
      vote = 'down';
    }
    return GalleryTagStyle(
      color: color != null ? '#$color' : null,
      background: bg != null ? '#$bg' : null,
      vote: vote,
    );
  }

  /// 画廊页标签样式(My Tags 高亮):解析 #taglist 表格
  /// (移植自 JHenTai _detailPageDocument2Tags 的 id/class 解析,
  /// 叠加列表页同款 style 正则提取颜色;选择器放宽为任意 td 下的
  /// td_ div,兼容新旧版 taglist 布局)。
  /// 返回 'ns:key' → GalleryTagStyle。
  static Map<String, GalleryTagStyle> extractTagStyles(String html) =>
      tagStylesFromDocument(html_parser.parse(html));

  static Map<String, GalleryTagStyle> tagStylesFromDocument(dom.Document doc) {
    final out = <String, GalleryTagStyle>{};
    for (final div in doc.querySelectorAll('#taglist div[id^="td_"]')) {
      final id = div.attributes['id'] ?? '';
      if (id.isEmpty || !id.startsWith('td_')) continue;
      final body = id.substring(3); // artist:xxx
      final idx = body.indexOf(':');
      final ns = idx < 0 ? 'temp' : body.substring(0, idx);
      final key =
          (idx < 0 ? body : body.substring(idx + 1)).replaceAll('_', ' ');
      final st = _tagStyleFrom(div);
      if (st.color == null && st.background == null && st.vote == null) {
        continue;
      }
      out['$ns:$key'] = st;
    }
    return out;
  }

  static dom.Element? _listItemContainer(dom.Element link) {
    dom.Element? gtr;
    dom.Element? gl;
    dom.Element? tr;
    var el = link.parent;
    while (el != null) {
      if (gtr == null &&
          (el.classes.contains('gtr') ||
              el.classes.contains('gtr0') ||
              el.classes.contains('gtr1') ||
              el.classes.contains('gtr2'))) {
        gtr = el;
      }
      if (el.classes.contains('gl1t')) return el;
      if (gl == null && el.classes.any((c) => c.startsWith('gl'))) {
        gl = el;
      }
      if (tr == null && el.localName == 'tr') {
        // 收藏夹等布局无 gtr 类:条目行 <tr> 含缩略图与标签单元格
        tr = el;
      }
      if (el.parent == null) break;
      el = el.parent;
    }
    // 收藏夹等布局中 gl* 是单元格类(gl2c/gl3c)而非条目容器:
    // tr 优先于 gl(仅 gld 缩略图布局无 tr,退回 gl 容器)
    return gtr ?? tr ?? gl ?? link.parent;
  }

  /// 画廊页解析兜底:标题 / 页数 / 体积 / 发布时间 / 标签 / 缩略图链接。
  GalleryMeta parseGalleryPage(String html, ParsedUrl u, String galleryToken) =>
      galleryMetadataFromDocument(html_parser.parse(html), u, galleryToken);

  /// 一次 HTML 解析同时提取封面、标签样式与画廊元数据(避免重复 parse)。
  static ({
    String? coverUrl,
    Map<String, GalleryTagStyle> tagStyles,
    GalleryMeta meta,
  }) parseGalleryPreviewPage(String html, ParsedUrl u, String galleryToken) {
    final doc = html_parser.parse(html);
    return (
      coverUrl: coverFromDocument(doc),
      tagStyles: tagStylesFromDocument(doc),
      meta: galleryMetadataFromDocument(doc, u, galleryToken),
    );
  }

  static int? _parseEhPostedUtc(String text) {
    final m = RegExp(r'(\d{4})-(\d{2})-(\d{2})\s+(\d{2}):(\d{2})')
        .firstMatch(text);
    if (m == null) return null;
    final dt = DateTime.utc(
      int.parse(m.group(1)!),
      int.parse(m.group(2)!),
      int.parse(m.group(3)!),
      int.parse(m.group(4)!),
      int.parse(m.group(5)!),
    );
    final sec = dt.millisecondsSinceEpoch ~/ 1000;
    return sec > 0 ? sec : null;
  }

  static GalleryMeta galleryMetadataFromDocument(
      dom.Document doc, ParsedUrl u, String galleryToken) {
    final titleNode = doc.querySelector('#gn') ?? doc.querySelector('title');
    var title = titleNode?.text.trim() ?? '';
    title = title.replaceFirst(
        RegExp(r'\s*-\s*(E-Hentai|ExHentai) Galleries\s*$'), '');
    if (title.isEmpty) title = 'Gallery ${u.gid}';
    // 日语原版标题(#gj,与 JHenTai detailPage2GalleryAndDetailAndApikey 一致)
    final jpn = doc.querySelector('#gj')?.text.trim();
    final titleJpn = (jpn == null || jpn.isEmpty) ? null : jpn;

    final gdd = doc.querySelector('#gdd');
    final gddText = gdd?.text ?? '';
    int? filesize;
    int? posted;
    if (gdd != null) {
      for (final row in gdd.querySelectorAll('tr')) {
        final label = row.querySelector('.gdt1')?.text.trim().toLowerCase() ?? '';
        final value = row.querySelector('.gdt2')?.text.trim() ?? '';
        if (value.isEmpty) continue;
        if (filesize == null && label.startsWith('file size')) {
          filesize = parseHumanFileSize(value);
        } else if (posted == null && label.startsWith('posted')) {
          posted = _parseEhPostedUtc(value);
        }
      }
    }
    filesize ??= parseHumanFileSize(
      RegExp(
        r'File\s*Size\s*:\s*([\d,]+(?:\.\d+)?\s*(?:Ti?B|Gi?B|Mi?B|Ki?B|B))\b',
        caseSensitive: false,
      ).firstMatch(gddText)?.group(1),
    );
    posted ??= _parseEhPostedUtc(
      RegExp(r'Posted\s*:\s*(\d{4}-\d{2}-\d{2}\s+\d{2}:\d{2})',
              caseSensitive: false)
          .firstMatch(gddText)
          ?.group(1) ??
          '',
    );

    final length = RegExp(r'([\d,]+)\s+pages?\b', caseSensitive: false)
            .firstMatch(gddText)
            ?.group(1) ??
        RegExp(r'\bof\s+([\d,]+)\s+images?\b', caseSensitive: false)
            .firstMatch(doc.querySelector('.gpc')?.text ?? '')
            ?.group(1);
    var filecount = int.tryParse(length?.replaceAll(',', '') ?? '');
    if (filecount != null && filecount <= 0) filecount = null;
    if (filecount == null &&
        doc.querySelector('.ptt a[href*="p="], a[rel="next"]') == null) {
      final numbers =
          _imagePageLinks(doc, u.gid).map((link) => link.$2).toSet();
      if (numbers.isNotEmpty &&
          numbers.contains(1) &&
          numbers.reduce((a, b) => a > b ? a : b) == numbers.length) {
        filecount = numbers.length;
      }
    }

    final tags = <String>{};
    for (final node in doc.querySelectorAll('#taglist [id^="td_"]')) {
      final tag = _tagFromPair(node.id.substring(3).replaceAll('_', ' '));
      if (tag != null) tags.add(tag);
    }
    for (final a in doc.querySelectorAll('a[href*="/tag/"]')) {
      final href = a.attributes['href'] ?? '';
      final idx = href.indexOf('/tag/');
      if (idx < 0) continue;
      try {
        // The gallery emits form-encoded tag paths (space as +, literal + as %2B).
        final path = href.substring(idx + 5).split(RegExp(r'[?#]')).first;
        final tag = Uri.decodeQueryComponent(path).replaceAll('_', ' ');
        if (tag.isNotEmpty) tags.add(tag);
      } on FormatException {
        continue;
      }
    }

    return GalleryMeta(
      gid: u.gid,
      token: galleryToken,
      site: u.site,
      title: title,
      titleJpn: titleJpn,
      posted: posted,
      filecount: filecount,
      filesize: filesize,
      uploader: doc.querySelector('#gdn a')?.text.trim(),
      category: doc.querySelector('#gdc .cn, #gdc .cs')?.text.trim(),
      rating: double.tryParse((doc.querySelector('#rating_label')?.text ?? '')
          .split(':')
          .last
          .trim()),
      thumbUrl: coverFromDocument(doc),
      tags: tags.toList(),
    );
  }

  /// 提取画廊页封面图 URL(移植自 JHenTai 的 #gd1 > div style 正则;
  /// 兼容 img[data-src] 新标记)。
  static String? extractCoverUrl(String html) =>
      coverFromDocument(html_parser.parse(html));

  static String? coverFromDocument(dom.Document doc) {
    final img = doc.querySelector('#gd1 img');
    final imgSrc = img == null
        ? null
        : img.attributes['data-src'] ?? img.attributes['src'];
    if (imgSrc != null && imgSrc.isNotEmpty) {
      final normalized = imgSrc.startsWith('//') ? 'https:$imgSrc' : imgSrc;
      final uri = Uri.tryParse(normalized);
      return uri != null && isAllowedImageUri(uri) ? uri.toString() : null;
    }
    final style = doc.querySelector('#gd1 > div')?.attributes['style'] ?? '';
    final m =
        RegExp(r'''url\(\s*['"]?([^)'"]+)['"]?\s*\)''', caseSensitive: false)
            .firstMatch(style);
    final url = m?.group(1)?.trim();
    if (url == null || url.isEmpty) return null;
    final normalized = url.startsWith('//') ? 'https:$url' : url;
    final uri = Uri.tryParse(normalized);
    return uri != null && isAllowedImageUri(uri) ? uri.toString() : null;
  }

  /// 从画廊页提取图页链接 [(pagePath, pageNum)]。
  List<(String, int)> extractImagePageLinks(dom.Document doc, int gid) =>
      _imagePageLinks(doc, gid);

  static List<(String, int)> _imagePageLinks(dom.Document doc, int gid) {
    final re = RegExp(r'^/s/[0-9a-f]{10}/' + gid.toString() + r'-(\d+)$');
    final seen = <int>{};
    final out = <(String, int)>[];
    for (final a in doc.querySelectorAll('a[href*="/s/"]')) {
      final href = a.attributes['href'] ?? '';
      final uri = Uri.tryParse(href);
      if (uri == null || !isAllowedEhSiteUri(uri)) continue;
      final m = re.firstMatch(uri.path);
      if (m == null) continue;
      final n = int.parse(m.group(1)!);
      if (seen.add(n)) out.add((uri.toString(), n));
    }
    return out;
  }
}
