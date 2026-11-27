part of 'venera_library.dart';

const _gallerySource = VeneraSource(
  'ehentai',
  'E-Hentai',
  '',
  officialGalleryScript,
);

void _requireGallery(VeneraSource source) {
  if (!source.isEhGallery) throw UnsupportedError('该图源不支持 E-Hentai 画廊功能');
}

// The official script authenticates at the forum, then copies its session to EX.
// Fill only missing site login fields after the script has accepted this login.
void _completeGalleryCookies(Directory session) {
  final jar = _Cookies(Directory(p.join(session.path, 'cookies')));
  const hosts = ['e-hentai.org', 'exhentai.org', 'forums.e-hentai.org'];
  final shared = <String, String>{};
  for (final host in hosts) {
    for (final c in jar.forUrl(Uri.https(host, '/'))) {
      if (const {
            'ipb_member_id',
            'ipb_pass_hash',
            'star',
            'igneous',
          }.contains(c['name']) &&
          c['value'] != '') {
        shared.putIfAbsent(c['name'] as String, () => c['value'] as String);
      }
    }
  }
  for (final host in hosts.take(2)) {
    final target = Uri.https(host, '/');
    final existing = jar.forUrl(target).map((c) => c['name']).toSet();
    for (final entry in shared.entries) {
      if (existing.contains(entry.key) ||
          (entry.key == 'igneous' && host != 'exhentai.org')) {
        continue;
      }
      jar.store(
        target,
        Cookie(entry.key, entry.value)
          ..domain = host
          ..path = '/'
          ..secure = true,
      );
    }
  }
}

extension VeneraGallery on VeneraLibrary {
  String? listGalleryUrl(VeneraSource source, String id) {
    if (!source.isEhGallery) return null;
    final result = parseGalleryInputs(source, id);
    if (result.errors.isNotEmpty || result.urls.length != 1) return null;
    final url = result.urls.single;
    return parseUrl(url)?.isImagePage == false ? url : null;
  }

  Future<String> galleryDetailsUrl(VeneraSource source, String input) async {
    final result = parseGalleryInputs(source, input);
    if (result.errors.isNotEmpty || result.urls.length != 1) {
      throw FormatException(result.errors.firstOrNull?.reason ?? '需要单个画廊标识或链接');
    }
    final url = result.urls.single;
    final parsed = parseUrl(url)!;
    if (!parsed.isImagePage) return url;
    final account = galleryAccount(source, site: parsed.site);
    final settings = Config.load().settings;
    final route = settings.sourceNetwork(source.identityUrl, account.proxy);
    final client = EhClient(
      directDns: route.directDns,
      ehViewerDirect: route.ehViewerDirect,
      session: EhSession(
        account: account,
        proxy: route.proxy,
        userAgent: settings.userAgent ?? EhSession.defaultUserAgent,
      ),
      limiter: RateLimiter(
        minInterval: Duration(
          milliseconds: (account.throttleSeconds * 1000).round(),
        ),
      ),
    );
    try {
      final token = await client.resolveGalleryToken(parsed);
      return Uri.https(parsed.site.host, '/g/${parsed.gid}/$token/').toString();
    } finally {
      client.dio.close(force: true);
    }
  }

  SearchHistoryStore searchHistory(VeneraSource source) {
    final dir = _profile(_dir, source);
    final store = SearchHistoryStore(dataDir: dir.path);
    if (source.isEhGallery && source.profileId == 'default') {
      final previous = File(p.join(Config.dataDirPath, 'search_history.json'));
      final migrated = File(p.join(dir.path, 'search_history.json'));
      final marker = File(p.join(dir.path, '.history-migrated'));
      if (!marker.existsSync() && previous.existsSync()) {
        if (!migrated.existsSync()) {
          _atomic(migrated, previous.readAsBytesSync());
        }
        _atomic(marker, const []);
      }
    }
    return store;
  }

  EhGalleryInputResult parseGalleryInputs(VeneraSource source, String input) {
    _requireGallery(source);
    final settings = _read(_settingsFile(_profileLocation(_dir, source)));
    final host = settings is Map && settings['domain'] == 'exhentai.org'
        ? 'exhentai.org'
        : 'e-hentai.org';
    final lines = const LineSplitter().convert(input);
    return parseEhGalleryInputs(
      lines
          .map((line) {
            final id = RegExp(
              r'^/?(?:g/)?(\d+/[a-f\d]{10})/?$',
              caseSensitive: false,
            ).firstMatch(line.trim());
            return id == null ? line : 'https://$host/g/${id[1]}/';
          })
          .join('\n'),
    );
  }

  List<Account> legacyGalleryAccounts(VeneraSource source) {
    _requireGallery(source);
    final registry = _AccountRegistry.read(_dir, source);
    final importedIds = {
      for (final a in registry.entries)
        _read(
          File(
            p.join(
              _profileLocation(_dir, source.withProfile(a.id)).path,
              'eh_network.json',
            ),
          ),
        )?['importedId'],
    };
    return Config.load().accounts
        .where((a) => !importedIds.contains(a.id))
        .toList();
  }

  Future<void> importGalleryAccount(
    VeneraSource source,
    String legacyId,
  ) async {
    _requireGallery(source);
    final old = Config.load().accounts.firstWhere((a) => a.id == legacyId);
    final registry = _AccountRegistry.read(_dir, source);
    if (!legacyGalleryAccounts(source).any((a) => a.id == legacyId)) return;
    final id = const Uuid().v4();
    final header = old.cookieHeader ?? '';
    final auth = EhCookie.parse(header);
    if (auth == null || !auth.valid) {
      throw const FormatException('旧账号缺少有效的登录凭据');
    }
    var name = old.name;
    var index = 2;
    while (registry.entries.any((a) => a.name == name)) {
      name = '${old.name} (${index++})';
    }
    final account = VeneraAccount._(id, name, old.enabled, 0);
    final profile = _profile(_dir, source.withProfile(id));
    final session = _newSession(profile);
    final jar = _Cookies(Directory(p.join(session.path, 'cookies')));
    try {
      for (final host in ['e-hentai.org', 'exhentai.org']) {
        for (final part in header.split(';')) {
          final i = part.indexOf('=');
          if (i < 1) continue;
          final cookie =
              Cookie(part.substring(0, i).trim(), part.substring(i + 1).trim())
                ..domain = host
                ..path = '/'
                ..secure = true;
          jar.store(Uri.https(host), cookie);
        }
      }
      _write(_slot(session, 'state', 'login'), true);
      _write(File(p.join(profile.path, 'eh_network.json')), {
        'importedId': legacyId,
        'proxy': old.proxy,
        'throttle': old.throttleSeconds,
      });
      _publishSession(profile, session);
      registry.entries.add(account);

      if (account.enabled) registry.selected = id;
      registry.save();
    } catch (_) {
      await _discardSession(profile, session);
      rethrow;
    }
  }

  Future<void> importGalleryCookie(VeneraSource source, EhCookie cookie) async {
    _requireGallery(source);
    if (!cookie.valid) throw const FormatException('Cookie 缺少会员 ID 或登录凭据');
    await login(source, [
      cookie.ipbMemberId,
      cookie.ipbPassHash!,
      cookie.igneous ?? '',
      '',
    ]);
  }

  Account galleryAccount(VeneraSource source, {EhSite site = EhSite.ehentai}) {
    _requireGallery(source);
    _accountGeneration(_dir, source);
    final profile = _profileLocation(_dir, source);
    final session = _activeSession(profile);
    final jar = _Cookies(Directory(p.join(session.path, 'cookies')));
    final signedIn = _read(_slot(session, 'state', 'login')) == true;
    final values = <String, String>{};
    if (signedIn) {
      for (final c in jar.forUrl(Uri.https(site.host, '/'))) {
        if (site != EhSite.exhentai && c['name'] == 'igneous') continue;
        values.putIfAbsent(c['name'] as String, () => c['value'] as String);
      }
    }
    final header = values.entries.map((e) => '${e.key}=${e.value}').join('; ');
    final network =
        _read(File(p.join(profile.path, 'eh_network.json'))) as Map?;
    final account = accounts(source)
        .where((a) => a.id == source.profileId)
        .firstOrNull;
    return Account(
      id: 'venera:ehentai:${source.profileId}',
      name: account?.name ?? '访客',
      rawCookie: header.isEmpty ? null : header,
      ipbMemberId: values['ipb_member_id'],
      ipbPassHash: values['ipb_pass_hash'],
      igneous: values['igneous'],
      proxy: network?['proxy'] as String?,
      throttleSeconds: (network?['throttle'] as num?)?.toDouble() ?? 3.0,
    );
  }

  Account resolveGalleryProfile(String profileId, EhSite site) =>
      galleryAccount(_gallerySource.withProfile(profileId), site: site);
}
