import 'dart:async';
import 'dart:convert';
import 'dart:ffi' show NativePort;
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';
import 'dart:ui' show IsolateNameServer;

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart'
    show
        CancelToken,
        Dio,
        DioException,
        DioExceptionType,
        Headers,
        HttpClientAdapter,
        RequestOptions,
        ResponseBody;
import 'package:eh2pdf_core/client/source_transport.dart' show sourceRetryGuard;
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:enough_convert/enough_convert.dart';
import 'package:flutter_qjs/flutter_qjs.dart';
import 'package:html/dom.dart';
import 'package:html/parser.dart' as html;
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:pool/pool.dart';
import 'package:pointycastle/export.dart' as pc;
import 'package:uuid/uuid.dart';

import 'browser_login_snapshot.dart';
import '../platform/network_route.dart';
import 'search_history.dart';

part 'venera_accounts.dart';
part 'venera_archive.dart';
part 'venera_thumbnails.dart';
part 'venera_recents.dart';
part 'venera_gallery.dart';
part 'venera_diagnostics.dart';
part 'venera_gallery_metadata.dart';
part 'venera_page_counts.dart';
part 'venera_host.dart';
part 'venera_jm_checkin.dart';
part 'venera_runtime.dart';

typedef VeneraSettingDialog = Future<int?> Function(
  String title,
  String content,
  List<Map<String, String>> actions,
);

class VeneraSource {
  const VeneraSource(
    this.key,
    this.name,
    this.version,
    this.scriptUrl, {
    this.profileId = 'default',
    this.repository,
  });
  final String key, name, version, scriptUrl, profileId;
  final String? repository;
  String get identityUrl => veneraStorageUrl(scriptUrl);
  bool get isEhGallery =>
      key == 'ehentai' && veneraFetchUrl(scriptUrl) == officialGalleryScript;
  bool _official(String id) =>
      key == id &&
      veneraFetchUrl(scriptUrl) ==
          Uri.parse(defaultVeneraIndex).resolve('$id.js').toString();
  bool get isOfficialPicacg => _official('picacg');
  bool get isOfficialWnacg => _official('wnacg');
  bool get hasPublicFavoriteFolders => _official('lanraragi');
  VeneraSource withProfile(String id) => VeneraSource(
    key,
    name,
    version,
    scriptUrl,
    profileId: id,
    repository: repository,
  );
}

class VeneraBook extends BookMetadata {
  const VeneraBook(
    this.id,
    this.title, {
    super.cover,
    super.subtitle,
    super.japaneseTitle,
    super.pageCount,
    super.tags,
    super.tagNames,
    super.thumbnailHook,
    super.authors,
    super.uploader,
    super.rating,
    super.tagStyles,
  });
  final String id, title;
  VeneraBook.fromMetadata(
    this.id,
    String sourceTitle,
    BookMetadata data, {
    bool? preferJapanese,
  }) : title =
           data.japaneseTitle != null &&
               (preferJapanese ?? Config.load().settings.preferJapaneseTitle)
           ? data.japaneseTitle!
           : sourceTitle,
       super(
         cover: data.cover,
         subtitle: data.subtitle,
         japaneseTitle: data.japaneseTitle,
         pageCount: data.pageCount,
         tags: data.tags,
         tagNames: data.tagNames,
         thumbnailHook: data.thumbnailHook,
         authors: data.authors,
         uploader: data.uploader,
         rating: data.rating,
         tagStyles: data.tagStyles,
       );
}

class VeneraDetails extends VeneraBook {
  const VeneraDetails(super.id, super.title, this.chapters, {this.encounterUrl});
  VeneraDetails._(String id, String title, this.chapters, BookMetadata data, this.encounterUrl)
    : super.fromMetadata(id, title, data, preferJapanese: false);
  final List<VeneraBook> chapters;
  final Uri? encounterUrl;

  VeneraDetails withFallback(VeneraBook? book) {
    if (book == null) return this;
    // Some list parsers flatten both tags and categories. Restore their
    // detail group, preferring Tags when the same word belongs to both.
    const tagGroups = {'tag', 'tags', '标签', '標籤'};
    const categoryGroups = {'category', 'categories', '分类', '分類'};
    final aliases = <String, String>{};
    for (final tag in tags) {
      final colon = tag.indexOf(':');
      if (colon <= 0) continue;
      final group = tag.substring(0, colon).trim().toLowerCase();
      final leaf = tag.substring(colon + 1).trim();
      if (leaf.contains(':')) continue;
      if (tagGroups.contains(group)) {
        aliases[leaf] = tag;
      } else if (categoryGroups.contains(group)) {
        aliases.putIfAbsent(leaf, () => tag);
      }
    }
    String canonical(String tag) => aliases[tag] ?? tag;
    return VeneraDetails._(
      id,
      japaneseTitle == null &&
              book.japaneseTitle != null &&
              Config.load().settings.preferJapaneseTitle
          ? book.japaneseTitle ?? title
          : title,
      chapters,
      BookMetadata(
        cover: cover ?? book.cover,
        subtitle: subtitle ?? book.subtitle,
        japaneseTitle: japaneseTitle ?? book.japaneseTitle,
        pageCount: pageCount ?? book.pageCount,
        authors: {...authors, ...book.authors}.toList(),
        uploader: uploader ?? book.uploader,
        rating: rating ?? book.rating,
        tags: {...tags.map(canonical), ...book.tags.map(canonical)}.toList(),
        tagNames: {
          for (final entry in book.tagNames.entries) canonical(entry.key): entry.value,
          ...tagNames,
        },
        tagStyles: {
          for (final entry in book.tagStyles.entries) canonical(entry.key): entry.value,
          ...tagStyles,
        },
        thumbnailHook: thumbnailHook || book.thumbnailHook,
      ),
      encounterUrl,
    );
  }
}

class VeneraQualityOption {
  const VeneraQualityOption(this.value, this.label);
  final Object value;
  final String label;
}

class VeneraQuality {
  VeneraQuality.fromMap(Map field)
    : key = field['key'] as String,
      title = field['title'] as String,
      value = field['value'],
      options = [
        for (final o in field['options'])
          VeneraQualityOption(o['value'], o['text']),
      ];
  final String key, title;
  final Object? value;
  final List<VeneraQualityOption> options;
}

class VeneraCapabilities {
  VeneraCapabilities.fromMap(Map flags)
    : quality = flags['quality'] is Map
          ? VeneraQuality.fromMap(flags['quality'])
          : null,
      id = flags['id'] == true,
      link = flags['link'] == true,
      search = flags['search'] == true,
      tagSuggestions = flags['tagSuggestions'] == true,
      archives = flags['archives'] == true,
      favorites = flags['favorites'] == true,
      publicFavoriteFolders = flags['publicFavoriteFolders'] == true,
      folders = flags['folders'] == true,
      login = flags['login'] == true,
      formLogin = flags['formLogin'] == true,
      loggedIn = flags['loggedIn'] == true,
      settings = flags['settings'] == true,
      webLogin = flags['webLogin'] == true;
  final VeneraQuality? quality;
  final bool id,
      link,
      search,
      tagSuggestions,
      archives,
      favorites,
      publicFavoriteFolders,
      folders,
      login,
      formLogin,
      loggedIn,
      settings,
      webLogin;
}

class VeneraPage {
  const VeneraPage(this.books, this.hasMore);
  final List<VeneraBook> books;
  final bool hasMore;
}

class VeneraLoginConnectionException implements Exception {
  const VeneraLoginConnectionException(
    this.host, {
    required this.certificateFailure,
  });
  final String host;
  final bool certificateFailure;
  @override
  String toString() => 'TLS connection to $host failed';
}

enum PicacgLoginFailure {
  credentials,
  clock,
  invalidRequest,
  denied,
  rateLimited,
  unavailable,
  invalidResponse,
}

class PicacgLoginException implements Exception {
  const PicacgLoginException(this.status, this.code, this.reason);
  final int status;
  final String? code;
  final PicacgLoginFailure reason;

  static PicacgLoginException? fromResponse(int status, Object body) {
    Map? response;
    if (body is String && body.length <= 256 * 1024) {
      try {
        final data = jsonDecode(body);
        if (data is Map) response = data;
      } on FormatException {
        // A proxy or a changed endpoint can return HTML.
      }
    }
    final data = response?['data'];
    final token = data is Map ? data['token'] : null;
    final success = status >= 200 && status < 300;
    if (success && token is String && token.trim().isNotEmpty) return null;
    String? code;
    for (final value in [response?['error'], response?['code']]) {
      if (value is! String && value is! int) continue;
      final text = value.toString();
      if (text != '$status' && RegExp(r'^(?:E)?[0-9]{1,6}$').hasMatch(text)) {
        code = text;
        break;
      }
    }
    // Site responses can echo credentials. Only the reason and a short
    // machine code cross the isolate boundary.
    final message = [
      response?['message'],
      response?['error'],
      response?['detail'],
    ].whereType<String>().join(' ').toLowerCase();
    final reason = switch (status) {
      429 => PicacgLoginFailure.rateLimited,
      >= 500 => PicacgLoginFailure.unavailable,
      _
          when RegExp(
            r'\b(?:invalid|incorrect|wrong)\s+(?:(?:e-?mail|username|account)\s*(?:or|/)\s*)?(?:password|credentials)\b'
            r'|\b(?:e-?mail|username|account)\s*(?:or|/)\s*password\s+(?:is|are)\s+(?:invalid|incorrect)\b',
          ).hasMatch(message) =>
        PicacgLoginFailure.credentials,
      _
          when RegExp(r'timestamp|clock skew|request time (?:expired|invalid)')
              .hasMatch(message) =>
        PicacgLoginFailure.clock,
      _
          when status == 400 ||
              RegExp(r'validation error|invalid (?:signature|request)')
                  .hasMatch(message) =>
        PicacgLoginFailure.invalidRequest,
      401 || 403 => PicacgLoginFailure.denied,
      _ => PicacgLoginFailure.invalidResponse,
    };
    return PicacgLoginException(status, code, reason);
  }

  @override
  String toString() => 'Picacg login HTTP $status (${reason.name})';
}

/// Pins the account and its previous session when the browser is opened.
class VeneraBrowserLogin {
  VeneraBrowserLogin._(this.url, this._accept);
  final Uri url;
  final Future<bool> Function(BrowserLoginSnapshot, bool Function()) _accept;
  bool _closed = false, _checking = false;

  Future<bool> accept(BrowserLoginSnapshot snapshot) async {
    if (_closed ||
        _checking ||
        !isAllowedLoginUri(snapshot.url, initial: url) ||
        snapshot.url.origin != url.origin) {
      return false;
    }
    _checking = true;
    try {
      final accepted = await _accept(snapshot, () => !_closed);
      if (accepted) _closed = true;
      return accepted;
    } finally {
      _checking = false;
    }
  }

  void cancel() => _closed = true;
}

const _sdkRaw =
    'https://raw.githubusercontent.com/venera-app/venera-prime/056a419a504258e6c6352871f9c888b3fd5bc2f4/assets/init.js';
const _sdkUrl =
    'https://cdn.jsdelivr.net/gh/venera-app/venera-prime@056a419a504258e6c6352871f9c888b3fd5bc2f4/assets/init.js';
const _sdkDigest =
    'bd9066a761b8aa0d7fa156c69917138072166c80667f7505d09fd26464bedc3a';

Uri _networkUri(String raw) {
  final uri = Uri.parse(raw.trim());
  if (!{'https', 'http'}.contains(uri.scheme) ||
      uri.host.isEmpty ||
      uri.userInfo.isNotEmpty) {
    throw const FormatException('需要 HTTP 或 HTTPS 地址');
  }
  return uri;
}

Uri _loginUri(String raw, {Uri? initial}) {
  final uri = Uri.tryParse(raw.trim());
  if (!isAllowedLoginUri(uri, initial: initial)) {
    throw const FormatException('登录地址无效');
  }
  return uri!;
}

Uri repositoryIndex(String value) {
  final u = _networkUri(value);
  final parts = u.pathSegments.where((e) => e.isNotEmpty).toList();
  if (u.host.toLowerCase() == 'github.com' && parts.length >= 2) {
    final repo = parts[1].replaceFirst(RegExp(r'\.git$'), '');
    final official = parts[0] == 'venera-app' && repo == 'venera-configs';
    var path = [official ? 'main' : 'HEAD', 'index.json'];
    if (parts.length >= 4 && {'blob', 'tree', 'raw'}.contains(parts[2])) {
      path = parts.sublist(3);
      if (parts[2] == 'tree') path.add('index.json');
    }
    final raw = Uri.https(
      'raw.githubusercontent.com',
      [parts[0], repo, ...path].join('/'),
    );
    return Uri.parse(veneraFetchUrl(raw.toString()));
  }
  final index = u.path.endsWith('.json') || u.hasQuery
      ? u
      : u.replace(path: p.url.join(u.path, 'index.json'));
  return Uri.parse(veneraFetchUrl(index.toString()));
}

typedef _NetworkSettings = ({
  String? proxy,
  DirectDnsProvider? directDns,
  bool ehViewerDirect,
  String? userAgent,
  int pageConcurrency,
});

_NetworkSettings _networkSettings([String? proxy, VeneraSource? source]) {
  final s = Config.load().settings;
  final route = source == null
      ? (proxy: proxy ?? s.effectiveGlobalProxy, directDns: null, ehViewerDirect: false)
      : s.sourceNetwork(source.identityUrl, proxy);
  return (
    proxy: route.proxy,
    directDns: route.directDns,
    ehViewerDirect: route.ehViewerDirect,
    userAgent: s.userAgent,
    pageConcurrency: s.directConcurrency.clamp(1, 16),
  );
}

const _sourceConnectTimeout = Duration(seconds: 20);

HttpClientAdapter _client(_NetworkSettings settings, {bool picacg = false}) =>
    sourceRouteAdapter(
      settings.proxy,
      settings.directDns,
      picacg: picacg,
      ehViewerDirect: settings.ehViewerDirect,
    );

String _hash(String value) => sha256.convert(utf8.encode(value)).toString();
void _atomic(File file, List<int> data) {
  file.parent.createSync(recursive: true);
  final tmp = File('${file.path}.${const Uuid().v4()}.tmp');
  try {
    tmp.writeAsBytesSync(data);
    tmp.renameSync(file.path);
  } finally {
    if (tmp.existsSync()) tmp.deleteSync();
  }
}

File _slot(Directory dir, String group, String name) =>
    File(p.join(dir.path, group, _hash(name)));
String _fileLabel(File file) {
  final parts = p.split(file.path);
  // Stable across restores of the same data directory and across worker isolates.
  final i = parts.lastIndexOf('venera');
  return i < 0 ? p.basename(file.path) : parts.sublist(i).join('/');
}

dynamic _read(File file) =>
    file.existsSync() ? CredentialVault.readJson(file, _fileLabel(file)) : null;
void _write(File file, dynamic value) =>
    CredentialVault.writeJson(file, value, _fileLabel(file));

// Web-only providers may use their own session cookie in lieu of a form.
List<String> _webFields(Uri uri) => switch (uri.host) {
  'nhentai.net' => ['access_token'],
  'www.creative-comic.tw' => ['accessToken', 'refreshToken'],
  'forums.mangadex.org' => ['xf_user'],
  _ => ['Cookie 名称', 'Cookie 值'],
};

File _settingsFile(Directory profile) =>
    File(p.join(profile.path, 'settings.json'));

class VeneraLibrary {
  const VeneraLibrary();
  static const instance = VeneraLibrary();
  static const guestProfileId = '\u0000guest';
  static const _noticePort = 'eh2pdf.venera.dailyNotices';
  static final _notices = _listenToDailyNotices();
  Stream<({VeneraSource source, String message})> get dailyNotices => _notices;

  static Stream<({VeneraSource source, String message})>
  _listenToDailyNotices() {
    late final StreamController<({VeneraSource source, String message})>
    controller;
    ReceivePort? port;
    controller = StreamController.broadcast(
      onListen: () {
        final listener = port = ReceivePort();
        IsolateNameServer.registerPortWithName(listener.sendPort, _noticePort);
        listener.listen(
          (event) =>
              controller.add(event as ({VeneraSource source, String message})),
        );
      },
      onCancel: () {
        if (IsolateNameServer.lookupPortByName(_noticePort) == port?.sendPort) {
          IsolateNameServer.removePortNameMapping(_noticePort);
        }
        port?.close();
        port = null;
      },
    );
    return controller.stream;
  }

  Directory get _dir => Directory(p.join(Config.dataDirPath, 'venera'));
  Future<List<String>> repositories() async => _repositories();
  List<String> _repositories() {
    final saved = _read(File(p.join(_dir.path, 'repositories.json'))) as List?;
    return _uniqueRepositories(saved?.cast<String>() ?? [defaultVeneraIndex]);
  }

  List<String> _uniqueRepositories(List<String> values) {
    final seen = <String>{};
    return [
      for (final value in values)
        if (seen.add(repositoryIndex(value).toString())) veneraFetchUrl(value),
    ];
  }

  Future<void> setRepositories(List<String> values) async => _write(
    File(p.join(_dir.path, 'repositories.json')),
    _uniqueRepositories(values),
  );

  File _catalogFile(Uri uri) {
    final slots = veneraStorageAliases(uri.toString())
        .map((url) => _slot(_dir, 'indexes', url));
    return slots.where((f) => f.existsSync()).firstOrNull ?? slots.first;
  }

  List<VeneraSource> _parseCatalog(Uri url, String body) {
    final rows = jsonDecode(body) as List;
    final results = <String, VeneraSource>{};
    for (final row in rows.whereType<Map>()) {
      final key = row['key'],
          name = row['name'],
          path = (row['url'] is String && row['url'].trim().isNotEmpty)
              ? row['url']
              : row['fileName'];
      if (key is! String ||
          key.isEmpty ||
          name is! String ||
          path is! String ||
          path.isEmpty) {
        continue;
      }
      Uri script;
      try {
        script = _networkUri(url.resolve(path.trim()).toString());
      } on FormatException {
        continue;
      }
      results.putIfAbsent(
        key,
        () => VeneraSource(
          key,
          name,
          row['version']?.toString() ?? '',
          veneraFetchUrl(script.toString()),
          repository: url.toString(),
        ),
      );
    }
    return results.values.toList();
  }

  List<VeneraSource> cachedCatalog(String repository) {
    final url = repositoryIndex(repository);
    final file = _catalogFile(url);
    if (!file.existsSync()) return [];
    try {
      return _parseCatalog(
        url,
        CredentialVault.readText(file, _fileLabel(file)),
      );
    } on FormatException {
      return [];
    }
  }

  Future<void> rememberSource(VeneraSource source) async {
    final items = [
      source,
      ...recentSources().where(
        (s) => s.key != source.key || s.identityUrl != source.identityUrl,
      ),
    ].take(3);
    _write(File(p.join(_dir.path, 'recent.json')), {
      'sources': [
        for (final item in items)
          {
            'key': item.key,
            'name': item.name,
            'url': item.scriptUrl,
            'version': item.version,
            if (item.repository != null) 'repository': item.repository,
          },
      ],
    });
  }

  Future<VeneraSource?> lastSource() async => recentSources().firstOrNull;

  static final _inFlight = <String, Future<List<VeneraSource>>>{};
  Future<List<VeneraSource>> catalog(String repository) {
    final url = repositoryIndex(repository);
    final key = jsonEncode([_dir.path, url.toString()]);
    return _inFlight.putIfAbsent(
      key,
      () => _loadCatalog(url).whenComplete(() {
        _inFlight.remove(key);
      }),
    );
  }

  Stream<List<VeneraSource>> watchCatalogPreview() async* {
    final repositories = await this.repositories();
    final known = <String, VeneraSource>{};
    void add(List<VeneraSource> sources) {
      for (final s in sources) {
        known[jsonEncode([s.key, s.identityUrl])] = s;
      }
    }

    final missing = <String>[];
    for (final repo in repositories) {
      final cached = cachedCatalog(repo);
      add(cached);
      if (cached.isEmpty) missing.add(repo);
    }
    yield known.values.toList();
    (Object, StackTrace)? failure;
    final pending = missing.map(
      (r) => catalog(r).onError((Object error, StackTrace stack) {
        failure ??= (error, stack);
        return <VeneraSource>[];
      }),
    );
    await for (final sources in Stream.fromFutures(pending)) {
      if (sources.isNotEmpty) {
        add(sources);
        yield known.values.toList();
      }
    }
    // Let the picker retain usable entries and offer to retry failed catalogs.
    final failed = failure;
    if (failed != null) {
      Error.throwWithStackTrace(failed.$1, failed.$2);
    }
  }

  Future<List<VeneraSource>> _loadCatalog(Uri url) async {
    final cache = _catalogFile(url);
    final settings = _networkSettings();
    final transport = _client(settings);
    try {
      final raw = await _fetch(
        transport,
        url,
        settings.userAgent ?? EhSession.defaultUserAgent,
      );
      final result = _parseCatalog(url, utf8.decode(raw));
      CredentialVault.atomicText(
        cache,
        CredentialVault.encrypt(utf8.decode(raw), _fileLabel(cache)),
      );
      return result;
    } catch (e, st) {
      Diagnostics.handled(
        'repository',
        '加载图源目录 · ${url.host}',
        e,
        st,
        level: cache.existsSync() ? 'warning' : 'error',
      );
      if (cache.existsSync()) {
        return _parseCatalog(
          url,
          CredentialVault.readText(cache, _fileLabel(cache)),
        );
      }
      rethrow;
    } finally {
      transport.close(force: true);
    }
  }

  Future<dynamic> _call(
    VeneraSource source,
    String operation, [
    List args = const [],
  ]) => _runSource(_dir.path, source, operation, args);
  Future<List<String>> profiles(VeneraSource s) async => [
    for (final account in accounts(s)) account.id,
  ];
  Future<void> addProfile(VeneraSource s, String name) async {
    _addAccount(s, name, name.trim());
  }

  Future<VeneraCapabilities> capabilities(VeneraSource s) async =>
      VeneraCapabilities.fromMap(await _call(s, 'capabilities'));
  List<VeneraBook> _books(List rows, {bool preferJapanese = false}) => [
    for (final r in rows)
      VeneraBook.fromMetadata(
        r[0] as String,
        r[1] as String,
        r.length > 2
            ? BookMetadata.fromJson(r[2] as Map)
            : const BookMetadata(),
        preferJapanese: preferJapanese,
      ),
  ];
  Future<VeneraPage> _page(
    VeneraSource s,
    String op,
    List args,
    int page,
  ) async {
    if (page < 1) throw RangeError.value(page, 'page');
    final result = await _call(s, op, [...args, page]) as Map;
    return VeneraPage(
      _books(
        result['books'] as List,
        preferJapanese: Config.load().settings.preferJapaneseTitle,
      ),
      result['hasMore'] == true,
    );
  }

  Future<VeneraPage> searchPage(VeneraSource s, String query, int page) =>
      _page(s, 'search', [query], page);
  Future<String> formatSearchTag(
    VeneraSource s,
    String namespace,
    String tag,
  ) async => await _call(s, 'formatSearchTag', [namespace, tag]) as String;
  Future<List<VeneraBook>> search(
    VeneraSource s,
    String query,
    int page,
  ) async => (await searchPage(s, query, page)).books;
  Future<List<VeneraBook>> favoriteFolders(VeneraSource s) async =>
      _books(await _call(s, 'favoriteFolders'));
  Future<VeneraPage> favorites(
    VeneraSource s, {
    String? folder,
    int page = 1,
  }) => _page(s, 'favorites', [folder], page);
  Future<VeneraDetails> details(VeneraSource s, String input) async {
    final value = input.trim();
    if (!RegExp(r'^https?://', caseSensitive: false).hasMatch(value)) {
      return detailsById(s, value);
    }
    return detailsByLink(s, value);
  }

  Future<VeneraDetails> detailsByLink(VeneraSource s, String value) {
    final uri = _networkUri(value);
    return _details(s, uri.toString(), uri.host);
  }

  Future<VeneraDetails> detailsById(VeneraSource s, String id) =>
      _details(s, id, null);
  Future<VeneraDetails> _details(
    VeneraSource s,
    String id,
    String? linkHost,
  ) async {
    if (id.isEmpty) throw const FormatException('作品标识为空');
    final r = s.isEhGallery
        ? await _call(s, 'details', [await galleryDetailsUrl(s, id), null])
        : await _call(s, 'details', [id, linkHost]);
    final metadata = BookMetadata.fromJson(r[3] as Map);
    final japanese = Config.load().settings.preferJapaneseTitle
        ? metadata.japaneseTitle
        : null;
    return VeneraDetails._(
      r[0],
      japanese != null && japanese.isNotEmpty ? japanese : r[1],
      _books(r[2]),
      metadata,
      r[4] is String ? Uri.tryParse(r[4] as String) : null,
    );
  }

  Future<VeneraBook> previewBook(SourceRequest request) async {
    final snapshot = request.metadata;
    if (snapshot != null) {
      return VeneraBook.fromMetadata(request.comicId, request.title, snapshot);
    }
    final source = VeneraSource(
      request.key,
      request.sourceName ?? request.key,
      request.version,
      request.scriptUrl,
      profileId: request.profileId,
    );
    return detailsById(source, request.comicId);
  }

  Future<Map<String, dynamic>> settings(VeneraSource s) async =>
      Map<String, dynamic>.from(await _call(s, 'settings'));
  Future<Map<String, dynamic>> sourceSettings(VeneraSource s) async =>
      Map<String, dynamic>.from(await _call(s, 'sourceSettings'));
  Future<void> saveSettings(VeneraSource s, Map<String, dynamic> values) async {
    final generation = _accountGeneration(_dir, s);
    final fields = await settings(s);
    _validateSettings(fields, values);
    if (_accountGeneration(_dir, s) != generation) {
      throw StateError('图源账号状态已改变');
    }
    final file = _settingsFile(_profile(_dir, s));
    final previous = (_read(file) as Map?)?.cast<String, dynamic>() ?? {};
    _write(file, {...previous, ...values});
  }

  static void _validateSettings(Map fields, Map<String, dynamic> values) {
    for (final e in values.entries) {
      final definition = fields[e.key];
      final valid =
          definition is Map &&
          switch (definition['type']) {
            'input' => e.value is String,
            'switch' => e.value is bool,
            'select' =>
              (definition['options'] as List).any(
                    (o) => o['value'] == e.value,
                  ) ||
                  (e.value == null && definition['value'] == null),
            _ => false,
          };
      if (!valid) throw FormatException('图源未提供该设置或选项：${e.key}');
      final pattern = definition['validator'];
      if (definition['type'] == 'input' &&
          e.value != definition['value'] &&
          pattern is String &&
          !RegExp(pattern).hasMatch(e.value as String)) {
        throw FormatException('输入格式不符合要求：${definition['title']}');
      }
    }
  }

  Future<void> runSettingAction(
    VeneraSource s,
    String key, {
    Map<String, dynamic> values = const {},
    required void Function(String) onMessage,
    required VeneraSettingDialog onDialog,
    CancelToken? cancel,
  }) async {
    final generation = _accountGeneration(_dir, s);
    final fields =
        await _runSource(_dir.path, s, 'settings', [], cancel: cancel) as Map;
    if (fields[key]?['type'] != 'callback') {
      throw FormatException('图源未提供该操作：$key');
    }
    _validateSettings(fields, values);
    if (_accountGeneration(_dir, s) != generation) {
      throw StateError('图源账号状态已改变');
    }
    if (cancel?.cancelError case final error?) throw error;
    await _runSource(
      _dir.path,
      s,
      'settingAction',
      [key],
      cancel: cancel,
      taskSettings: values,
      onMessage: onMessage,
      onDialog: onDialog,
    );
  }

  Future<List<String>> loginFields(VeneraSource s) async =>
      (await _call(s, 'fields') as List).cast<String>();
  Future<void> login(VeneraSource s, List<String> values) =>
      _signIn(s, 'login', values);
  Future<String> webLoginUrl(VeneraSource s) async =>
      _loginUri(await _call(s, 'webUrl') as String).toString();
  Future<List<String>> webLoginFields(VeneraSource s) async =>
      (await webLoginForm(s)).fields;

  Future<({List<String> fields, Uri? url})> webLoginForm(VeneraSource s) async {
    final spec = await _call(s, 'webFields') as Map;
    final fields = (spec['fields'] as List?)?.cast<String>();
    final rawUrl = spec['url'] as String?;
    final url = rawUrl == null ? null : _loginUri(rawUrl);
    if (fields != null && fields.isNotEmpty) return (fields: fields, url: url);
    if (url == null) throw const FormatException('登录地址无效');
    return (fields: _webFields(url), url: url);
  }

  Future<void> loginWebSession(
    VeneraSource s,
    Map<String, String> values, {
    String? expectedUrl,
  }) => _signIn(s, 'webLogin', [
    values,
    if (expectedUrl != null) _loginUri(expectedUrl).origin,
  ]);

  Future<VeneraBrowserLogin> beginBrowserLogin(VeneraSource s) async {
    if (s.profileId == guestProfileId) throw StateError('请选择用于登录的账号');
    final root = _dir;
    final generation = _accountGeneration(root, s);
    final previous = _activeSession(_profile(root, s));
    final url = Uri.parse(await webLoginUrl(s));
    return VeneraBrowserLogin._(
      url,
      (snapshot, stillOpen) => _verifyLogin(
        root,
        s,
        generation,
        previous,
        'browserLogin',
        [snapshot.toMap()],
        stillOpen,
      ),
    );
  }

  // Publish a new session only after the provider accepts it. In-flight workers
  // retain their original directory and cannot repopulate a signed-out profile.
  Future<void> _signIn(VeneraSource s, String operation, List args) async {
    if (s.profileId == guestProfileId) throw StateError('请选择用于登录的账号');
    final root = _dir;
    await _verifyLogin(
      root,
      s,
      _accountGeneration(root, s),
      _activeSession(_profile(root, s)),
      operation,
      args,
      () => true,
    );
  }

  Future<bool> _verifyLogin(
    Directory root,
    VeneraSource s,
    int generation,
    Directory previous,
    String operation,
    List args,
    bool Function() stillOpen,
  ) async {
    final profile = _profileLocation(root, s);
    void checkAccount() {
      if (_accountGeneration(root, s) != generation ||
          _activeSession(profile).path != previous.path) {
        throw StateError('账号状态已改变，请重新登录');
      }
    }

    checkAccount();
    final next = _newSession(profile);
    try {
      final accepted = await _runSource(
        root.path,
        s,
        operation,
        args,
        session: next,
      );
      if (!stillOpen() || accepted != true) {
        await _discardSession(profile, next);
        return false;
      }
      checkAccount();
      if (s.isEhGallery) _completeGalleryCookies(next);
      _publishSession(profile, next);
      Diagnostics.log('info', 'venera/${s.key}', '已建立登录会话');
    } catch (_) {
      await _discardSession(profile, next);
      rethrow;
    }
    await _discardSession(profile, previous);
    return true;
  }

  Future<void> logout(VeneraSource s) async {
    if (s.profileId == guestProfileId) throw StateError('请选择账号');
    _accountGeneration(_dir, s, allowDisabled: true);
    final profile = _profile(_dir, s);
    final previous = _activeSession(profile);
    _publishSession(profile, _newSession(profile));
    Diagnostics.log('info', 'venera/${s.key}', '已退出本地会话');
    try {
      await _runSource(_dir.path, s, 'logout', [], session: previous);
    } finally {
      await _discardSession(profile, previous);
    }
  }

  Future<List<String>> download(
    SourceRequest request,
    Directory destination,
    CancelToken cancel,
    void Function(int, int) progress, {
    void Function(int received)? onBytes,
  }) async {
    final s = VeneraSource(
      request.key,
      request.key,
      request.version,
      request.scriptUrl,
      profileId: request.profileId,
    );
    final result = await _runSource(
      _dir.path,
      s,
      'download',
      [
        request.comicId,
        request.chapterId,
        destination.path,
        request.archiveId,
        request.chapterIds,
      ],
      cancel: cancel,
      taskSettings: {
        if (request.qualityKey != null)
          request.qualityKey!: request.qualityValue,
      },
      progress: progress,
      onBytes: onBytes,
    );
    return (result as List).cast<String>();
  }
}

Directory _profileLocation(Directory root, VeneraSource s) => Directory(
  p.join(
    root.path,
    'profiles',
    _hash(
      jsonEncode([
        s.key,
        _profileUrl(root, s),
        if (s.profileId != 'default') s.profileId,
      ]),
    ),
  ),
);

Directory _profile(Directory root, VeneraSource s) {
  final profile = _profileLocation(root, s);
  final parent = profile.parent..createSync(recursive: true);
  if (!profile.existsSync()) {
    // createTemp uses a private directory mode on POSIX, including for login data.
    final temp = parent.createTempSync('.new-');
    try {
      temp.renameSync(profile.path);
    } on FileSystemException {
      if (!profile.existsSync()) rethrow;
    } finally {
      if (temp.existsSync()) temp.deleteSync();
    }
  }
  return profile;
}

Directory _activeSession(Directory base) {
  final id = _read(File(p.join(base.path, 'active_session')));
  return id == null
      ? base
      : Directory(p.join(base.path, 'sessions', id as String));
}

Directory _newSession(Directory base) => (Directory(
  p.join(base.path, 'sessions'),
)..createSync(recursive: true)).createTempSync('session-');
void _publishSession(Directory profile, Directory session) => _write(
  File(p.join(profile.path, 'active_session')),
  p.basename(session.path),
);
Future<void> _discardSession(Directory profile, Directory session) async {
  final dirs = session.path == profile.path
      ? [
          for (final key in ['data', 'cookies', 'cursor', 'state'])
            Directory(p.join(profile.path, key)),
        ]
      : [session];
  for (final dir in dirs) {
    if (await dir.exists()) await dir.delete(recursive: true);
  }
}

Future<dynamic> _runSource(
  String root,
  VeneraSource s,
  String op,
  List args, {
  CancelToken? cancel,
  Directory? session,
  Map<String, Object?> taskSettings = const {},
  void Function(int, int)? progress,
  void Function(int)? onBytes,
  void Function(String)? onMessage,
  VeneraSettingDialog? onDialog,
}) async {
  final scope = 'venera/${s.key}';
  final timer = Stopwatch()..start();
  Diagnostics.log('debug', scope, '$op · 开始');
  try {
    final result = await _invokeSource(
      root,
      s,
      op,
      args,
      cancel: cancel,
      session: session,
      taskSettings: taskSettings,
      progress: progress,
      onBytes: onBytes,
      onMessage: onMessage,
      onDialog: onDialog,
    );
    Diagnostics.log('debug', scope, '$op · 完成 ${timer.elapsedMilliseconds} ms');
    if ((op == 'probeSource' || op == 'probeAccount') &&
        const {'signedOut', 'inconclusive', 'unavailable'}.contains(result)) {
      Diagnostics.log('warning', scope, '$op · $result');
    }
    return result;
  } catch (e, st) {
    // The terminal task event owns download failures. It includes the original
    // isolate stack and task ID. A cancelled thumbnail or page count is expected.
    if (cancel?.isCancelled != true &&
        e is! DownloadInterrupt &&
        !(op == 'download' && Diagnostics.taskId != null)) {
      Diagnostics.handled(
        scope,
        '$op · 失败 (${timer.elapsedMilliseconds} ms)',
        e,
        st,
        sensitive: _privateOperation(op),
        safeReason: _privateOperation(op) ? _privateDiagnosticReason(e) : null,
      );
    }
    rethrow;
  }
}

String? _privateDiagnosticReason(Object error) {
  if (error is _JmCheckInFailure) return error.diagnosticMessage;
  if (error is PicacgLoginException ||
      error is VeneraLoginConnectionException) {
    return error.toString();
  }
  if (error is! StateError) return null;
  final name = error.message
      .toLowerCase()
      .replaceFirst(RegExp(r'^error:\s*'), '')
      .trim();
  return switch (name) {
    'failed to login' || 'invalid credentials' || '图源未接受登录信息' => '图源拒绝了登录凭据',
    '图源没有提供表单登录' => '图源没有提供表单登录',
    '图源账号状态已改变' => '图源账号状态已改变',
    _ => null,
  };
}

bool _privateOperation(String op) => const {
  'login',
  'webLogin',
  'browserLogin',
  'webUrl',
  'webFields',
  'fields',
  'logout',
  'probeAccount',
  'settingAction',
}.contains(op);

String _dailyGate(Directory session) => 'eh2pdf.daily.${_hash(session.path)}';
final _standaloneLaunchId = const Uuid().v4();
// The UI and download coordinators share the same routing service for this
// launch. Switching callers must not retrigger a startup mirror refresh.
String get _sourceLaunchId {
  final broker = SystemRoutes.broker;
  return broker == null ? _standaloneLaunchId : '$pid/${broker.nativePort}';
}

void _releaseDaily(Directory session, SendPort? owner) {
  final gate = _dailyGate(session);
  if (owner != null && IsolateNameServer.lookupPortByName(gate) == owner) {
    IsolateNameServer.removePortNameMapping(gate);
  }
}

Future<dynamic> _invokeSource(
  String root,
  VeneraSource s,
  String op,
  List args, {
  CancelToken? cancel,
  Directory? session,
  Map<String, Object?> taskSettings = const {},
  void Function(int, int)? progress,
  void Function(int)? onBytes,
  void Function(String)? onMessage,
  VeneraSettingDialog? onDialog,
}) async {
  final base = Directory(root);
  final generation = _accountGeneration(base, s, allowDisabled: op == 'logout');
  final sessionDir = session ?? _activeSession(_profile(base, s));
  final port = ReceivePort(), result = Completer<dynamic>();
  final idle = Duration(minutes: op == 'download' ? 3 : 2);
  Timer? timer, deadline;
  SendPort? control;
  Object? interrupted;
  var openDialogs = 0;
  void abort(Object error) {
    if (result.isCompleted || interrupted != null) return;
    interrupted = error;
    control?.send(null);
    deadline = Timer(const Duration(seconds: 3), () {
      if (!result.isCompleted) result.completeError(error);
    });
  }

  void heartbeat() {
    timer?.cancel();
    if (openDialogs == 0 && !result.isCompleted && interrupted == null) {
      timer = Timer(idle, () => abort(TimeoutException('图源响应超时')));
    }
  }

  Future<void> choose(List event) async {
    final reply = event[4] as SendPort;
    openDialogs++;
    heartbeat();
    try {
      final index = interrupted == null
          ? await onDialog?.call(
              event[1],
              event[2],
              (event[3] as List)
                  .map((a) => Map<String, String>.from(a as Map))
                  .toList(),
            )
          : null;
      reply.send(interrupted == null ? index : null);
    } catch (e) {
      abort(e);
      reply.send(null);
    } finally {
      openDialogs--;
      heartbeat();
    }
  }

  final sub = port.listen((event) {
    if (result.isCompleted) return;
    if (event == null) {
      result.completeError(interrupted ?? StateError('图源进程意外退出'));
      return;
    }
    if (event is! List || event.length < 2) return;
    heartbeat();
    switch (event[0]) {
      case 'control':
        control = event[1];
        if (interrupted != null) control!.send(null);
      case 'progress':
        if (interrupted == null) progress?.call(event[1], event[2]);
      case 'bytes':
        if (interrupted == null) onBytes?.call(event[1]);
      case 'heartbeat':
        break;
      case 'dailyFinished':
        _releaseDaily(sessionDir, control);
      case 'dailyNotice':
        try {
          if (interrupted == null &&
              _accountGeneration(base, s) == generation &&
              _activeSession(_profileLocation(base, s)).path ==
                  sessionDir.path) {
            IsolateNameServer.lookupPortByName(VeneraLibrary._noticePort)
                ?.send((source: s, message: event[1] as String));
          }
        } on StateError {
          // The profile was removed or disabled while its daily request was in flight.
        }
      case 'settingMessage':
        try {
          if (interrupted == null) onMessage?.call(event[1] as String);
        } catch (e) {
          abort(e);
        }
      case 'settingDialog':
        unawaited(choose(event));
      case 'diagnostic':
        final data = event[1] as Map;
        if (Diagnostics.accepts?.call(data['level'] as String) != false) {
          Diagnostics.sink?.call(
            DiagnosticEntry.fromJson({
              ...data,
              if (Diagnostics.taskId != null) 'task_id': Diagnostics.taskId,
            }),
          );
        }
      case 'result':
        if (interrupted != null) {
          result.completeError(interrupted!);
        } else {
          result.complete(event[1]);
        }
      case 'error':
        result.completeError(
          interrupted ??
              (event[1] is _JmCheckInFailure ? event[1] : StateError(event[1])),
          event.length > 2 ? StackTrace.fromString(event[2] as String) : null,
        );
      case 'loginConnection':
        result.completeError(
          interrupted ??
              VeneraLoginConnectionException(
                event[1] as String,
                certificateFailure: event[2] == true,
              ),
          event.length > 3 ? StackTrace.fromString(event[3] as String) : null,
        );
      case 'picacgLogin':
        result.completeError(
          interrupted ??
              PicacgLoginException(
                event[1] as int,
                event[2] as String?,
                PicacgLoginFailure.values.byName(event[3] as String),
              ),
          event.length > 4 ? StackTrace.fromString(event[4] as String) : null,
        );
      default:
        result.completeError(
          StateError(event.first.toString()),
          StackTrace.fromString(event[1].toString()),
        );
    }
  });
  Isolate? worker;
  try {
    worker = await Isolate.spawn(
      _sourceWorker,
      [
        root,
        s,
        op,
        args,
        port.sendPort,
        _networkSettings(VeneraLibrary.instance.accountProxy(s), s),
        sessionDir.path,
        session == null,
        taskSettings,
        generation,
        CredentialVault.isolateKey,
        onBytes != null,
        Diagnostics.sink != null,
        _sourceLaunchId,
      ],
      onError: port.sendPort,
      onExit: port.sendPort,
    );
    heartbeat();
    if (cancel != null) unawaited(cancel.whenCancel.then(abort));
    final value = await result.future;
    if (_accountGeneration(base, s, allowDisabled: op == 'logout') !=
        generation) {
      throw StateError('图源账号状态已改变');
    }
    return value;
  } finally {
    timer?.cancel();
    deadline?.cancel();
    await sub.cancel();
    port.close();
    worker?.kill(priority: Isolate.immediate);
    _releaseDaily(sessionDir, control);
  }
}

Future<void> _sourceWorker(List request) async {
  installNetworkRouteClient();
  CredentialVault.attach(request[10]);
  final port = request[4] as SendPort;
  final network = request[5] as _NetworkSettings;
  if (request[12] == true) {
    Diagnostics.sink = (entry) => port.send(['diagnostic', entry.toJson()]);
  }
  final runtime = _Runtime(
    Directory(request[0]),
    request[1],
    network,
    Directory(request[6]),
    request[7],
    request[8],
    request[9] as int,
    allowDisabled: request[2] == 'logout',
  );
  runtime.host.operation = request[2] as String;
  runtime.host.launchId = request[13] as String;
  final control = ReceivePort();
  final interrupted = Completer<void>();
  runtime.host.claimDaily = () => IsolateNameServer.registerPortWithName(
    control.sendPort,
    _dailyGate(runtime.host.dir),
  );
  runtime.host.onDailyFinished = () => port.send(['dailyFinished', null]);
  runtime.host.onDailyNotice = (message) => port.send(['dailyNotice', message]);
  if (request[2] == 'settingAction') {
    runtime.host.onSettingMessage = (message) =>
        port.send(['settingMessage', message]);
    runtime.host.onSettingDialog = (title, content, actions) async {
      final reply = ReceivePort();
      try {
        port.send(['settingDialog', title, content, actions, reply.sendPort]);
        return await Future.any<int?>([
          reply.first.then((choice) => choice as int?),
          interrupted.future.then((_) => null),
        ]);
      } finally {
        reply.close();
      }
    };
  }
  if (request[2] == 'pageCount') {
    runtime.host.onCountProgress = () => port.send(['heartbeat', null]);
  }
  control.listen((_) {
    runtime.host.stop();
    if (!interrupted.isCompleted) interrupted.complete();
  });
  port.send(['control', control.sendPort]);
  var received = 0, sent = 0;
  Timer? byteTimer;
  void reportBytes() {
    if (received == sent) return;
    port.send(['bytes', received]);
    sent = received;
  }

  void addBytes(int length) {
    if (length <= 0) return;
    received += length;
    if (byteTimer?.isActive == true) return;
    reportBytes();
    byteTimer = Timer.periodic(const Duration(milliseconds: 350), (timer) {
      if (received == sent) {
        timer.cancel();
      } else {
        reportBytes();
      }
    });
  }

  final onChunk = request[11] == true ? addBytes : null;
  Future<dynamic> run() async {
    runtime.host.checkSession();
    await runtime.open();
    runtime.host.checkSession();
    if (runtime.host.stopped) throw StateError('已取消');
    if (request[2] == 'download') {
      final a = request[3] as List;
      if (a[3] is String) {
        return runtime.downloadArchive(
          a[0],
          a[3],
          Directory(a[2]),
          (i, n) => port.send(['progress', i, n]),
          onChunk,
        );
      }
      return runtime.download(
        a[0],
        a[1],
        (a[4] as List).cast<String>(),
        Directory(a[2]),
        network.pageConcurrency,
        (i, n) => port.send(['progress', i, n]),
        onChunk,
      );
    }
    if (request[2] == 'thumbnail') {
      final input = (request[3] as List).single;
      return runtime.vm.evaluate(
        'readPage(${jsonEncode([input, null, null])}, true)',
      );
    }
    return runtime.call(request[2], request[3]);
  }

  List response;
  try {
    response = [
      'result',
      await Future.any([
        run().whenComplete(runtime.finishDailyWork),
        interrupted.future.then((_) => throw StateError('已取消')),
      ]),
    ];
  } catch (e, st) {
    final failure = runtime.host.loginConnectionError;
    final rejection = runtime.host.picacgLoginError;
    // QuickJS rejects a Dart Future with an empty Dart trace. The original
    // script frames are carried separately by JSError.
    final scriptStack = e is JSError ? e.stack : '';
    final stack = scriptStack.isNotEmpty
        ? scriptStack
        : (st == StackTrace.empty ? StackTrace.current : st).toString();
    final message = e is JSError ? e.message : e.toString();
    if (request[2] == 'login' && rejection != null) {
      response = [
        'picacgLogin',
        rejection.status,
        rejection.code,
        rejection.reason.name,
        stack,
      ];
    } else if (request[2] == 'login' && failure != null) {
      response = [
        'loginConnection',
        failure.host,
        failure.certificateFailure,
        stack,
      ];
    } else {
      final webLogin =
          runtime.source.isOfficialWnacg &&
          (request[2] == 'browserLogin' || request[2] == 'webLogin');
      response = [
        'error',
        if (request[2] == 'settingAction' &&
            runtime.host.jmCheckInFailure != null)
          runtime.host.jmCheckInFailure
        else
          webLogin ? message.split('\n').first : message,
        stack,
      ];
    }
  }
  try {
    await runtime.close();
  } catch (e, st) {
    if (response.first == 'result') {
      response = ['error', e.toString(), st.toString()];
    } else {
      Diagnostics.log(
        'warning',
        'venera/${runtime.source.key}',
        '关闭图源引擎失败',
        error: e.runtimeType,
        stackTrace: st,
      );
    }
  }
  byteTimer?.cancel();
  reportBytes();
  control.close();
  Isolate.exit(port, response);
}
