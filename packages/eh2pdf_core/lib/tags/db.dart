/// EhTagTranslation 汉化库:下载官方发布资产(db.text.json.gz)→ 解析 → 本地 JSON 缓存。
///
/// 存储选择说明:该数据集只读、约 1.3MB(压缩),本地以 JSON 文件缓存并整表载入
/// 内存做 O(1) 查询,不引入 SQLite 原生依赖(相对 PLAN 的 drift 方案是简化,收益相同)。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' as ar;
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

class TagDb {
  const TagDb({
    required this.namespaces,
    required this.tags,
    required this.version,
  });

  /// 命名空间 key → 中文名(含 rows 命名空间本身)。
  final Map<String, String> namespaces;

  /// 'ns:tag' → 中文名。
  final Map<String, String> tags;

  /// 上游 release 版本号。
  final String version;

  int get tagCount => tags.length;
  int get namespaceCount => namespaces.length;

  static const String downloadUrl =
      'https://github.com/EhTagTranslation/Database/releases/latest/download/db.text.json.gz';

  /// 从 release JSON 结构构造。
  factory TagDb.fromReleaseJson(Map<String, dynamic> json) {
    final namespaces = <String, String>{};
    final tags = <String, String>{};
    final version = json['version']?.toString() ?? '';
    for (final entry in json['data'] as List? ?? const []) {
      final e = (entry as Map).cast<String, dynamic>();
      final ns = e['namespace'] as String?;
      if (ns == null) continue;
      final fm = (e['frontMatters'] as Map?)?.cast<String, dynamic>() ?? const {};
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
    return TagDb(namespaces: namespaces, tags: tags, version: version);
  }

  /// 下载并解析官方资产,缓存到 [dataDir]。
  static Future<TagDb> fetch(String dataDir) async {
    final dio = Dio();
    final resp = await dio.get(
      downloadUrl,
      options: Options(responseType: ResponseType.bytes),
    );
    final gz = resp.data as Uint8List;
    final raw = utf8.decode(ar.GZipDecoder().decodeBytes(gz));
    final db = TagDb.fromReleaseJson(jsonDecode(raw) as Map<String, dynamic>);
    await db.save(dataDir);
    return db;
  }

  /// 本地缓存路径。
  static String _dbPath(String dataDir) => p.join(dataDir, 'tagdb.json');

  /// 读取本地缓存;不存在/损坏返回 null。
  static Future<TagDb?> loadOrNull(String dataDir) async {
    final f = File(_dbPath(dataDir));
    if (!f.existsSync()) return null;
    try {
      final json = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      return TagDb.fromReleaseJson(json);
    } catch (_) {
      return null;
    }
  }

  /// 优先本地,缺失时联网获取。
  static Future<TagDb> loadOrFetch(String dataDir) async {
    final local = await loadOrNull(dataDir);
    if (local != null) return local;
    return fetch(dataDir);
  }

  /// 以 release JSON 原样缓存(保留 version 与全部命名空间)。
  Future<void> save(String dataDir) async {
    final dir = Directory(dataDir);
    await dir.create(recursive: true);
    final json = <String, dynamic>{
      'version': version,
      'data': [
        {
          'namespace': 'rows',
          'frontMatters': {'name': '内容索引'},
          'data': {
            for (final e in namespaces.entries) e.key: {'name': e.value},
          },
        },
        for (final ns in namespaces.keys.where((n) => n != 'rows'))
          {
            'namespace': ns,
            'frontMatters': {'name': namespaces[ns]},
            'data': {
              for (final e in tags.entries.where((e) => e.key.startsWith('$ns:')))
                e.key.substring(ns.length + 1): {'name': e.value},
            },
          },
      ],
    };
    await File(_dbPath(dataDir)).writeAsString(jsonEncode(json), flush: true);
  }
}
