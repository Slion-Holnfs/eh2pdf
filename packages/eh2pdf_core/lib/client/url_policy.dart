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

/// 图片服务白名单。原图/重采样图只应来自 EH 自有域名或官方图片 CDN:
/// e-hentai.org / exhentai.org / ehgt.org / *.hath.network(H@H 节点)。
bool isAllowedImageHost(String host) => _hostMatches(host, const [
      'e-hentai.org',
      'exhentai.org',
      'ehgt.org',
      'hath.network',
    ]);

/// 图片 URL 策略:HTTPS + EH 自有图片域名 + 无用户信息。
///
/// 与 [isSecureHttpsUri] 的差异:不限制端口。H@H 节点直连出图使用任意
/// 自定义端口(实测 :1064 / :8686 / :18000 / :50123 / :51212 / :52431 /
/// :54538 / :58008),此前强制 443 会使图页解析报
/// 「图页图片地址不在 HTTPS 图片服务白名单内」。JHenTai 对图片 URL 不做
/// 任何校验,本库保留主机限制作为下载侧 SSRF 防线,仅放宽端口约束。
bool isAllowedImageUri(Uri uri) =>
    uri.scheme.toLowerCase() == 'https' &&
    uri.host.isNotEmpty &&
    uri.userInfo.isEmpty &&
    isAllowedImageHost(uri.host);
