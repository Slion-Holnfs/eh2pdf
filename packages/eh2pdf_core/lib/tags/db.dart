/// EhTagTranslation 汉化库:下载官方发布资产(db.text.json.gz)→ 解析 → 本地 JSON 缓存。
///
/// 存储选择说明:该数据集只读、约 1.3MB(压缩),本地以 JSON 文件缓存并整表载入
/// 内存做 O(1) 查询,不引入 SQLite 原生依赖(相对 PLAN 的 drift 方案是简化,收益相同)。
///
/// 版本/更新时间:缓存 JSON 记录 upstream release 版本号与本地更新时间,
/// 供设置页展示与自动更新间隔判断(对齐 JHenTai tag_translation_service
/// 的 timeStamp 展示 + 启动检查逻辑)。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../client/eh.dart';
import '../pdf/native_pdf.dart' show extractNativeGzip;

class TagDb {
  const TagDb({
    required this.namespaces,
    required this.tags,
    required this.version,
    this.updatedAt,
  });

  /// 命名空间 key → 中文名(含 rows 命名空间本身)。
  final Map<String, String> namespaces;

  /// 'ns:tag' → 中文名。
  final Map<String, String> tags;

  /// 上游 release 版本号。
  final String version;

  /// 本地缓存写入时间(用于自动更新间隔判断;release 原始 JSON 无此字段)。
  final DateTime? updatedAt;

  int get tagCount => tags.length;
  int get namespaceCount => namespaces.length;

  static const String downloadUrl =
      'https://github.com/EhTagTranslation/Database/releases/latest/download/db.text.json.gz';

  /// 从 release JSON 结构构造。
  factory TagDb.fromReleaseJson(Map<String, dynamic> json) {
    final namespaces = <String, String>{};
    final tags = <String, String>{};
    final version = json['version']?.toString() ?? '';
    final updatedRaw = json['updated_at'];
    final updatedAt =
        updatedRaw is String ? DateTime.tryParse(updatedRaw) : null;
    for (final entry in json['data'] as List? ?? const []) {
      final e = (entry as Map).cast<String, dynamic>();
      final ns = e['namespace'] as String?;
      if (ns == null) continue;
      final fm =
          (e['frontMatters'] as Map?)?.cast<String, dynamic>() ?? const {};
      final data = (e['data'] as Map?)?.cast<String, dynamic>() ?? const {};
      if (ns == 'rows') {
        // rows 是"命名空间本身"的汉化,不产生标签
        data.forEach((k, v) {
          final name = v is Map ? v['name'] as String? : null;
          namespaces[k] = (name == null || name.isEmpty) ? k : name;
        });
        continue;
      }
      namespaces[ns] = (fm['name'] as String?) ?? ns;
      data.forEach((tag, v) {
        final name = v is Map ? v['name'] as String? : null;
        tags['$ns:$tag'] = (name == null || name.isEmpty) ? tag : name;
      });
    }
    return TagDb(
        namespaces: namespaces,
        tags: tags,
        version: version,
        updatedAt: updatedAt);
  }

  /// 下载并解析官方资产,缓存到 [dataDir]。
  /// [proxy]/[userAgent] 复用全局 HTTP 设置(与 EhClient 同栈)。
  static Future<TagDb> fetch(String dataDir,
      {String? proxy, String? userAgent}) async {
    final directory = await Directory(dataDir).create(recursive: true);
    final staging = await directory.createTemp('.eh2pdf-tags-');
    Dio? dio;
    try {
      dio = EhClient.buildDio(proxy: proxy, userAgent: userAgent);
      final resp = await dio.get<ResponseBody>(
        downloadUrl,
        options: Options(responseType: ResponseType.stream),
      );
      final packed = File(p.join(staging.path, 'release.gz'));
      const limit = 128 << 20;
      var received = 0;
      final sink = packed.openWrite();
      try {
        await sink.addStream(resp.data!.stream.map((chunk) {
          received += chunk.length;
          if (received > limit) {
            throw StateError('Tag database download exceeds size limit');
          }
          return chunk;
        }));
      } finally {
        await sink.close();
      }
      final output = p.join(staging.path, 'release.json');
      return await _importRelease(packed.path, output, dataDir, limit);
    } finally {
      dio?.close(force: true);
      await staging.delete(recursive: true);
    }
  }

  static Future<TagDb> _importRelease(String source, String output, String dataDir,
      int limit) => Isolate.run(() async {
    extractNativeGzip(utf8.encode(source), isPath: true, stagedOutput: output,
        maxTotalBytes: limit);
    final json = jsonDecode(await File(output).readAsString()) as Map<String, dynamic>;
    json['updated_at'] = DateTime.now().toIso8601String();
    final db = TagDb.fromReleaseJson(json);
    await db.save(dataDir);
    return db;
  });

  /// 本地缓存路径。
  static File cacheFile(String dataDir) => File(p.join(dataDir, 'tagdb.json'));

  /// 读取本地缓存;不存在/损坏返回 null。
  static Future<TagDb?> loadOrNull(String dataDir) => Isolate.run(() {
    final f = cacheFile(dataDir);
    if (!f.existsSync()) return null;
    try {
      final json = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      return TagDb.fromReleaseJson(json);
    } catch (_) {
      return null;
    }
  });

  /// 优先本地,缺失时联网获取。
  static Future<TagDb> loadOrFetch(String dataDir,
      {String? proxy, String? userAgent}) async {
    final local = await loadOrNull(dataDir);
    if (local != null) return local;
    return fetch(dataDir, proxy: proxy, userAgent: userAgent);
  }

  /// 以 release JSON 原样缓存(保留 version 与全部命名空间,
  /// 附加 updated_at 供自动更新间隔判断)。原子写(tmp+rename)。
  Future<void> save(String dataDir) async {
    final dir = Directory(dataDir);
    await dir.create(recursive: true);
    final byNamespace = <String, Map<String, Object?>>{
      for (final ns in namespaces.keys.where((n) => n != 'rows')) ns: {},
    };
    tags.forEach((fullKey, value) {
      final colon = fullKey.indexOf(':');
      if (colon <= 0) return;
      byNamespace[fullKey.substring(0, colon)]?[fullKey.substring(colon + 1)] =
          {'name': value};
    });
    final json = <String, dynamic>{
      'version': version,
      'updated_at': DateTime.now().toIso8601String(),
      'data': [
        {
          'namespace': 'rows',
          'frontMatters': {'name': '内容索引'},
          'data': {
            for (final e in namespaces.entries) e.key: {'name': e.value},
          },
        },
        for (final group in byNamespace.entries)
          {
            'namespace': group.key,
            'frontMatters': {'name': namespaces[group.key]},
            'data': group.value,
          },
      ],
    };
    final f = cacheFile(dataDir);
    final staging = await dir.createTemp('.eh2pdf-tag-cache-');
    try {
      final tmp = File(p.join(staging.path, 'tagdb.json'));
      await tmp.writeAsString(jsonEncode(json), flush: true);
      await tmp.rename(f.path);
    } finally {
      await staging.delete(recursive: true);
    }
  }

  // ------------------------------------------------------------ 搜索联想

  /// 标签联想候选(移植自 JHenTai TagAutoCompletionMatch,裁剪)。
  /// [matchStart]/[matchEnd] 为待替换 token 在输入串中的区间。
  List<TagAutocomplete> searchTags(String input, {int limit = 50}) {
    final token = _lastToken(input);
    if (token == null || token.key.isEmpty) return const [];
    final nsKey = token.ns == null ? null : _resolveNamespace(token.ns!);
    // 键名未知的 namespace(拼写错误等)→ 不联想
    if (token.ns != null && nsKey == null) return const [];

    if (limit < 0) throw RangeError.value(limit, 'limit');
    if (limit == 0) return const [];
    final part = token.key.toLowerCase();
    final prefix = nsKey == null ? null : '$nsKey:';
    final matches = <TagAutocomplete>[];
    final fullKeys = <String>[];
    final ranks = <int>[];
    final order = <int>[];

    TagAutocomplete materialize(
        String ns, String fullKey, int start, String zh, int score) {
      return TagAutocomplete(
        namespace: ns,
        key: fullKey.substring(start),
        nsZh: namespaces[ns] ?? ns,
        zh: zh,
        operator: token.operator,
        matchStart: token.start,
        matchEnd: token.end,
        score: score,
      );
    }

    tags.forEach((fullKey, zh) {
      if (prefix != null && !fullKey.startsWith(prefix)) return;
      final sep = prefix == null ? fullKey.indexOf(':') : prefix.length - 1;
      if (sep <= 0) return;
      final start = sep + 1;
      final folded = fullKey.toLowerCase();
      final foldedStart = identical(folded, fullKey) ? start : folded.indexOf(':') + 1;
      final keyPos = folded.indexOf(part, foldedStart);
      int score;
      if (keyPos == foldedStart) {
        score = 0;
      } else {
        final zhPos = zh.toLowerCase().indexOf(part);
        if (zhPos == 0) {
          score = 1;
        } else if (keyPos >= 0) {
          score = 2;
        } else if (zhPos >= 0) {
          score = 3;
        } else {
          return;
        }
      }
      if (nsKey == null) {
        // Each match keeps a reference to the database key. Its two low rank
        // bits hold the score (0..3), and the rest hold the suffix length.
        order.add(fullKeys.length);
        fullKeys.add(fullKey);
        ranks.add((fullKey.length - start) * 4 + score);
        return;
      }
      // Within a namespace each key is unique. Keep its best K candidates.
      if (matches.length == limit) {
        final last = matches.last;
        if (score > last.score ||
            (score == last.score && fullKey.length - start > last.key.length)) {
          return;
        }
      }
      final match = materialize(nsKey, fullKey, start, zh, score);
      var lo = 0, hi = matches.length;
      while (lo < hi) {
        final mid = (lo + hi) ~/ 2;
        if (_compareMatches(matches[mid], match) < 0) {
          lo = mid + 1;
        } else {
          hi = mid;
        }
      }
      if (lo < limit) {
        if (matches.length == limit) matches.removeLast();
        matches.insert(lo, match);
      }
    });
    if (nsKey != null) return matches.toList(growable: false);

    // Sorting the full set from its original insertion order preserves the
    // tie ordering of List.sort for equal keys across namespaces.
    order.sort((i, j) {
      final left = ranks[i], right = ranks[j];
      final byScore = (left & 3) - (right & 3);
      if (byScore != 0) return byScore;
      if (left != right) return left.compareTo(right);
      return _compareTagSuffix(fullKeys[i], fullKeys[j], left >> 2);
    });
    return order.take(limit).map((index) {
      final fullKey = fullKeys[index], rank = ranks[index];
      final start = fullKey.length - (rank >> 2);
      return materialize(
          fullKey.substring(0, start - 1), fullKey, start, tags[fullKey]!, rank & 3);
    }).toList(growable: false);
  }

  // Both keys already have the same suffix length. Compare the UTF-16 code
  // units in place so sorting does not allocate a substring per comparison.
  static int _compareTagSuffix(String left, String right, int length) {
    final startLeft = left.length - length, startRight = right.length - length;
    for (var i = 0; i < length; i++) {
      final difference =
          left.codeUnitAt(startLeft + i) - right.codeUnitAt(startRight + i);
      if (difference != 0) return difference;
    }
    return 0;
  }

  static int _compareMatches(TagAutocomplete a, TagAutocomplete b) {
    final byScore = a.score.compareTo(b.score);
    if (byScore != 0) return byScore;
    final byLen = a.key.length.compareTo(b.key.length);
    return byLen != 0 ? byLen : a.key.compareTo(b.key);
  }

  /// 解析末 token(操作符/命名空间/键),与 JHenTai 的
  /// `[-~]?(\S+?):"([^"]+)"?|[-~]?(\S+?)` 语义对齐(只取最后一个);
  /// 兼容插入后再编辑的 `ns:"key$"` 形式。
  ({int start, int end, String? operator, String? ns, String key})? _lastToken(
      String input) {
    final m = RegExp(r'\S+').allMatches(input).toList();
    if (m.isEmpty) return null;
    final last = m.last;
    var text = input.substring(last.start, last.end);
    String? op;
    if (text.startsWith('-') || text.startsWith('~')) {
      op = text[0];
      text = text.substring(1);
    }
    if (text.startsWith('"')) text = text.substring(1);
    if (text.endsWith('"')) text = text.substring(0, text.length - 1);

    String strip(String s) {
      var v = s;
      if (v.startsWith('"')) v = v.substring(1);
      if (v.endsWith(r'$')) v = v.substring(0, v.length - 1);
      if (v.endsWith('"')) v = v.substring(0, v.length - 1);
      return v;
    }

    final idx = text.indexOf(':');
    if (idx > 0) {
      return (
        start: last.start,
        end: last.end,
        operator: op,
        ns: text.substring(0, idx),
        key: strip(text.substring(idx + 1)),
      );
    }
    return (
      start: last.start,
      end: last.end,
      operator: op,
      ns: null,
      key: strip(text),
    );
  }

  /// 命名空间中文别名(移植自 JHenTai EHNamespace.chineseDesc,
  /// 补充社区常用叫法):联想时中文命名空间输入可反查缩写。
  static const Map<String, List<String>> namespaceAliases = {
    'language': ['语言'],
    'artist': ['作者', '画师', '艺术家'],
    'character': ['角色'],
    'female': ['女性'],
    'male': ['男性'],
    'parody': ['原作', '作品'],
    'group': ['团队', '社团'],
    'mixed': ['混合'],
    'cosplayer': ['角色扮演者'],
    'reclass': ['重新分类'],
    'temp': ['临时'],
    'other': ['其他'],
    'location': ['地点'],
  };

  /// namespace 解析:EH 缩写直通;中文名(官方 rows 译名,如「艺术家」,
  /// 或 JHenTai 别名「作者/画师」等)反查缩写
  /// (镜像 JHenTai EHNamespace.findNameSpaceFromDescOrAbbr)。
  String? _resolveNamespace(String input) {
    if (namespaces.containsKey(input)) return input;
    for (final e in namespaces.entries) {
      if (e.key != 'rows' && e.value == input) return e.key;
    }
    for (final e in namespaceAliases.entries) {
      if (e.value.contains(input)) return e.key;
    }
    return null;
  }
}

/// 标签联想候选。
class TagAutocomplete {
  const TagAutocomplete({
    required this.namespace,
    required this.key,
    required this.nsZh,
    required this.zh,
    this.operator,
    required this.matchStart,
    required this.matchEnd,
    this.score = 0,
  });

  /// EH 命名空间缩写(artist/character/...)。
  final String namespace;

  /// 标签键。
  final String key;

  /// 命名空间中文名。
  final String nsZh;

  /// 标签中文名(未收录时等于 key)。
  final String zh;

  /// 输入中的前置操作符(- 排除 / ~ 弱匹配)。
  final String? operator;

  /// 待替换 token 区间。
  final int matchStart;
  final int matchEnd;

  /// 匹配得分(0 前缀键 < 1 前缀汉化 < 2 包含键 < 3 包含汉化)。
  final int score;

  /// 插入搜索框的完整文本(镜像 JHenTai:`ns:"key$"`,精确匹配语法)。
  String get insert => '${operator ?? ''}$namespace:"$key\$" ';
}
