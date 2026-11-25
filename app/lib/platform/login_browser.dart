import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:desktop_webview_window/desktop_webview_window.dart';
import 'package:flutter/services.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../services/browser_login_snapshot.dart';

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
    } on FileSystemException {
      /* May belong to another running window. */
    } on PlatformException {
      /* The login entry point retries the reset. */
    } on MissingPluginException {
      /* Host has no embedded browser. */
    } finally {
      await lock?.close();
    }
  }

  Set<String> _origins = const {};
  void Function()? _desktopListener;
  Future<void>? _opening, _closing;
  bool _closed = false;

  WebViewController? get androidController => _android;

  Future<void> open(
    Uri url, {
    required String title,
    required Set<String> origins,
    required void Function() onPageChanged,
    required void Function() onWindowClosed,
  }) {
    if (_closed || _opening != null) throw StateError('登录窗口已关闭或打开');
    if (!_webUrl(url) || !origins.contains(url.origin)) {
      throw const FormatException('登录地址无效');
    }
    _origins = Set.unmodifiable(origins);
    return _opening = _open(url, title, onPageChanged, onWindowClosed);
  }

  static bool _webUrl(Uri? url) =>
      url != null &&
      url.host.isNotEmpty &&
      url.userInfo.isEmpty &&
      (url.scheme == 'https' || url.scheme == 'http');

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
            onPageFinished: (_) {
              if (!_closed) changed();
            },
            onUrlChange: (_) {
              if (!_closed) changed();
            },
            onNavigationRequest: (navigation) =>
                _webUrl(Uri.tryParse(navigation.url))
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
          (location) => _webUrl(Uri.tryParse(location)),
        );
        if (!_closed) await window.launch(url.toString());
      } else {
        throw UnsupportedError(Platform.operatingSystem);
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

  Future<BrowserLoginSnapshot?> snapshot() async {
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
        try { storage = Object.fromEntries(Object.entries(localStorage)); } catch (_) {}
        const hasLoginForm = Array.from(document.querySelectorAll('input[name="login_pass"]'))
          .some(field => field.getClientRects().length > 0);
        const logoutAction = value => (value || '').split(/['"]/).some((arg, i) =>
          i % 2 === 1 && arg.split(/[?#]/)[0] === '/users-logout.html');
        const hasAccountLogout = !hasLoginForm &&
          Array.from(document.querySelectorAll('a[href*="users-logout"], [onclick*="users-logout"]')).some(a =>
            (a.origin === location.origin && a.pathname === '/users-logout.html') ||
            logoutAction(a.getAttribute('onclick')) ||
            (a.protocol === 'javascript:' && logoutAction(a.getAttribute('href'))));
        return JSON.stringify({url:location.href,title:document.title,storage,
          userAgent:navigator.userAgent,hasAccountLogout,hasLoginForm});
      })()
    ''';
    Object? data = mobile != null
        ? await mobile.runJavaScriptReturningResult(script)
        : await desktop!.evaluateJavaScript(script);
    // Android and WebView2 return JS strings with different JSON wrapping.
    for (var i = 0; i < 2 && data is String; i++) {
      data = jsonDecode(data);
    }
    if (data is! Map || _closed) return null;
    final url = Uri.tryParse(data['url'] as String? ?? '');
    if (!_webUrl(url) || url!.origin != initial.origin) return null;
    final cookies = mobile == null
        ? _desktopCookies(await desktop!.getAllCookies(), url)
        : _androidCookies(
            await _channel.invokeListMethod<String>(
                  'cookies',
                  url.toString(),
                ) ??
                [],
            url,
          );
    final finalUrl = Uri.tryParse(await currentUrl() ?? '');
    if (_closed || !identical(_owner, this) || finalUrl != url) {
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
    );
  }

  static List<Map<String, dynamic>> _desktopCookies(
    List<WebviewCookie> cookies,
    Uri url,
  ) => [
    for (final cookie in cookies)
      if (_matchesDomain(url.host, cookie.domain))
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

  static bool _matchesDomain(String host, String domain) {
    final name = domain.toLowerCase().replaceFirst(RegExp(r'^\.'), '');
    return name.isNotEmpty && (host == name || host.endsWith('.$name'));
  }

  static List<Map<String, dynamic>> _androidCookies(
    List<String> headers,
    Uri url,
  ) {
    final cookies = <Map<String, dynamic>>[];
    for (final header in headers) {
      try {
        final c = Cookie.fromSetCookieValue(header);
        if (c.domain != null && !_matchesDomain(url.host, c.domain!)) continue;
        final expires = c.maxAge == null
            ? c.expires
            : DateTime.now().add(Duration(seconds: c.maxAge!));
        cookies.add({
          'name': c.name,
          'value': c.value,
          'domain': c.domain,
          'path': c.path ?? '/',
          'secure':
              c.secure || (url.scheme == 'https' && !header.contains(';')),
          'httpOnly': c.httpOnly,
          'expires': expires?.millisecondsSinceEpoch,
        });
      } on FormatException {
        // An unsupported attribute on one cookie must not discard the rest.
      }
    }
    return cookies;
  }

  Future<void> close() {
    _closed = true;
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
      } on FileSystemException {
        await Future<void>.delayed(Duration(milliseconds: 200 << i));
      }
    }
    return false;
  }
}
