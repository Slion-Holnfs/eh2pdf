/// URL 识别:E-H/EX 画廊页(/g/)与图页(/s/)链接。
library;

import 'models.dart';

/// 解析结果。
class ParsedUrl {
  const ParsedUrl({
    required this.site,
    required this.gid,
    required this.token,
    this.pageNum,
    this.isImagePage = false,
  });

  final EhSite site;
  final int gid;

  /// 画廊 token;对图页链接而言是"图页 token"(需经 gtoken 换画廊 token)。
  final String token;
  final int? pageNum;

  /// 是否为 /s/ 图页链接(不含画廊 token)。
  final bool isImagePage;

  @override
  String toString() =>
      'ParsedUrl(site: $site, gid: $gid, token: $token, pageNum: $pageNum, isImagePage: $isImagePage)';
}

/// 画廊页:/g/{gid}/{gallery_token}/
final RegExp _galleryRe = RegExp(
  r'^https?://(?:www\.)?(e-hentai|exhentai)\.org/g/(\d+)/([0-9a-f]{10})',
  caseSensitive: false,
);

/// 图页:/s/{page_token}/{gid}-{n}
final RegExp _pageRe = RegExp(
  r'^https?://(?:www\.)?(e-hentai|exhentai)\.org/s/([0-9a-f]{10})/(\d+)(?:-(\d+))?',
  caseSensitive: false,
);

/// 解析用户输入;无法识别时返回 null。
ParsedUrl? parseUrl(String input) {
  final text = input.trim();

  final g = _galleryRe.firstMatch(text);
  if (g != null) {
    final gid = int.tryParse(g.group(2)!);
    if (gid == null) return null; // 超出 int 范围的畸形 gid
    return ParsedUrl(
      site: g.group(1)!.toLowerCase() == 'exhentai'
          ? EhSite.exhentai
          : EhSite.ehentai,
      gid: gid,
      token: g.group(3)!,
    );
  }

  final s = _pageRe.firstMatch(text);
  if (s != null) {
    final gid = int.tryParse(s.group(3)!);
    if (gid == null) return null; // 超出 int 范围的畸形 gid
    // 页号存在但超范围/非法 → 整条链接视为无效(避免静默丢页号)
    final pageNum = s.group(4) != null ? int.tryParse(s.group(4)!) : null;
    if (s.group(4) != null && pageNum == null) return null;
    return ParsedUrl(
      site: s.group(1)!.toLowerCase() == 'exhentai'
          ? EhSite.exhentai
          : EhSite.ehentai,
      gid: gid,
      token: s.group(2)!,
      pageNum: pageNum,
      isImagePage: true,
    );
  }

  return null;
}

class EhGalleryInputError {
  const EhGalleryInputError({
    required this.line,
    required this.raw,
    required this.reason,
  });

  final int line;
  final String raw;
  final String reason;
}

class EhGalleryInputResult {
  const EhGalleryInputResult({required this.urls, required this.errors});

  final List<String> urls;
  final List<EhGalleryInputError> errors;
}

final _galleryIdentifier =
    RegExp(r'^/?(?:g/)?(\d+)/([\da-f]{10})/?$', caseSensitive: false);
final _singlePagePath =
    RegExp(r'^/s/[\da-f]{10}/\d+(?:-\d+)?/?$', caseSensitive: false);

({String? url, String? error}) parseEhGalleryEntry(String raw) {
  final input = raw.trim();
  if (input.isEmpty) return (url: null, error: null);
  if (RegExp(r'^\d+$').hasMatch(input)) {
    return (
      url: null,
      error: '纯数字缺少 token，请填写 gid/token（如 123456/0123456789）或完整画廊链接'
    );
  }
  final id = _galleryIdentifier.firstMatch(input);
  final uri = id == null
      ? Uri.tryParse(input.contains('://') ? input : 'https://$input')
      : Uri.https('e-hentai.org', '/g/${id[1]}/${id[2]}/');
  if (uri != null &&
      (uri.scheme == 'https' || uri.scheme == 'http') &&
      uri.userInfo.isEmpty &&
      !uri.hasPort) {
    final parsed = parseUrl(uri.toString());
    if (parsed != null &&
        parsed.gid > 0 &&
        (parsed.isImagePage
            ? _singlePagePath.hasMatch(uri.path) &&
                (parsed.pageNum == null || parsed.pageNum! > 0)
            : uri.path.startsWith('/g/') &&
                _galleryIdentifier.hasMatch(uri.path))) {
      final token = parsed.token.toLowerCase();
      final path = parsed.isImagePage
          ? '/s/$token/${parsed.gid}${parsed.pageNum == null ? '' : '-${parsed.pageNum}'}'
          : '/g/${parsed.gid}/$token/';
      return (
        url: Uri.https(
                parsed.site == EhSite.exhentai
                    ? 'exhentai.org'
                    : 'e-hentai.org',
                path)
            .toString(),
        error: null
      );
    }
  }
  return (url: null, error: '无法识别的画廊链接或 gid/token（示例：123456/0123456789）');
}

EhGalleryInputResult parseEhGalleryInputs(String raw) {
  final urls = <String>[];
  final errors = <EhGalleryInputError>[];
  final lines = raw.split('\n');
  for (var i = 0; i < lines.length; i++) {
    final trimmed = lines[i].trim();
    if (trimmed.isEmpty) continue;
    final parsed = parseEhGalleryEntry(trimmed);
    if (parsed.url != null) {
      urls.add(parsed.url!);
    } else if (parsed.error != null) {
      errors.add(
        EhGalleryInputError(line: i + 1, raw: trimmed, reason: parsed.error!),
      );
    }
  }
  return EhGalleryInputResult(urls: urls, errors: errors);
}
