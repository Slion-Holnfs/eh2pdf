import 'dart:io';
import 'dart:isolate';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/foundation.dart';

/// Original keys remain available to source scripts, search and tag highlights.
class TagDisplayNames {
  TagDisplayNames(this.database) {
    for (final entry in database.namespaces.entries) {
      final key = _key(entry.key);
      _namespaces[key] = entry.value;
      _namespaceKeys[_key(entry.value)] = key;
      for (final alias in TagDb.namespaceAliases[key] ?? const <String>[]) {
        _namespaceKeys[_key(alias)] = key;
      }
    }
    for (final entry in database.tags.entries) {
      final key = _key(entry.key);
      final split = key.indexOf(':');
      if (split <= 0) continue;
      final name = key.substring(split + 1);
      _qualified[key] = entry.value;
      if (!_bare.containsKey(name)) {
        _bare[name] = entry.value;
      } else if (_bare[name] != entry.value) {
        _bare[name] = null;
      }
    }
  }

  final TagDb database;
  final _namespaces = <String, String>{};
  final _namespaceKeys = <String, String>{};
  final _qualified = <String, String>{};
  final _bare = <String, String?>{};

  static String _key(String value) =>
      value.trim().toLowerCase().replaceAll('_', ' ');

  String label(String raw) {
    final split = raw.indexOf(':');
    if (split <= 0) return _bare[_key(raw)] ?? raw;
    final namespace = raw.substring(0, split).trim();
    final name = raw.substring(split + 1).trim();
    final rawNamespace = _key(namespace);
    if (const {'tag', 'tags', '标签', '標籤'}.contains(rawNamespace)) {
      return _bare[_key(name)] ?? raw;
    }
    final ns = _namespaces.containsKey(rawNamespace)
        ? rawNamespace
        : _namespaceKeys[rawNamespace] ?? rawNamespace;
    final translated = _qualified['$ns:${_key(name)}'];
    final prefix = _namespaces[ns];
    if (translated == null && prefix == null) return raw;
    return '${prefix ?? namespace}:${translated ?? name}';
  }
}

class SearchTags {
  SearchTags._(this.directory);
  final String directory;
  final _names = ValueNotifier<TagDisplayNames?>(null);
  (DateTime, int)? _stamp;
  DateTime? _retryAfter;
  Future<TagDb>? _reading, _refreshing;
  static SearchTags? _shared;

  static SearchTags get _current {
    final dir = Config.dataDirPath;
    final shared = _shared;
    return shared != null && shared.directory == dir
        ? shared
        : _shared = SearchTags._(dir);
  }

  static ValueListenable<TagDisplayNames?> get displayNames {
    final current = _current;
    final retry = current._retryAfter;
    if (current._names.value == null &&
        (retry == null || !DateTime.now().isBefore(retry))) {
      current._load().ignore();
    }
    return current._names;
  }

  // A new search also picks up an externally replaced on-disk database.
  static Future<TagDb> load() => _current._load();
  static Future<TagDb> refresh() => _current._refresh();

  Future<TagDb> _load() =>
      _refreshing ??
      (_reading ??= _publish(false).whenComplete(() => _reading = null));

  Future<TagDb> _refresh() =>
      _refreshing ??= _publish(true).whenComplete(() => _refreshing = null);

  Future<TagDb> _publish(bool refresh) async {
    if (refresh && _reading != null) {
      try {
        await _reading;
      } catch (_) {
        // A manual update can recover from a missing or damaged local file.
      }
    }
    try {
      final file = TagDb.cacheFile(directory);
      Future<(DateTime, int)?> stamp() async {
        final stat = await file.stat();
        return stat.type == FileSystemEntityType.file
            ? (stat.modified, stat.size)
            : null;
      }

      final before = await stamp();
      final current = _names.value;
      if (!refresh && before != null && before == _stamp && current != null) {
        return current.database;
      }
      final settings = Config.load().settings;
      final index = await _readIndex(
        directory,
        settings.effectiveGlobalProxy,
        settings.userAgent,
        refresh,
      );
      final after = await stamp();
      _stamp = refresh || before == null || before == after ? after : null;
      _names.value = index;
      _retryAfter = null;
      return index.database;
    } catch (e, st) {
      Diagnostics.handled(
        'tags',
        refresh ? '更新标签库失败' : '加载标签库失败',
        e,
        st,
        level: refresh ? 'error' : 'warning',
      );
      _retryAfter = DateTime.now().add(const Duration(minutes: 1));
      rethrow;
    }
  }

  static Future<TagDisplayNames> _readIndex(
    String directory,
    String? proxy,
    String? agent,
    bool refresh,
  ) {
    final broker = SystemRoutes.broker;
    return Isolate.run(() async {
      SystemRoutes.broker = broker;
      final db = await (refresh
          ? TagDb.fetch(directory, proxy: proxy, userAgent: agent)
          : TagDb.loadOrFetch(directory, proxy: proxy, userAgent: agent));
      return TagDisplayNames(db);
    });
  }
}
