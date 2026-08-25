/// 网络请求 URL 白名单策略。
library;

/// 仅允许 HTTPS、无用户信息、默认/443 端口的 URL。
bool isSecureHttpsUri(Uri uri) {
  final scheme = uri.scheme.toLowerCase();
  return scheme == 'https' &&
      uri.host.isNotEmpty &&
      uri.userInfo.isEmpty &&
      (!uri.hasPort || uri.port == 443);
}

bool _hostMatches(String host, Iterable<String> roots) {
  final value = host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  for (final root in roots) {
    if (value == root || value.endsWith('.$root')) return true;
  }
  return false;
}

/// EH/EX 页面与 API 域名白名单。
bool isEhSiteHost(String host) =>
    _hostMatches(host, const ['e-hentai.org', 'exhentai.org']);

bool isAllowedEhSiteUri(Uri uri) =>
    isSecureHttpsUri(uri) && isEhSiteHost(uri.host);

/// 图片服务白名单。原图/重采样图只应来自 EH 自有域名或官方图片 CDN。
bool isAllowedImageHost(String host) => _hostMatches(host, const [
      'e-hentai.org',
      'exhentai.org',
      'ehgt.org',
      'hath.network',
    ]);

bool isAllowedImageUri(Uri uri) =>
    isSecureHttpsUri(uri) && isAllowedImageHost(uri.host);
