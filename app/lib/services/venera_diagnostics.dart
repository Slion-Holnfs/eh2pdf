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
    final timer = Timer(const Duration(seconds: 18), () => cancel.cancel());
    try {
      final result = await _runSource(
        _dir.path,
        s,
        account ? 'probeAccount' : 'probeSource',
        [],
        cancel: cancel,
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
    Future<T> Function(Dio, Directory) call,
  ) async {
    _requireGallery(s);
    final root = _dir, profile = _profileLocation(root, s);
    final generation = _accountGeneration(root, s);
    final session = _activeSession(profile);
    if (!isSignedIn(s)) throw StateError('请先登录当前账号');
    final net = _networkSettings(accountProxy(s));
    final dio = EhClient.buildDio(proxy: net.proxy, userAgent: net.userAgent);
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

  Future<AccountCheckResult> checkGallerySites(VeneraSource s) async {
    _requireGallery(s);
    if (!isSignedIn(s)) {
      _accountGeneration(_dir, s);
      return const AccountCheckResult(loggedIn: false, exhentaiOk: false);
    }
    return _withGalleryClient(
      s,
      (dio, _) => AccountChecker(dio: dio).check(
        galleryAccount(s),
        exAccount: galleryAccount(s, site: EhSite.exhentai),
      ),
    );
  }

  Future<AccountBalance> galleryBalance(VeneraSource s) => _withGalleryClient(
    s,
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
      (dio, session) async => (
        await AccountChecker(dio: dio)
            .requestIgneous(galleryAccount(s, site: EhSite.exhentai)),
        session,
      ),
    );
    if (cookie == null) return false;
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
