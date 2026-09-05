/// 全局设置:下载/归档/PDF/HTTP。
library;

import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:package_info_plus/package_info_plus.dart';

import '../workers/coordinator_host.dart';
import 'adaptive.dart';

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
  String _appVersion = '';
  String _appBuild = '';
  late String _archiveSource;
  late String _archiveDltype;
  late int _maxConcurrency;
  late int _directConcurrency;
  late int _packConcurrency;
  late bool _pdfCover;
  late double _jpegQuality;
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
    _maxConcurrency = s.maxConcurrency;
    _directConcurrency = s.directConcurrency;
    _packConcurrency = s.packConcurrency;
    _pdfCover = s.pdfCover;
    _jpegQuality = s.jpegQuality.toDouble();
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
    // 软件版本(与 JHenTai setting_about_page 同款 package_info_plus)
    PackageInfo.fromPlatform()
        .then((info) {
          if (!mounted) return;
          setState(() {
            _appVersion = info.version;
            _appBuild = info.buildNumber;
          });
        })
        .catchError((_) {});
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
    'maxConcurrency': _maxConcurrency,
    'directConcurrency': _directConcurrency,
    'packConcurrency': _packConcurrency,
    'pdfCover': _pdfCover,
    'jpegQuality': _jpegQuality,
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
        directConcurrency: _directConcurrency,
        delayJitter: AppSettings.normalizeDelayJitter(
          _jitter.text
              .split(',')
              .map((e) => double.tryParse(e.trim()))
              .whereType<double>(),
        ),
        pdfCover: _pdfCover,
        jpegQuality: _jpegQuality.round(),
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
      );
      await Config(
        accounts: cfg.accounts,
        aahKeys: cfg.aahKeys,
        settings: updated,
      ).save();
      CoordinatorHost.instance.reloadConfig();
      if (mounted) {
        setState(() => _savedDraft = _draftSnapshot());
        if (showSuccess) {
          ScaffoldMessenger.of(context).showSnackBar(
            const SnackBar(content: Text('已保存(新任务生效;任务并发数需重启应用)')),
          );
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
        ScaffoldMessenger.of(
          context,
        ).showSnackBar(SnackBar(content: Text('无法打开系统目录选择器($e),可直接在上方输入路径')));
      }
    }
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
          constraints: const BoxConstraints(maxWidth: 880),
          child: ListView(
            padding: const EdgeInsets.fromLTRB(20, 8, 20, 40),
            children: [
              const SectionHeader('偏好设置', subtitle: '调整下载、封装和网络行为；保存后对新任务生效'),
              _section('图廊'),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('标题优先日语原版'),
                subtitle: const Text(
                  '图廊标题默认显示日语原版(与 JHenTai preferJapaneseTitle 一致);'
                  '关闭后显示罗马音/翻译标题',
                ),
                value: _preferJapaneseTitle,
                onChanged: (v) => setState(() => _preferJapaneseTitle = v),
              ),
              // 转前预览开关已移除:预览/确认由首页「确认后开始」单独控制
              // (与设置侧不再重复;保留历史配置字段兼容旧 config.json)
              _section('下载'),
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
                    tooltip: '系统路径选择器',
                    icon: const Icon(Icons.folder_open),
                    onPressed: () => _pickDir(
                      _downloadDir,
                      defaultPath: Config().downloadDir,
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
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
                    tooltip: '系统路径选择器',
                    icon: const Icon(Icons.folder_open),
                    onPressed: () =>
                        _pickDir(_cacheDir, defaultPath: Config().cacheRootDir),
                  ),
                ],
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('全局任务并发: $_maxConcurrency'),
                subtitle: Slider(
                  min: 1,
                  max: 16,
                  divisions: 15,
                  value: _maxConcurrency.toDouble(),
                  label: '$_maxConcurrency',
                  onChanged: (v) => setState(() => _maxConcurrency = v.round()),
                ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('PDF/CBZ 封装并发: $_packConcurrency'),
                subtitle: Slider(
                  min: 1,
                  max: 16,
                  divisions: 15,
                  value: _packConcurrency.toDouble(),
                  label: '$_packConcurrency',
                  onChanged: (v) =>
                      setState(() => _packConcurrency = v.round()),
                ),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('直下图片并发: $_directConcurrency'),
                subtitle: Slider(
                  min: 1,
                  max: 16,
                  divisions: 15,
                  value: _directConcurrency.toDouble(),
                  label: '$_directConcurrency',
                  onChanged: (v) =>
                      setState(() => _directConcurrency = v.round()),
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
                      decoration: const InputDecoration(labelText: '超时(秒)'),
                    ),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _jitter,
                decoration: const InputDecoration(
                  labelText: '限速抖动区间(秒, 逗号分隔)',
                  hintText: '如 1.0, 4.0',
                ),
              ),
              _section('归档'),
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
                      '决定首页「归档」模式的下载源的专用逻辑:'
                      '自动 = AAH 密钥池 → 官方原图 → 官方重采样(逐级自动升级,后两级耗 GP);'
                      '仅 AAH = 只用密钥池(原图归档);官方 = 从站点下载归档,类型在首页选择。'
                      '「自动」/「AAH」时首页不显示归档类型。首页「自动」模式是另一套逻辑(直下 → AAH → 官方),不受此处影响',
                      style: TextStyle(
                        fontSize: 12,
                        color: Theme.of(context).colorScheme.outline,
                      ),
                    ),
                  ],
                ),
              ),
              _section('PDF'),
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('封面页(标题/链接/汉化标签)'),
                value: _pdfCover,
                onChanged: (v) => setState(() => _pdfCover = v),
              ),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('JPEG 质量: ${_jpegQuality.round()}'),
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
                decoration: const InputDecoration(
                  labelText: 'CJK 字体路径(可选,自动探测系统字体)',
                ),
              ),
              _section('标签汉化 (EhTagTranslation)'),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text(
                  _tagDbLoading
                      ? '更新中...'
                      : _tagDbVersion == null
                      ? '未安装(转换时自动下载)'
                      : '版本: $_tagDbVersion',
                ),
                subtitle: _tagDbUpdatedAt == null
                    ? const Text('标签中文翻译库,数据来自 EhTagTranslation/Database')
                    : Text(
                        '更新时间: ${_tagDbUpdatedAt!.toLocal().toString().substring(0, 16)}',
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
              _section('HTTP'),
              TextField(
                controller: _userAgent,
                decoration: const InputDecoration(labelText: 'User-Agent(可选)'),
              ),
              const SizedBox(height: 12),
              TextField(
                controller: _globalProxy,
                decoration: const InputDecoration(
                  labelText: '全局代理(可选)',
                  hintText: 'http://host:port 或 socks5://host:port(参考 JHenTai 支持 http/socks5/direct)',
                ),
              ),
              _section('关于'),
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: const Text('软件版本'),
                subtitle: Text(
                  _appVersion.isEmpty
                      ? 'EH To PDF'
                      : 'EH To PDF $_appVersion${_appBuild.isEmpty ? '' : '+$_appBuild'}',
                ),
                trailing: const Icon(Icons.info_outline),
              ),
              const SizedBox(height: 24),
              FilledButton.icon(
                onPressed: _save,
                icon: const Icon(Icons.save_outlined),
                label: const Text('保存设置'),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _section(String title) => Padding(
    padding: const EdgeInsets.only(top: 16, bottom: 8),
    child: Text(
      title,
      style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w600),
    ),
  );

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
        SnackBar(content: Text('标签库已更新至 ${db.version}(${db.tagCount} 个标签)')),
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
