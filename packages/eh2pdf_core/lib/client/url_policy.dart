/// 网络请求 URL 白名单策略。
library;

import 'dart:io';
import 'dart:typed_data';

/// Login accepts HTTPS, or HTTP on an explicitly selected local development
/// origin. A login that starts over HTTPS must stay on HTTPS at each hop.
bool isAllowedLoginUri(Uri? uri, {Uri? initial}) {
  if (uri == null || uri.host.isEmpty || uri.userInfo.isNotEmpty) return false;
  if (uri.isScheme('https')) return true;
  if (!uri.isScheme('http')) return false;
  if (uri.host != 'localhost' &&
      !(InternetAddress.tryParse(uri.host)?.isLoopback ?? false)) {
    return false;
  }
  return initial == null ||
      (initial.isScheme('http') && initial.origin == uri.origin);
}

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

/// Reject local, unspecified and synthetic network addresses, including IPv4-mapped IPv6.
bool isPublicNetworkAddress(InternetAddress ip) {
  final b = ip.rawAddress;
  if (ip.isLoopback || ip.isLinkLocal || ip.isMulticast) return false;
  if (b.length == 4) {
    return b[0] != 0 &&
        b[0] != 10 &&
        b[0] != 127 &&
        b[0] < 224 &&
        !(b[0] == 100 && b[1] >= 64 && b[1] < 128) &&
        !(b[0] == 172 && b[1] >= 16 && b[1] < 32) &&
        !(b[0] == 192 && (b[1] == 0 || b[1] == 168)) &&
        !(b[0] == 198 && (b[1] == 18 || b[1] == 19));
  }
  final mapped =
      b.take(10).every((v) => v == 0) && b[10] == 255 && b[11] == 255;
  // The standard NAT64 prefix is common on IPv6-only mobile networks.
  final translated =
      b[0] == 0 &&
      b[1] == 0x64 &&
      b[2] == 0xff &&
      b[3] == 0x9b &&
      b.skip(4).take(8).every((v) => v == 0);
  if (mapped || translated) {
    return isPublicNetworkAddress(
      InternetAddress.fromRawAddress(Uint8List.sublistView(b, 12)),
    );
  }
  return b[0] & 0xe0 == 0x20;
}
