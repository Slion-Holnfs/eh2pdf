/// 会话工厂:为每账号生成统一的请求头(cookie/UA/代理)。
library;

import '../models.dart';
import '../parser.dart';

class EhSession {
  EhSession({
    this.account,
    this.proxy,
    this.userAgent = defaultUserAgent,
  });

  static const String defaultUserAgent =
      'eh2pdf/0.1 (personal use; throttled downloader)';

  final Account? account;

  /// 会话级代理(优先于全局)。
  final String? proxy;
  final String userAgent;

  /// 组装 HTTP 请求头。
  Map<String, String> headers() {
    final h = <String, String>{
      'User-Agent': userAgent,
      'Accept': 'text/html,application/json;q=0.9,*/*;q=0.8',
    };
    final cookie = account?.cookieHeader;
    if (cookie != null && cookie.isNotEmpty) h['Cookie'] = cookie;
    return h;
  }

  Uri apiUri(EhSite site) => Uri.parse(site.apiUrl);

  Uri galleryPageUri(ParsedUrl u, String galleryToken, {int page = 0}) =>
      Uri.parse('https://${u.site.host}/g/${u.gid}/$galleryToken/?p=$page');

  Uri imagePageUri(String pagePath) => Uri.parse(pagePath);
}
