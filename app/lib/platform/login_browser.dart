import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:desktop_webview_window/desktop_webview_window.dart';
import 'package:flutter/services.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../services/browser_login_snapshot.dart';
import 'wnacg_login_probe.dart';

/// A login window owns the app's WebView storage until it closes. Browser
/// profiles managed by Chrome, Firefox and other external apps are separate.
class LoginBrowser {
  static const _channel = MethodChannel('org.slion.eh2pdf/login_browser');
  static LoginBrowser? _owner;
  WebViewController? _android;
  Webview? _desktop;
  Directory? _profile;
  RandomAccessFile? _sessionLock;
  static File get _cleanMarker =>
      File(p.join(Config.dataDirPath, 'login-browser-clean-v1'));

  static Future<RandomAccessFile> _lock() async {
    final file = File(p.join(Config.dataDirPath, 'login-browser.lock'));
    await file.parent.create(recursive: true);
    final lock = await file.open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.exclusive);
      return lock;
    } catch (_) {
      await lock.close();
      rethrow;
    }
  }

  // A process killed inside a login flow cannot run the ordinary close hook.
  // Clean app-owned browser state before opening a new account session.
  static Future<void> cleanupInterrupted() async {
    final marker = _cleanMarker;
    if (_owner != null || (!Platform.isWindows && marker.existsSync())) return;
    RandomAccessFile? lock;
    try {
      lock = await _lock();
      if (!Platform.isWindows && marker.existsSync()) return;
      if (Platform.isAndroid || Platform.isLinux) {
        await _channel.invokeMethod<void>('reset');
      } else if (Platform.isWindows) {
        final root = Directory(
          p.join((await getTemporaryDirectory()).path, 'eh2pdf-managed-logins'),
        );
        if (await root.exists()) {
          await for (final item in root.list(followLinks: false)) {
            if (item is Directory &&
                p.basename(item.path).startsWith('session-')) {
              if (!await _deleteProfile(item)) return;
            }
          }
        }
      }
      await marker.create();
    } on FileSystemException catch (e, st) {
      // A different window can legitimately hold the session lock.
      if (lock != null) {
        Diagnostics.handled('browser', '清理旧登录会话失败', e, st, level: 'warning');
      }
    } on PlatformException catch (e, st) {
      Diagnostics.handled(
        'browser',
        '重置内置浏览器失败',
        e,
        st,
        level: 'warning',
        safeReason: e.code,
      );
    } on MissingPluginException {
      /* Host has no embedded browser. */
    } finally {
      await lock?.close();
    }
  }

  Set<String> _origins = const {};
  Uri? _loginOrigin;
  void Function()? _desktopListener;
  Future<void>? _opening, _closing;
  bool _closed = false;
  bool _wnacg = false;
  Timer? _sessionWatch;
  Digest? _lastWnacgState;
  DateTime? _retryAfter;
  int _probeId = 0, _rechecks = 0;

  WebViewController? get androidController => _android;

  Future<void> open(
    Uri url, {
    required String title,
    required Set<String> origins,
    bool wnacg = false,
    required void Function() onPageChanged,
    required void Function() onWindowClosed,
  }) {
    if (_closed || _opening != null) throw StateError('登录窗口已关闭或打开');
    if (!_webUrl(url) || !origins.contains(url.origin)) {
      throw const FormatException('登录地址无效');
    }
    _loginOrigin = url;
    _origins = Set.unmodifiable(origins);
    _wnacg = wnacg;
    return _opening = _open(url, title, onPageChanged, onWindowClosed);
  }

  bool _webUrl(Uri? url) => isAllowedLoginUri(url, initial: _loginOrigin);

  bool _allowNavigation(String raw, {bool mainFrame = true}) {
    final uri = Uri.tryParse(raw);
    if (!_webUrl(uri)) return false;
    // A local development login can upgrade to HTTPS. Once it does, even a
    // redirect back to its original HTTP address is a downgrade.
    if (mainFrame && uri!.isScheme('https')) _loginOrigin = uri;
    return true;
  }

  Future<void> _open(
    Uri url,
    String title,
    void Function() changed,
    void Function() closed,
  ) async {
    final previous = _owner;
    if (previous?._closing != null) await previous!._closing;
    if (_closed) return;
    if (_owner != null) throw StateError('已有登录窗口正在使用');
    _owner = this;
    try {
      _sessionLock = await _lock();
      final marker = _cleanMarker;
      if (marker.existsSync()) marker.deleteSync();
      if (Platform.isAndroid || Platform.isLinux) {
        await _channel.invokeMethod<void>('reset');
      }
      if (_closed) return;
      if (Platform.isAndroid) {
        final controller = _android = WebViewController();
        await controller.clearCache();
        await controller.setJavaScriptMode(JavaScriptMode.unrestricted);
        await controller.setNavigationDelegate(
          NavigationDelegate(
            onPageFinished: (location) {
              if (!_closed && _allowNavigation(location)) changed();
            },
            onUrlChange: (_) {
              if (!_closed) changed();
            },
            onNavigationRequest: (navigation) =>
                _allowNavigation(
                  navigation.url,
                  mainFrame: navigation.isMainFrame,
                )
                ? NavigationDecision.navigate
                : NavigationDecision.prevent,
          ),
        );
        if (!_closed) await controller.loadRequest(url);
      } else if (Platform.isWindows || Platform.isLinux) {
        if (!await WebviewWindow.isWebviewAvailable()) {
          throw UnsupportedError('WebView2 Runtime');
        }
        if (Platform.isWindows) {
          final temp = await getTemporaryDirectory();
          final root = await Directory(
            p.join(temp.path, 'eh2pdf-managed-logins'),
          ).create(recursive: true);
          _profile = await root.createTemp('session-');
        }
        if (_closed) return;
        final window = _desktop = await WebviewWindow.create(
          configuration: CreateConfiguration(
            title: title,
            windows: WindowsWebviewOptions(
              userDataFolder: _profile?.path ?? '',
            ),
          ),
        );
        _desktopListener = () {
          if (!_closed && !window.navigationState.value.isLoading) changed();
        };
        window.navigationState.addListener(_desktopListener!);
        unawaited(
          window.onClose.then((_) {
            if (_closed) return;
            // The native close button can destroy the window before the route
            // disposes. Release its profile even when the route stays visible.
            unawaited(close().catchError((_) {}));
            closed();
          }),
        );
        await window.setOnUrlRequestCallback(
          (location) => _allowNavigation(location),
        );
        if (!_closed) await window.launch(url.toString());
      } else {
        throw UnsupportedError(Platform.operatingSystem);
      }
      if (_wnacg && !_closed) {
        // The mobile login form submits via AJAX, sometimes with no navigation.
        _sessionWatch = Timer.periodic(
          const Duration(seconds: 2),
          (_) => changed(),
        );
      }
    } catch (_) {
      await _release();
      rethrow;
    }
  }

  Future<void> navigate(Uri url) async {
    if (_closed || !_webUrl(url) || !_origins.contains(url.origin)) return;
    if (_android != null) {
      await _android!.loadRequest(url);
    } else {
      await _desktop?.launch(url.toString());
    }
  }

  Future<BrowserLoginSnapshot?> snapshot({bool forceCheck = false}) async {
    if (_closed || !identical(_owner, this)) return null;
    final mobile = _android;
    final desktop = _desktop;
    if (mobile == null && desktop == null) return null;
    Future<String?> currentUrl() async => mobile == null
        ? desktop!.navigationState.value.url
        : await mobile.currentUrl();
    final initial = Uri.tryParse(await currentUrl() ?? '');
    if (!_webUrl(initial) || !_origins.contains(initial!.origin) || _closed) {
      return null;
    }

    // Bind the read to the document too. A redirect can commit between a
    // native navigation notification and JavaScript execution.
    final script =
        '''
      (() => {
        if (location.origin !== ${jsonEncode(initial.origin)} || document.readyState === "loading") return null;
        let storage = {};
        if (!$_wnacg) {
          try { storage = Object.fromEntries(Object.entries(localStorage)); } catch (_) {}
        }
        const hasLoginForm = Array.from(document.querySelectorAll('input[name="login_pass"]'))
          .some(field => field.getClientRects().length > 0);
        const logoutAction = value => (value || '').split(/['"]/).some((arg, i) =>
          i % 2 === 1 && arg.split(/[?#]/)[0] === '/users-logout.html');
        const hasAccountLogout = !hasLoginForm &&
          Array.from(document.querySelectorAll('a[href*="users-logout"], [onclick*="users-logout"]')).some(a =>
            (a.origin === location.origin && a.pathname === '/users-logout.html') ||
            logoutAction(a.getAttribute('onclick')) ||
            (a.protocol === 'javascript:' && logoutAction(a.getAttribute('href'))));
        const loginPosts = $_wnacg ? performance.getEntriesByType('resource')
          .filter(r => { try { return new URL(r.name).pathname === '/users-check_login.html'; } catch (_) { return false; } })
          .length : 0;
        return JSON.stringify({url:location.href,title:document.title,storage,
          userAgent:navigator.userAgent,hasAccountLogout,hasLoginForm,loginPosts});
      })()
    ''';
    Future<Object?> evaluate(String js) async => mobile != null
        ? await mobile.runJavaScriptReturningResult(js)
        : await desktop!.evaluateJavaScript(js);
    final data = _decodeResult(await evaluate(script));
    if (data is! Map || _closed) return null;
    final url = Uri.tryParse(data['url'] as String? ?? '');
    if (!_webUrl(url) || url!.origin != initial.origin) return null;
    var cookies = await _readCookies(url);
    bool? membership;
    if (_wnacg) {
      final candidates = cookies.where(wnacgSessionCookie);
      final names =
          candidates
              .map(
                (c) =>
                    jsonEncode([c['domain'], c['path'], c['name'], c['value']]),
              )
              .toList()
            ..sort();
      final state = sha256.convert(
        utf8.encode(
          jsonEncode([
            url.path,
            data['hasLoginForm'],
            data['hasAccountLogout'],
            data['loginPosts'],
            names,
          ]),
        ),
      );
      final now = DateTime.now();
      if (!forceCheck &&
          _lastWnacgState == state &&
          !(_retryAfter?.isBefore(now) ?? false)) {
        return null;
      }
      if (_closed) return null;
      if (_lastWnacgState != state || forceCheck) _rechecks = 0;
      _lastWnacgState = state;
      _retryAfter = null;
      if (names.isNotEmpty) {
        final status = await _browserMembership(url.origin, evaluate);
        if (status == 'gone') {
          _lastWnacgState = null;
          return null;
        }
        if (status == 'member') membership = true;
        if (status == 'guest') membership = false;
        if (membership == true) {
          cookies = await _readCookies(
            url,
          ); // A protected response can rotate the session cookie.
        } else if (_rechecks < 2 &&
            (membership == null ||
                data['hasLoginForm'] != true ||
                data['loginPosts'] != 0)) {
          _rechecks++;
          _retryAfter = DateTime.now().add(const Duration(seconds: 20));
        }
      }
    }
    final finalUrl = Uri.tryParse(await currentUrl() ?? '');
    if (_closed ||
        !identical(_owner, this) ||
        !_webUrl(finalUrl) ||
        (_wnacg ? finalUrl!.origin != url.origin : finalUrl != url)) {
      return null;
    }
    return BrowserLoginSnapshot(
      url: url,
      title: data['title'] as String? ?? '',
      cookies: cookies,
      localStorage: Map<String, String>.from(data['storage'] as Map),
      userAgent: data['userAgent'] as String?,
      hasAccountLogout: data['hasAccountLogout'] == true,
      hasLoginForm: data['hasLoginForm'] == true,
      wnacgMembership: membership,
    );
  }

  Future<String> _browserMembership(
    String origin,
    Future<Object?> Function(String) evaluate,
  ) async {
    final id = ++_probeId;
    try {
      final started = _decodeResult(
        await evaluate(startWnacgLoginProbe(origin, id)),
      );
      if (started != 'pending') return started == 'gone' ? 'gone' : 'unknown';
      final elapsed = Stopwatch()..start();
      while (!_closed && elapsed.elapsed < const Duration(seconds: 6)) {
        await Future<void>.delayed(const Duration(milliseconds: 180));
        if (_closed) return 'gone';
        final state = _decodeResult(
          await evaluate(readWnacgLoginProbe(origin, id)),
        );
        if (state != 'pending') return state is String ? state : 'gone';
      }
    } on PlatformException {
      // Navigation can tear down the document during evaluation. The final
      // origin check still applies when the native HTTP check takes over.
    }
    return _closed ? 'gone' : 'unknown';
  }

  Future<List<Map<String, dynamic>>> _readCookies(Uri url) async {
    if (_android == null) {
      final desktop = _desktop;
      return desktop == null
          ? []
          : _desktopCookies(await desktop.getAllCookies(), url);
    }
    final list = await _readAndroidCookies(url);
    if (!_wnacg) return list;
    // Android only returns cookies for the requested path, including HttpOnly cookies.
    final accountUrl = url.resolve('/users-users_fav.html');
    if (accountUrl.path == url.path) return list;
    final keys = list.map((c) => (c['domain'], c['path'], c['name'])).toSet();
    for (final c in await _readAndroidCookies(accountUrl)) {
      if (keys.add((c['domain'], c['path'], c['name']))) list.add(c);
    }
    return list;
  }

  static Future<List<Map<String, dynamic>>> _readAndroidCookies(Uri uri) async {
    final raw = await _channel.invokeMapMethod<String, dynamic>(
      'cookies',
      uri.toString(),
    );
    return parseAndroidLoginCookies(
      (raw?['details'] as List? ?? []).cast<String>(),
      raw?['header'] as String?,
      uri,
    );
  }

  static Object? _decodeResult(Object? data) {
    // Android and desktop return JS strings with different JSON wrapping.
    for (var i = 0; i < 2 && data is String; i++) {
      if (data.isEmpty || data == 'null') return null;
      if (!data.startsWith('"') && !data.startsWith('{')) break;
      data = jsonDecode(data);
    }
    return data;
  }

  static List<Map<String, dynamic>> _desktopCookies(
    List<WebviewCookie> cookies,
    Uri url,
  ) => [
    for (final cookie in cookies)
      if (loginCookieMatchesDomain(url.host, cookie.domain))
        {
          'name': cookie.name,
          'value': cookie.value,
          'path': cookie.path,
          'domain': cookie.domain == url.host ? null : cookie.domain,
          'secure': cookie.secure,
          'httpOnly': cookie.httpOnly,
          'expires': cookie.sessionOnly
              ? null
              : cookie.expires?.millisecondsSinceEpoch,
        },
  ];

  Future<void> close() {
    _closed = true;
    _sessionWatch?.cancel();
    _lastWnacgState = null;
    return _closing ??= _close();
  }

  Future<void> _close() async {
    try {
      await _opening;
    } catch (_) {
      /* The open caller receives the error. */
    }
    await _release();
  }

  Future<void> _release() async {
    if (!identical(_owner, this)) return;
    if (_sessionLock == null) {
      _owner = null;
      return;
    }
    final desktop = _desktop, mobile = _android;
    _desktop = null;
    _android = null;
    try {
      if (desktop != null) {
        if (_desktopListener != null) {
          desktop.navigationState.removeListener(_desktopListener!);
        }
        await desktop.close();
        await desktop.onClose;
      } else if (mobile != null) {
        await mobile.setJavaScriptMode(JavaScriptMode.disabled);
        await mobile.loadHtmlString('');
      }
    } finally {
      try {
        if (Platform.isAndroid || Platform.isLinux) {
          await _channel.invokeMethod<void>('reset');
        }
        final profile = _profile;
        if (profile == null || await _deleteProfile(profile)) {
          await _cleanMarker.create();
        }
      } finally {
        await _sessionLock?.close();
        _sessionLock = null;
        if (identical(_owner, this)) _owner = null;
      }
    }
  }

  static Future<bool> _deleteProfile(Directory profile) async {
    // WebView2 releases file handles asynchronously after the window closes.
    for (var i = 0; i < 6; i++) {
      try {
        if (await profile.exists()) await profile.delete(recursive: true);
        return true;
      } on FileSystemException catch (e, st) {
        if (i == 5) {
          Diagnostics.handled(
            'browser',
            '关闭登录窗口后清理会话目录失败',
            e,
            st,
            level: 'warning',
          );
          return false;
        }
        await Future<void>.delayed(Duration(milliseconds: 200 << i));
      }
    }
    return false;
  }
}
