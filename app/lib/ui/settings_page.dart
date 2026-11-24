/// 全局设置:下载/归档/PDF/HTTP。
library;

import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';

import '../services/app_log.dart';
import '../services/cache_service.dart';
import '../state.dart';
import '../workers/coordinator_host.dart';
import 'about_page.dart';
import 'log_page.dart';
import 'theme_page.dart';

class SettingsPage extends StatefulWidget {
  const SettingsPage({super.key});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final TextEditingController _downloadDir;
  late final TextEditingController _cacheDir;
  late final TextEditingController _retry;
  late final TextEditingController _timeout;
  late final TextEditingController _jitter;
  late final TextEditingController _cjkFont;
  late final TextEditingController _userAgent;
  late final TextEditingController _globalProxy;
  late bool _preferJapaneseTitle;
  late int _tagDbAutoHours;
  String? _tagDbVersion;
  DateTime? _tagDbUpdatedAt;
  bool _tagDbLoading = false;
  late String _archiveSource;
  late String _archiveDltype;
  late int _archiveConcurrency;
  late int _maxConcurrency;
  late int _directConcurrency;
  late int _packConcurrency;
  late bool _clearCacheOnExit;
  late double _jpegQuality;
  late bool _normalizeImageSize;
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
    _jitter = TextEditingController(
      text: s.delayJitter.map((e) => e.toString()).join(', '),
    );
    _cjkFont = TextEditingController(text: s.cjkFont ?? '');
    _userAgent = TextEditingController(text: s.userAgent ?? '');
    _globalProxy = TextEditingController(text: s.globalProxy ?? '');
    _preferJapaneseTitle = s.preferJapaneseTitle;
    _tagDbAutoHours = s.tagDbAutoUpdateHours;
    _archiveSource = s.archiveSource;
    _archiveDltype = s.archiveDltype;
    _archiveConcurrency = s.archiveConcurrency;
    _maxConcurrency = s.maxConcurrency;
    _directConcurrency = s.directConcurrency;
    _packConcurrency = s.packConcurrency;
    _clearCacheOnExit = s.clearCacheOnExit;
    _jpegQuality = s.jpegQuality.toDouble();
    _normalizeImageSize = s.normalizeImageSize;
    _logLevel = s.logLevel;
    _savedDraft = _draftSnapshot();
    for (final controller in [
      _downloadDir,
      _cacheDir,
      _retry,
      _timeout,
      _jitter,
      _cjkFont,
      _userAgent,
      _globalProxy,
    ]) {
      controller.addListener(_onDraftChanged);
    }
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
    _downloadDir.dispose();
    _cacheDir.dispose();
    _retry.dispose();
    _timeout.dispose();
    _jitter.dispose();
    _cjkFont.dispose();
    _userAgent.dispose();
    _globalProxy.dispose();
    super.dispose();
  }

  void _onDraftChanged() {
    if (mounted) setState(() {});
  }

  String _draftSnapshot() => jsonEncode({
    'downloadDir': _downloadDir.text,
    'cacheDir': _cacheDir.text,
    'retry': _retry.text,
    'timeout': _timeout.text,
    'jitter': _jitter.text,
    'cjkFont': _cjkFont.text,
    'userAgent': _userAgent.text,
    'globalProxy': _globalProxy.text,
    'preferJapaneseTitle': _preferJapaneseTitle,
    'tagDbAutoHours': _tagDbAutoHours,
    'archiveSource': _archiveSource,
    'archiveDltype': _archiveDltype,
    'archiveConcurrency': _archiveConcurrency,
    'maxConcurrency': _maxConcurrency,
    'directConcurrency': _directConcurrency,
    'packConcurrency': _packConcurrency,
    'clearCacheOnExit': _clearCacheOnExit,
    'jpegQuality': _jpegQuality,
    'normalizeImageSize': _normalizeImageSize,
    'logLevel': _logLevel,
  });

  bool get _hasUnsavedChanges => _draftSnapshot() != _savedDraft;

  Future<bool> _save({bool showSuccess = true}) async {
    try {
      final cfg = Config.load();
      final s = cfg.settings;
      final updated = AppSettings(
        processing: s.processing,
        downloadDir: _downloadDir.text.trim().isEmpty
            ? null
            : _downloadDir.text.trim(),
        cacheDir: _cacheDir.text.trim().isEmpty ? null : _cacheDir.text.trim(),
        maxConcurrency: _maxConcurrency,
        packConcurrency: _packConcurrency,
        retry: (int.tryParse(_retry.text) ?? s.retry).clamp(1, 10),
        timeoutSeconds: (int.tryParse(_timeout.text) ?? s.timeoutSeconds).clamp(
          1,
          600,
        ),
        archiveSource: _archiveSource,
        archiveDltype: _archiveDltype,
        archiveConcurrency: _archiveConcurrency,
        directConcurrency: _directConcurrency,
        delayJitter: AppSettings.normalizeDelayJitter(
          _jitter.text
              .split(',')
              .map((e) => double.tryParse(e.trim()))
              .whereType<double>(),
        ),
        // 旧字段仅为配置兼容；生成封面页已统一由首页任务配置控制。
        pdfCover: s.pdfCover,
        jpegQuality: _jpegQuality.round(),
        normalizeImageSize: _normalizeImageSize,
        cjkFont: _cjkFont.text.trim().isEmpty ? null : _cjkFont.text.trim(),
        userAgent: _userAgent.text.trim().isEmpty
            ? null
            : _userAgent.text.trim(),
        globalProxy: _globalProxy.text.trim().isEmpty
            ? null
            : _globalProxy.text.trim(),
        // 域名前置已从产品设置中移除；保存时关闭历史配置，避免隐藏开关
        // 继续影响网络行为。
        domainFronting: false,
        preferJapaneseTitle: _preferJapaneseTitle,
        tagDbAutoUpdateHours: _tagDbAutoHours,
        enablePreview: s.enablePreview,
        themeMode: s.themeMode,
        dynamicColor: s.dynamicColor,
        themeSeedColor: s.themeSeedColor,
        logLevel: _logLevel,
        clearCacheOnExit: _clearCacheOnExit,
      );
      await Config(
        accounts: cfg.accounts,
        aahKeys: cfg.aahKeys,
        settings: updated,
      ).save();
      if (_archiveSource != s.archiveSource &&
          AppState.instance.homeSettings.archiveSource != null) {
        AppState.instance.updateHomeSettings(
          AppState.instance.homeSettings.copyWith(
            archiveSource: _archiveSource,
          ),
        );
      }
      CoordinatorHost.instance.reloadConfig();
      AppLog.instance.setMinimumLevel(_logLevel);
      if (mounted) {
        setState(() => _savedDraft = _draftSnapshot());
        if (showSuccess) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('设置已保存')));
        }
      }
      return true;
    } catch (e) {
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
    if (choice == _UnsavedChoice.save && !await _save(showSuccess: false)) {
      return;
    }
    if (!mounted) return;
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop(result);
    });
  }

  /// 打开系统目录选择器(与 JHenTai 同款 file_picker,Android 走
  /// Storage Access Framework 同样可用)。未设置路径时以当前默认路径
  /// 作为初始目录。
  Future<void> _pickDir(
    TextEditingController ctrl, {
    String? defaultPath,
  }) async {
    try {
      final current = ctrl.text.trim();
      String? initial;
      if (current.isNotEmpty && Directory(current).existsSync()) {
        initial = current;
      } else if (defaultPath != null &&
          defaultPath.isNotEmpty &&
          Directory(defaultPath).existsSync()) {
        initial = defaultPath;
      }
      final dir = await FilePicker.getDirectoryPath(initialDirectory: initial);
      if (dir != null) setState(() => ctrl.text = dir);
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
      child: _settingsScaffold(context),
    );
  }

  Widget _settingsScaffold(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('设置'),
        actions: [
          IconButton(
            tooltip: '保存',
            icon: const Icon(Icons.save_outlined),
            onPressed: _save,
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 720),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 16, 20, 40),
            children: [
              _section('主题', [
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.palette_outlined),
                  title: const Text('主题'),
                  subtitle: Text(_themeSummary()),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () async {
                    await Navigator.of(context).push(
                      MaterialPageRoute<void>(
                        builder: (_) => const ThemePage(),
                      ),
                    );
                    if (mounted) setState(() {});
                  },
                ),
              ]),
              _section('图廊', [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('优先显示日语标题'),
                  subtitle: const Text('无日语标题时显示默认标题'),
                  value: _preferJapaneseTitle,
                  onChanged: (v) => setState(() => _preferJapaneseTitle = v),
                ),
                // 转前预览开关已移除:预览/确认由首页「确认后开始」单独控制
                // (与设置侧不再重复;保留历史配置字段兼容旧 config.json)
              ]),
              _section('下载', [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _downloadDir,
                        decoration: InputDecoration(
                          labelText: '输出目录',
                          hintText: '默认: ${Config().downloadDir}',
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      tooltip: '选择目录',
                      icon: const Icon(Icons.folder_open),
                      onPressed: () => _pickDir(
                        _downloadDir,
                        defaultPath: Config().downloadDir,
                      ),
                    ),
                  ],
                ),
                Row(
                  crossAxisAlignment: CrossAxisAlignment.center,
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _cacheDir,
                        decoration: InputDecoration(
                          labelText: '缓存目录',
                          hintText: '默认: ${Config().cacheRootDir}',
                        ),
                      ),
                    ),
                    const SizedBox(width: 4),
                    IconButton(
                      tooltip: '选择目录',
                      icon: const Icon(Icons.folder_open),
                      onPressed: () => _pickDir(
                        _cacheDir,
                        defaultPath: Config().cacheRootDir,
                      ),
                    ),
                  ],
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.cleaning_services_outlined),
                  title: const Text('清除下载缓存'),
                  subtitle: const Text('保留任务和导出文件'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: _clearCache,
                ),
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('转换完成后清除缓存'),
                  subtitle: const Text('逐项清理，保留导出文件和未完成任务'),
                  value: _clearCacheOnExit,
                  onChanged: (value) =>
                      setState(() => _clearCacheOnExit = value),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('同时下载任务：$_maxConcurrency'),
                  subtitle: Slider(
                    min: 1,
                    max: 16,
                    divisions: 15,
                    value: _maxConcurrency.toDouble(),
                    label: '$_maxConcurrency',
                    onChanged: (v) =>
                        setState(() => _maxConcurrency = v.round()),
                  ),
                ),
                Builder(
                  builder: (_) {
                    final packCap = effectivePdfPackConcurrency(16)
                        .clamp(1, 16)
                        .toInt();
                    final packVal = effectivePdfPackConcurrency(
                      _packConcurrency,
                    ).clamp(1, packCap).toInt();
                    final canEdit = packCap > 1;
                    return ListTile(
                      contentPadding: EdgeInsets.zero,
                      title: Text(
                        packCap < 16
                            ? '同时封装任务：$packVal（当前设备上限 $packCap）'
                            : '同时封装任务：$packVal',
                      ),
                      subtitle: Slider(
                        min: 1,
                        max: packCap.toDouble(),
                        divisions: canEdit ? packCap - 1 : null,
                        value: packVal.toDouble(),
                        label: '$packVal',
                        onChanged: canEdit
                            ? (v) =>
                                  setState(() => _packConcurrency = v.round())
                            : null,
                      ),
                    );
                  },
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('单任务图片并发：$_directConcurrency'),
                  subtitle: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Slider(
                        min: 1,
                        max: 16,
                        divisions: 15,
                        value: _directConcurrency.toDouble(),
                        label: '$_directConcurrency',
                        onChanged: (v) =>
                            setState(() => _directConcurrency = v.round()),
                      ),
                      const Text(
                        '原生直下与普通图源图片下载共用此设置；有状态的图源钩子会顺序处理。',
                        style: TextStyle(fontSize: 12),
                      ),
                    ],
                  ),
                ),
                Row(
                  children: [
                    Expanded(
                      child: TextField(
                        controller: _retry,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: '重试次数'),
                      ),
                    ),
                    const SizedBox(width: 12),
                    Expanded(
                      child: TextField(
                        controller: _timeout,
                        keyboardType: TextInputType.number,
                        decoration: const InputDecoration(labelText: '超时（秒）'),
                      ),
                    ),
                  ],
                ),
                TextField(
                  controller: _jitter,
                  decoration: const InputDecoration(
                    labelText: '请求间隔范围（秒）',
                    hintText: '1.0, 4.0',
                  ),
                ),
              ]),
              _section('归档', [
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 8),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.stretch,
                    children: [
                      SegmentedButton<String>(
                        segments: const [
                          ButtonSegment(value: 'auto', label: Text('自动')),
                          ButtonSegment(value: 'aah', label: Text('仅 AAH')),
                          ButtonSegment(value: 'official', label: Text('官方')),
                        ],
                        selected: {_archiveSource},
                        showSelectedIcon: false,
                        onSelectionChanged: (s) =>
                            setState(() => _archiveSource = s.first),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        '自动：AAH → 官方归档 → 直下。官方归档可能消耗 GP。',
                        style: TextStyle(
                          fontSize: 12,
                          color: Theme.of(context).colorScheme.outline,
                        ),
                      ),
                    ],
                  ),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('归档下载线程：$_archiveConcurrency'),
                  subtitle: Slider(
                    min: 1,
                    max: 16,
                    divisions: 15,
                    value: _archiveConcurrency.toDouble(),
                    label: '$_archiveConcurrency',
                    onChanged: (value) =>
                        setState(() => _archiveConcurrency = value.round()),
                  ),
                ),
              ]),
              _section('PDF', [
                SwitchListTile(
                  contentPadding: EdgeInsets.zero,
                  title: const Text('统一图片尺寸'),
                  subtitle: const Text('按画廊主流尺寸等比例规范化'),
                  value: _normalizeImageSize,
                  onChanged: (value) =>
                      setState(() => _normalizeImageSize = value),
                ),
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  title: Text('JPEG 质量：${_jpegQuality.round()}'),
                  subtitle: Slider(
                    min: 60,
                    max: 100,
                    divisions: 40,
                    value: _jpegQuality,
                    label: '${_jpegQuality.round()}',
                    onChanged: (v) => setState(() => _jpegQuality = v),
                  ),
                ),
                TextField(
                  controller: _cjkFont,
                  decoration: const InputDecoration(labelText: '中文字体（可选）'),
                ),
              ]),
              _section('标签翻译', [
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
                    icon: const Icon(Icons.refresh),
                    onPressed: _tagDbLoading ? null : _updateTagDb,
                  ),
                ),
                DropdownButtonFormField<int>(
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
              ]),
              _section('HTTP', [
                TextField(
                  controller: _userAgent,
                  decoration: const InputDecoration(labelText: 'User-Agent'),
                ),
                TextField(
                  controller: _globalProxy,
                  decoration: const InputDecoration(
                    labelText: '代理（可选）',
                    hintText: 'http://host:port 或 socks5://host:port',
                  ),
                ),
              ]),
              _section('日志', [
                DropdownButtonFormField<String>(
                  initialValue: _logLevel,
                  decoration: const InputDecoration(labelText: '日志等级'),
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
              ]),
              _section('关于', [
                ListTile(
                  contentPadding: EdgeInsets.zero,
                  leading: const Icon(Icons.info_outline),
                  title: const Text('关于'),
                  trailing: const Icon(Icons.chevron_right),
                  onTap: () => Navigator.of(context).push(
                    MaterialPageRoute<void>(builder: (_) => const AboutPage()),
                  ),
                ),
              ]),
              const SizedBox(height: 24),
              FilledButton.icon(
                onPressed: _save,
                icon: const Icon(Icons.save_outlined),
                label: const Text('保存'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _section(String title, List<Widget> children) => Padding(
    padding: const EdgeInsets.only(bottom: 16),
    child: Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(4, 4, 4, 8),
          child: Text(
            title,
            style: Theme.of(context).textTheme.labelLarge?.copyWith(
              color: Theme.of(context).colorScheme.primary,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        Card(
          margin: EdgeInsets.zero,
          child: Padding(
            padding: const EdgeInsets.all(16),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < children.length; i++) ...[
                  if (i > 0) const Divider(height: 20, indent: 16),
                  children[i],
                ],
              ],
            ),
          ),
        ),
      ],
    ),
  );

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
    } catch (error) {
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
      final s = Config.load().settings;
      final db = await TagDb.fetch(
        Config.dataDirPath,
        proxy: s.globalProxy,
        userAgent: s.userAgent,
      );
      if (!mounted) return;
      setState(() {
        _tagDbLoading = false;
        _tagDbVersion = db.version;
        _tagDbUpdatedAt = db.updatedAt;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('标签库已更新：${db.version}（${db.tagCount} 个）')),
      );
    } catch (e) {
      if (!mounted) return;
      setState(() => _tagDbLoading = false);
      ScaffoldMessenger.of(context)
          .showSnackBar(SnackBar(content: Text('标签库更新失败: $e')));
    }
  }
}

enum _UnsavedChoice { cancel, discard, save }
