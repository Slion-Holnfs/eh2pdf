part of 'venera_library.dart';

// null identifies the built-in source. Source identity is independent of its
// version, display label, and selected account.
extension RecentVeneraSources on VeneraLibrary {
  List<VeneraSource?> recentSources() {
    final Object? raw;
    try {
      raw = _read(File(p.join(_dir.path, 'recent.json')));
    } on FormatException {
      return [];
    }
    if (raw == null) return [];
    final repositories = _repositories()
        .map((r) => repositoryIndex(r).toString())
        .toSet();
    final catalogs = <String, List<VeneraSource>>{};
    VeneraSource? find(String key, String url, Iterable<String> repos) {
      for (final repo in repos) {
        final catalog = catalogs.putIfAbsent(repo, () => cachedCatalog(repo));
        for (final source in catalog) {
          if (source.key == key && source.scriptUrl == url) return source;
        }
      }
      return null;
    }

    if (raw is List && raw.length == 2 && raw.every((v) => v is String)) {
      final last = find(raw[0], raw[1], repositories);
      return [?last];
    }
    if (raw is! Map || raw['sources'] is! List) return [];
    final result = <VeneraSource?>[];
    for (final entry in raw['sources'] as List) {
      if (entry == null) {
        result.add(null);
      } else if (entry case {
        'key': String key,
        'url': String url,
        'name': String name,
        'version': String version,
      }) {
        final repo = entry['repository'] as String?;
        if (repo == null) {
          result.add(VeneraSource(key, name, version, url));
        } else {
          final current = find(key, url, repositories);
          if (current != null) {
            result.add(current);
          } else if (repositories.contains(repo) && catalogs[repo]!.isEmpty) {
            // Preserve an explicitly used source when the catalog cache is missing offline.
            result.add(VeneraSource(key, name, version, url, repository: repo));
          }
        }
      }
      if (result.length == 3) break;
    }
    return result;
  }
}
