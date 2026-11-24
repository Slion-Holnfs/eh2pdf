/// E-Hentai「我的标签」(My Tags / Watched Tags)配置。
///
/// 移植自 JHenTai my_tags_setting + myTagsPage2TagSetNamesAndTagSetsAndApikey:
/// 拉取 mytags.php(tagset 参数)→ 解析标签集开关/默认颜色与每个标签的
/// watched/hidden/颜色/权重 → 供转前预览对已关注标签高亮
/// (对应 JHenTai details_page_logic._addColor2WatchedTags)。
library;

import 'package:html/parser.dart' as html_parser;
import '../models.dart';

/// 单个关注标签条目。
class WatchedTag {
  const WatchedTag({
    required this.ns,
    required this.key,
    this.watched = false,
    this.hidden = false,
    this.color,
    this.weight = 0,
  });

  final String ns;
  final String key;
  final bool watched;
  final bool hidden;

  /// '#RRGGBB'。
  final String? color;
  final int weight;

  String get tag => '$ns:$key';
}

/// 我的标签配置(标签集)。
class MyTags {
  const MyTags({
    this.enabled = false,
    this.defaultColor,
    this.tags = const [],
  });

  /// 标签集开关(#tagset_enable)。
  final bool enabled;

  /// 标签集默认背景色(#tagcolor)。
  final String? defaultColor;

  final List<WatchedTag> tags;

  Map<String, WatchedTag> get byTag => {
        for (final t in tags) t.tag: t,
      };

  /// 标签是否处于关注(watched)状态。
  bool isWatched(String ns, String key) => byTag['$ns:$key']?.watched ?? false;

  Map<String, String> get watchedColors => {
        if (enabled)
          for (final tag in tags)
            if (tag.watched) tag.tag: tag.color ?? defaultColor ?? '#3377FF',
      };

  /// 解析 mytags.php HTML(选择器与 JHenTai
  /// myTagsPage2TagSetNamesAndTagSetsAndApikey 一致)。
  static MyTags parse(String html) {
    final doc = html_parser.parse(html);
    final enabled = doc.querySelector('#tagset_enable[checked]') != null;
    final defaultColor = doc.querySelector('#tagcolor')?.attributes['value'];
    final tags = <WatchedTag>[];
    for (final div in doc.querySelectorAll('#usertags_outer > div')) {
      final id = div.attributes['id'] ?? '';
      if (id == 'usertag_0') continue;
      final tagId = id.startsWith('usertag_') ? id.substring(8) : id;
      final title =
          div.querySelector('#tagpreview_$tagId')?.attributes['title'] ?? '';
      if (title.isEmpty) continue;
      final idx = title.indexOf(':');
      final ns = idx < 0 ? 'temp' : title.substring(0, idx);
      final key = idx < 0 ? title : title.substring(idx + 1);
      final color =
          _cleanHex(div.querySelector('#tagcolor_$tagId')?.attributes['value']);
      tags.add(WatchedTag(
        ns: ns,
        key: key,
        watched: div.querySelector('#tagwatch_$tagId[checked]') != null,
        hidden: div.querySelector('#taghide_$tagId[checked]') != null,
        color: color,
        weight: int.tryParse(
                div.querySelector('#tagweight_$tagId')?.attributes['value'] ??
                    '0') ??
            0,
      ));
    }
    return MyTags(
      enabled: enabled,
      defaultColor: _cleanHex(defaultColor),
      tags: tags,
    );
  }

  static String? _cleanHex(String? v) {
    if (v == null) return null;
    final t = v.trim().replaceFirst('#', '');
    if (!RegExp(r'^[0-9a-fA-F]{6}$').hasMatch(t)) return null;
    return '#$t';
  }
}

/// 依据关注标签背景色计算前景文字色(暗底亮字/亮底暗字,
/// 与 JHenTai estimateBrightnessForColor 分支一致);
/// 缺省背景取 JHenTai ehWatchedTagDefaultBackGroundColor(0xFF3377FF)。
String watchedForegroundFor(String? background) {
  final bg = background ?? '#3377FF';
  final rgb = _parseHex(bg);
  if (rgb == null) return '#F1F1F1';
  final luminance =
      (0.2126 * rgb.$1 + 0.7152 * rgb.$2 + 0.0722 * rgb.$3) / 255.0;
  return luminance > 0.5 ? '#090909' : '#F1F1F1';
}

Map<String, Object?> galleryTagAppearance(
    GalleryTagStyle? inline, String? watchedColor) {
  if (watchedColor == null) return inline?.toJson() ?? const {};
  final background = inline?.background ?? watchedColor;
  return {
    'background': background,
    'color': inline?.color ?? watchedForegroundFor(background),
    if (inline?.vote != null) 'vote': inline!.vote,
  };
}

(int, int, int)? _parseHex(String hex) {
  final m = RegExp(r'^#?([0-9a-fA-F]{6})$').firstMatch(hex.trim());
  if (m == null) return null;
  final v = int.parse(m.group(1)!, radix: 16);
  return ((v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF);
}
