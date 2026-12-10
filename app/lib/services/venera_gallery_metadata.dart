part of 'venera_library.dart';

/// Metadata from HTML already fetched and parsed by the official EH script.
/// Owned by one source call, so concurrent accounts cannot share documents.
class _GalleryDocuments {
  final _pending = <String, Uri>{};
  final _details = <(EhSite, int, String), Map<String, dynamic>>{};
  final _entries = <(EhSite, int, String), GalleryEntry>{};

  void received(Uri uri, String body) {
    if (uri.host != 'e-hentai.org' && uri.host != 'exhentai.org') return;
    if (uri.path != '/' &&
        uri.path != '/favorites.php' &&
        uri.path != '/watched' &&
        !uri.path.startsWith('/g/') &&
        !uri.path.startsWith('/tag/')) {
      return;
    }
    if (_pending.length == 2) _pending.remove(_pending.keys.first);
    _pending[body] = uri;
  }

  void parsed(String body, Document document) {
    final uri = _pending.remove(body);
    if (uri == null) return;
    final parsed = parseUrl(uri.toString());
    if (parsed == null) {
      final site = uri.host == 'exhentai.org'
          ? EhSite.exhentai
          : EhSite.ehentai;
      for (final entry in EhClient.galleryEntriesFromDocument(document, site)) {
        _entries[(site, entry.gid, entry.token)] = entry;
      }
      return;
    }
    // Login, removal and other HTTP-200 notice pages aren't gallery details.
    if (document.querySelector('#gn')?.text.trim().isNotEmpty != true ||
        document.querySelector('#gd1, #gdd, #taglist, #gdt') == null) {
      return;
    }
    final meta = EhClient.galleryMetadataFromDocument(
      document,
      parsed,
      parsed.token,
    );
    final href = document
        .querySelector('#eventpane div > a[href]')
        ?.attributes['href'];
    final link = href == null ? null : Uri.tryParse(href);
    final encounter = link == null ? null : uri.resolveUri(link);
    _details[(parsed.site, parsed.gid, parsed.token)] = {
      'title': meta.title,
      'subtitle': meta.titleJpn,
      'japaneseTitle': meta.titleJpn,
      'uploader': meta.uploader,
      'cover': meta.thumbUrl,
      'maxPage': meta.filecount,
      'fileSize': meta.filesize,
      'rating': meta.rating,
      if (encounter != null &&
          encounter.scheme == 'https' &&
          encounter.userInfo.isEmpty &&
          encounter.port == 443 &&
          (encounter.host == 'hentaiverse.org' ||
              encounter.host.endsWith('.hentaiverse.org')))
        'encounterUrl': encounter.toString(),
      'tags': meta.tags,
      'tagStyles': {
        for (final e in EhClient.tagStylesFromDocument(document).entries)
          e.key: e.value.toJson(),
      },
    };
  }

  Map<String, dynamic>? detail(String id) {
    final p = parseUrl(id);
    return p == null ? null : _details[(p.site, p.gid, p.token)];
  }

  Future<Map<String, dynamic>> previews(
    _Host host,
    List<String> ids, {
    required bool details,
    required Map listTags,
  }) async {
    final parsed = {
      for (final id in ids)
        if (parseUrl(id) case final p? when !p.isImagePage) id: p,
    };
    if (parsed.isEmpty) return {};
    final meta = <(EhSite, int, String), GalleryMeta>{};
    // A result page has one metadata API call per 25 books instead of a
    // separate authenticated HTML request for every tile.
    final colorsFuture = _watched(host);
    if (!details) {
      for (final site in parsed.values.map((p) => p.site).toSet()) {
        final books = parsed.values.where((p) => p.site == site).toList();
        for (var i = 0; i < books.length; i += 25) {
          try {
            final batch = books.skip(i).take(25);
            final response = await host
                .network({
                  'url': site.apiUrl,
                  'http_method': 'POST',
                  'headers': {'Content-Type': 'application/json'},
                  'data': {
                    'method': 'gdata',
                    'gidlist': [
                      for (final p in batch) [p.gid, p.token],
                    ],
                    'namespace': 1,
                  },
                }, maxBytes: 4 << 20)
                .timeout(const Duration(seconds: 5));
            if (response['status'] != 200) break;
            final envelope = jsonDecode(response['body'] as String);
            final rows = envelope is Map ? envelope['gmetadata'] : null;
            if (rows is! List) break;
            for (final row in rows.whereType<Map<String, dynamic>>()) {
              if (row['error'] != null ||
                  row['gid'] is! int ||
                  row['token'] is! String) {
                continue;
              }
              try {
                final m = GalleryMeta.fromGdata(row, site);
                meta[(site, m.gid, m.token)] = m;
              } on TypeError {
                // An incomplete optional row must not hide other search results.
                continue;
              }
            }
          } on Exception catch (e, st) {
            Diagnostics.log(
              'warning',
              'venera/ehentai',
              '获取画廊扩展信息失败，使用列表数据',
              error: e,
              stackTrace: st,
            );
            break;
          }
        }
      }
    }
    final watched = await colorsFuture;
    host.checkSession();
    final out = <String, dynamic>{};
    for (final item in parsed.entries) {
      final p = item.value;
      final key = (p.site, p.gid, p.token);
      final page = _details[key];
      final row = _entries[key], api = meta[key];
      final tags = <String>{
        ...?api?.tags,
        ...?row?.tags,
        ...?(page?['tags'] as List?)?.whereType<String>(),
        ...?(listTags[item.key] as List?)?.whereType<String>(),
      };
      final styles = <String, dynamic>{
        ...?page?['tagStyles'] as Map<String, dynamic>?,
      };
      for (final tag in tags) {
        final inline = styles[tag] is Map
            ? GalleryTagStyle.fromJson(Map<String, dynamic>.from(styles[tag]))
            : row?.tagStyles[tag];
        final style = galleryTagAppearance(inline, watched[tag]);
        if (style.isNotEmpty) styles[tag] = style;
      }
      out[item.key] = {
        ...?page,
        'japaneseTitle': page?['japaneseTitle'] ?? api?.titleJpn,
        'pageCount': page?['maxPage'] ?? api?.filecount ?? row?.pages,
        'fileSize': page?['fileSize'] ?? api?.filesize,
        'cover': page?['cover'] ?? api?.thumbUrl ?? row?.thumbUrl,
        'uploader': page?['uploader'] ?? api?.uploader,
        'rating': page?['rating'] ?? api?.rating,
        'tags': tags.toList(),
        'tagStyles': styles,
      };
    }
    return out;
  }

  Future<Map<String, String>> _watched(_Host host) async {
    if (_read(_slot(host.dir, 'state', 'login')) != true) return {};
    final cache = _slot(host.dir, 'state', 'eh-watched-tag-colors');
    final now = DateTime.now().millisecondsSinceEpoch;
    final saved = _read(cache) as Map?;
    final previous = Map<String, String>.from(saved?['colors'] as Map? ?? {});
    if ((saved?['until'] as int? ?? 0) > now) return previous;
    var result = previous;
    var ttl = const Duration(minutes: 1);
    try {
      final response = await host
          .network({
            'url': 'https://e-hentai.org/mytags',
            'http_method': 'GET',
          }, maxBytes: 4 << 20)
          .timeout(const Duration(seconds: 4));
      if (response['status'] == 200) {
        result = MyTags.parse(response['body'] as String).watchedColors;
        ttl = const Duration(minutes: 10);
      }
    } on Exception catch (e, st) {
      Diagnostics.log(
        'warning',
        'venera/ehentai',
        '获取关注标签样式失败',
        error: e,
        stackTrace: st,
      );
      // Row styles and available metadata can still be shown offline.
    }
    host.checkSession();
    _write(cache, {'colors': result, 'until': now + ttl.inMilliseconds});
    return result;
  }
}
