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
