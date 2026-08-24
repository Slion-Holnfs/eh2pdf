/// 标签汉化:把 "ns:tag" 结构化为 (命名空间汉化, 标签汉化),未收录保留原文。
library;

import 'db.dart';

class TagInfo {
  const TagInfo({
    required this.raw,
    required this.ns,
    required this.tag,
    required this.nsZh,
    required this.tagZh,
  });

  final String raw;
  final String ns;
  final String tag;
  final String nsZh;
  final String tagZh;

  /// 是否产生过汉化(任一环节命中)。
  bool get translated => nsZh != ns || tagZh != tag;

  /// 展示形式:"女性:晒痕" 或未汉化时保留原文。
  String get display => ns.isEmpty
      ? (tagZh.isEmpty ? tag : tagZh)
      : '${nsZh == ns ? ns : nsZh}:${tagZh == tag ? tag : tagZh}';
}

/// 翻译单个标签。
TagInfo translateTag(String raw, TagDb db) {
  final idx = raw.indexOf(':');
  if (idx <= 0) {
    return TagInfo(raw: raw, ns: '', tag: raw, nsZh: '', tagZh: raw);
  }
  final ns = raw.substring(0, idx);
  final tag = raw.substring(idx + 1);
  return TagInfo(
    raw: raw,
    ns: ns,
    tag: tag,
    nsZh: db.namespaces[ns] ?? ns,
    tagZh: db.tags['$ns:$tag'] ?? tag,
  );
}

/// 批量翻译并保持顺序。
List<TagInfo> translateTags(Iterable<String> tags, TagDb db) =>
    [for (final t in tags) translateTag(t, db)];

/// 按命名空间分组(保序):[(ns, [TagInfo])]。
List<(String, List<TagInfo>)> groupByNamespace(
    Iterable<String> tags, TagDb db) {
  final order = <String>[];
  final groups = <String, List<TagInfo>>{};
  for (final t in tags) {
    final info = translateTag(t, db);
    final key = info.ns.isEmpty ? '(无命名空间)' : info.ns;
    groups.putIfAbsent(key, () => []).add(info);
    if (!order.contains(key)) order.add(key);
  }
  return [for (final k in order) (k, groups[k]!)];
}
