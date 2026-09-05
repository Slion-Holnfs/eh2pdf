import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;

/// 站点搜索历史。与设置分开保存，最多保留最近 10 条非空关键词。
class SearchHistoryStore {
  SearchHistoryStore({String? dataDir})
    : _file = File(
        p.join(dataDir ?? Config.dataDirPath, 'search_history.json'),
      );

  final File _file;

  Future<List<String>> load() async {
    try {
      if (!await _file.exists()) return const [];
      final decoded = jsonDecode(await _file.readAsString());
      if (decoded is! List) return const [];
      return decoded
          .whereType<String>()
          .map((e) => e.trim())
          .where((e) => e.isNotEmpty)
          .take(10)
          .toList(growable: false);
    } catch (_) {
      return const [];
    }
  }

  Future<List<String>> add(String term) async {
    final value = term.trim();
    if (value.isEmpty) return load();
    final history = await load();
    final updated = [
      value,
      for (final old in history)
        if (old != value) old,
    ].take(10).toList(growable: false);
    await _save(updated);
    return updated;
  }

  Future<void> clear() async {
    try {
      if (await _file.exists()) await _file.delete();
    } catch (_) {}
  }

  Future<void> _save(List<String> values) async {
    await _file.parent.create(recursive: true);
    final temp = File('${_file.path}.tmp');
    await temp.writeAsString(jsonEncode(values), flush: true);
    if (await _file.exists()) await _file.delete();
    await temp.rename(_file.path);
  }
}
