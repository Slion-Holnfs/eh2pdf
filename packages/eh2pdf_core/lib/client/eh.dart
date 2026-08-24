/// E-Hentai 客户端:gdata/gtoken API + 画廊页 HTML 解析兜底。
library;

import 'dart:convert';

import 'package:dio/dio.dart';
import 'package:html/dom.dart' as dom;
import 'package:html/parser.dart' as html_parser;

import '../models.dart';
import '../parser.dart';
import 'limiter.dart';
import 'session.dart';

class EhApiException implements Exception {
  EhApiException(this.message);
  final String message;
  @override
  String toString() => 'EhApiException: $message';
}

class EhClient {
  EhClient({
    required this.session,
    required this.limiter,
    Dio? dio,
  }) : _dio = dio ?? Dio();

  final EhSession session;
  final RateLimiter limiter;
  final Dio _dio;

  /// 会话内动态收集的 cookie(nw/sk/event 等),静态账号 cookie 不在此列。
  final Map<String, String> _dynamicCookies = {};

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
      throw EhApiException('$method 响应非 JSON: ${raw.length > 120 ? raw.substring(0, 120) : raw}');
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

  /// 获取图廊元数据:优先 gdata API,失败回退画廊页解析。
  Future<GalleryMeta> metadata(ParsedUrl u) async {
    final galleryToken =
        u.isImagePage ? await _resolveToken(u) : u.token;
    try {
      return await _metadataViaGdata(u.gid, galleryToken, u.site);
    } on EhApiException {
      final html = await galleryPageHtml(u, galleryToken, page: 0);
      return parseGalleryPage(html, u, galleryToken);
    }
  }

  /// gtoken:由 /s/ 图页链接换回画廊 token。
  Future<String> _resolveToken(ParsedUrl u) async {
    await limiter.acquire();
    final resp = await _dio.post(
      session.apiUri(u.site).toString(),
      data: {
        'method': 'gtoken',
        // 官方格式:[gid, page_token, page_num](gid 在前)
        'pagelist': [
          [u.gid, u.token, u.pageNum ?? 1],
        ],
      },
      options: _opts(type: ResponseType.plain),
    );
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
    await limiter.acquire();
    final resp = await _dio.post(
      session.apiUri(site).toString(),
      data: {
        'method': 'gdata',
        'gidlist': [
          [gid, token],
        ],
        'namespace': 1,
      },
      options: _opts(type: ResponseType.plain),
    );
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

  /// 拉取画廊页 HTML。
  ///
  /// 画廊可能带内容警告插页(Offensive For Everyone),此时页面不含图片列表;
  /// 按站点机制携带 nw=session(必要时 nw=always)重新请求以获得真实页面。
  Future<String> galleryPageHtml(
      ParsedUrl u, String galleryToken, {required int page}) async {
    final uri = session.galleryPageUri(u, galleryToken, page: page);
    var body = await _get(uri.toString());
    if (body.contains('Content Warning')) {
      body = await _get('${uri.toString()}${uri.query.isEmpty ? '?' : '&'}nw=session');
      if (body.contains('Content Warning')) {
        body = await _get('${uri.toString()}${uri.query.isEmpty ? '?' : '&'}nw=always');
      }
    }
    return body;
  }

  /// GET 并返回文本;手动跟随 3xx 重定向(最多 5 跳),每跳吸收 Set-Cookie。
  /// 例:内容警告的 nw=session → 302 + Set-Cookie: nw=1 → 真实图廊页。
  Future<String> _get(String url) async {
    var current = url;
    for (var hop = 0; hop < 6; hop++) {
      await limiter.acquire();
      final resp = await _dio.get(
        current,
        options: _opts(type: ResponseType.plain),
      );
      _absorbCookies(resp);
      final status = resp.statusCode ?? 0;
      if (status >= 300 && status < 400) {
        final loc = resp.headers.value('location');
        if (loc == null || loc.isEmpty) return (resp.data as String?) ?? '';
        current = Uri.parse(current).resolve(loc).toString();
        continue;
      }
      return (resp.data as String?) ?? '';
    }
    throw EhApiException('重定向次数过多: $current');
  }

  /// 拉取图页 HTML(/s/ 链接)。
  Future<String> imagePageHtml(String pagePath) =>
      _get(session.imagePageUri(pagePath).toString());

  /// 收藏夹第 n 页 HTML(0 起)。
  Future<String> favoritesPageHtml({required EhSite site, int page = 0}) =>
      _get(session.favoritesPageUri(site, page: page).toString());

  /// 搜索结果第 n 页 HTML(0 起)。
  Future<String> searchPageHtml(String term,
          {required EhSite site, int page = 0}) =>
      _get(session.searchPageUri(site, term, page: page).toString());

  /// 解析列表页(收藏夹/搜索结果)中的图廊条目。
  ///
  /// 兼容 gld(缩略图)/itg 表格两种布局:向上找条目容器(.gtr/.gl*),
  /// 提取标题(.glink/.glt)、分类(.cn/.cs)、页数(.gpc)、缩略图(data-src)。
  List<GalleryEntry> parseGalleryEntries(String html, EhSite site) {
    final doc = html_parser.parse(html);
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
        final gpc = container.querySelector('.gpc')?.text.trim();
        pages = int.tryParse(
            gpc?.replaceAll(RegExp(r'[^0-9]'), '') ?? '');
        final img = container.querySelector('img');
        thumbUrl = img?.attributes['data-src'] ?? img?.attributes['src'];
      }
      out.add(GalleryEntry(
        gid: gid,
        token: m.group(2)!,
        site: site,
        title: title.isEmpty ? 'Gallery $gid' : title,
        category: category,
        pages: pages,
        thumbUrl: thumbUrl,
      ));
    }
    return out;
  }

  dom.Element? _listItemContainer(dom.Element link) {
    dom.Element? gtr;
    dom.Element? gl;
    var el = link.parent;
    while (el != null) {
      if (gtr == null &&
          (el.classes.contains('gtr') ||
              el.classes.contains('gtr0') ||
              el.classes.contains('gtr1') ||
              el.classes.contains('gtr2'))) {
        gtr = el;
      }
      if (gl == null && el.classes.any((c) => c.startsWith('gl'))) {
        gl = el;
      }
      if (el.parent == null) break;
      el = el.parent;
    }
    return gtr ?? gl ?? link.parent;
  }

  /// 画廊页解析兜底:标题 / 页数 / 标签 / 缩略图链接。
  GalleryMeta parseGalleryPage(String html, ParsedUrl u, String galleryToken) {
    final doc = html_parser.parse(html);
    final titleNode = doc.querySelector('title');
    var title = titleNode?.text.trim() ?? '';
    title = title.replaceFirst(RegExp(r'\s*-\s*(E-Hentai|ExHentai) Galleries\s*$'), '');
    if (title.isEmpty) title = 'Gallery ${u.gid}';

    final pageLinks = extractImagePageLinks(doc, u.gid);
    final filecount =
        pageLinks.isEmpty ? null : pageLinks.map((e) => e.$2).reduce((a, b) => a > b ? a : b);

    final tags = <String>[];
    for (final a in doc.querySelectorAll('a[href*="/tag/"]')) {
      final href = a.attributes['href'] ?? '';
      final idx = href.indexOf('/tag/');
      if (idx < 0) continue;
      final tag = Uri.decodeComponent(href.substring(idx + 5));
      if (tag.isNotEmpty && !tags.contains(tag)) tags.add(tag);
    }

    return GalleryMeta(
      gid: u.gid,
      token: galleryToken,
      site: u.site,
      title: title,
      filecount: filecount,
      tags: tags,
    );
  }

  /// 从画廊页提取图页链接 [(pagePath, pageNum)]。
  List<(String, int)> extractImagePageLinks(dom.Document doc, int gid) {
    final re = RegExp('https?://[^"\']+/s/[0-9a-f]{10}/$gid-(\\d+)');
    final seen = <int>{};
    final out = <(String, int)>[];
    for (final a in doc.querySelectorAll('a[href*="/s/"]')) {
      final href = a.attributes['href'] ?? '';
      final m = re.firstMatch(href);
      if (m == null) continue;
      final n = int.parse(m.group(1)!);
      if (seen.add(n)) out.add((href, n));
    }
    return out;
  }
}
