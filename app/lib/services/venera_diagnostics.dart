part of 'venera_library.dart';

enum VeneraProbeStatus {
  available,
  unavailable,
  unsupported,
  signedOut,
  inconclusive,
}

final _igneousRefreshes = <(String, int), Future<bool>>{};

extension VeneraDiagnostics on VeneraLibrary {
  Future<VeneraProbeStatus> testSource(VeneraSource s) =>
      _probe(s, account: false);

  Future<VeneraProbeStatus> testAccount(VeneraSource s) async {
    if (!s.isEhGallery) return _probe(s, account: true);
    try {
      final check = await checkGallerySites(s);
      if (check.loggedIn) return VeneraProbeStatus.available;
      Diagnostics.log(
        'warning',
        'venera/${s.key}',
        check.loginDetermined ? '账号会话已过期' : '无法确定账号状态',
      );
      return check.loginDetermined
          ? VeneraProbeStatus.signedOut
          : VeneraProbeStatus.inconclusive;
    } catch (_) {
      return VeneraProbeStatus.inconclusive;
    }
  }

  Future<VeneraProbeStatus> _probe(
    VeneraSource s, {
    required bool account,
  }) async {
    final cancel = CancelToken();
    final timer = Timer(const Duration(seconds: 18), () {
      Diagnostics.log(
        'warning',
        'venera/${s.key}',
        account ? '账号测试超时' : '图源测试超时',
      );
      cancel.cancel();
    });
    try {
      final result = await _runSource(
        _dir.path,
        s,
        account ? 'probeAccount' : 'probeSource',
        [],
        cancel: cancel,
        // The official search also launches an optional daily E-Hentai news
        // request. Its status must not decide the availability of ExHentai.
        taskSettings: s.isEhGallery ? const {'ehevent': false} : const {},
      );
      return VeneraProbeStatus.values.byName(result as String);
    } catch (_) {
      return account
          ? VeneraProbeStatus.inconclusive
          : VeneraProbeStatus.unavailable;
    } finally {
      timer.cancel();
    }
  }

  Future<T> _withGalleryClient<T>(
    VeneraSource s,
    String operation,
    Future<T> Function(Dio, Directory) call,
  ) async {
    try {
      return await _gallerySession(s, call);
    } catch (e, st) {
      Diagnostics.handled(
        'venera/${s.key}',
        operation,
        e,
        st,
        sensitive: e is! DioException,
      );
      rethrow;
    }
  }

  Future<T> _gallerySession<T>(
    VeneraSource s,
    Future<T> Function(Dio, Directory) call,
  ) async {
    _requireGallery(s);
    final root = _dir, profile = _profileLocation(root, s);
    final generation = _accountGeneration(root, s);
    final session = _activeSession(profile);
    if (!isSignedIn(s)) throw StateError('请先登录当前账号');
    final net = _networkSettings(accountProxy(s), s);
    final dio = EhClient.buildDio(
      proxy: net.proxy,
      userAgent: net.userAgent,
      directDns: net.directDns,
      ehViewerDirect: net.ehViewerDirect,
    );
    try {
      final result = await call(dio, session);
      if (_accountGeneration(root, s) != generation ||
          _activeSession(profile).path != session.path) {
        throw StateError('账号状态已改变');
      }
      return result;
    } finally {
      dio.close(force: true);
    }
  }

  AccountChecker _galleryChecker(Dio dio, Directory session) {
    final jar = _Cookies(Directory(p.join(session.path, 'cookies')));
    return AccountChecker(
      dio: dio,
      forumCookies: (uri) => jar.forUrl(uri)
          .map((cookie) => "${cookie['name']}=${cookie['value']}")
          .join('; '),
    );
  }

  Future<AccountCheckResult> checkGallerySites(VeneraSource s) async {
    _requireGallery(s);
    if (!isSignedIn(s)) {
      _accountGeneration(_dir, s);
      return const AccountCheckResult(loggedIn: false, exhentaiOk: false);
    }
    return _withGalleryClient(
      s,
      '站点校验',
      (dio, session) => _galleryChecker(dio, session).check(
        galleryAccount(s),
        exAccount: galleryAccount(s, site: EhSite.exhentai),
      ),
    );
  }

  Future<AccountBalance> galleryBalance(VeneraSource s) => _withGalleryClient(
    s,
    '查询余额',
    (dio, _) => AccountBalanceChecker(dio: dio).check(galleryAccount(s)),
  );

  Future<bool> refreshIgneous(VeneraSource s) {
    _requireGallery(s);
    final generation = _accountGeneration(_dir, s);
    final key = (thumbnailSessionKey(s), generation);
    return _igneousRefreshes.putIfAbsent(
      key,
      () => _refreshIgneous(s, generation).whenComplete(() {
        _igneousRefreshes.remove(key);
      }),
    );
  }

  Future<bool> _refreshIgneous(VeneraSource s, int generation) async {
    final (cookie, session) = await _withGalleryClient(
      s,
      '刷新 igneous',
      (dio, session) async => (
        await _galleryChecker(dio, session)
            .requestIgneous(galleryAccount(s, site: EhSite.exhentai)),
        session,
      ),
    );
    if (cookie == null) {
      Diagnostics.log('warning', 'venera/${s.key}', '站点未签发 igneous');
      return false;
    }
    if (_accountGeneration(_dir, s) != generation ||
        _activeSession(_profileLocation(_dir, s)).path != session.path ||
        !isSignedIn(s)) {
      throw StateError('账号状态已改变');
    }
    _Cookies(Directory(p.join(session.path, 'cookies')))
        .store(Uri.https('exhentai.org', '/'), cookie);
    return true;
  }
}
