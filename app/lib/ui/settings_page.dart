/// 全局设置：分层导航首屏与目录缓存、下载输出、标签翻译、网络及日志二级页面。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';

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

/// 全局设置共享草稿：统一管理首屏与二级页面的表单状态、校验、保存与未保存检测。
class _SettingsDraft extends ChangeNotifier {
  _SettingsDraft({
    this.directSourceCatalogStream,
    this.directDnsTester,
  }) {
    final s = Config.load().settings;
    downloadDir = TextEditingController(text: s.downloadDir ?? '');
    cacheDir = TextEditingController(text: s.cacheDir ?? '');
    final delayJitter = s.normalizedDelayJitter;
    jitterMin = TextEditingController(
      text: formatIntervalSeconds(delayJitter.first),
    );
    jitterMax = TextEditingController(
      text: formatIntervalSeconds(delayJitter.last),
    );
    globalProxy = TextEditingController(text: s.globalProxy ?? '');
    _initialGlobalProxy = globalProxy.text.trim();
    autoRoute = s.autoRoute;
    sourceDirectEnabled = s.sourceDirectEnabled;
    ehViewerDirect = s.ehViewerDirect;
    directSourceUrls = normalizeDirectSourceUrls(s.directSourceUrls);
    directDnsKey = _dnsKeyFor(s.directDns);
    _persistedDirectDnsKey = directDnsKey;
    final initialCustomDns = s.directDns.isCustom
        ? s.directDns
        : s.savedCustomDns;
    _savedCustomDns = initialCustomDns;
    customDnsUrl = TextEditingController(text: initialCustomDns?.url ?? '');
    customDnsBootstrapIps = TextEditingController(
      text: initialCustomDns == null
          ? ''
          : initialCustomDns.bootstrapIps.join(', '),
    );
    catalogState = ValueNotifier<DirectSourceCatalogState>(
      const DirectSourceCatalogState(),
    );
    preferJapaneseTitle = s.preferJapaneseTitle;
    tagDbAutoHours = s.tagDbAutoUpdateHours;
    maxConcurrency = s.maxConcurrency;
    directConcurrency = s.directConcurrency;
    packConcurrency = s.packConcurrency;
    clearCacheOnExit = s.clearCacheOnExit;
    normalizeImageSize = s.normalizeImageSize;
    compressImages = s.compressImages;
    imageCompressionQuality = s.imageCompressionQuality.clamp(1, 100).toInt();
    pdfEncryption = s.pdfEncryption;
    logLevel = s.logLevel;
    _savedDraft = _draftSnapshot();
    if (sourceDirectEnabled) {
      _ensureCatalogSubscribed();
    }
    for (final controller in [
      downloadDir,
      cacheDir,
      jitterMin,
      jitterMax,
      globalProxy,
    ]) {
      controller.addListener(_onDraftChanged);
    }
    customDnsUrl.addListener(_onCustomDnsUrlChanged);
    customDnsBootstrapIps.addListener(_onCustomDnsBootstrapIpsChanged);
    // 异步载入本地 EhTagTranslation 版本（设置页与子页展示）
    TagDb.loadOrNull(Config.dataDirPath).then((db) {
      if (_disposed) return;
      tagDbVersion = db?.version;
      tagDbUpdatedAt = db?.updatedAt;
      _notify();
    });
  }

  static const String customDnsKey = 'custom';
  static final List<({DirectDnsProvider provider, String label})>
  directDnsPresets = [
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

  final Stream<List<DirectSourceOption>> Function()? directSourceCatalogStream;
  final Future<Duration> Function(DirectDnsProvider provider)? directDnsTester;

  late final TextEditingController downloadDir;
  late final TextEditingController cacheDir;
  late final TextEditingController jitterMin;
  late final TextEditingController jitterMax;
  late final TextEditingController globalProxy;
  late String _initialGlobalProxy;
  late bool autoRoute;
  late bool sourceDirectEnabled;
  late bool ehViewerDirect;
  late List<String> directSourceUrls;
  late String directDnsKey;
  late String _persistedDirectDnsKey;
  DirectDnsProvider? _savedCustomDns;
  late final TextEditingController customDnsUrl;
  late final TextEditingController customDnsBootstrapIps;
  bool customDnsUrlTouched = false;
  bool showCustomDnsErrors = false;
  bool _suppressCustomDnsDraftChange = false;
  int _dnsTestGeneration = 0;
  bool dnsTestInProgress = false;
  ({bool ok, String message})? dnsTestResult;
  late final ValueNotifier<DirectSourceCatalogState> catalogState;
  StreamSubscription<List<DirectSourceOption>>? _catalogSub;
  late bool preferJapaneseTitle;
  late int tagDbAutoHours;
  String? tagDbVersion;
  DateTime? tagDbUpdatedAt;
  bool tagDbLoading = false;
  late int maxConcurrency;
  late int directConcurrency;
  late int packConcurrency;
  late bool clearCacheOnExit;
  late bool normalizeImageSize;
  late bool compressImages;
  late int imageCompressionQuality;
  late bool pdfEncryption;
  late String logLevel;
  late String _savedDraft;
  bool _disposed = false;

  void _notify() {
    if (!_disposed) notifyListeners();
  }

  @override
  void dispose() {
    _disposed = true;
    _dnsTestGeneration++;
    _catalogSub?.cancel();
    catalogState.dispose();
    downloadDir.dispose();
    cacheDir.dispose();
    jitterMin.dispose();
    jitterMax.dispose();
    globalProxy.dispose();
    customDnsUrl.dispose();
    customDnsBootstrapIps.dispose();
    super.dispose();
  }

  void _onDraftChanged() => _notify();

  bool get isCustomDnsSelected => directDnsKey == customDnsKey;

  bool get hasUnsavedChanges => _draftSnapshot() != _savedDraft;

  static DirectDnsProvider? _presetByKey(String key) {
    for (final entry in directDnsPresets) {
      if (entry.provider.name == key) return entry.provider;
    }
    return null;
  }

  static String _dnsKeyFor(DirectDnsProvider provider) {
    if (provider.isCustom) return customDnsKey;
    return _presetByKey(provider.name)?.name ?? DirectDnsProvider.alidns.name;
  }

  void _invalidateDnsTest() {
    _dnsTestGeneration++;
    dnsTestInProgress = false;
    dnsTestResult = null;
  }

  void _onCustomDnsUrlChanged() {
    if (_suppressCustomDnsDraftChange) return;
    customDnsUrlTouched = true;
    if (dnsTestInProgress || dnsTestResult != null) {
      _invalidateDnsTest();
    }
    _notify();
  }

  void _onCustomDnsBootstrapIpsChanged() {
    if (_suppressCustomDnsDraftChange) return;
    if (dnsTestInProgress || dnsTestResult != null) {
      _invalidateDnsTest();
    }
    _notify();
  }

  void setDirectDns(String? value) {
    final nextKey = value ?? DirectDnsProvider.alidns.name;
    if (nextKey == directDnsKey) return;
    directDnsKey = nextKey;
    _invalidateDnsTest();
    if (!isCustomDnsSelected) {
      showCustomDnsErrors = false;
    }
    _notify();
  }

  void setClearCacheOnExit(bool value) {
    clearCacheOnExit = value;
    _notify();
  }

  void setMaxConcurrency(int value) {
    maxConcurrency = value;
    _notify();
  }

  void setPackConcurrency(int value) {
    packConcurrency = value;
    _notify();
  }

  void setDirectConcurrency(int value) {
    directConcurrency = value;
    _notify();
  }

  void setNormalizeImageSize(bool value) {
    normalizeImageSize = value;
    _notify();
  }

  void setCompressImages(bool value) {
    if (compressImages == value) return;
    compressImages = value;
    _notify();
  }

  void setImageCompressionQuality(int value) {
    final clamped = value.clamp(1, 100).toInt();
    if (imageCompressionQuality == clamped) return;
    imageCompressionQuality = clamped;
    _notify();
  }

  void setPdfEncryption(bool value) {
    pdfEncryption = value;
    _notify();
  }

  void setPreferJapaneseTitle(bool value) {
    preferJapaneseTitle = value;
    _notify();
  }

  void setTagDbAutoHours(int value) {
    tagDbAutoHours = value;
    _notify();
  }

  void setAutoRoute(bool value) {
    autoRoute = value;
    _notify();
  }

  void setEhViewerDirect(bool value) {
    ehViewerDirect = value;
    _notify();
  }

  void setLogLevel(String value) {
    logLevel = value;
    _notify();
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
    catalogState.value = DirectSourceCatalogState(
      sources: catalogState.value.sources,
      loading: true,
    );
    try {
      final stream = directSourceCatalogStream != null
          ? directSourceCatalogStream!()
          : VeneraLibrary.instance.watchCatalogPreview().map(_mapVeneraSources);
      _catalogSub = stream.listen(
        (sources) {
          if (_disposed) return;
          final nextSources = List<DirectSourceOption>.unmodifiable(sources);
          catalogState.value = DirectSourceCatalogState(
            sources: nextSources,
            loading: catalogState.value.loading && nextSources.isEmpty,
          );
        },
        onError: (Object error, StackTrace stackTrace) {
          Diagnostics.handled('settings', '加载直连图源列表', error, stackTrace);
          if (_disposed) return;
          catalogState.value = DirectSourceCatalogState(
            sources: catalogState.value.sources,
            loading: false,
            error: error,
          );
        },
        onDone: () {
          if (_disposed) return;
          if (catalogState.value.loading) {
            catalogState.value = DirectSourceCatalogState(
              sources: catalogState.value.sources,
              loading: false,
              error: catalogState.value.error,
            );
          }
        },
      );
    } catch (error, stackTrace) {
      Diagnostics.handled('settings', '订阅直连图源列表', error, stackTrace);
      catalogState.value = DirectSourceCatalogState(
        sources: catalogState.value.sources,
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

  void toggleSourceDirect(bool enabled) {
    if (enabled) {
      _ensureCatalogSubscribed();
    }
    sourceDirectEnabled = enabled;
    _invalidateDnsTest();
    if (!enabled) {
      showCustomDnsErrors = false;
    }
    _notify();
  }

  Future<void> openDirectSourcePicker(BuildContext context) async {
    _ensureCatalogSubscribed();
    final selected = await showDirectSourcePicker(
      context,
      initialSelectedUrls: directSourceUrls,
      catalogListenable: catalogState,
      onRetry: _retryCatalogSubscription,
    );
    if (_disposed || selected == null) return;
    directSourceUrls = normalizeDirectSourceUrls(selected);
    _notify();
  }

  String directSourcesSummary(DirectSourceCatalogState catalog) {
    if (directSourceUrls.isEmpty) {
      return '未选择图源（请至少选择 1 个）';
    }
    final byUrl = <String, DirectSourceOption>{
      for (final source in catalog.sources) source.identityUrl: source,
    };
    final labels = <String>[];
    var offlineCount = 0;
    for (final url in directSourceUrls) {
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
    return '已选 ${directSourceUrls.length} 个$offlineNote：$preview';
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
  evaluateCustomDns({
    bool requireUrl = false,
    String? rawUrlOverride,
    String? rawIpsOverride,
  }) {
    final rawUrl = (rawUrlOverride ?? customDnsUrl.text).trim();
    final rawIps = _parseBootstrapIps(
      rawIpsOverride ?? customDnsBootstrapIps.text,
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

  Future<void> testDirectDnsConnection() async {
    if (dnsTestInProgress) return;
    final DirectDnsProvider? provider;
    if (isCustomDnsSelected) {
      final eval = evaluateCustomDns(requireUrl: true);
      provider = eval.provider;
      if (provider == null) {
        showCustomDnsErrors = true;
        _invalidateDnsTest();
        _notify();
        return;
      }
    } else {
      provider = _presetByKey(directDnsKey) ?? DirectDnsProvider.alidns;
    }

    final generation = ++_dnsTestGeneration;
    dnsTestInProgress = true;
    dnsTestResult = null;
    _notify();

    try {
      final tester = directDnsTester ?? testDirectDns;
      final elapsed = await tester(provider);
      if (_disposed || generation != _dnsTestGeneration) return;
      final ms = elapsed.inMilliseconds < 0 ? 0 : elapsed.inMilliseconds;
      dnsTestInProgress = false;
      dnsTestResult = (ok: true, message: '测试通过 · $ms ms');
      _notify();
    } catch (error, stackTrace) {
      if (_disposed || generation != _dnsTestGeneration) return;
      final reason = _sanitizeDnsTestError(error);
      Diagnostics.handled(
        'settings',
        '测试直连 DNS',
        reason,
        stackTrace,
        sensitive: true,
      );
      dnsTestInProgress = false;
      dnsTestResult = (ok: false, message: '测试失败 · $reason');
      _notify();
    }
  }

  String formatIntervalSeconds(double value) {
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
  evaluateRequestInterval() {
    final minParsed = _parseIntervalEndpoint(jitterMin.text);
    final maxParsed = _parseIntervalEndpoint(jitterMax.text);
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

  String? proxyError() {
    final text = globalProxy.text.trim();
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

  bool get hasBlockingProxyError =>
      proxyError() != null && globalProxy.text.trim() != _initialGlobalProxy;

  String? networkValidationError({bool includeUntouchedCustomDns = false}) {
    final interval = evaluateRequestInterval();
    if (interval.minError != null || interval.maxError != null) {
      return '请求间隔范围有误，请修正';
    }
    if (hasBlockingProxyError) {
      return '代理地址格式有误，请修正';
    }
    if (sourceDirectEnabled && directSourceUrls.isEmpty) {
      return '已开启图源直连，请至少选择 1 个图源';
    }
    if (sourceDirectEnabled && isCustomDnsSelected) {
      final eval = evaluateCustomDns(
        requireUrl:
            includeUntouchedCustomDns ||
            showCustomDnsErrors ||
            customDnsUrlTouched,
      );
      if (eval.urlError != null) return eval.urlError;
      if (eval.ipsError != null) return eval.ipsError;
      if (includeUntouchedCustomDns && eval.provider == null) {
        return '请输入 HTTPS DoH 地址';
      }
    }
    return null;
  }

  String storageSummary() {
    final hasDownload = configuredFolderPath(downloadDir.text) != null;
    final hasCache = configuredFolderPath(cacheDir.text) != null;
    final dirLabel = switch ((hasDownload, hasCache)) {
      (false, false) => '默认目录',
      (true, false) => '自定义输出目录',
      (false, true) => '自定义缓存目录',
      (true, true) => '自定义输出与缓存目录',
    };
    final cacheLabel = clearCacheOnExit ? '完成后清缓存' : '保留缓存';
    return '$dirLabel · $cacheLabel';
  }

  String outputSummary() {
    final packCap = effectivePdfPackConcurrency(16).clamp(1, 16).toInt();
    final packVal = effectivePdfPackConcurrency(
      packConcurrency,
    ).clamp(1, packCap).toInt();
    final parts = <String>[
      '下载 $maxConcurrency · 封装 $packVal',
      normalizeImageSize ? '统一尺寸' : '原图尺寸',
      if (compressImages) '导出压缩 $imageCompressionQuality%',
      if (pdfEncryption) 'PDF 加密',
    ];
    return parts.join(' · ');
  }

  static String tagDbIntervalLabel(int hours) => switch (hours) {
    0 => '手动更新',
    24 => '每天更新',
    72 => '每 3 天更新',
    168 => '每周更新',
    336 => '每两周更新',
    720 => '每月更新',
    _ => '每 $hours 小时更新',
  };

  String tagDbSummary() {
    if (tagDbLoading) return '正在更新标签库...';
    final version = tagDbVersion == null ? '未安装' : '版本 $tagDbVersion';
    return '$version · ${tagDbIntervalLabel(tagDbAutoHours)}';
  }

  String networkSummary() {
    final parts = <String>[
      if (autoRoute) '自动切换',
      if (globalProxy.text.trim().isNotEmpty) '已设代理',
      if (ehViewerDirect) 'EhViewer 直连',
      if (sourceDirectEnabled) '图源直连（${directSourceUrls.length}）',
    ];
    final interval = evaluateRequestInterval();
    final minText = jitterMin.text.trim();
    final maxText = jitterMax.text.trim();
    final isDefaultInterval =
        (minText.isEmpty && maxText.isEmpty) ||
        (interval.min == 1.0 && interval.max == 4.0);
    if (!isDefaultInterval &&
        interval.minError == null &&
        interval.maxError == null) {
      if (interval.min != null && interval.max != null) {
        final lo = formatIntervalSeconds(interval.min!);
        final hi = formatIntervalSeconds(interval.max!);
        parts.add(lo == hi ? '间隔 $lo 秒' : '间隔 $lo–$hi 秒');
      } else if (interval.min != null) {
        parts.add('间隔 ${formatIntervalSeconds(interval.min!)} 秒');
      } else if (interval.max != null) {
        parts.add('间隔 ${formatIntervalSeconds(interval.max!)} 秒');
      }
    }
    return parts.isEmpty ? '默认系统网络' : parts.join(' · ');
  }

  static String logLevelLabel(String level) => switch (level) {
    'debug' => '调试',
    'warning' => '警告',
    'error' => '错误',
    _ => '信息',
  };

  String diagnosticsSummary() => '日志等级：${logLevelLabel(logLevel)}';

  String _draftSnapshot({
    String? jitterMinOverride,
    String? jitterMaxOverride,
    String? customDnsUrlOverride,
    String? customDnsBootstrapIpsOverride,
    DirectDnsProvider? savedCustomDns,
    bool overrideSavedCustomDns = false,
    String? persistedDirectDnsKey,
  }) {
    final effectiveUrlText = customDnsUrlOverride ?? customDnsUrl.text;
    final effectiveIpsText =
        customDnsBootstrapIpsOverride ?? customDnsBootstrapIps.text;
    final effectiveSavedCustomBase = overrideSavedCustomDns
        ? savedCustomDns
        : _savedCustomDns;
    final customEval = evaluateCustomDns(
      rawUrlOverride: effectiveUrlText,
      rawIpsOverride: effectiveIpsText,
    );
    final effectiveSavedCustom =
        customEval.provider ?? effectiveSavedCustomBase;
    final fallbackPersistedKey =
        persistedDirectDnsKey ?? _persistedDirectDnsKey;
    final effectiveDirectDnsKey =
        !sourceDirectEnabled &&
            isCustomDnsSelected &&
            customEval.provider == null
        ? fallbackPersistedKey
        : directDnsKey;
    return jsonEncode({
      'downloadDir': downloadDir.text,
      'cacheDir': cacheDir.text,
      'jitterMin': jitterMinOverride ?? jitterMin.text,
      'jitterMax': jitterMaxOverride ?? jitterMax.text,
      'globalProxy': globalProxy.text,
      'autoRoute': autoRoute,
      'sourceDirectEnabled': sourceDirectEnabled,
      'ehViewerDirect': ehViewerDirect,
      'directSourceUrls': List<String>.of(directSourceUrls)..sort(),
      'directDns': effectiveDirectDnsKey,
      if (sourceDirectEnabled && isCustomDnsSelected) ...{
        'customDnsUrl': effectiveUrlText,
        'customDnsBootstrapIps': effectiveIpsText,
      } else ...{
        'savedCustomDnsUrl': effectiveSavedCustom?.url,
        'savedCustomDnsBootstrapIps': effectiveSavedCustom?.bootstrapIps,
      },
      'preferJapaneseTitle': preferJapaneseTitle,
      'tagDbAutoHours': tagDbAutoHours,
      'maxConcurrency': maxConcurrency,
      'directConcurrency': directConcurrency,
      'packConcurrency': packConcurrency,
      'clearCacheOnExit': clearCacheOnExit,
      'normalizeImageSize': normalizeImageSize,
      'compressImages': compressImages,
      'imageCompressionQuality': imageCompressionQuality,
      'pdfEncryption': pdfEncryption,
      'logLevel': logLevel,
    });
  }

  Future<bool> save(
    BuildContext context, {
    bool showSuccess = true,
    VoidCallback? onOpenNetwork,
  }) async {
    final interval = evaluateRequestInterval();
    if (interval.minError != null || interval.maxError != null) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: const Text('请先修正请求间隔范围后再保存'),
              action: onOpenNetwork == null
                  ? null
                  : SnackBarAction(
                      label: '去修正',
                      onPressed: onOpenNetwork,
                    ),
            ),
          );
      }
      return false;
    }
    if (hasBlockingProxyError) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: const Text('请先修正代理地址后再保存'),
              action: onOpenNetwork == null
                  ? null
                  : SnackBarAction(
                      label: '去修正',
                      onPressed: onOpenNetwork,
                    ),
            ),
          );
      }
      return false;
    }
    if (sourceDirectEnabled && directSourceUrls.isEmpty) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: const Text('已开启图源直连，请至少选择一个直连图源'),
              action: SnackBarAction(
                label: '选择图源',
                onPressed: () {
                  if (context.mounted) openDirectSourcePicker(context);
                },
              ),
            ),
          );
      }
      return false;
    }
    final customDnsEval = evaluateCustomDns(
      requireUrl: sourceDirectEnabled && isCustomDnsSelected,
    );
    if (sourceDirectEnabled &&
        isCustomDnsSelected &&
        customDnsEval.provider == null) {
      showCustomDnsErrors = true;
      _notify();
      if (context.mounted) {
        ScaffoldMessenger.of(context)
          ..hideCurrentSnackBar()
          ..showSnackBar(
            SnackBar(
              content: const Text('请先修正自定义 DNS 配置后再保存'),
              action: onOpenNetwork == null
                  ? null
                  : SnackBarAction(
                      label: '去修正',
                      onPressed: onOpenNetwork,
                    ),
            ),
          );
      }
      return false;
    }

    final intervalMin = interval.min;
    final intervalMax = interval.max;
    final submittedMinText = jitterMin.text;
    final submittedMaxText = jitterMax.text;
    final submittedCustomUrl = customDnsUrl.text;
    final submittedCustomIps = customDnsBootstrapIps.text;
    final shouldNormalizeInterval = intervalMin == null || intervalMax == null;
    try {
      final cfg = Config.load();
      final s = cfg.settings;
      final validCustomFromDraft = customDnsEval.provider;
      final resolvedSavedCustom =
          validCustomFromDraft ?? _savedCustomDns ?? s.savedCustomDns;
      final DirectDnsProvider resolvedDirectDns;
      if (isCustomDnsSelected) {
        resolvedDirectDns = validCustomFromDraft ?? s.directDns;
      } else {
        resolvedDirectDns =
            _presetByKey(directDnsKey) ?? DirectDnsProvider.alidns;
      }
      final updated = AppSettings(
        processing: s.processing,
        downloadDir: configuredFolderPath(downloadDir.text),
        cacheDir: configuredFolderPath(cacheDir.text),
        maxConcurrency: maxConcurrency,
        packConcurrency: packConcurrency,
        // 重试次数与超时已从常规设置隐藏，保存时原样保留已有配置。
        retry: s.retry,
        timeoutSeconds: s.timeoutSeconds,
        // 归档来源与并发已移至主页配置，此处透传最新配置以兼容旧数据。
        archiveSource: s.archiveSource,
        archiveDltype: s.archiveDltype,
        archiveConcurrency: s.archiveConcurrency,
        directConcurrency: directConcurrency,
        delayJitter: AppSettings.normalizeDelayJitter([
          ?intervalMin,
          ?intervalMax,
        ]),
        // 旧字段仅为配置兼容；生成封面页已统一由首页任务配置控制。
        pdfCover: s.pdfCover,
        // 历史 JPEG 质量、本地字体路径与 User-Agent 已从常规设置移除，保存时原样保留。
        jpegQuality: s.jpegQuality,
        normalizeImageSize: normalizeImageSize,
        compressImages: compressImages,
        imageCompressionQuality: imageCompressionQuality,
        pdfEncryption: pdfEncryption,
        cjkFont: s.cjkFont,
        userAgent: s.userAgent,
        globalProxy: globalProxy.text.trim().isEmpty
            ? null
            : globalProxy.text.trim(),
        sourceDirectEnabled: sourceDirectEnabled,
        ehViewerDirect: ehViewerDirect,
        directSourceUrls: List<String>.unmodifiable(directSourceUrls),
        directDns: resolvedDirectDns,
        savedCustomDns: resolvedSavedCustom,
        // 域名前置已从产品设置中移除；保存时关闭历史配置，避免隐藏开关
        // 继续影响网络行为。
        domainFronting: false,
        preferJapaneseTitle: preferJapaneseTitle,
        autoRoute: autoRoute,
        tagDbAutoUpdateHours: tagDbAutoHours,
        enablePreview: s.enablePreview,
        themeMode: s.themeMode,
        dynamicColor: s.dynamicColor,
        themeSeedColor: s.themeSeedColor,
        logLevel: logLevel,
        clearCacheOnExit: clearCacheOnExit,
      );
      final savedJitter = shouldNormalizeInterval
          ? updated.normalizedDelayJitter
          : null;
      final plannedMinText = savedJitter != null
          ? formatIntervalSeconds(savedJitter.first)
          : submittedMinText;
      final plannedMaxText = savedJitter != null
          ? formatIntervalSeconds(savedJitter.last)
          : submittedMaxText;
      final plannedCustomUrl = validCustomFromDraft != null
          ? validCustomFromDraft.url
          : submittedCustomUrl;
      final plannedCustomIps = validCustomFromDraft != null
          ? validCustomFromDraft.bootstrapIps.join(', ')
          : submittedCustomIps;
      final persistedDnsKey = _dnsKeyFor(resolvedDirectDns);
      final submittedDraft = _draftSnapshot(
        jitterMinOverride: plannedMinText,
        jitterMaxOverride: plannedMaxText,
        customDnsUrlOverride: plannedCustomUrl,
        customDnsBootstrapIpsOverride: plannedCustomIps,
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
      if (!_disposed) {
        if (shouldNormalizeInterval &&
            jitterMin.text == submittedMinText &&
            jitterMax.text == submittedMaxText) {
          if (jitterMin.text != plannedMinText) {
            jitterMin.text = plannedMinText;
          }
          if (jitterMax.text != plannedMaxText) {
            jitterMax.text = plannedMaxText;
          }
        }
        if (validCustomFromDraft != null &&
            customDnsUrl.text == submittedCustomUrl &&
            customDnsBootstrapIps.text == submittedCustomIps) {
          _suppressCustomDnsDraftChange = true;
          try {
            if (customDnsUrl.text != plannedCustomUrl) {
              customDnsUrl.text = plannedCustomUrl;
            }
            if (customDnsBootstrapIps.text != plannedCustomIps) {
              customDnsBootstrapIps.text = plannedCustomIps;
            }
          } finally {
            _suppressCustomDnsDraftChange = false;
          }
        }
        _initialGlobalProxy = updated.globalProxy ?? '';
        _savedCustomDns = resolvedSavedCustom;
        _persistedDirectDnsKey = persistedDnsKey;
        _savedDraft = submittedDraft;
        _notify();
      }
      if (showSuccess && context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(const SnackBar(content: Text('设置已保存')));
      }
      return true;
    } catch (e, stackTrace) {
      Diagnostics.handled('settings', '保存应用设置', e, stackTrace, sensitive: true);
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('保存设置失败: $e')));
      }
      return false;
    }
  }

  /// 打开目录选择器（Android 默认进入应用内全屏路径选择页并保留系统
  /// 目录入口，桌面直接调用系统目录选择器）。未设置路径时以当前默认路径
  /// 作为初始目录。
  Future<void> pickDir(
    BuildContext context,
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
      if (_disposed || dir == null || dir.trim().isEmpty) return;
      ctrl.text = dir;
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('目录选择器不可用：$e')));
      }
    }
  }

  Future<void> clearCache(BuildContext context) async {
    final hasActive = AppState.instance.tasks.any(
      (task) =>
          task.state == TaskState.queued ||
          task.state == TaskState.running ||
          task.state == TaskState.paused ||
          task.state == TaskState.awaitingConfirm,
    );
    if (hasActive) {
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(const SnackBar(content: Text('请先完成或取消所有活动任务')));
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
    if (confirmed != true || !context.mounted) return;
    try {
      final result = await CacheService.clearDownloadCache(
        rootPath: Config.load().cacheRootDir,
      );
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(
          content: Text(
            '已清除 ${result.directories} 个缓存目录（${humanReadableSize(result.bytes)}）',
          ),
        ),
      );
    } catch (error, stackTrace) {
      Diagnostics.handled('settings', '清除应用缓存', error, stackTrace);
      if (!context.mounted) return;
      ScaffoldMessenger.of(
        context,
      ).showSnackBar(SnackBar(content: Text('清除缓存失败：$error')));
    }
  }

  /// 手动更新 EhTagTranslation(镜像 JHenTai tagTranslationService
  /// fetchDataFromGithub:下载 release 资产 → 解析 → 本地缓存,展示版本)。
  Future<void> updateTagDb(BuildContext context) async {
    tagDbLoading = true;
    _notify();
    try {
      final db = await SearchTags.refresh();
      if (_disposed) return;
      tagDbLoading = false;
      tagDbVersion = db.version;
      tagDbUpdatedAt = db.updatedAt;
      _notify();
      if (context.mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('标签库已更新：${db.version}（${db.tagCount} 个）')),
        );
      }
    } catch (e, stackTrace) {
      Diagnostics.handled('settings', '更新标签翻译库', e, stackTrace);
      if (!_disposed) {
        tagDbLoading = false;
        _notify();
      }
      if (context.mounted) {
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('标签库更新失败: $e')));
      }
    }
  }
}

class _SettingsPageState extends State<SettingsPage> {
  late final _SettingsDraft _draft;
  bool _allowPop = false;
  bool _promptingUnsavedChanges = false;

  @override
  void initState() {
    super.initState();
    _draft = _SettingsDraft(
      directSourceCatalogStream: widget.directSourceCatalogStream,
      directDnsTester: widget.directDnsTester,
    );
  }

  @override
  void dispose() {
    _draft.dispose();
    super.dispose();
  }

  void _openNetworkSettings() {
    if (!mounted || ModalRoute.of(context)?.isCurrent != true) return;
    Navigator.of(context).push(
      MaterialPageRoute<void>(
        builder: (_) => _NetworkSettingsPage(draft: _draft),
      ),
    );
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
      final saved = await _draft.save(
        context,
        showSuccess: false,
        onOpenNetwork: _openNetworkSettings,
      );
      if (!mounted || !saved || _draft.hasUnsavedChanges) return;
    }
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop(result);
    });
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
    return ListenableBuilder(
      listenable: _draft,
      builder: (context, _) {
        final networkError = _draft.networkValidationError(
          includeUntouchedCustomDns: true,
        );
        return PopScope<Object?>(
          canPop: _allowPop || !_draft.hasUnsavedChanges,
          onPopInvokedWithResult: _onPopInvoked,
          child: WorkspacePage(
            title: '设置',
            actions: [
              _buildSaveAction(
                context,
                _draft,
                onOpenNetwork: _openNetworkSettings,
              ),
            ],
            body: ListView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: WorkspacePage.pagePadding(context),
              children: [
                WorkspaceSection(
                  title: '输出与存储',
                  itemSpacing: 0,
                  children: _withDividers(context, [
                    _SettingsNavTile(
                      key: const ValueKey('settingsStorageTile'),
                      icon: Icons.folder_outlined,
                      title: '目录与缓存',
                      subtitle: _draft.storageSummary(),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => _StorageSettingsPage(
                            draft: _draft,
                            onOpenNetwork: _openNetworkSettings,
                          ),
                        ),
                      ),
                    ),
                    _SettingsNavTile(
                      key: const ValueKey('settingsOutputTile'),
                      icon: Icons.tune_outlined,
                      title: '下载与 PDF',
                      subtitle: _draft.outputSummary(),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => _DownloadOutputSettingsPage(
                            draft: _draft,
                            onOpenNetwork: _openNetworkSettings,
                          ),
                        ),
                      ),
                    ),
                  ]),
                ),
                WorkspaceSection(
                  title: '外观与翻译',
                  itemSpacing: 0,
                  children: _withDividers(context, [
                    _SettingsNavTile(
                      key: const ValueKey('settingsThemeTile'),
                      icon: Icons.palette_outlined,
                      title: '主题',
                      subtitle: _themeSummary(),
                      onTap: () async {
                        await Navigator.of(context).push(
                          MaterialPageRoute<void>(
                            builder: (_) => const ThemePage(),
                          ),
                        );
                        if (mounted) setState(() {});
                      },
                    ),
                    SwitchListTile(
                      key: const ValueKey('preferJapaneseTitleSwitch'),
                      contentPadding: EdgeInsets.zero,
                      secondary: const Icon(Icons.language_outlined),
                      title: const Text('优先显示日语标题'),
                      subtitle: const Text('无日语标题时显示默认标题'),
                      value: _draft.preferJapaneseTitle,
                      onChanged: _draft.setPreferJapaneseTitle,
                    ),
                    _SettingsNavTile(
                      key: const ValueKey('settingsTagDbTile'),
                      icon: Icons.translate_outlined,
                      title: '标签翻译',
                      subtitle: _draft.tagDbSummary(),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => _TagTranslationSettingsPage(
                            draft: _draft,
                            onOpenNetwork: _openNetworkSettings,
                          ),
                        ),
                      ),
                    ),
                  ]),
                ),
                WorkspaceSection(
                  title: '网络',
                  itemSpacing: 0,
                  children: [
                    _SettingsNavTile(
                      key: const ValueKey('settingsNetworkTile'),
                      icon: Icons.public_outlined,
                      title: '网络与连接',
                      subtitle: networkError ?? _draft.networkSummary(),
                      isError: networkError != null,
                      onTap: _openNetworkSettings,
                    ),
                  ],
                ),
                WorkspaceSection(
                  title: '日志与关于',
                  itemSpacing: 0,
                  children: _withDividers(context, [
                    _SettingsNavTile(
                      key: const ValueKey('settingsDiagnosticsTile'),
                      icon: Icons.receipt_long_outlined,
                      title: '诊断与日志',
                      subtitle: _draft.diagnosticsSummary(),
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => _DiagnosticsSettingsPage(
                            draft: _draft,
                            onOpenNetwork: _openNetworkSettings,
                          ),
                        ),
                      ),
                    ),
                    _SettingsNavTile(
                      key: const ValueKey('settingsAboutTile'),
                      icon: Icons.info_outline,
                      title: '关于',
                      onTap: () => Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => const AboutPage(),
                        ),
                      ),
                    ),
                  ]),
                ),
              ],
            ),
          ),
        );
      },
    );
  }
}

class _StorageSettingsPage extends StatelessWidget {
  const _StorageSettingsPage({
    required this.draft,
    required this.onOpenNetwork,
  });

  final _SettingsDraft draft;
  final VoidCallback onOpenNetwork;

  @override
  Widget build(BuildContext context) {
    final defaults = Config();
    return ListenableBuilder(
      listenable: draft,
      builder: (context, _) => WorkspacePage(
        title: '目录与缓存',
        actions: [_buildSaveAction(context, draft)],
        body: ListView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: WorkspacePage.pagePadding(context),
          children: [
            WorkspaceSection(
              title: '存储目录',
              children: [
                _buildDirectoryField(
                  controller: draft.downloadDir,
                  label: '输出目录',
                  defaultPath: defaults.downloadDir,
                  textInputAction: TextInputAction.next,
                  onPick: () => draft.pickDir(
                    context,
                    draft.downloadDir,
                    defaultPath: defaults.downloadDir,
                  ),
                ),
                _buildDirectoryField(
                  controller: draft.cacheDir,
                  label: '缓存目录',
                  defaultPath: defaults.cacheRootDir,
                  textInputAction: TextInputAction.done,
                  onPick: () => draft.pickDir(
                    context,
                    draft.cacheDir,
                    defaultPath: defaults.cacheRootDir,
                  ),
                ),
              ],
            ),
            WorkspaceSection(
              title: '缓存管理',
              itemSpacing: 0,
              children: _withDividers(context, [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('转换完成后清除缓存'),
                  subtitle: const Text('保留导出文件和未完成任务'),
                  value: draft.clearCacheOnExit,
                  onChanged: draft.setClearCacheOnExit,
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.cleaning_services_outlined),
                  title: const Text('清除下载缓存'),
                  subtitle: const Text('保留任务和导出文件'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => draft.clearCache(context),
                ),
              ]),
            ),
          ],
        ),
      ),
    );
  }
}

class _DownloadOutputSettingsPage extends StatelessWidget {
  const _DownloadOutputSettingsPage({
    required this.draft,
    required this.onOpenNetwork,
  });

  final _SettingsDraft draft;
  final VoidCallback onOpenNetwork;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: draft,
      builder: (context, _) {
        final packCap = effectivePdfPackConcurrency(16).clamp(1, 16).toInt();
        final packVal = effectivePdfPackConcurrency(
          draft.packConcurrency,
        ).clamp(1, packCap).toInt();
        final canEditPack = packCap > 1;
        final sectionGap = SizedBox(
          height: MediaQuery.sizeOf(context).width < 420 ? 14 : 16,
        );

        return WorkspacePage(
          title: '下载与 PDF',
          actions: [_buildSaveAction(context, draft)],
          body: ListView(
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: WorkspacePage.pagePadding(context),
            children: [
              WorkspaceSection(
                title: '并发设置',
                children: [
                  _buildResponsivePair(
                    breakpoint: 620,
                    spacing: 24,
                    stackedSeparator: sectionGap,
                    first: _buildSliderControl(
                      context,
                      label: '同时下载任务：${draft.maxConcurrency}',
                      min: 1,
                      max: 16,
                      divisions: 15,
                      value: draft.maxConcurrency.toDouble(),
                      valueLabel: '${draft.maxConcurrency}',
                      onChanged: (v) => draft.setMaxConcurrency(v.round()),
                    ),
                    second: _buildSliderControl(
                      context,
                      label: packCap < 16
                          ? '同时封装任务：$packVal（当前设备上限 $packCap）'
                          : '同时封装任务：$packVal',
                      min: 1,
                      max: packCap.toDouble(),
                      divisions: canEditPack ? packCap - 1 : null,
                      value: packVal.toDouble(),
                      valueLabel: '$packVal',
                      onChanged: canEditPack
                          ? (v) => draft.setPackConcurrency(v.round())
                          : null,
                    ),
                  ),
                  _buildSliderControl(
                    context,
                    label: '单任务图片并发：${draft.directConcurrency}',
                    min: 1,
                    max: 16,
                    divisions: 15,
                    value: draft.directConcurrency.toDouble(),
                    valueLabel: '${draft.directConcurrency}',
                    onChanged: (v) => draft.setDirectConcurrency(v.round()),
                    note: '适用于直下与图源图片下载，有状态图源钩子会顺序执行。',
                  ),
                ],
              ),
              WorkspaceSection(
                title: 'PDF 输出',
                itemSpacing: 0,
                children: _withDividers(context, [
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('统一图片尺寸'),
                    subtitle: const Text('关闭压缩时只调整页面排版，超过安全像素上限才缩小'),
                    value: draft.normalizeImageSize,
                    onChanged: draft.setNormalizeImageSize,
                  ),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('PDF 加密'),
                    subtitle: const Text('合成前设置密码，仅对 PDF 生效'),
                    value: draft.pdfEncryption,
                    onChanged: draft.setPdfEncryption,
                  ),
                  Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SwitchListTile(
                        key: const ValueKey('compressImagesSwitch'),
                        contentPadding: EdgeInsets.zero,
                        title: const Text('导出图片压缩'),
                        subtitle: const Text('开启后作用于 PDF 正文与同时导出的 CBZ（保留动图），不改原图'),
                        value: draft.compressImages,
                        onChanged: draft.setCompressImages,
                      ),
                      Padding(
                        padding: const EdgeInsets.only(top: 4, bottom: 12),
                        child: _buildSliderControl(
                          context,
                          sliderKey: const ValueKey(
                            'imageCompressionQualitySlider',
                          ),
                          label: '导出压缩质量 ${draft.imageCompressionQuality}%',
                          min: 1,
                          max: 100,
                          divisions: 99,
                          value: draft.imageCompressionQuality.toDouble(),
                          valueLabel: '${draft.imageCompressionQuality}%',
                          hideTickMarks: true,
                          semanticFormatterCallback: (v) => '${v.round()}%',
                          onChanged: draft.compressImages
                              ? (v) =>
                                    draft.setImageCompressionQuality(v.round())
                              : null,
                          note: draft.compressImages
                              ? '数值越高画质越好，体积越大'
                              : '开启后可调节',
                        ),
                      ),
                    ],
                  ),
                ]),
              ),
            ],
          ),
        );
      },
    );
  }
}

class _TagTranslationSettingsPage extends StatelessWidget {
  const _TagTranslationSettingsPage({
    required this.draft,
    required this.onOpenNetwork,
  });

  final _SettingsDraft draft;
  final VoidCallback onOpenNetwork;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: draft,
      builder: (context, _) => WorkspacePage(
        title: '标签翻译',
        actions: [_buildSaveAction(context, draft)],
        body: ListView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: WorkspacePage.pagePadding(context),
          children: [
            WorkspaceSection(
              title: 'EhTagTranslation 标签库',
              children: [
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text(
                    draft.tagDbLoading
                        ? '更新中...'
                        : draft.tagDbVersion == null
                        ? '未安装 · 使用时自动下载'
                        : '版本 ${draft.tagDbVersion}',
                  ),
                  subtitle: draft.tagDbUpdatedAt == null
                      ? const Text('用于封面与搜索标签翻译')
                      : Text(
                          '更新于 ${draft.tagDbUpdatedAt!.toLocal().toString().substring(0, 16)}',
                        ),
                  trailing: IconButton(
                    tooltip: '手动更新',
                    icon: draft.tagDbLoading
                        ? const SizedBox(
                            width: 18,
                            height: 18,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.refresh),
                    onPressed: draft.tagDbLoading
                        ? null
                        : () => draft.updateTagDb(context),
                  ),
                ),
                ChoiceField<int>(
                  initialValue: draft.tagDbAutoHours,
                  items: const [
                    DropdownMenuItem(value: 0, child: Text('从不自动更新')),
                    DropdownMenuItem(value: 24, child: Text('每天')),
                    DropdownMenuItem(value: 72, child: Text('每 3 天')),
                    DropdownMenuItem(value: 168, child: Text('每周')),
                    DropdownMenuItem(value: 336, child: Text('每两周')),
                    DropdownMenuItem(value: 720, child: Text('每月')),
                  ],
                  onChanged: (v) => draft.setTagDbAutoHours(v ?? 0),
                  decoration: const InputDecoration(labelText: '自动更新间隔'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _NetworkSettingsPage extends StatelessWidget {
  const _NetworkSettingsPage({required this.draft});

  final _SettingsDraft draft;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: draft,
      builder: (context, _) => WorkspacePage(
        title: '网络与连接',
        actions: [_buildSaveAction(context, draft)],
        body: ListView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: WorkspacePage.pagePadding(context),
          children: [
            WorkspaceSection(
              title: '连接与代理',
              children: [
                SwitchListTile(
                  key: const ValueKey('autoRouteSwitch'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('自动切换连接'),
                  subtitle: const Text('优先走 VPN 或系统代理，不可达时切换直连；手动代理始终优先'),
                  value: draft.autoRoute,
                  onChanged: draft.setAutoRoute,
                ),
                FieldBodyHitBoundary(
                  child: TextField(
                    key: const ValueKey('globalProxyField'),
                    controller: draft.globalProxy,
                    autocorrect: false,
                    enableSuggestions: false,
                    textInputAction: TextInputAction.done,
                    decoration: InputDecoration(
                      labelText: '代理（可选）',
                      hintText: 'http://host:port 或 socks5://host:port',
                      hintMaxLines: 2,
                      errorText: draft.proxyError(),
                      errorMaxLines: 2,
                    ),
                  ),
                ),
              ],
            ),
            WorkspaceSection(
              title: '直连与加密 DNS',
              children: [
                SwitchListTile(
                  key: const ValueKey('ehViewerDirectSwitch'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('EhViewer 画廊直连'),
                  subtitle: const Text('E-Hentai / ExHentai 使用 EhViewer 线路；手动代理优先'),
                  value: draft.ehViewerDirect,
                  onChanged: draft.setEhViewerDirect,
                ),
                SwitchListTile(
                  key: const ValueKey('sourceDirectSwitch'),
                  contentPadding: EdgeInsets.zero,
                  title: const Text('图源直连'),
                  subtitle: Text(
                    !draft.sourceDirectEnabled &&
                            draft.directSourceUrls.isNotEmpty
                        ? '已保留 ${draft.directSourceUrls.length} 个已选图源，重新开启后恢复'
                        : '为所选图源启用加密 DNS 与直连，账号独立代理优先',
                  ),
                  value: draft.sourceDirectEnabled,
                  onChanged: draft.toggleSourceDirect,
                ),
                if (draft.sourceDirectEnabled) ...[
                  ValueListenableBuilder<DirectSourceCatalogState>(
                    valueListenable: draft.catalogState,
                    builder: (context, catalog, _) => ListTile(
                      key: const ValueKey('directSourcesTile'),
                      contentPadding: EdgeInsets.zero,
                      leading: const Icon(Icons.public_outlined),
                      title: const Text('直连图源'),
                      subtitle: Text(
                        draft.directSourcesSummary(catalog),
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: draft.directSourceUrls.isEmpty
                            ? TextStyle(
                                color: Theme.of(context).colorScheme.error,
                              )
                            : null,
                      ),
                      trailing: const Icon(Icons.chevron_right),
                      onTap: () => draft.openDirectSourcePicker(context),
                    ),
                  ),
                  _buildDirectDnsControls(context, draft),
                ],
              ],
            ),
            WorkspaceSection(
              title: '请求间隔',
              children: [_buildRequestIntervalField(context, draft)],
            ),
          ],
        ),
      ),
    );
  }
}

class _DiagnosticsSettingsPage extends StatelessWidget {
  const _DiagnosticsSettingsPage({
    required this.draft,
    required this.onOpenNetwork,
  });

  final _SettingsDraft draft;
  final VoidCallback onOpenNetwork;

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: draft,
      builder: (context, _) => WorkspacePage(
        title: '诊断与日志',
        actions: [_buildSaveAction(context, draft)],
        body: ListView(
          keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
          padding: WorkspacePage.pagePadding(context),
          children: [
            WorkspaceSection(
              title: '日志',
              children: [
                ChoiceField<String>(
                  key: const ValueKey('logLevelChoice'),
                  initialValue: draft.logLevel,
                  decoration: const InputDecoration(
                    labelText: '日志等级',
                    helperText: '保存后仅对新日志生效',
                    helperMaxLines: 2,
                  ),
                  items: const [
                    DropdownMenuItem(value: 'debug', child: Text('调试')),
                    DropdownMenuItem(value: 'info', child: Text('信息')),
                    DropdownMenuItem(value: 'warning', child: Text('警告')),
                    DropdownMenuItem(value: 'error', child: Text('错误')),
                  ],
                  onChanged: (value) => draft.setLogLevel(value ?? 'info'),
                ),
                ListTile(
                  key: const ValueKey('openLogPageTile'),
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.receipt_long_outlined),
                  title: const Text('运行日志'),
                  subtitle: const Text('查看和导出诊断日志'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => const LogPage()),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}

class _SettingsNavTile extends StatelessWidget {
  const _SettingsNavTile({
    super.key,
    required this.icon,
    required this.title,
    this.subtitle,
    this.isError = false,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String? subtitle;
  final bool isError;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colorScheme = Theme.of(context).colorScheme;
    return ListTile(
      contentPadding: EdgeInsets.zero,
      leading: Icon(
        isError ? Icons.error_outline : icon,
        color: isError ? colorScheme.error : null,
      ),
      title: Text(title),
      subtitle: subtitle == null
          ? null
          : Text(
              subtitle!,
              style: isError ? TextStyle(color: colorScheme.error) : null,
            ),
      trailing: const Icon(Icons.chevron_right),
      onTap: onTap,
    );
  }
}

Widget _buildSaveAction(
  BuildContext context,
  _SettingsDraft draft, {
  VoidCallback? onOpenNetwork,
}) {
  return Padding(
    padding: const EdgeInsetsDirectional.only(end: 4),
    child: Tooltip(
      message: '保存',
      excludeFromSemantics: true,
      child: TextButton.icon(
        onPressed: draft.hasUnsavedChanges
            ? () => draft.save(context, onOpenNetwork: onOpenNetwork)
            : null,
        icon: const Icon(Icons.save_outlined, size: 18),
        label: const Text('保存'),
      ),
    ),
  );
}

List<Widget> _withDividers(BuildContext context, List<Widget> children) {
  final theme = Theme.of(context);
  final isDark = theme.brightness == Brightness.dark;
  final dividerColor = theme.colorScheme.outlineVariant.withAlpha(
    isDark ? 48 : 80,
  );
  return [
    for (var i = 0; i < children.length; i++) ...[
      if (i > 0) Divider(height: 1, thickness: 1, color: dividerColor),
      children[i],
    ],
  ];
}

Widget _buildDirectDnsControls(BuildContext context, _SettingsDraft draft) {
  final theme = Theme.of(context);
  final colorScheme = theme.colorScheme;
  final customDnsEval = draft.isCustomDnsSelected
      ? draft.evaluateCustomDns(
          requireUrl: draft.showCustomDnsErrors || draft.customDnsUrlTouched,
        )
      : null;
  final testResult = draft.dnsTestResult;

  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      ChoiceField<String>(
        key: const ValueKey('directDnsChoice'),
        initialValue: draft.directDnsKey,
        decoration: const InputDecoration(
          labelText: '加密 DNS',
          helperText: '用于直连图源的域名解析',
          helperMaxLines: 2,
        ),
        items: [
          for (final preset in _SettingsDraft.directDnsPresets)
            DropdownMenuItem<String>(
              value: preset.provider.name,
              child: Text(preset.label),
            ),
          const DropdownMenuItem<String>(
            value: _SettingsDraft.customDnsKey,
            child: Text('自定义 DoH'),
          ),
        ],
        onChanged: draft.setDirectDns,
      ),
      if (draft.isCustomDnsSelected) ...[
        const SizedBox(height: 12),
        FieldBodyHitBoundary(
          child: TextField(
            key: const ValueKey('directDnsCustomUrl'),
            controller: draft.customDnsUrl,
            autocorrect: false,
            enableSuggestions: false,
            keyboardType: TextInputType.url,
            textInputAction: TextInputAction.next,
            decoration: InputDecoration(
              labelText: '自定义 DoH 地址',
              hintText: 'https://dns.example.com/dns-query',
              hintMaxLines: 2,
              helperText: '仅支持 HTTPS，省略路径时默认 /dns-query',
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
            controller: draft.customDnsBootstrapIps,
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
              helperText: '多个 IPv4 或 IPv6 地址用空格或逗号分隔',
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
          onPressed: draft.dnsTestInProgress
              ? null
              : draft.testDirectDnsConnection,
          icon: draft.dnsTestInProgress
              ? const SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              : const Icon(Icons.network_check_outlined, size: 18),
          label: Text(draft.dnsTestInProgress ? '测试中...' : '测试 DNS'),
        ),
      ),
      if (testResult != null) ...[
        const SizedBox(height: 8),
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              testResult.ok ? Icons.check_circle_outline : Icons.error_outline,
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
  required TextInputAction textInputAction,
  required VoidCallback onPick,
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
          textInputAction: textInputAction,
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
        onPressed: onPick,
      ),
    ],
  );
}

Widget _buildSliderControl(
  BuildContext context, {
  Key? sliderKey,
  required String label,
  required double value,
  required double min,
  required double max,
  required int? divisions,
  required String valueLabel,
  required ValueChanged<double>? onChanged,
  bool hideTickMarks = false,
  SemanticFormatterCallback? semanticFormatterCallback,
  String? note,
}) {
  final theme = Theme.of(context);
  final colorScheme = theme.colorScheme;
  final enabled = onChanged != null;
  final disabledForeground = colorScheme.onSurface.withAlpha(97);
  final disabledInactiveTrack = colorScheme.onSurface.withAlpha(31);
  final disabledThumb = Color.alphaBlend(
    disabledForeground,
    colorScheme.surface,
  );
  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Semantics(
        enabled: enabled ? null : false,
        child: Text(
          label,
          style: theme.textTheme.bodyLarge?.copyWith(
            color: enabled ? null : disabledForeground,
            fontWeight: FontWeight.w500,
            fontFeatures: const [FontFeature.tabularFigures()],
          ),
        ),
      ),
      const SizedBox(height: 2),
      SliderTheme(
        data: SliderTheme.of(context).copyWith(
          trackHeight: 4,
          overlayShape: const RoundSliderOverlayShape(overlayRadius: 18),
          tickMarkShape: hideTickMarks ? SliderTickMarkShape.noTickMark : null,
          disabledActiveTrackColor: disabledForeground,
          disabledInactiveTrackColor: disabledInactiveTrack,
          disabledThumbColor: disabledThumb,
        ),
        child: Slider(
          key: sliderKey,
          min: min,
          max: max,
          divisions: divisions,
          value: value,
          label: valueLabel,
          semanticFormatterCallback: semanticFormatterCallback,
          onChanged: onChanged,
        ),
      ),
      if (note != null) ...[
        const SizedBox(height: 2),
        Semantics(
          enabled: enabled ? null : false,
          child: Text(
            note,
            style: theme.textTheme.bodySmall?.copyWith(
              color: enabled
                  ? colorScheme.onSurfaceVariant
                  : colorScheme.onSurfaceVariant.withAlpha(153),
            ),
          ),
        ),
      ],
    ],
  );
}

Widget _buildRequestIntervalField(BuildContext context, _SettingsDraft draft) {
  final theme = Theme.of(context);
  final interval = draft.evaluateRequestInterval();
  final minEmpty = draft.jitterMin.text.trim().isEmpty;
  final maxEmpty = draft.jitterMax.text.trim().isEmpty;
  final minHint = minEmpty && maxEmpty
      ? '默认 1'
      : (minEmpty && interval.max != null ? '同最长' : '1');
  final maxHint = minEmpty && maxEmpty
      ? '默认 4'
      : (maxEmpty && interval.min != null ? '同最短' : '4');

  return Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(
        '直下时各页间随机等待，仅填一端用固定间隔，均留空恢复默认 1–4 秒。',
        style: theme.textTheme.bodySmall?.copyWith(
          color: theme.colorScheme.onSurfaceVariant,
        ),
      ),
      const SizedBox(height: 12),
      _buildResponsivePair(
        breakpoint: 400,
        spacing: 12,
        first: FieldBodyHitBoundary(
          child: TextField(
            key: const ValueKey('requestIntervalMin'),
            controller: draft.jitterMin,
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
            controller: draft.jitterMax,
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
      final sideBySide = constraints.maxWidth >= breakpoint && scaledText <= 18;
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

enum _UnsavedChoice { cancel, discard, save }
