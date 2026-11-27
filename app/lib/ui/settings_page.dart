/// 全局设置：目录缓存、下载并发、PDF、外观图廊、标签库、网络与日志。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';

import '../services/app_log.dart';
import '../services/cache_service.dart';
import '../services/local_folder.dart' show configuredFolderPath;
import '../services/search_tags.dart';
import '../services/venera_library.dart';
import '../state.dart';
import '../workers/coordinator_host.dart';
import 'about_page.dart';
import 'choice_field.dart';
import 'direct_source_picker.dart';
import 'field_body_hit_boundary.dart';
import 'folder_picker_page.dart';
import 'log_page.dart';
import 'theme_page.dart';
import 'workspace_page.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    this.directSourceCatalogStream,
    this.directDnsTester,
  });

  /// 可选的直连图源目录流工厂（供测试注入）；未提供时订阅
  /// [VeneraLibrary.instance.watchCatalogPreview]。
  final Stream<List<DirectSourceOption>> Function()? directSourceCatalogStream;

  /// 可选的直连 DNS 测试函数（供测试注入）；未提供时调用 [testDirectDns]。
  final Future<Duration> Function(DirectDnsProvider provider)? directDnsTester;

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _downloadDir;
  late final TextEditingController _cacheDir;
  late final TextEditingController _retry;
  late final TextEditingController _timeout;
  late final TextEditingController _jitterMin;
  late final TextEditingController _jitterMax;
  late final TextEditingController _cjkFont;
  late final TextEditingController _userAgent;
  late final TextEditingController _globalProxy;
  late bool _autoRoute;
  static const String _customDnsKey = 'custom';
  static final List<({DirectDnsProvider provider, String label})>
  _directDnsPresets = [
    (provider: DirectDnsProvider.alidns, label: '阿里公共 DNS（默认）'),
    (provider: DirectDnsProvider.dnspod, label: '腾讯 DNSPod'),
    (provider: DirectDnsProvider.dns360, label: '360 安全 DNS'),
    (provider: DirectDnsProvider.adguard, label: 'AdGuard DNS（无过滤）'),
    (provider: DirectDnsProvider.cloudflare, label: 'Cloudflare'),
    (provider: DirectDnsProvider.google, label: 'Google'),
    (provider: DirectDnsProvider.controlD, label: 'Control D（无过滤）'),
    (provider: DirectDnsProvider.openDns, label: 'Cisco OpenDNS（标准）'),
    (provider: DirectDnsProvider.wikimedia, label: 'Wikimedia DNS'),
    (provider: DirectDnsProvider.cleanBrowsing, label: 'CleanBrowsing（安全过滤）'),
  ];

  late bool _sourceDirectEnabled;
  late bool _ehViewerDirect;
  late List<String> _directSourceUrls;
  late String _directDnsKey;
  late String _persistedDirectDnsKey;
  DirectDnsProvider? _savedCustomDns;
  late final TextEditingController _customDnsUrl;
  late final TextEditingController _customDnsBootstrapIps;
  bool _customDnsUrlTouched = false;
  bool _showCustomDnsErrors = false;
  bool _suppressCustomDnsDraftChange = false;
  int _dnsTestGeneration = 0;
  bool _dnsTestInProgress = false;
  ({bool ok, String message})? _dnsTestResult;
  late final ValueNotifier<DirectSourceCatalogState> _catalogState;
  StreamSubscription<List<DirectSourceOption>>? _catalogSub;
  late bool _preferJapaneseTitle;
  late int _tagDbAutoHours;
  String? _tagDbVersion;
  DateTime? _tagDbUpdatedAt;
  bool _tagDbLoading = false;
  late int _maxConcurrency;
  late int _directConcurrency;
  late int _packConcurrency;
  late bool _clearCacheOnExit;
  late double _jpegQuality;
  late bool _normalizeImageSize;
  late bool _pdfEncryption;
  late String _logLevel;
  late String _savedDraft;
  bool _allowPop = false;
  bool _promptingUnsavedChanges = false;

  @override
  void initState() {
    super.initState();
    final s = Config.load().settings;
    _downloadDir = TextEditingController(text: s.downloadDir ?? '');
    _cacheDir = TextEditingController(text: s.cacheDir ?? '');
    _retry = TextEditingController(text: '${s.retry}');
    _timeout = TextEditingController(text: '${s.timeoutSeconds}');
    final delayJitter = s.normalizedDelayJitter;
    _jitterMin = TextEditingController(
      text: _formatIntervalSeconds(delayJitter.first),
    );
    _jitterMax = TextEditingController(
      text: _formatIntervalSeconds(delayJitter.last),
    );
    _cjkFont = TextEditingController(text: s.cjkFont ?? '');
    _userAgent = TextEditingController(text: s.userAgent ?? '');
    _globalProxy = TextEditingController(text: s.globalProxy ?? '');
    _autoRoute = s.autoRoute;
    _sourceDirectEnabled = s.sourceDirectEnabled;
    _ehViewerDirect = s.ehViewerDirect;
    _directSourceUrls = normalizeDirectSourceUrls(s.directSourceUrls);
    _directDnsKey = _dnsKeyFor(s.directDns);
    _persistedDirectDnsKey = _directDnsKey;
    final initialCustomDns = s.directDns.isCustom
        ? s.directDns
        : s.savedCustomDns;
    _savedCustomDns = initialCustomDns;
    _customDnsUrl = TextEditingController(text: initialCustomDns?.url ?? '');
    _customDnsBootstrapIps = TextEditingController(
      text: initialCustomDns == null
          ? ''
          : initialCustomDns.bootstrapIps.join(', '),
    );
    _catalogState = ValueNotifier<DirectSourceCatalogState>(
      const DirectSourceCatalogState(),
    );
    _preferJapaneseTitle = s.preferJapaneseTitle;
    _tagDbAutoHours = s.tagDbAutoUpdateHours;
    _maxConcurrency = s.maxConcurrency;
    _directConcurrency = s.directConcurrency;
    _packConcurrency = s.packConcurrency;
    _clearCacheOnExit = s.clearCacheOnExit;
    _jpegQuality = s.jpegQuality.toDouble();
    _normalizeImageSize = s.normalizeImageSize;
    _pdfEncryption = s.pdfEncryption;
    _logLevel = s.logLevel;
    _savedDraft = _draftSnapshot();
    if (_sourceDirectEnabled) {
      _ensureCatalogSubscribed();
    }
    for (final controller in [
      _downloadDir,
      _cacheDir,
      _retry,
      _timeout,
      _jitterMin,
      _jitterMax,
      _cjkFont,
      _userAgent,
      _globalProxy,
    ]) {
      controller.addListener(_onDraftChanged);
    }
    _customDnsUrl.addListener(_onCustomDnsUrlChanged);
    _customDnsBootstrapIps.addListener(_onCustomDnsBootstrapIpsChanged);
    // 异步载入本地 EhTagTranslation 版本(设置页展示)
    TagDb.loadOrNull(Config.dataDirPath).then((db) {
      if (!mounted) return;
      setState(() {
        _tagDbVersion = db?.version;
        _tagDbUpdatedAt = db?.updatedAt;
      });
    });
  }

  @override
  void dispose() {
    _dnsTestGeneration++;
    _catalogSub?.cancel();
    _catalogState.dispose();
    _downloadDir.dispose();
    _cacheDir.dispose();
    _retry.dispose();
    _timeout.dispose();
    _jitterMin.dispose();
    _jitterMax.dispose();
    _cjkFont.dispose();
    _userAgent.dispose();
    _globalProxy.dispose();
    _customDnsUrl.dispose();
    _customDnsBootstrapIps.dispose();
    super.dispose();
  }

  void _onDraftChanged() {
    if (mounted) setState(() {});
  }

  bool get _isCustomDnsSelected => _directDnsKey == _customDnsKey;

  static DirectDnsProvider? _presetByKey(String key) {
    for (final entry in _directDnsPresets) {
      if (entry.provider.name == key) return entry.provider;
    }
    return null;
  }

  static String _dnsKeyFor(DirectDnsProvider provider) {
    if (provider.isCustom) return _customDnsKey;
    return _presetByKey(provider.name)?.name ?? DirectDnsProvider.alidns.name;
  }

  void _invalidateDnsTest() {
    _dnsTestGeneration++;
    _dnsTestInProgress = false;
    _dnsTestResult = null;
  }

  void _onCustomDnsUrlChanged() {
    if (_suppressCustomDnsDraftChange) return;
    _customDnsUrlTouched = true;
    if (_dnsTestInProgress || _dnsTestResult != null) {
      _invalidateDnsTest();
    }
    if (mounted) setState(() {});
  }

  void _onCustomDnsBootstrapIpsChanged() {
    if (_suppressCustomDnsDraftChange) return;
    if (_dnsTestInProgress || _dnsTestResult != null) {
      _invalidateDnsTest();
    }
    if (mounted) setState(() {});
  }

  void _onDirectDnsChanged(String? value) {
    final nextKey = value ?? DirectDnsProvider.alidns.name;
    if (nextKey == _directDnsKey) return;
    setState(() {
      _directDnsKey = nextKey;
      _invalidateDnsTest();
      if (!_isCustomDnsSelected) {
        _showCustomDnsErrors = false;
      }
    });
  }

  static String _trimText(String? raw) => raw?.trim() ?? '';

  static List<DirectSourceOption> _mapVeneraSources(
    List<VeneraSource> sources,
  ) {
    final result = <DirectSourceOption>[];
    final seen = <String>{};
    for (final source in sources) {
      final url = _trimText(source.identityUrl);
      if (url.isEmpty || !seen.add(url)) continue;
      final name = _trimText(source.name);
      final key = _trimText(source.key);
      result.add(
        DirectSourceOption(
          identityUrl: url,
          name: name.isNotEmpty ? name : (key.isNotEmpty ? key : url),
          key: key,
        ),
      );
    }
    return result;
  }

  void _ensureCatalogSubscribed() {
    if (_catalogSub != null) return;
    _catalogState.value = DirectSourceCatalogState(
      sources: _catalogState.value.sources,
      loading: true,
    );
    try {
      final stream = widget.directSourceCatalogStream != null
          ? widget.directSourceCatalogStream!()
          : VeneraLibrary.instance.watchCatalogPreview().map(_mapVeneraSources);
      _catalogSub = stream.listen(
        (sources) {
          if (!mounted) return;
          final nextSources = List<DirectSourceOption>.unmodifiable(sources);
          _catalogState.value = DirectSourceCatalogState(
            sources: nextSources,
            loading: _catalogState.value.loading && nextSources.isEmpty,
          );
        },
        onError: (Object error, StackTrace stackTrace) {
          Diagnostics.handled('settings', '加载直连图源列表', error, stackTrace);
          if (!mounted) return;
          _catalogState.value = DirectSourceCatalogState(
            sources: _catalogState.value.sources,
            loading: false,
            error: error,
          );
        },
        onDone: () {
          if (!mounted) return;
          if (_catalogState.value.loading) {
            _catalogState.value = DirectSourceCatalogState(
              sources: _catalogState.value.sources,
              loading: false,
              error: _catalogState.value.error,
            );
          }
        },
      );
    } catch (error, stackTrace) {
      Diagnostics.handled('settings', '订阅直连图源列表', error, stackTrace);
      _catalogState.value = DirectSourceCatalogState(
        sources: _catalogState.value.sources,
        loading: false,
        error: error,
      );
    }
  }

  void _retryCatalogSubscription() {
    _catalogSub?.cancel();
    _catalogSub = null;
    _ensureCatalogSubscribed();
  }

  void _toggleSourceDirect(bool enabled) {
    if (enabled) {
      _ensureCatalogSubscribed();
    }
    setState(() {
      _sourceDirectEnabled = enabled;
      _invalidateDnsTest();
      if (!enabled) {
        _showCustomDnsErrors = false;
      }
    });
  }

  Future<void> _openDirectSourcePicker() async {
    _ensureCatalogSubscribed();
    final selected = await showDirectSourcePicker(
      context,
      initialSelectedUrls: _directSourceUrls,
      catalogListenable: _catalogState,
      onRetry: _retryCatalogSubscription,
    );
    if (!mounted || selected == null) return;
    setState(() {
      _directSourceUrls = normalizeDirectSourceUrls(selected);
    });
  }

  String _directSourcesSummary(DirectSourceCatalogState catalog) {
    if (_directSourceUrls.isEmpty) {
      return '未选择图源（请至少选择 1 个）';
    }
    final byUrl = <String, DirectSourceOption>{
      for (final source in catalog.sources) source.identityUrl: source,
    };
    final labels = <String>[];
    var offlineCount = 0;
    for (final url in _directSourceUrls) {
      final matched = byUrl[url];
      if (matched != null) {
        labels.add(matched.name);
      } else {
        if (!catalog.loading) offlineCount++;
        labels.add(fallbackDirectSourceLabel(url));
      }
    }
    final preview = labels.length <= 3
        ? labels.join('、')
        : '${labels.take(3).join('、')} 等';
    final offlineNote = offlineCount > 0 ? '（含 $offlineCount 个未在当前目录）' : '';
    return '已选 ${_directSourceUrls.length} 个$offlineNote：$preview';
  }

  static List<String> _parseBootstrapIps(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return const [];
    return trimmed
        .split(RegExp(r'[\s,，]+'))
        .where((part) => part.isNotEmpty)
        .toList(growable: false);
  }

  static String _describeCustomDnsUrlError(String rawUrl) {
    final uri = Uri.tryParse(rawUrl);
    if (uri == null || uri.scheme.toLowerCase() != 'https') {
      return '请使用 https:// 开头的 DoH 地址';
    }
    if (uri.userInfo.isNotEmpty) {
      return 'DoH 地址不能包含用户名或密码';
    }
    if (uri.host.isEmpty) {
      return '请输入有效的 DoH 主机地址';
    }
    if (uri.hasFragment) {
      return 'DoH 地址不能包含 # 片段标识';
    }
    return '请输入有效的 HTTPS DoH 地址';
  }

  static String _describeBootstrapIpsError(List<String> ips) {
    for (final ip in ips) {
      if (InternetAddress.tryParse(ip) == null) {
        return '请输入有效的 IPv4 或 IPv6 地址，多个地址用空格或逗号分隔';
      }
    }
    return '引导 IP 无效，请检查所填 IPv4 或 IPv6 地址';
  }

  ({DirectDnsProvider? provider, String? urlError, String? ipsError})
  _evaluateCustomDns({
    bool requireUrl = false,
    String? rawUrlOverride,
    String? rawIpsOverride,
  }) {
    final rawUrl = (rawUrlOverride ?? _customDnsUrl.text).trim();
    final rawIps = _parseBootstrapIps(
      rawIpsOverride ?? _customDnsBootstrapIps.text,
    );
    String? urlError;
    String? ipsError;
    DirectDnsProvider? urlOnlyProvider;

    if (rawUrl.isEmpty) {
      if (requireUrl) {
        urlError = '请输入 HTTPS DoH 地址';
      }
    } else {
      try {
        urlOnlyProvider = DirectDnsProvider.custom(rawUrl);
      } on FormatException {
        urlError = _describeCustomDnsUrlError(rawUrl);
      }
    }

    if (rawIps.isNotEmpty) {
      if (urlOnlyProvider != null) {
        try {
          final full = DirectDnsProvider.custom(rawUrl, bootstrapIps: rawIps);
          return (provider: full, urlError: null, ipsError: null);
        } on FormatException {
          ipsError = _describeBootstrapIpsError(rawIps);
          return (provider: null, urlError: null, ipsError: ipsError);
        }
      }
      try {
        DirectDnsProvider.custom(
          'https://dns.example/dns-query',
          bootstrapIps: rawIps,
        );
      } on FormatException {
        ipsError = _describeBootstrapIpsError(rawIps);
      }
      return (provider: null, urlError: urlError, ipsError: ipsError);
    }

    return (provider: urlOnlyProvider, urlError: urlError, ipsError: null);
  }

  static String _sanitizeDnsTestError(Object error) {
    var text = error.toString();
    text = text
        .replaceAll(RegExp(r'[\r\n\t]+'), ' ')
        .replaceAll(RegExp(r'[\x00-\x1F\x7F]'), '')
        .trim();
    text = text.replaceAllMapped(
      RegExp(
        r'([a-zA-Z][a-zA-Z0-9+.-]*://)(?:[^\s/?#]*@)?([^\s/?#]*)([^\s?#]*)(?:\?[^\s#]*)?(?:#[^\s]*)?',
      ),
      (match) => '${match.group(1)}${match.group(2)}${match.group(3)}',
    );
    text = text.replaceAllMapped(
      RegExp(
        r'\b(Bearer|Basic)\s+[A-Za-z0-9\-._~+/=]+',
        caseSensitive: false,
      ),
      (match) => '${match.group(1)} [已隐藏]',
    );
    text = text.replaceAllMapped(
      RegExp(
        r'\b(password|passwd|pwd|secret|token|api[_-]?key|authorization)\s*[:=]\s*[^\s,;]+',
        caseSensitive: false,
      ),
      (match) => '${match.group(1)}=[已隐藏]',
    );
    text = text
        .replaceFirst(
          RegExp(
            r'^(?:Exception|StateError|FormatException|HttpException|SocketException|TlsException|HandshakeException|TimeoutException)\s*:\s*',
          ),
          '',
        )
        .replaceAll(RegExp(r'\s{2,}'), ' ')
        .trim();
    if (text.isEmpty) return 'DNS 请求失败';
    const maxLen = 160;
    if (text.length > maxLen) {
      return '${text.substring(0, maxLen)}...';
    }
    return text;
  }

  Future<void> _testDirectDns() async {
    if (_dnsTestInProgress) return;
    final DirectDnsProvider? provider;
    if (_isCustomDnsSelected) {
      final eval = _evaluateCustomDns(requireUrl: true);
      provider = eval.provider;
      if (provider == null) {
        setState(() {
          _showCustomDnsErrors = true;
          _invalidateDnsTest();
        });
        return;
      }
    } else {
      provider = _presetByKey(_directDnsKey) ?? DirectDnsProvider.alidns;
    }

    final generation = ++_dnsTestGeneration;
    setState(() {
      _dnsTestInProgress = true;
      _dnsTestResult = null;
    });

    try {
      final tester = widget.directDnsTester ?? testDirectDns;
      final elapsed = await tester(provider);
      if (!mounted || generation != _dnsTestGeneration) return;
      final ms = elapsed.inMilliseconds < 0 ? 0 : elapsed.inMilliseconds;
      setState(() {
        _dnsTestInProgress = false;
        _dnsTestResult = (ok: true, message: '测试通过 · $ms ms');
      });
    } catch (error, stackTrace) {
      if (!mounted || generation != _dnsTestGeneration) return;
      final reason = _sanitizeDnsTestError(error);
      Diagnostics.handled(
        'settings',
        '测试直连 DNS',
        reason,
        stackTrace,
        sensitive: true,
      );
      setState(() {
        _dnsTestInProgress = false;
        _dnsTestResult = (ok: false, message: '测试失败 · $reason');
      });
    }
  }

  String _draftSnapshot({
    String? jitterMin,
    String? jitterMax,
    String? customDnsUrl,
    String? customDnsBootstrapIps,
    DirectDnsProvider? savedCustomDns,
    bool overrideSavedCustomDns = false,
    String? persistedDirectDnsKey,
  }) {
    final effectiveUrlText = customDnsUrl ?? _customDnsUrl.text;
    final effectiveIpsText =
        customDnsBootstrapIps ?? _customDnsBootstrapIps.text;
    final effectiveSavedCustomBase = overrideSavedCustomDns
        ? savedCustomDns
        : _savedCustomDns;
    final customEval = _evaluateCustomDns(
      rawUrlOverride: effectiveUrlText,
      rawIpsOverride: effectiveIpsText,
    );
    final effectiveSavedCustom =
        customEval.provider ?? effectiveSavedCustomBase;
    final fallbackPersistedKey =
        persistedDirectDnsKey ?? _persistedDirectDnsKey;
    final effectiveDirectDnsKey =
        !_sourceDirectEnabled &&
            _isCustomDnsSelected &&
            customEval.provider == null
        ? fallbackPersistedKey
        : _directDnsKey;
    return jsonEncode({
      'downloadDir': _downloadDir.text,
      'cacheDir': _cacheDir.text,
      'retry': _retry.text,
      'timeout': _timeout.text,
      'jitterMin': jitterMin ?? _jitterMin.text,
      'jitterMax': jitterMax ?? _jitterMax.text,
      'cjkFont': _cjkFont.text,
      'userAgent': _userAgent.text,
      'globalProxy': _globalProxy.text,
      'autoRoute': _autoRoute,
      'sourceDirectEnabled': _sourceDirectEnabled,
      'ehViewerDirect': _ehViewerDirect,
      'directSourceUrls': List<String>.of(_directSourceUrls)..sort(),
      'directDns': effectiveDirectDnsKey,
      if (_sourceDirectEnabled && _isCustomDnsSelected) ...{
        'customDnsUrl': effectiveUrlText,
        'customDnsBootstrapIps': effectiveIpsText,
      } else ...{
        'savedCustomDnsUrl': effectiveSavedCustom?.url,
        'savedCustomDnsBootstrapIps': effectiveSavedCustom?.bootstrapIps,
      },
      'preferJapaneseTitle': _preferJapaneseTitle,
      'tagDbAutoHours': _tagDbAutoHours,
      'maxConcurrency': _maxConcurrency,
      'directConcurrency': _directConcurrency,
      'packConcurrency': _packConcurrency,
      'clearCacheOnExit': _clearCacheOnExit,
      'jpegQuality': _jpegQuality,
      'normalizeImageSize': _normalizeImageSize,
      'pdfEncryption': _pdfEncryption,
      'logLevel': _logLevel,
    });
  }

  bool get _hasUnsavedChanges => _draftSnapshot() != _savedDraft;

  String? _retryError() {
    final text = _retry.text.trim();
    if (text.isEmpty) return null;
    final value = int.tryParse(text);
    if (value == null || value < 1 || value > 10) {
      return '请输入 1–10 的整数（保存时自动校正）';
    }
    return null;
  }

  String? _timeoutError() {
    final text = _timeout.text.trim();
    if (text.isEmpty) return null;
    final value = int.tryParse(text);
    if (value == null || value < 1 || value > 600) {
      return '请输入 1–600 的整数（保存时自动校正）';
    }
    return null;
  }

  String _formatIntervalSeconds(double value) {
    final normalized = value == 0 ? 0.0 : value;
    final text = normalized.toString();
    return text.endsWith('.0') ? text.substring(0, text.length - 2) : text;
  }

  ({double? value, String? error}) _parseIntervalEndpoint(String raw) {
    final text = raw.trim();
    if (text.isEmpty) return (value: null, error: null);
    final value = double.tryParse(text);
    if (value == null) {
      return (value: null, error: '请输入数字');
    }
    if (!value.isFinite) {
      return (value: null, error: '请输入有限数字');
    }
    if (value < 0) {
      return (value: null, error: '不能小于 0');
    }
    return (value: value == 0 ? 0.0 : value, error: null);
  }

  ({double? min, double? max, String? minError, String? maxError})
  _evaluateRequestInterval() {
    final minParsed = _parseIntervalEndpoint(_jitterMin.text);
    final maxParsed = _parseIntervalEndpoint(_jitterMax.text);
    final min = minParsed.value;
    final max = maxParsed.value;
    var minError = minParsed.error;
    var maxError = maxParsed.error;
    if (minError == null &&
        maxError == null &&
        min != null &&
        max != null &&
        min > max) {
      minError = '不能大于最长间隔';
      maxError = '不能小于最短间隔';
    }
    return (min: min, max: max, minError: minError, maxError: maxError);
  }

  String? _proxyError() {
    final text = _globalProxy.text.trim();
    if (text.isEmpty) return null;
    final uri = Uri.tryParse(text);
    const allowedSchemes = {'http', 'https', 'socks5', 'socks5h'};
    if (uri == null ||
        !allowedSchemes.contains(uri.scheme.toLowerCase()) ||
        uri.host.isEmpty) {
      return '请使用 http://、https:// 或 socks5:// 代理地址';
    }
    return null;
  }

  Future<bool> _save({bool showSuccess = true}) async {
    final interval = _evaluateRequestInterval();
    if (interval.minError != null || interval.maxError != null) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('请先修正请求间隔范围后再保存')));
      }
      return false;
    }
    if (_sourceDirectEnabled && _directSourceUrls.isEmpty) {
      if (mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: const Text('已开启图源直连，请至少选择一个直连图源'),
              action: SnackBarAction(
                label: '选择图源',
                onPressed: () {
                  if (mounted) _openDirectSourcePicker();
                },
              ),
            ),
          );
      }
      return false;
    }
    final customDnsEval = _evaluateCustomDns(
      requireUrl: _sourceDirectEnabled && _isCustomDnsSelected,
    );
    if (_sourceDirectEnabled &&
        _isCustomDnsSelected &&
        customDnsEval.provider == null) {
      if (mounted) {
        setState(() => _showCustomDnsErrors = true);
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            const SnackBar(content: Text('请先修正自定义 DNS 配置后再保存')),
          );
      }
      return false;
    }
    final intervalMin = interval.min;
    final intervalMax = interval.max;
    final submittedMinText = _jitterMin.text;
    final submittedMaxText = _jitterMax.text;
    final submittedCustomUrl = _customDnsUrl.text;
    final submittedCustomIps = _customDnsBootstrapIps.text;
    final shouldNormalizeInterval = intervalMin == null || intervalMax == null;
    try {
      final cfg = Config.load();
      final s = cfg.settings;
      final validCustomFromDraft = customDnsEval.provider;
      final resolvedSavedCustom =
          validCustomFromDraft ?? _savedCustomDns ?? s.savedCustomDns;
      final DirectDnsProvider resolvedDirectDns;
      if (_isCustomDnsSelected) {
        resolvedDirectDns = validCustomFromDraft ?? s.directDns;
      } else {
        resolvedDirectDns =
            _presetByKey(_directDnsKey) ?? DirectDnsProvider.alidns;
      }
      final updated = AppSettings(
        processing: s.processing,
        downloadDir: configuredFolderPath(_downloadDir.text),
        cacheDir: configuredFolderPath(_cacheDir.text),
        maxConcurrency: _maxConcurrency,
        packConcurrency: _packConcurrency,
        retry: (int.tryParse(_retry.text) ?? s.retry).clamp(1, 10),
        timeoutSeconds: (int.tryParse(_timeout.text) ?? s.timeoutSeconds).clamp(
          1,
          600,
        ),
        // 归档来源与并发已移至主页配置，此处透传最新配置以兼容旧数据与 CLI。
        archiveSource: s.archiveSource,
        archiveDltype: s.archiveDltype,
        archiveConcurrency: s.archiveConcurrency,
        directConcurrency: _directConcurrency,
        delayJitter: AppSettings.normalizeDelayJitter([
          ?intervalMin,
          ?intervalMax,
        ]),
        // 旧字段仅为配置兼容；生成封面页已统一由首页任务配置控制。
        pdfCover: s.pdfCover,
        jpegQuality: _jpegQuality.round(),
        normalizeImageSize: _normalizeImageSize,
        pdfEncryption: _pdfEncryption,
        cjkFont: _cjkFont.text.trim().isEmpty ? null : _cjkFont.text.trim(),
        userAgent: _userAgent.text.trim().isEmpty
            ? null
            : _userAgent.text.trim(),
        globalProxy: _globalProxy.text.trim().isEmpty
            ? null
            : _globalProxy.text.trim(),
        sourceDirectEnabled: _sourceDirectEnabled,
        ehViewerDirect: _ehViewerDirect,
        directSourceUrls: List<String>.unmodifiable(_directSourceUrls),
        directDns: resolvedDirectDns,
        savedCustomDns: resolvedSavedCustom,
        // 域名前置已从产品设置中移除；保存时关闭历史配置，避免隐藏开关
        // 继续影响网络行为。
        domainFronting: false,
        preferJapaneseTitle: _preferJapaneseTitle,
        autoRoute: _autoRoute,
        tagDbAutoUpdateHours: _tagDbAutoHours,
        enablePreview: s.enablePreview,
        themeMode: s.themeMode,
        dynamicColor: s.dynamicColor,
        themeSeedColor: s.themeSeedColor,
        logLevel: _logLevel,
        clearCacheOnExit: _clearCacheOnExit,
      );
      final savedJitter = shouldNormalizeInterval
          ? updated.normalizedDelayJitter
          : null;
      final plannedMinText = savedJitter != null
          ? _formatIntervalSeconds(savedJitter.first)
          : submittedMinText;
      final plannedMaxText = savedJitter != null
          ? _formatIntervalSeconds(savedJitter.last)
          : submittedMaxText;
      final plannedCustomUrl = validCustomFromDraft != null
          ? validCustomFromDraft.url
          : submittedCustomUrl;
      final plannedCustomIps = validCustomFromDraft != null
          ? validCustomFromDraft.bootstrapIps.join(', ')
          : submittedCustomIps;
      final persistedDnsKey = _dnsKeyFor(resolvedDirectDns);
      final submittedDraft = _draftSnapshot(
        jitterMin: plannedMinText,
        jitterMax: plannedMaxText,
        customDnsUrl: plannedCustomUrl,
        customDnsBootstrapIps: plannedCustomIps,
        savedCustomDns: resolvedSavedCustom,
        overrideSavedCustomDns: true,
        persistedDirectDnsKey: persistedDnsKey,
      );
      await Config(
        accounts: cfg.accounts,
        aahKeys: cfg.aahKeys,
        settings: updated,
      ).save();
      CoordinatorHost.instance.reloadConfig();
      AppLog.instance.setMinimumLevel(updated.logLevel);
      if (mounted) {
        if (shouldNormalizeInterval &&
            _jitterMin.text == submittedMinText &&
            _jitterMax.text == submittedMaxText) {
          if (_jitterMin.text != plannedMinText) {
            _jitterMin.text = plannedMinText;
          }
          if (_jitterMax.text != plannedMaxText) {
            _jitterMax.text = plannedMaxText;
          }
        }
        if (validCustomFromDraft != null &&
            _customDnsUrl.text == submittedCustomUrl &&
            _customDnsBootstrapIps.text == submittedCustomIps) {
          _suppressCustomDnsDraftChange = true;
          try {
            if (_customDnsUrl.text != plannedCustomUrl) {
              _customDnsUrl.text = plannedCustomUrl;
            }
            if (_customDnsBootstrapIps.text != plannedCustomIps) {
              _customDnsBootstrapIps.text = plannedCustomIps;
            }
          } finally {
            _suppressCustomDnsDraftChange = false;
          }
        }
        setState(() {
          _savedCustomDns = resolvedSavedCustom;
          _persistedDirectDnsKey = persistedDnsKey;
          _savedDraft = submittedDraft;
        });
        if (showSuccess) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('设置已保存')));
        }
      }
      return true;
    } catch (e, stackTrace) {
      Diagnostics.handled('settings', '保存应用设置', e, stackTrace, sensitive: true);
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存设置失败: $e')));
      }
      return false;
    }
  }

  Future<void> _onPopInvoked(bool didPop, Object? result) async {
    if (didPop || _allowPop || _promptingUnsavedChanges) return;
    _promptingUnsavedChanges = true;
    _UnsavedChoice? choice;
    try {
      choice = await showDialog<_UnsavedChoice>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('保存设置？'),
          content: const Text('设置已修改但尚未保存。离开前要保存这些更改吗？'),
          actions: [
            TextButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, _UnsavedChoice.cancel),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, _UnsavedChoice.discard),
              child: const Text('不保存'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, _UnsavedChoice.save),
              child: const Text('保存并退出'),
            ),
          ],
        ),
      );
    } finally {
      _promptingUnsavedChanges = false;
    }
    if (!mounted || choice == null || choice == _UnsavedChoice.cancel) return;
    if (choice == _UnsavedChoice.save) {
      final saved = await _save(showSuccess: false);
      if (!mounted || !saved || _hasUnsavedChanges) return;
    }
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop(result);
    });
  }

  /// 打开目录选择器（Android 默认进入应用内全屏路径选择页并保留系统
  /// 目录入口，桌面直接调用系统目录选择器）。未设置路径时以当前默认路径
  /// 作为初始目录。
  Future<void> _pickDir(
    TextEditingController ctrl, {
    String? defaultPath,
  }) async {
    try {
      final current = configuredFolderPath(ctrl.text);
      String? initial;
      if (current != null && Directory(current).existsSync()) {
        initial = current;
      } else if (defaultPath != null &&
          defaultPath.isNotEmpty &&
          Directory(defaultPath).existsSync()) {
        initial = defaultPath;
      }
      final dir = await chooseFolder(
        context,
        images: false,
        initialDirectory: initial,
      );
      if (!mounted) return;
      if (dir != null && dir.trim().isNotEmpty) {
        setState(() => ctrl.text = dir);
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('目录选择器不可用：$e')));
      }
    }
  }

  String _themeSummary() {
    final settings = Config.load().settings;
    final mode = switch (settings.themeMode) {
      'light' => '日间',
      'dark' => '夜间',
      _ => '跟随系统',
    };
    return settings.dynamicColor ? '$mode · 动态取色' : '$mode · 自定义颜色';
  }

  @override
  Widget build(BuildContext context) {
    return PopScope<Object?>(
      canPop: _allowPop || !_hasUnsavedChanges,
      onPopInvokedWithResult: _onPopInvoked,
      child: _buildWorkspace(context),
    );
  }

  Widget _buildWorkspace(BuildContext context) {
    final defaults = Config();
    final packCap = effectivePdfPackConcurrency(16).clamp(1, 16).toInt();
    final packVal = effectivePdfPackConcurrency(_packConcurrency)
        .clamp(1, packCap)
        .toInt();
    final canEditPack = packCap > 1;
    final sectionGap = SizedBox(
      height: MediaQuery.sizeOf(context).width < 420 ? 14 : 16,
    );

    return WorkspacePage(
      title: '设置',
      actions: [
        Padding(
          padding: const EdgeInsetsDirectional.only(end: 4),
          child: Tooltip(
            message: '保存',
            excludeFromSemantics: true,
            child: TextButton.icon(
              onPressed: _hasUnsavedChanges ? _save : null,
              icon: const Icon(Icons.save_outlined, size: 18),
              label: const Text('保存'),
            ),
          ),
        ),
      ],
      body: ListView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: WorkspacePage.pagePadding(context),
        children: [
          WorkspaceSection(
            title: '目录与缓存',
            children: [
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildDirectoryField(
                    controller: _downloadDir,
                    label: '输出目录',
                    defaultPath: defaults.downloadDir,
                  ),
                  const SizedBox(height: 14),
                  _buildDirectoryField(
                    controller: _cacheDir,
                    label: '缓存目录',
                    defaultPath: defaults.cacheRootDir,
                  ),
                ],
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('转换完成后清除缓存'),
                subtitle: const Text('逐项清理，保留导出文件和未完成任务'),
                value: _clearCacheOnExit,
                onChanged: (value) => setState(() => _clearCacheOnExit = value),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.cleaning_services_outlined),
                title: const Text('清除下载缓存'),
                subtitle: const Text('保留任务和导出文件'),
                trailing: const Icon(Icons.chevron_right),
                onTap: _clearCache,
              ),
            ],
          ),
          WorkspaceSection(
            title: '下载与并发',
            children: [
              _buildResponsivePair(
                breakpoint: 620,
                spacing: 24,
                stackedSeparator: sectionGap,
                first: _buildSliderControl(
                  label: '同时下载任务：$_maxConcurrency',
                  min: 1,
                  max: 16,
                  divisions: 15,
                  value: _maxConcurrency.toDouble(),
                  valueLabel: '$_maxConcurrency',
                  onChanged: (v) => setState(() => _maxConcurrency = v.round()),
                ),
                second: _buildSliderControl(
                  label: packCap < 16
                      ? '同时封装任务：$packVal（当前设备上限 $packCap）'
                      : '同时封装任务：$packVal',
                  min: 1,
                  max: packCap.toDouble(),
                  divisions: canEditPack ? packCap - 1 : null,
                  value: packVal.toDouble(),
                  valueLabel: '$packVal',
                  onChanged: canEditPack
                      ? (v) => setState(() => _packConcurrency = v.round())
                      : null,
                ),
              ),
              _buildSliderControl(
                label: '单任务图片并发：$_directConcurrency',
                min: 1,
                max: 16,
                divisions: 15,
                value: _directConcurrency.toDouble(),
                valueLabel: '$_directConcurrency',
                onChanged: (v) =>
                    setState(() => _directConcurrency = v.round()),
                note: '官方 ehentai 直下与其余 Venera 图源图片下载共用此设置；有状态的图源钩子会顺序处理。',
              ),
            ],
          ),
          WorkspaceSection(
            title: 'PDF 输出',
            children: [
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('统一图片尺寸'),
                subtitle: const Text('按画廊主流尺寸等比例规范化'),
                value: _normalizeImageSize,
                onChanged: (value) =>
                    setState(() => _normalizeImageSize = value),
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('PDF 加密'),
                subtitle: const Text('合成前设置密码，仅对 PDF 生效'),
                value: _pdfEncryption,
                onChanged: (value) => setState(() => _pdfEncryption = value),
              ),
              _buildSliderControl(
                label: 'JPEG 质量：${_jpegQuality.round()}',
                min: 60,
                max: 100,
                divisions: 40,
                value: _jpegQuality,
                valueLabel: '${_jpegQuality.round()}',
                onChanged: (v) => setState(() => _jpegQuality = v),
              ),
              TextField(
                controller: _cjkFont,
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.done,
                decoration: const InputDecoration(labelText: '中文字体（可选）'),
              ),
            ],
          ),
          WorkspaceSection(
            title: '外观与图廊',
            children: [
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.palette_outlined),
                title: const Text('主题'),
                subtitle: Text(_themeSummary()),
                trailing: const Icon(Icons.chevron_right),
                onTap: () async {
                  await Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => const ThemePage()),
                  );
                  if (mounted) setState(() {});
                },
              ),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('优先显示日语标题'),
                subtitle: const Text('无日语标题时显示默认标题'),
                value: _preferJapaneseTitle,
                onChanged: (v) => setState(() => _preferJapaneseTitle = v),
              ),
              // 转前预览开关已移除:预览/确认由首页「确认后开始」单独控制
              // (与设置侧不再重复;保留历史配置字段兼容旧 config.json)
            ],
          ),
          WorkspaceSection(
            title: '标签翻译',
            children: [
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _tagDbLoading
                      ? '更新中...'
                      : _tagDbVersion == null
                      ? '未安装 · 使用时自动下载'
                      : '版本 $_tagDbVersion',
                ),
                subtitle: _tagDbUpdatedAt == null
                    ? const Text('EhTagTranslation 标签库')
                    : Text(
                        '更新于 ${_tagDbUpdatedAt!.toLocal().toString().substring(0, 16)}',
                      ),
                trailing: IconButton(
                  tooltip: '手动更新',
                  icon: _tagDbLoading
                      ? const SizedBox(
                          width: 18,
                          height: 18,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh),
                  onPressed: _tagDbLoading ? null : _updateTagDb,
                ),
              ),
              ChoiceField<int>(
                initialValue: _tagDbAutoHours,
                items: const [
                  DropdownMenuItem(value: 0, child: Text('从不自动更新')),
                  DropdownMenuItem(value: 24, child: Text('每天')),
                  DropdownMenuItem(value: 72, child: Text('每 3 天')),
                  DropdownMenuItem(value: 168, child: Text('每周')),
                  DropdownMenuItem(value: 336, child: Text('每两周')),
                  DropdownMenuItem(value: 720, child: Text('每月')),
                ],
                onChanged: (v) => setState(() => _tagDbAutoHours = v ?? 0),
                decoration: const InputDecoration(labelText: '自动更新间隔'),
              ),
            ],
          ),
          WorkspaceSection(
            title: '网络与请求',
            children: [
              SwitchListTile(
                key: const ValueKey('autoRouteSwitch'),
                contentPadding: EdgeInsets.zero,
                title: const Text('自动切换连接'),
                subtitle: const Text(
                  'VPN 接管本应用或系统代理能连接该站点时走系统网络，否则已开启的“EhViewer 画廊直连”优先生效，所选直连图源直接走 DoH/ECH，其余仍走系统。已手动设置的代理优先。',
                ),
                value: _autoRoute,
                onChanged: (value) => setState(() => _autoRoute = value),
              ),
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  FieldBodyHitBoundary(
                    child: TextField(
                      controller: _globalProxy,
                      autocorrect: false,
                      enableSuggestions: false,
                      textInputAction: TextInputAction.next,
                      decoration: InputDecoration(
                        labelText: '代理（可选）',
                        hintText: 'http://host:port 或 socks5://host:port',
                        hintMaxLines: 2,
                        errorText: _proxyError(),
                        errorMaxLines: 2,
                      ),
                    ),
                  ),
                  const SizedBox(height: 14),
                  TextField(
                    controller: _userAgent,
                    autocorrect: false,
                    enableSuggestions: false,
                    textInputAction: TextInputAction.next,
                    decoration: const InputDecoration(labelText: 'User-Agent'),
                  ),
                ],
              ),
              SwitchListTile(
                key: const ValueKey('ehViewerDirectSwitch'),
                contentPadding: EdgeInsets.zero,
                title: const Text('EhViewer 画廊直连'),
                subtitle: const Text(
                  '关闭“自动切换连接”时 EH/EX 固定走 EhViewer，开启时若 VPN 接管本应用或系统代理能连接该站点则走官方，否则直接走 EhViewer。已手动设置的代理优先。',
                ),
                value: _ehViewerDirect,
                onChanged: (value) => setState(() => _ehViewerDirect = value),
              ),
              SwitchListTile(
                key: const ValueKey('sourceDirectSwitch'),
                contentPadding: EdgeInsets.zero,
                title: const Text('图源直连'),
                subtitle: Text(
                  !_sourceDirectEnabled && _directSourceUrls.isNotEmpty
                      ? '已保留 ${_directSourceUrls.length} 个已选图源，重新开启后恢复。所选源可使用加密 DNS，支持 ECH 的域名启用 ECH，未开启自动切换连接时固定直连并绕过全局代理。'
                      : '所选源可使用加密 DNS，支持 ECH 的域名启用 ECH，未开启自动切换连接时固定直连并绕过全局代理。账号独立代理优先，浏览器登录使用系统网络。',
                ),
                value: _sourceDirectEnabled,
                onChanged: _toggleSourceDirect,
              ),
              if (_sourceDirectEnabled) ...[
                ValueListenableBuilder<DirectSourceCatalogState>(
                  valueListenable: _catalogState,
                  builder: (context, catalog, _) => ListTile(
                    key: const ValueKey('directSourcesTile'),
                    contentPadding: EdgeInsets.zero,
                    leading: const Icon(Icons.public_outlined),
                    title: const Text('直连图源'),
                    subtitle: Text(
                      _directSourcesSummary(catalog),
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: _directSourceUrls.isEmpty
                          ? TextStyle(
                              color: Theme.of(context).colorScheme.error,
                            )
                          : null,
                    ),
                    trailing: const Icon(Icons.chevron_right),
                    onTap: _openDirectSourcePicker,
                  ),
                ),
                _buildDirectDnsControls(context),
              ],
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  _buildResponsivePair(
                    breakpoint: 400,
                    spacing: 12,
                    first: FieldBodyHitBoundary(
                      child: TextField(
                        controller: _retry,
                        keyboardType: TextInputType.number,
                        textInputAction: TextInputAction.next,
                        decoration: InputDecoration(
                          labelText: '重试次数',
                          errorText: _retryError(),
                          errorMaxLines: 2,
                        ),
                      ),
                    ),
                    second: FieldBodyHitBoundary(
                      child: TextField(
                        controller: _timeout,
                        keyboardType: TextInputType.number,
                        textInputAction: TextInputAction.next,
                        decoration: InputDecoration(
                          labelText: '超时（秒）',
                          errorText: _timeoutError(),
                          errorMaxLines: 2,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(height: 18),
                  _buildRequestIntervalField(context),
                ],
              ),
            ],
          ),
          WorkspaceSection(
            title: '日志与关于',
            children: [
              ChoiceField<String>(
                initialValue: _logLevel,
                decoration: const InputDecoration(
                  labelText: '日志等级',
                  helperText: '保存后仅对新日志生效，记录所选及更高等级：调试含细节，信息记常规，警告记异常，错误仅记错误。',
                  helperMaxLines: 3,
                ),
                items: const [
                  DropdownMenuItem(value: 'debug', child: Text('调试')),
                  DropdownMenuItem(value: 'info', child: Text('信息')),
                  DropdownMenuItem(value: 'warning', child: Text('警告')),
                  DropdownMenuItem(value: 'error', child: Text('错误')),
                ],
                onChanged: (value) =>
                    setState(() => _logLevel = value ?? 'info'),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.receipt_long_outlined),
                title: const Text('运行日志'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const LogPage()),
                ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.info_outline),
                title: const Text('关于'),
                trailing: const Icon(Icons.chevron_right),
                onTap: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const AboutPage()),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildDirectDnsControls(BuildContext context) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    final customDnsEval = _isCustomDnsSelected
        ? _evaluateCustomDns(
            requireUrl: _showCustomDnsErrors || _customDnsUrlTouched,
          )
        : null;
    final testResult = _dnsTestResult;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ChoiceField<String>(
          key: const ValueKey('directDnsChoice'),
          initialValue: _directDnsKey,
          decoration: const InputDecoration(
            labelText: '加密 DNS',
            helperText: '自动模式下 EH/EX 可使用 Cloudflare、Control D 和内置站点地址作为备用。固定自定义模式只查询所选解析器。',
            helperMaxLines: 3,
          ),
          items: [
            for (final preset in _directDnsPresets)
              DropdownMenuItem<String>(
                value: preset.provider.name,
                child: Text(preset.label),
              ),
            const DropdownMenuItem<String>(
              value: _customDnsKey,
              child: Text('自定义 DoH'),
            ),
          ],
          onChanged: _onDirectDnsChanged,
        ),
        if (_isCustomDnsSelected) ...[
          const SizedBox(height: 12),
          FieldBodyHitBoundary(
            child: TextField(
              key: const ValueKey('directDnsCustomUrl'),
              controller: _customDnsUrl,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.url,
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(
                labelText: '自定义 DoH 地址',
                hintText: 'https://dns.example.com/dns-query',
                hintMaxLines: 2,
                helperText: '仅支持 HTTPS，省略路径时默认 /dns-query，可附带查询参数',
                helperMaxLines: 2,
                errorText: customDnsEval?.urlError,
                errorMaxLines: 2,
              ),
            ),
          ),
          const SizedBox(height: 12),
          FieldBodyHitBoundary(
            child: TextField(
              key: const ValueKey('directDnsBootstrapIps'),
              controller: _customDnsBootstrapIps,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: TextInputType.text,
              minLines: 1,
              maxLines: 2,
              textInputAction: TextInputAction.done,
              decoration: InputDecoration(
                labelText: '引导 IP（可选）',
                hintText: '223.5.5.5, 2400:3200::1',
                hintMaxLines: 2,
                helperText: '填写 DoH 主机对应的 IPv4 或 IPv6，多个地址用空格或逗号分隔',
                helperMaxLines: 2,
                errorText: customDnsEval?.ipsError,
                errorMaxLines: 2,
              ),
            ),
          ),
        ],
        const SizedBox(height: 12),
        Align(
          alignment: AlignmentDirectional.centerStart,
          child: OutlinedButton.icon(
            key: const ValueKey('testDirectDnsButton'),
            onPressed: _dnsTestInProgress ? null : _testDirectDns,
            icon: _dnsTestInProgress
                ? const SizedBox(
                    width: 16,
                    height: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.network_check_outlined, size: 18),
            label: Text(_dnsTestInProgress ? '测试中...' : '测试 DNS'),
          ),
        ),
        if (testResult != null) ...[
          const SizedBox(height: 8),
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(
                testResult.ok
                    ? Icons.check_circle_outline
                    : Icons.error_outline,
                size: 18,
                color: testResult.ok ? colorScheme.primary : colorScheme.error,
              ),
              const SizedBox(width: 6),
              Expanded(
                child: Text(
                  testResult.message,
                  key: const ValueKey('directDnsTestStatus'),
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: testResult.ok
                        ? colorScheme.onSurfaceVariant
                        : colorScheme.error,
                  ),
                ),
              ),
            ],
          ),
        ],
      ],
    );
  }

  Widget _buildDirectoryField({
    required TextEditingController controller,
    required String label,
    required String defaultPath,
  }) {
    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        Expanded(
          child: TextField(
            controller: controller,
            maxLines: 1,
            autocorrect: false,
            enableSuggestions: false,
            textInputAction: TextInputAction.next,
            decoration: InputDecoration(
              labelText: label,
              hintText: '默认: $defaultPath',
              hintMaxLines: 1,
            ),
          ),
        ),
        const SizedBox(width: 8),
        IconButton.outlined(
          tooltip: '选择目录',
          icon: const Icon(Icons.folder_open),
          onPressed: () => _pickDir(controller, defaultPath: defaultPath),
        ),
      ],
    );
  }

  Widget _buildSliderControl({
    required String label,
    required double value,
    required double min,
    required double max,
    required int? divisions,
    required String valueLabel,
    required ValueChanged<double>? onChanged,
    String? note,
  }) {
    final theme = Theme.of(context);
    final colorScheme = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text(
          label,
          style: theme.textTheme.bodyLarge?.copyWith(
            fontWeight: FontWeight.w500,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
        const SizedBox(height: 2),
        SliderTheme(
          data: SliderTheme.of(context).copyWith(
            trackHeight: 4,
            overlayShape: const RoundSliderOverlayShape(overlayRadius: 18),
          ),
          child: Slider(
            min: min,
            max: max,
            divisions: divisions,
            value: value,
            label: valueLabel,
            onChanged: onChanged,
          ),
        ),
        if (note != null) ...[
          const SizedBox(height: 2),
          Text(
            note,
            style: theme.textTheme.bodySmall?.copyWith(
              color: colorScheme.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );
  }

  Widget _buildRequestIntervalField(BuildContext context) {
    final theme = Theme.of(context);
    final interval = _evaluateRequestInterval();
    final minEmpty = _jitterMin.text.trim().isEmpty;
    final maxEmpty = _jitterMax.text.trim().isEmpty;
    final minHint = minEmpty && maxEmpty
        ? '默认 1'
        : (minEmpty && interval.max != null ? '同最长' : '1');
    final maxHint = minEmpty && maxEmpty
        ? '默认 4'
        : (maxEmpty && interval.min != null ? '同最短' : '4');

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Text('请求间隔范围', style: theme.textTheme.titleSmall),
        const SizedBox(height: 4),
        Text(
          '直下时各页之间随机等待，仅填一端用固定间隔，均留空恢复默认 1–4 秒。',
          style: theme.textTheme.bodySmall?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
        const SizedBox(height: 10),
        _buildResponsivePair(
          breakpoint: 400,
          spacing: 12,
          first: FieldBodyHitBoundary(
            child: TextField(
              key: const ValueKey('requestIntervalMin'),
              controller: _jitterMin,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              textInputAction: TextInputAction.next,
              decoration: InputDecoration(
                labelText: '最短间隔',
                hintText: minHint,
                suffixText: '秒',
                floatingLabelBehavior: FloatingLabelBehavior.always,
                errorText: interval.minError,
                errorMaxLines: 2,
              ),
            ),
          ),
          second: FieldBodyHitBoundary(
            child: TextField(
              key: const ValueKey('requestIntervalMax'),
              controller: _jitterMax,
              autocorrect: false,
              enableSuggestions: false,
              keyboardType: const TextInputType.numberWithOptions(decimal: true),
              textInputAction: TextInputAction.done,
              decoration: InputDecoration(
                labelText: '最长间隔',
                hintText: maxHint,
                suffixText: '秒',
                floatingLabelBehavior: FloatingLabelBehavior.always,
                errorText: interval.maxError,
                errorMaxLines: 2,
              ),
            ),
          ),
        ),
      ],
    );
  }

  Widget _buildResponsivePair({
    required Widget first,
    required Widget second,
    double breakpoint = 440,
    double spacing = 12,
    Widget? stackedSeparator,
  }) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final scaledText = MediaQuery.textScalerOf(context).scale(14);
        final sideBySide =
            constraints.maxWidth >= breakpoint && scaledText <= 18;
        if (sideBySide) {
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Expanded(child: first),
              SizedBox(width: spacing),
              Expanded(child: second),
            ],
          );
        }
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            first,
            stackedSeparator ?? SizedBox(height: spacing),
            second,
          ],
        );
      },
    );
  }

  Future<void> _clearCache() async {
    final hasActive = AppState.instance.tasks.any(
      (task) =>
          task.state == TaskState.queued ||
          task.state == TaskState.running ||
          task.state == TaskState.paused ||
          task.state == TaskState.awaitingConfirm,
    );
    if (hasActive) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请先完成或取消所有活动任务')));
      return;
    }
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('清除下载缓存？'),
        content: const Text('任务和导出文件会保留。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text('清除'),
          ),
        ],
      ),
    );
    if (confirmed != true || !mounted) return;
    try {
      final result = await CacheService.clearDownloadCache(
        rootPath: Config.load().cacheRootDir,
      );
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已清除 ${result.directories} 个缓存目录（${humanReadableSize(result.bytes)}）',
          ),
        ),
      );
    } catch (error, stackTrace) {
      Diagnostics.handled('settings', '清除应用缓存', error, stackTrace);
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('清除缓存失败：$error')));
    }
  }

  /// 手动更新 EhTagTranslation(镜像 JHenTai tagTranslationService
  /// fetchDataFromGithub:下载 release 资产 → 解析 → 本地缓存,展示版本)。
  Future<void> _updateTagDb() async {
    setState(() => _tagDbLoading = true);
    try {
      final db = await SearchTags.refresh();
      if (!mounted) return;
      setState(() {
        _tagDbLoading = false;
        _tagDbVersion = db.version;
        _tagDbUpdatedAt = db.updatedAt;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('标签库已更新：${db.version}（${db.tagCount} 个）')),
      );
    } catch (e, stackTrace) {
      Diagnostics.handled('settings', '更新标签翻译库', e, stackTrace);
      if (!mounted) return;
      setState(() => _tagDbLoading = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('标签库更新失败: $e')));
    }
  }
}

enum _UnsavedChoice { cancel, discard, save }
