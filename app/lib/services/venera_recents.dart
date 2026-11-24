part of 'venera_library.dart';

extension RecentVeneraSources on VeneraLibrary {
  List<VeneraSource> recentSources() {
    final Object? raw;
    try {
      raw = _read(File(p.join(_dir.path, 'recent.json')));
    } on FormatException {
      return [];
    }
    if (raw == null) return [];
    final repos = _repositories()
        .map((r) => repositoryIndex(r).toString())
        .toSet();
    final catalogs = <String, List<VeneraSource>>{};
    List<VeneraSource> catalog(String repo) =>
        catalogs.putIfAbsent(repo, () => cachedCatalog(repo));
    VeneraSource? find(String key, String url) {
      final id = veneraStorageUrl(url);
      for (final repo in repos) {
        for (final s in catalog(repo)) {
          if (s.key == key && s.identityUrl == id) return s;
        }
      }
      return null;
    }

    if (raw case [String key, String url]) return [?find(key, url)];
    if (raw is! Map || raw['sources'] is! List) return [];
    final result = <VeneraSource>[];
    final seen = <(String, String)>{};
    for (final entry in raw['sources'] as List) {
      VeneraSource? source;
      if (entry == null && repos.contains(defaultVeneraIndex)) {
        source = catalog(defaultVeneraIndex)
            .where((s) => s.isEhGallery)
            .firstOrNull;
      } else if (entry case {
        'key': String key,
        'url': String url,
        'name': String name,
        'version': String version,
      }) {
        source = find(key, url);
        final repo = entry['repository'];
        if (source == null &&
            (repo == null ||
                (repo is String &&
                    repos.contains(veneraFetchUrl(repo)) &&
                    catalog(veneraFetchUrl(repo)).isEmpty))) {
          source = VeneraSource(
            key,
            name,
            version,
            veneraFetchUrl(url),
            repository: repo is String ? veneraFetchUrl(repo) : null,
          );
        }
      }
      if (source != null && seen.add((source.key, source.identityUrl))) {
        result.add(source);
      }
      if (result.length == 3) break;
    }
    return result;
  }
}
