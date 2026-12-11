/// 统一浏览器登录页：供 E-Hentai 与 Venera 图源共用。
///
/// Android / Linux / Windows 默认进入应用内浏览器（Android 为页内 WebView，
/// 桌面端为应用拥有的独立浏览器窗口），用户也可随时显式切换到外部浏览器。
library;

import 'dart:async';
import 'dart:io' show Platform;

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:url_launcher/url_launcher.dart';
import 'package:webview_flutter/webview_flutter.dart';

import '../platform/login_browser.dart';
import '../services/browser_login_snapshot.dart';
import '../services/venera_library.dart';
import 'browser_import_sheet.dart';
import 'field_body_hit_boundary.dart';
import 'workspace_page.dart';

enum _LoginMode { inApp, external }

enum _BrowserPhase { idle, opening, ready, windowClosed, error }

class LoginSheet extends StatefulWidget {
  const LoginSheet({super.key}) : source = null, accountLabel = null;

  const LoginSheet.source(
    VeneraSource this.source, {
    super.key,
    this.accountLabel,
  });

  final VeneraSource? source;
  final String? accountLabel;

  @override
  State<LoginSheet> createState() => _LoginSheetState();
}

class _LoginSheetState extends State<LoginSheet> {
  static const _ehForumsLoginUrl =
      'https://forums.e-hentai.org/index.php?act=Login&CODE=01';
  static const _exHentaiUrl = 'https://exhentai.org/';
  static const Set<String> _ehOrigins = {
    'https://forums.e-hentai.org',
    'https://e-hentai.org',
    'https://exhentai.org',
  };

  _LoginMode _mode = _LoginMode.inApp;
  _BrowserPhase _phase = _BrowserPhase.idle;

  int _sessionId = 0;
  bool _inInitState = false;
  bool _disposed = false;
  bool _completed = false;

  LoginBrowser? _browser;
  VeneraBrowserLogin? _veneraAttempt;
  Uri? _targetUrl;
  String? _browserError;

  EhCookie? _capturedEhCookie;

  bool _checking = false;
  bool _checkPending = false;
  bool _pendingExplicit = false;
  bool _explicitChecking = false;
  bool _autoReadErrorReported = false;
  String? _inlineNotice;
  bool _inlineNoticeIsError = false;

  // External fallback state (EH error notice & Venera manual web session form).
  String _externalUrl = '';
  List<String> _externalFields = const [];
  final Map<String, TextEditingController> _externalCtrls = {};
  final Map<String, bool> _externalObscure = {};
  bool _externalLoaded = false;
  bool _externalLoading = false;
  bool _externalSubmitting = false;
  String? _externalError;
  int _externalLoadEpoch = 0;

  bool get _isEh => widget.source == null;

  bool get _isOfficialWnacg => widget.source?.isOfficialWnacg ?? false;

  bool get _isGuest => widget.source?.profileId == VeneraLibrary.guestProfileId;

  bool _isWnacgCookieField(String field) =>
      _isOfficialWnacg && field.trim().toLowerCase() == 'cookie';

  bool get _supportsDesktopBrowserImport =>
      !kIsWeb && (Platform.isLinux || Platform.isWindows);

  String? get _accountLabel {
    final label = widget.accountLabel?.trim();
    if (label == null || label.isEmpty) return null;
    return label;
  }

  String get _pageTitle =>
      _isEh ? '浏览器登录 · E-Hentai' : '浏览器登录 · ${widget.source!.name}';

  bool get _hasValidEhCookie =>
      _capturedEhCookie != null && _capturedEhCookie!.valid;

  bool get _hasEhIgneous =>
      _hasValidEhCookie &&
      (_capturedEhCookie!.igneous?.trim().isNotEmpty ?? false);

  String get _ehStatusSummary => _hasEhIgneous
      ? '已检测到 E-Hentai 与 ExHentai 登录态，可完成登录。'
      : '已检测到 E-Hentai 登录态（可访问 ExHentai 获取 EX 权限，或直接完成）。';

  Uri? get _validExternalUri {
    final parsed = _parseHttpUri(_externalUrl);
    if (parsed != null && isAllowedLoginUri(parsed, initial: _targetUrl)) {
      return parsed;
    }
    final fallback = _targetUrl;
    if (fallback != null && isAllowedLoginUri(fallback)) {
      return fallback;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    if (_isGuest) {
      _phase = _BrowserPhase.idle;
      return;
    }
    _phase = _BrowserPhase.opening;
    _inInitState = true;
    unawaited(_startInAppLogin(initial: true));
    _inInitState = false;
  }

  @override
  void dispose() {
    _disposed = true;
    _sessionId++;
    _externalLoadEpoch++;
    _cancelVeneraAttempt();
    final browser = _browser;
    _browser = null;
    if (browser != null) {
      unawaited(browser.close().catchError((_) {}));
    }
    for (final ctrl in _externalCtrls.values) {
      ctrl.dispose();
    }
    _externalCtrls.clear();
    super.dispose();
  }

  bool _isSessionActive(int sessionId) =>
      !_disposed && !_completed && sessionId == _sessionId;

  void _safeSetState(VoidCallback fn) {
    if (!mounted || _disposed) return;
    if (_inInitState) {
      fn();
    } else {
      setState(fn);
    }
  }

  void _cancelVeneraAttempt() {
    final attempt = _veneraAttempt;
    _veneraAttempt = null;
    if (attempt != null) {
      try {
        attempt.cancel();
      } catch (_) {}
    }
  }

  void _disposeControllersLater(List<TextEditingController> ctrls) {
    if (ctrls.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final ctrl in ctrls) {
        ctrl.dispose();
      }
    });
  }

  static Uri? _parseHttpUri(String raw) {
    final uri = Uri.tryParse(raw.trim());
    if (uri == null || uri.host.isEmpty) return null;
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    return uri;
  }

  static String _cleanErrorText(Object error) {
    var text = error.toString().trim();
    const prefixes = [
      'Bad state: ',
      'StateError: ',
      'Exception: ',
      'FormatException: ',
    ];
    var changed = true;
    while (changed) {
      changed = false;
      for (final prefix in prefixes) {
        if (text.startsWith(prefix)) {
          text = text.substring(prefix.length).trim();
          changed = true;
        }
      }
    }
    return text.isEmpty ? '操作失败' : text;
  }

  static String _cookieHost(Map<String, dynamic> cookie, Uri snapshotUrl) {
    final rawDomain = (cookie['domain'] ?? '').toString().trim();
    if (rawDomain.isNotEmpty) {
      if (rawDomain.contains('://')) {
        final uri = Uri.tryParse(rawDomain);
        if (uri != null && uri.host.isNotEmpty) {
          return uri.host.toLowerCase();
        }
      }
      final normalized = rawDomain.toLowerCase().replaceFirst(
        RegExp(r'^\.+'),
        '',
      );
      if (normalized.isNotEmpty) return normalized;
    }
    final rawOrigin = (cookie['origin'] ?? cookie['url'] ?? '')
        .toString()
        .trim();
    if (rawOrigin.isNotEmpty) {
      final uri = Uri.tryParse(rawOrigin);
      if (uri != null && uri.host.isNotEmpty) {
        return uri.host.toLowerCase();
      }
    }
    return snapshotUrl.host.toLowerCase();
  }

  static EhCookie? _extractEhCookie(
    BrowserLoginSnapshot snapshot, {
    EhCookie? previous,
  }) {
    String? memberId;
    String? passHash;
    String? igneous;

    for (final c in snapshot.cookies) {
      final name = (c['name'] ?? '').toString().trim();
      final value = (c['value'] ?? '').toString().trim();
      if (name.isEmpty || value.isEmpty) continue;

      final host = _cookieHost(c, snapshot.url);
      if (host == 'forums.e-hentai.org' || host == 'e-hentai.org') {
        if (name == 'ipb_member_id' && value != '0') {
          memberId ??= value;
        } else if (name == 'ipb_pass_hash' && value != '0') {
          passHash ??= value;
        }
      } else if (host == 'exhentai.org') {
        if (name == 'igneous' && value.toLowerCase() != 'mystery') {
          igneous ??= value;
        }
      }
    }

    final fresh = EhCookie(
      ipbMemberId: memberId ?? '',
      ipbPassHash: passHash,
      igneous: igneous,
    );
    if (fresh.valid) {
      final mergedIgneous =
          igneous ??
          (previous != null && previous.ipbMemberId == fresh.ipbMemberId
              ? previous.igneous
              : null);
      return EhCookie(
        ipbMemberId: fresh.ipbMemberId,
        ipbPassHash: fresh.ipbPassHash,
        igneous: mergedIgneous,
      );
    }

    if (previous != null && previous.valid) {
      if (igneous != null && igneous != previous.igneous) {
        return EhCookie(
          ipbMemberId: previous.ipbMemberId,
          ipbPassHash: previous.ipbPassHash,
          igneous: igneous,
        );
      }
      return previous;
    }

    return null;
  }

  Future<void> _startInAppLogin({bool initial = false}) async {
    if (_disposed || _completed || _isGuest) return;

    final sessionId = ++_sessionId;
    _cancelVeneraAttempt();
    final oldBrowser = _browser;
    _browser = null;
    _checking = false;
    _checkPending = false;
    _pendingExplicit = false;
    _explicitChecking = false;
    _autoReadErrorReported = false;
    _capturedEhCookie = null;

    if (oldBrowser != null) {
      unawaited(oldBrowser.close().catchError((_) {}));
    }

    if (!initial) {
      _safeSetState(() {
        _mode = _LoginMode.inApp;
        _phase = _BrowserPhase.opening;
        _browserError = null;
        _inlineNotice = null;
        _inlineNoticeIsError = false;
      });
    }

    LoginBrowser? browser;
    VeneraBrowserLogin? attempt;

    try {
      final Uri openUrl;
      final String windowTitle;

      if (_isEh) {
        openUrl = Uri.parse(_ehForumsLoginUrl);
        windowTitle = 'E-Hentai 登录';
      } else {
        attempt = await VeneraLibrary.instance.beginBrowserLogin(
          widget.source!,
        );
        if (!_isSessionActive(sessionId)) {
          attempt.cancel();
          return;
        }
        _veneraAttempt = attempt;
        openUrl = attempt.url;
        windowTitle = '${widget.source!.name} 登录';
      }

      if (!isAllowedLoginUri(openUrl, initial: _targetUrl)) {
        throw Exception('登录地址不符合安全要求');
      }

      final origins = _isEh ? _ehOrigins : {openUrl.origin};
      _targetUrl = openUrl;

      // 先写入 State 再调用 open，避免 open 期间触发回调时找不到实例。
      browser = LoginBrowser();
      _browser = browser;

      await browser.open(
        openUrl,
        title: windowTitle,
        origins: origins,
        wnacg: _isOfficialWnacg,
        onPageChanged: () => _handlePageChanged(sessionId),
        onWindowClosed: () => _handleWindowClosed(sessionId),
      );

      if (!_isSessionActive(sessionId)) {
        unawaited(browser.close().catchError((_) {}));
        return;
      }

      if (_browser == browser) {
        _safeSetState(() {
          _phase = _BrowserPhase.ready;
          _browserError = null;
        });
      }
    } catch (e, stackTrace) {
      Diagnostics.handled('login', '启动内置浏览器登录', e, stackTrace, sensitive: true);
      if (!_isSessionActive(sessionId)) {
        attempt?.cancel();
        if (browser != null) {
          unawaited(browser.close().catchError((_) {}));
        }
        return;
      }

      if (_veneraAttempt == attempt) {
        _cancelVeneraAttempt();
      } else {
        attempt?.cancel();
      }
      if (_browser == browser) {
        _browser = null;
      }
      // 先递增会话号以屏蔽失败实例关闭时可能触发的 onWindowClosed。
      _sessionId++;
      if (browser != null) {
        unawaited(browser.close().catchError((_) {}));
      }
      _safeSetState(() {
        _phase = _BrowserPhase.error;
        _browserError = _cleanErrorText(e);
      });
    }
  }

  void _handlePageChanged(int sessionId) {
    if (!_isSessionActive(sessionId) || _mode != _LoginMode.inApp) return;
    if (_browser == null) return;
    unawaited(_requestCheck(sessionId: sessionId, explicit: false));
  }

  void _handleWindowClosed(int sessionId) {
    if (!_isSessionActive(sessionId) || _mode != _LoginMode.inApp) return;
    _sessionId++;
    _cancelVeneraAttempt();
    _browser = null;
    _checking = false;
    _checkPending = false;
    _pendingExplicit = false;
    _explicitChecking = false;
    _safeSetState(() {
      _phase = _BrowserPhase.windowClosed;
    });
  }

  Future<void> _requestCheck({
    required int sessionId,
    required bool explicit,
  }) async {
    if (!_isSessionActive(sessionId) || _mode != _LoginMode.inApp) return;

    if (_checking) {
      _checkPending = true;
      if (explicit) {
        _pendingExplicit = true;
        if (!_explicitChecking) {
          _safeSetState(() => _explicitChecking = true);
        }
      }
      return;
    }

    _checking = true;
    var runExplicit = explicit;
    if (runExplicit) {
      _safeSetState(() {
        _explicitChecking = true;
        _inlineNotice = null;
        _inlineNoticeIsError = false;
      });
    }

    try {
      while (true) {
        _checkPending = false;
        _pendingExplicit = false;

        if (!_isSessionActive(sessionId) || _mode != _LoginMode.inApp) {
          break;
        }

        final browser = _browser;
        if (browser == null) {
          if (runExplicit) {
            await _handleExplicitWithoutBrowser(sessionId);
          }
          break;
        }

        final done = await _runSingleCheck(
          sessionId: sessionId,
          browser: browser,
          explicit: runExplicit,
        );
        if (done || !_isSessionActive(sessionId) || _mode != _LoginMode.inApp) {
          break;
        }

        if (_checkPending) {
          runExplicit = _pendingExplicit;
          if (runExplicit && !_explicitChecking) {
            _safeSetState(() => _explicitChecking = true);
          }
          continue;
        }
        break;
      }
    } finally {
      if (sessionId == _sessionId) {
        _checking = false;
        _checkPending = false;
        _pendingExplicit = false;
        if (_explicitChecking) {
          _safeSetState(() => _explicitChecking = false);
        }
      }
    }
  }

  Future<void> _handleExplicitWithoutBrowser(int sessionId) async {
    if (!_isSessionActive(sessionId)) return;
    if (_isEh && _hasValidEhCookie) {
      await _completeWith<EhCookie>(_capturedEhCookie!);
      return;
    }
    _showExplicitFeedback('登录窗口已关闭且尚未检测到有效登录态，请重新打开或改用外部浏览器。', isError: true);
  }

  Future<bool> _runSingleCheck({
    required int sessionId,
    required LoginBrowser browser,
    required bool explicit,
  }) async {
    BrowserLoginSnapshot? snap;
    try {
      snap = await browser.snapshot(forceCheck: explicit);
    } catch (e) {
      if (!_isSessionActive(sessionId)) return false;
      if (explicit) {
        if (_isEh && _hasValidEhCookie) {
          await _completeWith<EhCookie>(_capturedEhCookie!);
          return true;
        }
        _showExplicitFeedback('读取登录状态失败：${_cleanErrorText(e)}', isError: true);
      } else if (!_autoReadErrorReported) {
        _autoReadErrorReported = true;
        _safeSetState(() {
          _inlineNotice = '自动读取登录状态失败，完成后请点击「完成登录」重试。';
          _inlineNoticeIsError = true;
        });
      }
      return false;
    }

    if (!_isSessionActive(sessionId)) return false;

    if (snap == null) {
      if (explicit) {
        if (_isEh && _hasValidEhCookie) {
          await _completeWith<EhCookie>(_capturedEhCookie!);
          return true;
        }
        _showExplicitFeedback(
          _isOfficialWnacg
              ? '页面尚在加载，请稍候再点击「完成登录」。'
              : '暂未读取到登录信息，请完成登录后再点击「完成登录」。',
          isError: false,
        );
      }
      return false;
    }

    _autoReadErrorReported = false;

    if (_isEh) {
      final extracted = _extractEhCookie(snap, previous: _capturedEhCookie);
      if (extracted != null && extracted.valid) {
        final changed =
            _capturedEhCookie == null ||
            _capturedEhCookie!.ipbMemberId != extracted.ipbMemberId ||
            _capturedEhCookie!.ipbPassHash != extracted.ipbPassHash ||
            _capturedEhCookie!.igneous != extracted.igneous;
        _capturedEhCookie = extracted;
        if (changed || _inlineNoticeIsError) {
          _safeSetState(() {
            if (_inlineNoticeIsError) {
              _inlineNotice = null;
              _inlineNoticeIsError = false;
            }
          });
        }
      }

      if (explicit) {
        final cookie = _capturedEhCookie;
        if (cookie != null && cookie.valid) {
          await _completeWith<EhCookie>(cookie);
          return true;
        }
        _showExplicitFeedback(
          '尚未检测到有效的 E-Hentai 登录态，请在浏览器中完成登录后重试。',
          isError: true,
        );
      }
      return false;
    }

    final attempt = _veneraAttempt;
    if (attempt == null) return false;
    try {
      final accepted = await attempt.accept(snap);
      if (!_isSessionActive(sessionId)) return false;
      if (accepted) {
        _veneraAttempt = null;
        await _completeWith<bool>(true);
        return true;
      }
      if (explicit) {
        _showExplicitFeedback(
          _isOfficialWnacg
              ? (snap.cookies.any(wnacgSessionCookie)
                    ? '已读取到登录 Cookie，但尚未验证登录状态，请稍候再点击「完成登录」。'
                    : '暂未读取到登录 Cookie，请在当前页完成登录后再点击「完成登录」。')
              : '尚未检测到登录完成状态，请在页面中完成登录后再试，或改用外部浏览器。',
          isError: false,
        );
      } else if (_inlineNoticeIsError) {
        _safeSetState(() {
          _inlineNotice = null;
          _inlineNoticeIsError = false;
        });
      }
      return false;
    } catch (e) {
      if (!_isSessionActive(sessionId)) return false;
      if (explicit) {
        _showExplicitFeedback(_cleanErrorText(e), isError: true);
      } else if (!_autoReadErrorReported) {
        _autoReadErrorReported = true;
        _safeSetState(() {
          _inlineNotice = '自动检查登录状态失败，请点击「完成登录」重试。';
          _inlineNoticeIsError = true;
        });
      }
      return false;
    }
  }

  void _showExplicitFeedback(String message, {required bool isError}) {
    _safeSetState(() {
      _inlineNotice = message;
      _inlineNoticeIsError = isError;
    });
    if (mounted && !_inInitState) {
      final messenger = ScaffoldMessenger.maybeOf(context);
      messenger
        ?..hideCurrentSnackBar()
        ..showSnackBar(SnackBar(content: Text(message)));
    }
  }

  Future<void> _completeWith<T>(T? result) async {
    if (_completed || _disposed) return;
    _completed = true;
    _sessionId++;
    _cancelVeneraAttempt();
    final browser = _browser;
    _browser = null;
    if (browser != null) {
      try {
        await browser.close();
      } catch (_) {}
    }
    if (mounted) {
      Navigator.of(context).pop(result);
    }
  }

  Future<void> _cancelAndExit() async {
    await _completeWith<Object?>(null);
  }

  Future<void> _finishWithCapturedEhCookie() async {
    final cookie = _capturedEhCookie;
    if (cookie == null || !cookie.valid) return;
    await _completeWith<EhCookie>(cookie);
  }

  Future<void> _navigateExHentai() async {
    final browser = _browser;
    if (browser == null || _completed || _disposed) return;
    final sessionId = _sessionId;
    try {
      await browser.navigate(Uri.parse(_exHentaiUrl));
      if (!_isSessionActive(sessionId)) return;
      if (_inlineNoticeIsError) {
        _safeSetState(() {
          _inlineNotice = null;
          _inlineNoticeIsError = false;
        });
      }
    } catch (e) {
      if (!_isSessionActive(sessionId)) return;
      _showExplicitFeedback(
        '打开 ExHentai 失败：${_cleanErrorText(e)}',
        isError: true,
      );
    }
  }

  Future<void> _reloadInAppBrowser() async {
    final browser = _browser;
    if (browser == null || _completed || _disposed) return;
    final ctrl = browser.androidController;
    if (ctrl != null) {
      try {
        await ctrl.reload();
      } catch (_) {}
      return;
    }
    final target = _targetUrl;
    if (target != null) {
      try {
        await browser.navigate(target);
      } catch (_) {}
    }
  }

  void _switchToExternal() {
    if (_disposed || _completed) return;
    _sessionId++;
    _cancelVeneraAttempt();
    final browser = _browser;
    _browser = null;
    _checking = false;
    _checkPending = false;
    _pendingExplicit = false;
    _explicitChecking = false;
    if (browser != null) {
      unawaited(browser.close().catchError((_) {}));
    }

    _safeSetState(() {
      _mode = _LoginMode.external;
      _phase = _BrowserPhase.idle;
      _browserError = null;
      _inlineNotice = null;
      _inlineNoticeIsError = false;
      _externalError = null;
    });

    if (!_isEh && !_isGuest && !_externalLoaded && !_externalLoading) {
      unawaited(_loadExternalFields());
    }
  }

  void _switchToInApp() {
    if (_disposed || _completed || _externalSubmitting) return;
    _externalLoadEpoch++;
    unawaited(_startInAppLogin());
  }

  Future<void> _openExternalUri(Uri uri) async {
    if (!isAllowedLoginUri(uri, initial: _targetUrl)) {
      if (mounted) {
        setState(() => _externalError = '登录地址不符合安全要求，无法打开外部浏览器');
      }
      return;
    }
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && mounted) {
        setState(() => _externalError = '无法打开外部浏览器，请手动访问：$uri');
      } else if (mounted && _externalError != null) {
        setState(() => _externalError = null);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _externalError = _cleanErrorText(e));
      }
    }
  }

  Future<void> _importFromDesktopBrowser() async {
    if (_disposed || _completed) return;
    final cookie = await showModalBottomSheet<EhCookie>(
      context: context,
      builder: (_) => const BrowserImportSheet(),
    );
    if (cookie == null || _disposed || _completed || !mounted) return;
    await _completeWith<EhCookie>(cookie);
  }

  Future<void> _loadExternalFields() async {
    if (_isEh || _isGuest || _disposed || _completed) return;
    final epoch = ++_externalLoadEpoch;
    final oldCtrls = List<TextEditingController>.from(_externalCtrls.values);
    _safeSetState(() {
      _externalLoading = true;
      _externalLoaded = false;
      _externalError = null;
      _externalUrl = '';
      _externalFields = const [];
      _externalCtrls.clear();
      _externalObscure.clear();
    });
    _disposeControllersLater(oldCtrls);

    try {
      final source = widget.source!;
      final form = await VeneraLibrary.instance.webLoginForm(source);
      if (!mounted || _disposed || epoch != _externalLoadEpoch) return;
      final rawFields = form.fields;
      final rawUrl = form.url?.toString() ?? '';

      final seen = <String>{};
      final fields = [
        for (final f in rawFields)
          if (f.trim().isNotEmpty && seen.add(f.trim())) f.trim(),
      ];
      for (final f in fields) {
        _externalCtrls[f] = TextEditingController();
      }
      setState(() {
        _externalUrl = rawUrl;
        _externalFields = fields;
        _externalLoading = false;
        _externalLoaded = true;
        _externalError = null;
      });
    } catch (e) {
      if (!mounted || _disposed || epoch != _externalLoadEpoch) return;
      setState(() {
        _externalLoading = false;
        _externalLoaded = false;
        _externalError = _cleanErrorText(e);
      });
    }
  }

  Future<void> _submitExternalSession() async {
    if (_isEh || _isGuest || _externalSubmitting || _externalFields.isEmpty) {
      return;
    }
    final values = <String, String>{};
    for (final field in _externalFields) {
      final val = _externalCtrls[field]!.text.trim();
      if (val.isNotEmpty) values[field] = val;
    }
    if (values.isEmpty) {
      setState(() => _externalError = '请至少填写一项会话字段');
      return;
    }
    setState(() {
      _externalSubmitting = true;
      _externalError = null;
    });
    try {
      await VeneraLibrary.instance.loginWebSession(
        widget.source!,
        values,
        expectedUrl: _externalUrl.isEmpty ? null : _externalUrl,
      );
      if (!mounted || _disposed || _completed) return;
      await _completeWith<bool>(true);
    } catch (e, stackTrace) {
      Diagnostics.handled('login', '提交外部登录会话', e, stackTrace, sensitive: true);
      if (!mounted || _disposed || _completed) return;
      setState(() {
        _externalSubmitting = false;
        _externalError = _cleanErrorText(e);
      });
    }
  }

  bool _exitingByPop = false;

  Future<void> _handlePopInvoked(bool didPop, Object? _) async {
    if (didPop || _externalSubmitting || _exitingByPop) return;
    _exitingByPop = true;
    try {
      await Future<void>.sync(_cancelAndExit);
    } finally {
      _exitingByPop = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final androidController = _browser?.androidController;
    final showInlineWebView =
        !_isGuest &&
        _mode == _LoginMode.inApp &&
        _phase == _BrowserPhase.ready &&
        androidController != null;

    return PopScope(
      canPop: _completed,
      onPopInvokedWithResult: _handlePopInvoked,
      child: WorkspacePage(
        title: _pageTitle,
        maxWidth: showInlineWebView ? double.infinity : 840,
        actions: showInlineWebView
            ? [
                IconButton(
                  tooltip: '刷新',
                  icon: const Icon(Icons.refresh),
                  onPressed: _explicitChecking ? null : _reloadInAppBrowser,
                ),
              ]
            : const [],
        bottomNavigationBar: showInlineWebView
            ? _buildInlineBottomBar(context)
            : null,
        body: showInlineWebView
            ? _buildInlineWebViewBody(context, androidController)
            : SingleChildScrollView(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 20,
                ),
                child: Center(
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 560),
                    child: _buildPanelBody(context),
                  ),
                ),
              ),
      ),
    );
  }

  Widget _buildInlineWebViewBody(
    BuildContext context,
    WebViewController controller,
  ) {
    final accountLabel = _accountLabel;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (accountLabel != null)
          _CompactStrip(
            icon: Icons.person_outline,
            message: '目标账号：$accountLabel',
          ),
        if (_inlineNotice != null)
          _CompactStrip(
            icon: _inlineNoticeIsError
                ? Icons.error_outline
                : Icons.info_outline,
            message: _inlineNotice!,
            isError: _inlineNoticeIsError,
          )
        else if (_isEh && _hasValidEhCookie)
          _CompactStrip(
            icon: Icons.check_circle_outline,
            message: _ehStatusSummary,
            isSuccess: true,
          ),
        Expanded(
          key: ValueKey<Object>(controller),
          child: WebViewWidget(controller: controller),
        ),
      ],
    );
  }

  Widget _buildInlineBottomBar(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Material(
      color: cs.surface,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: cs.outlineVariant)),
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilledButton.icon(
                  onPressed: _explicitChecking
                      ? null
                      : () => _requestCheck(
                          sessionId: _sessionId,
                          explicit: true,
                        ),
                  icon: _explicitChecking
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.check, size: 18),
                  label: Text(_explicitChecking ? '读取中...' : '完成登录'),
                ),
                if (_isEh)
                  OutlinedButton.icon(
                    onPressed: _explicitChecking ? null : _navigateExHentai,
                    icon: const Icon(Icons.visibility_outlined, size: 18),
                    label: const Text('访问 ExHentai'),
                  ),
                TextButton.icon(
                  onPressed: _switchToExternal,
                  icon: const Icon(Icons.open_in_new, size: 17),
                  label: const Text('改用外部浏览器'),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }

  Widget _buildPanelBody(BuildContext context) {
    if (_isGuest) {
      return _buildGuestBody(context);
    }
    if (_mode == _LoginMode.external) {
      return _isEh
          ? _buildEhExternalBody(context)
          : _buildVeneraExternalBody(context);
    }
    return switch (_phase) {
      _BrowserPhase.idle || _BrowserPhase.opening => _buildOpeningBody(context),
      _BrowserPhase.ready => _buildDesktopActiveBody(context),
      _BrowserPhase.windowClosed => _buildDesktopClosedBody(context),
      _BrowserPhase.error => _buildBrowserErrorBody(context),
    };
  }

  Widget _buildGuestBody(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_accountLabel != null) ...[
          _AccountChipBanner(label: _accountLabel!),
          const SizedBox(height: 16),
        ],
        const _NoticeBanner(message: '访客模式不支持登录，请先启用或新建账号。', isError: true),
      ],
    );
  }

  Widget _buildOpeningBody(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_accountLabel != null) ...[
          _AccountChipBanner(label: _accountLabel!),
          const SizedBox(height: 16),
        ],
        Row(
          children: [
            const SizedBox(
              width: 20,
              height: 20,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                _isEh ? '正在打开应用内浏览器...' : '正在准备应用内登录页...',
                style: theme.textTheme.titleMedium,
              ),
            ),
          ],
        ),
        const SizedBox(height: 10),
        Text(
          '如长时间未响应，可直接切换到外部浏览器继续登录。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: cs.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 20),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            OutlinedButton.icon(
              onPressed: _switchToExternal,
              icon: const Icon(Icons.open_in_new, size: 17),
              label: const Text('改用外部浏览器'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildDesktopActiveBody(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_accountLabel != null) ...[
          _AccountChipBanner(label: _accountLabel!),
          const SizedBox(height: 16),
        ],
        Text('已在应用内浏览器窗口中打开登录页', style: theme.textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(
          _isEh
              ? '请在弹出的浏览器窗口中完成登录；如需 EX 权限可先点击「访问 ExHentai」，确认后再点击「完成登录」。'
              : _isOfficialWnacg
              ? '请在原站手动完成验证码与登录，回到应用点击「完成登录」进行验证。'
              : '请在弹出的浏览器窗口中完成登录。识别成功后会自动保存；若未自动完成，请点击「完成登录」重新读取。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.45,
          ),
        ),
        if (_isEh && _hasValidEhCookie) ...[
          const SizedBox(height: 14),
          _NoticeBanner(message: _ehStatusSummary, isSuccess: true),
        ],
        if (_inlineNotice != null) ...[
          const SizedBox(height: 14),
          _NoticeBanner(message: _inlineNotice!, isError: _inlineNoticeIsError),
        ],
        const SizedBox(height: 20),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            FilledButton.icon(
              onPressed: _explicitChecking
                  ? null
                  : () => _requestCheck(sessionId: _sessionId, explicit: true),
              icon: _explicitChecking
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.check, size: 18),
              label: Text(_explicitChecking ? '读取中...' : '完成登录'),
            ),
            if (_isEh)
              OutlinedButton.icon(
                onPressed: _explicitChecking ? null : _navigateExHentai,
                icon: const Icon(Icons.visibility_outlined, size: 18),
                label: const Text('访问 ExHentai'),
              ),
            OutlinedButton.icon(
              onPressed: _switchToExternal,
              icon: const Icon(Icons.open_in_new, size: 17),
              label: const Text('改用外部浏览器'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildDesktopClosedBody(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final ehReady = _isEh && _hasValidEhCookie;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_accountLabel != null) ...[
          _AccountChipBanner(label: _accountLabel!),
          const SizedBox(height: 16),
        ],
        Text(
          ehReady ? '登录窗口已关闭，已获取登录凭据' : '登录窗口已关闭',
          style: theme.textTheme.titleMedium,
        ),
        const SizedBox(height: 8),
        Text(
          ehReady
              ? (_hasEhIgneous
                    ? '已获取 E-Hentai 与 ExHentai 登录态，可直接完成导入，或重新打开窗口。'
                    : '已获取 E-Hentai 登录态，可直接完成导入，或重新打开窗口访问 ExHentai。')
              : '尚未检测到有效登录态，可重新打开应用内浏览器或改用外部浏览器。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.45,
          ),
        ),
        if (_inlineNotice != null) ...[
          const SizedBox(height: 14),
          _NoticeBanner(message: _inlineNotice!, isError: _inlineNoticeIsError),
        ],
        const SizedBox(height: 20),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            if (ehReady) ...[
              FilledButton.icon(
                onPressed: _finishWithCapturedEhCookie,
                icon: const Icon(Icons.check, size: 18),
                label: const Text('使用已获取凭据完成'),
              ),
              OutlinedButton.icon(
                onPressed: _switchToInApp,
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('重新打开窗口'),
              ),
            ] else
              FilledButton.icon(
                onPressed: _switchToInApp,
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('重新打开窗口'),
              ),
            OutlinedButton.icon(
              onPressed: _switchToExternal,
              icon: const Icon(Icons.open_in_new, size: 17),
              label: const Text('改用外部浏览器'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildBrowserErrorBody(BuildContext context) {
    final theme = Theme.of(context);
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_accountLabel != null) ...[
          _AccountChipBanner(label: _accountLabel!),
          const SizedBox(height: 16),
        ],
        Text('应用内浏览器不可用', style: theme.textTheme.titleMedium),
        const SizedBox(height: 12),
        _NoticeBanner(
          message: _browserError ?? '无法启动应用内浏览器，请重试或改用外部浏览器。',
          isError: true,
        ),
        const SizedBox(height: 20),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            FilledButton.icon(
              onPressed: _switchToExternal,
              icon: const Icon(Icons.open_in_new, size: 17),
              label: const Text('改用外部浏览器'),
            ),
            OutlinedButton.icon(
              onPressed: _switchToInApp,
              icon: const Icon(Icons.refresh, size: 18),
              label: const Text('重试应用内浏览器'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildEhExternalBody(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final canImportFromBrowser = _supportsDesktopBrowserImport;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('使用外部浏览器登录', style: theme.textTheme.titleMedium),
        const SizedBox(height: 8),
        Text(
          canImportFromBrowser
              ? '请先在外部浏览器中登录 E-Hentai，完成后可主动从已安装浏览器导入 Cookie，或返回账号表单手动粘贴。'
              : '请先在外部浏览器中登录 E-Hentai 并复制 Cookie，再返回账号表单粘贴或手动填写。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.45,
          ),
        ),
        if (_externalError != null) ...[
          const SizedBox(height: 14),
          _NoticeBanner(message: _externalError!, isError: true),
        ],
        const SizedBox(height: 20),
        Wrap(
          spacing: 10,
          runSpacing: 10,
          children: [
            FilledButton.icon(
              onPressed: () => _openExternalUri(Uri.parse(_ehForumsLoginUrl)),
              icon: const Icon(Icons.open_in_new, size: 17),
              label: const Text('打开外部浏览器登录'),
            ),
            if (canImportFromBrowser)
              OutlinedButton.icon(
                onPressed: _importFromDesktopBrowser,
                icon: const Icon(Icons.cookie_outlined, size: 18),
                label: const Text('从已安装浏览器导入 Cookie'),
              )
            else
              OutlinedButton.icon(
                onPressed: _cancelAndExit,
                icon: const Icon(Icons.assignment_return_outlined, size: 18),
                label: const Text('返回账号表单粘贴'),
              ),
            OutlinedButton.icon(
              onPressed: _switchToInApp,
              icon: const Icon(Icons.web_asset, size: 18),
              label: const Text('返回应用内浏览器'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildVeneraExternalBody(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final externalUri = _validExternalUri;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_accountLabel != null) ...[
          _AccountChipBanner(label: _accountLabel!),
          const SizedBox(height: 16),
        ],
        if (_externalLoading) ...[
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 28),
            child: Column(
              children: [
                CircularProgressIndicator(strokeWidth: 2.5),
                SizedBox(height: 12),
                Text('正在读取网页会话字段...'),
              ],
            ),
          ),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              OutlinedButton.icon(
                onPressed: _switchToInApp,
                icon: const Icon(Icons.web_asset, size: 18),
                label: const Text('返回应用内浏览器'),
              ),
            ],
          ),
        ] else if (_externalFields.isEmpty) ...[
          if (_externalError != null)
            _NoticeBanner(
              message: _externalError!,
              isError: true,
              onRetry: _loadExternalFields,
            )
          else
            Text(
              '此图源未提供可用的网页会话字段，暂无法手动导入会话。',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          const SizedBox(height: 16),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              if (externalUri != null)
                OutlinedButton.icon(
                  onPressed: () => _openExternalUri(externalUri),
                  icon: const Icon(Icons.open_in_new, size: 17),
                  label: const Text('在外部浏览器中打开原站'),
                ),
              FilledButton.icon(
                onPressed: _switchToInApp,
                icon: const Icon(Icons.web_asset, size: 18),
                label: const Text('返回应用内浏览器'),
              ),
            ],
          ),
        ] else ...[
          Text(
            _isOfficialWnacg
                ? '请先在外部浏览器中打开原站并手动完成验证码与登录，再在下方「Cookie」栏粘贴完整的 Cookie 请求头值（只填名称=值对，可用分号分隔）并保存。'
                : '请先在外部浏览器中打开原站并完成登录，再将下方要求的会话字段填入保存。',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.45,
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            children: [
              if (externalUri != null)
                OutlinedButton.icon(
                  onPressed: _externalSubmitting
                      ? null
                      : () => _openExternalUri(externalUri),
                  icon: const Icon(Icons.open_in_new, size: 17),
                  label: const Text('在外部浏览器中打开原站'),
                ),
              TextButton.icon(
                onPressed: _externalSubmitting ? null : _switchToInApp,
                icon: const Icon(Icons.web_asset, size: 18),
                label: const Text('返回应用内浏览器'),
              ),
            ],
          ),
          const SizedBox(height: 16),
          for (var i = 0; i < _externalFields.length; i++) ...[
            if (i > 0) const SizedBox(height: 14),
            FieldBodyHitBoundary(
              child: TextField(
                controller: _externalCtrls[_externalFields[i]],
                enabled: !_externalSubmitting,
                obscureText: _externalObscure[_externalFields[i]] ?? true,
                autocorrect: false,
                enableSuggestions: false,
                maxLines: 1,
                textInputAction: i == _externalFields.length - 1
                    ? TextInputAction.done
                    : TextInputAction.next,
                onSubmitted: i == _externalFields.length - 1
                    ? (_) => _submitExternalSession()
                    : null,
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  labelText: _externalFields[i],
                  hintText: _isWnacgCookieField(_externalFields[i])
                      ? 'name1=value1; name2=value2'
                      : null,
                  helperText: _isWnacgCookieField(_externalFields[i])
                      ? '填写完整 Cookie 请求头值（只填名称=值对，可用分号分隔）'
                      : null,
                  helperMaxLines: _isWnacgCookieField(_externalFields[i])
                      ? 2
                      : null,
                  suffixIcon: IconButton(
                    onPressed: _externalSubmitting
                        ? null
                        : () => setState(() {
                            final key = _externalFields[i];
                            _externalObscure[key] =
                                !(_externalObscure[key] ?? true);
                          }),
                    tooltip: (_externalObscure[_externalFields[i]] ?? true)
                        ? '显示'
                        : '隐藏',
                    icon: Icon(
                      (_externalObscure[_externalFields[i]] ?? true)
                          ? Icons.visibility_outlined
                          : Icons.visibility_off_outlined,
                      size: 18,
                    ),
                  ),
                ),
              ),
            ),
          ],
          if (_externalError != null) ...[
            const SizedBox(height: 14),
            _NoticeBanner(message: _externalError!, isError: true),
          ],
          const SizedBox(height: 20),
          Wrap(
            spacing: 10,
            runSpacing: 10,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              FilledButton(
                onPressed: _externalSubmitting ? null : _submitExternalSession,
                child: _externalSubmitting
                    ? const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          SizedBox(width: 8),
                          Text('提交中...'),
                        ],
                      )
                    : const Text('保存会话'),
              ),
            ],
          ),
        ],
      ],
    );
  }
}

class _AccountChipBanner extends StatelessWidget {
  const _AccountChipBanner({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        color: cs.secondaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          children: [
            Icon(
              Icons.person_outline,
              size: 18,
              color: cs.onSecondaryContainer,
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '目标账号：$label',
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: cs.onSecondaryContainer),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _NoticeBanner extends StatelessWidget {
  const _NoticeBanner({
    required this.message,
    this.isError = false,
    this.isSuccess = false,
    this.onRetry,
  });

  final String message;
  final bool isError;
  final bool isSuccess;
  final VoidCallback? onRetry;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final Color bg;
    final Color fg;
    final IconData icon;
    if (isError) {
      bg = cs.errorContainer;
      fg = cs.onErrorContainer;
      icon = Icons.error_outline;
    } else if (isSuccess) {
      bg = cs.primaryContainer;
      fg = cs.onPrimaryContainer;
      icon = Icons.check_circle_outline;
    } else {
      bg = cs.secondaryContainer;
      fg = cs.onSecondaryContainer;
      icon = Icons.info_outline;
    }

    return DecoratedBox(
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(icon, size: 18, color: fg),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                style: Theme.of(context).textTheme.bodyMedium
                    ?.copyWith(color: fg, height: 1.4),
              ),
            ),
            if (onRetry != null) ...[
              const SizedBox(width: 8),
              TextButton(
                onPressed: onRetry,
                style: TextButton.styleFrom(foregroundColor: fg),
                child: const Text('重试'),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _CompactStrip extends StatelessWidget {
  const _CompactStrip({
    required this.icon,
    required this.message,
    this.isError = false,
    this.isSuccess = false,
  });

  final IconData icon;
  final String message;
  final bool isError;
  final bool isSuccess;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final Color bg;
    final Color fg;
    if (isError) {
      bg = cs.errorContainer;
      fg = cs.onErrorContainer;
    } else if (isSuccess) {
      bg = cs.primaryContainer;
      fg = cs.onPrimaryContainer;
    } else {
      bg = cs.secondaryContainer;
      fg = cs.onSecondaryContainer;
    }

    return ColoredBox(
      color: bg,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
        child: Row(
          children: [
            Icon(icon, size: 16, color: fg),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                message,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall
                    ?.copyWith(color: fg),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
