/// 主页图源平级工作台：中性首页与图源切换、共享输出/校序/质量配置、本地导入及任务队列。
library;

import 'dart:async';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/venera_library.dart';
import '../state.dart';
import 'accounts_page.dart';
import 'adaptive.dart';
import 'browse_sheet.dart';
import 'choice_field.dart';
import 'confirm_dialog.dart';
import 'folder_picker_page.dart';
import 'keys_page.dart';
import 'page_order_page.dart';
import 'preview_sheet.dart';
import 'settings_page.dart';
import 'source_panel.dart';
import 'workspace_picker.dart';

bool selectionHasCancellableTasks(Iterable<ConvertTask> tasks) => tasks.any(
  (t) =>
      t.state == TaskState.queued ||
      t.state == TaskState.running ||
      t.state == TaskState.awaitingConfirm ||
      t.state == TaskState.paused,
);

enum _QueueFilter { all, active, confirm, paused, done, failed }

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _urlController = TextEditingController();
  final _urlFocus = FocusNode();
  final _mobileScrollController = ScrollController();
  final _queueHeaderKey = GlobalKey();
  final Set<String> _selected = {};
  _QueueFilter _filter = _QueueFilter.all;

  bool _pickingFolder = false;
  bool _nativeSelected = false;
  VeneraSource? _selectedSource;
  String? _selectedSourceName;
  List<VeneraSource?> _recentSources = const [];
  String? _ehAccount;
  String? _inputError;
  int _archiveConcurrency = 4;
  int? _archiveConcurrencyDraft;
  bool _savingArchiveConcurrency = false;
  bool _archiveAdvancedExpanded = false;

  HomeSettings get _home => AppState.instance.homeSettings;
  bool get _hasActiveSource => _nativeSelected || _selectedSource != null;

  List<Account> get _enabledAccounts =>
      Config.load().accounts.where((a) => a.enabled).toList(growable: false);

  String? _resolveEhAccount(List<Account> accounts) {
    if (accounts.isEmpty) return null;
    if (_ehAccount != null && accounts.any((a) => a.name == _ehAccount)) {
      return _ehAccount;
    }
    return accounts.first.name;
  }

  String get _activeSourceLabel {
    if (_nativeSelected) {
      final name = _selectedSourceName?.trim();
      return (name != null && name.isNotEmpty) ? name : 'E-Hentai / ExHentai';
    }
    final name = _selectedSourceName?.trim();
    if (name != null && name.isNotEmpty) return name;
    final src = _selectedSource;
    if (src != null) {
      return src.name.isNotEmpty ? src.name : src.key;
    }
    return '';
  }

  @override
  void initState() {
    super.initState();
    AppState.instance.addListener(_onState);
    _ehAccount = _resolveEhAccount(_enabledAccounts);
    _archiveConcurrency = _readArchiveConcurrency();
    _refreshRecentSources(notify: false);
  }

  @override
  void dispose() {
    AppState.instance.removeListener(_onState);
    _mobileScrollController.dispose();
    _urlFocus.dispose();
    _urlController.dispose();
    super.dispose();
  }

  void _onState() {
    if (mounted) {
      _selected.removeWhere((id) => AppState.instance.taskById(id) == null);
      setState(() {});
    }
  }

  void _snack(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  int _clampConcurrency(int value) => value < 1 ? 1 : (value > 16 ? 16 : value);

  int _readArchiveConcurrency({int fallback = 4}) {
    try {
      return _clampConcurrency(Config.load().settings.archiveConcurrency);
    } catch (_) {
      return fallback;
    }
  }

  Future<void> _updateArchiveConcurrency(int value) async {
    final target = _clampConcurrency(value);
    final previous = _archiveConcurrency;
    if (target == previous) {
      if (_archiveConcurrencyDraft != null) {
        setState(() => _archiveConcurrencyDraft = null);
      }
      return;
    }
    setState(() {
      _archiveConcurrency = target;
      _archiveConcurrencyDraft = null;
      _savingArchiveConcurrency = true;
    });
    try {
      await AppState.instance.setArchiveConcurrency(target);
      if (!mounted) return;
      final saved = _readArchiveConcurrency(fallback: target);
      setState(() {
        _archiveConcurrency = saved;
        _savingArchiveConcurrency = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _archiveConcurrency = previous;
        _archiveConcurrencyDraft = null;
        _savingArchiveConcurrency = false;
      });
      _snack('保存归档下载线程失败：$e');
    }
  }

  List<VeneraSource?> _readRecentSources() {
    try {
      return List<VeneraSource?>.unmodifiable(
        VeneraLibrary.instance.recentSources(),
      );
    } catch (_) {
      return const [];
    }
  }

  bool _sameRecentSources(List<VeneraSource?> a, List<VeneraSource?> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x == null || y == null) {
        if (x != y) return false;
      } else if (x.key != y.key ||
          x.scriptUrl != y.scriptUrl ||
          x.version != y.version ||
          x.name != y.name ||
          x.repository != y.repository) {
        return false;
      }
    }
    return true;
  }

  void _refreshRecentSources({bool notify = true}) {
    final next = _readRecentSources();
    if (!notify) {
      _recentSources = next;
      return;
    }
    if (mounted && !_sameRecentSources(_recentSources, next)) {
      setState(() => _recentSources = next);
    }
  }

  void _rememberSource(VeneraSource? source) {
    try {
      unawaited(
        VeneraLibrary.instance
            .rememberSource(source)
            .then((_) => _refreshRecentSources())
            .catchError((_) {}),
      );
    } catch (_) {
      // 忽略落盘失败，不阻塞切换
    }
  }

  void _activateNativeSource({String? displayName}) {
    _rememberSource(null);
    setState(() {
      _nativeSelected = true;
      _selectedSource = null;
      _selectedSourceName = _nonEmptyOr(displayName, 'E-Hentai / ExHentai');
      _ehAccount = _resolveEhAccount(_enabledAccounts);
    });
  }

  void _activateVeneraSource(VeneraSource source, {String? displayName}) {
    final name = _nonEmptyOr(displayName, _sourceLabel(source));
    _rememberSource(source);
    setState(() {
      _nativeSelected = false;
      _selectedSource = source;
      _selectedSourceName = name;
    });
  }

  void _clearActiveSource() {
    final recent = _readRecentSources();
    setState(() {
      _nativeSelected = false;
      _selectedSource = null;
      _selectedSourceName = null;
      _recentSources = recent;
    });
  }

  String _nonEmptyOr(String? value, String fallback) {
    final trimmed = value?.trim();
    return (trimmed != null && trimmed.isNotEmpty) ? trimmed : fallback;
  }

  String _sourceLabel(VeneraSource source) =>
      _nonEmptyOr(source.name, source.key);

  void _applyWorkspaceChoice(WorkspaceChoice picked) {
    if (picked.native) {
      _activateNativeSource(displayName: picked.name);
      return;
    }
    final source = picked.source;
    if (source != null) {
      _activateVeneraSource(source, displayName: picked.name);
    }
  }

  Future<void> _pickSource() async {
    final picked = await pickWorkspaceSource(context);
    if (!mounted) return;
    if (picked != null) {
      _applyWorkspaceChoice(picked);
    }
    _refreshRecentSources();
  }

  void _submitEh() {
    final parsed = parseEhGalleryInputs(_urlController.text);
    if (parsed.errors.isNotEmpty) {
      final details = parsed.errors
          .take(3)
          .map((e) => '第 ${e.line} 行：${e.reason}')
          .join('\n');
      final msg = parsed.errors.length > 3
          ? '$details\n…共 ${parsed.errors.length} 行格式有误'
          : details;
      setState(() => _inputError = msg);
      _snack(
        parsed.errors.length == 1
            ? msg
            : '有 ${parsed.errors.length} 条输入格式有误，请按提示修改',
      );
      return;
    }
    if (parsed.urls.isEmpty) {
      const msg = '请输入至少一个画廊链接或 gid/token';
      setState(() => _inputError = msg);
      _snack(msg);
      return;
    }
    final accounts = _enabledAccounts;
    if (accounts.isEmpty) {
      _snack('请先添加并启用 EH 账号');
      return;
    }
    final accountName = _resolveEhAccount(accounts);
    AppState.instance.submitBatch(
      parsed.urls,
      _home.toOptions(accountName: accountName),
    );
    _urlController.clear();
    if (_inputError != null) {
      setState(() => _inputError = null);
    }
    _snack('已加入 ${parsed.urls.length} 个任务');
  }

  Future<void> _pickLocalFolder() async {
    if (_pickingFolder) return;
    setState(() => _pickingFolder = true);
    try {
      final folder = await chooseFolder(context, images: true);
      if (!mounted) return;
      if (folder == null || folder.trim().isEmpty) return;
      AppState.instance.submitFolder(folder, _home.toOptions());
      _snack('已加入本地文件夹，等待校序，请在任务卡点击“校对顺序”继续');
    } catch (e) {
      if (!mounted) return;
      _snack('导入本地文件夹失败：$e');
    } finally {
      if (mounted) {
        setState(() => _pickingFolder = false);
      }
    }
  }

  Future<void> _pasteClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      _snack('剪贴板中没有可用内容');
      return;
    }
    final current = _urlController.text.trim();
    _urlController.text = current.isEmpty ? text : '$current\n$text';
    _urlController.selection = TextSelection.collapsed(
      offset: _urlController.text.length,
    );
    if (_inputError != null) {
      setState(() => _inputError = null);
    }
    _urlFocus.requestFocus();
  }

  void _scrollToQueue() {
    final ctx = _queueHeaderKey.currentContext;
    if (ctx != null) {
      Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOut,
      );
      return;
    }
    if (_mobileScrollController.hasClients) {
      _mobileScrollController.animateTo(
        _mobileScrollController.position.maxScrollExtent,
        duration: const Duration(milliseconds: 280),
        curve: Curves.easeOut,
      );
    }
  }

  // ------------------------------------------------------------ 队列管理菜单

  Future<void> _queueAction(String action) async {
    final state = AppState.instance;
    final allTasks = state.tasks;
    switch (action) {
      case 'pause_all':
        final active = allTasks
            .where(
              (t) =>
                  t.state == TaskState.queued ||
                  t.state == TaskState.running ||
                  t.state == TaskState.awaitingConfirm,
            )
            .length;
        if (active == 0) {
          _snack('没有进行中的任务');
          return;
        }
        state.pauseAll();
      case 'resume_all':
        final paused = allTasks
            .where((t) => t.state == TaskState.paused)
            .length;
        if (paused == 0) {
          _snack('没有已暂停的任务');
          return;
        }
        state.resumeAll();
      case 'retry_failed':
        final failed = allTasks
            .where((t) => t.state == TaskState.failed)
            .length;
        if (failed == 0) {
          _snack('没有失败的任务');
          return;
        }
        state.retryAllFailed();
        _snack('已重新尝试 $failed 个失败任务');
      case 'clear_finished':
        final finished = allTasks
            .where(
              (t) =>
                  t.state == TaskState.done ||
                  t.state == TaskState.failed ||
                  t.state == TaskState.cancelled,
            )
            .length;
        if (finished == 0) {
          _snack('没有已完成/失败的任务');
          return;
        }
        final ok = await showEhConfirm(
          context,
          title: '清空已结束任务',
          content: '移除 $finished 个已结束任务？',
          okText: '清空',
        );
        if (ok) state.clearFinished();
      case 'clear_all':
        if (allTasks.isEmpty) {
          _snack('队列为空');
          return;
        }
        final active = state.activeCount;
        final ok = await showEhConfirm(
          context,
          title: '清空全部队列',
          content: active > 0
              ? '取消运行中的任务并清空队列？'
              : '移除全部 ${allTasks.length} 个任务？',
          okText: '清空',
          danger: true,
        );
        if (ok) state.clearAll();
    }
  }

  // ------------------------------------------------------------ 批量操作

  void _toggleSelect(String id, bool? v) {
    setState(() {
      if (v == true) {
        _selected.add(id);
      } else {
        _selected.remove(id);
      }
    });
  }

  void _selectAll(List<ConvertTask> currentTasks) {
    setState(() {
      final ids = currentTasks.map((t) => t.id).toSet();
      if (ids.isNotEmpty && ids.every(_selected.contains)) {
        _selected.removeAll(ids);
      } else {
        _selected.addAll(ids);
      }
    });
  }

  Future<void> _batchAction(String op) async {
    final ids = _selected.toList();
    if (ids.isEmpty) {
      _snack('请先选择任务');
      return;
    }
    final n = ids.length;
    bool ok = true;
    bool deleteFiles = false;
    if (op == 'cancel') {
      ok = await showEhConfirm(
        context,
        title: '批量取消',
        content: '取消所选 $n 个任务？',
        okText: '取消任务',
        danger: true,
      );
    } else if (op == 'delete') {
      final r = await showEhDeleteConfirm(
        context,
        title: '删除所选任务？',
        content: '删除所选 $n 个任务？运行中的任务会先取消。',
      );
      if (r == null) {
        ok = false;
      } else {
        deleteFiles = r.deleteFiles;
      }
    }
    if (!ok || !mounted) return;
    final state = AppState.instance;
    switch (op) {
      case 'pause':
        state.batchPause(ids);
      case 'resume':
        state.batchResume(ids);
      case 'cancel':
        state.batchCancel(ids);
      case 'delete':
        state.batchRemove(ids, deleteFiles: deleteFiles);
    }
    setState(() => _selected.removeAll(ids));
  }

  // ------------------------------------------------------------ 路由与菜单

  void _openEhBrowse({String initialKind = 'favorites'}) {
    final accountName = _resolveEhAccount(_enabledAccounts);
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      constraints: const BoxConstraints(maxWidth: 980),
      builder: (_) =>
          BrowseSheet(initialKind: initialKind, initialAccount: accountName),
    );
  }

  Future<void> _openAccounts() => _openPage(const AccountsPage());

  Future<void> _openPage(Widget page) async {
    await Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => page));
    if (!mounted) return;
    if (page is SettingsPage) {
      final next = _readArchiveConcurrency(fallback: _archiveConcurrency);
      if (next != _archiveConcurrency) {
        setState(() => _archiveConcurrency = next);
      }
    } else if (page is AccountsPage) {
      setState(() => _ehAccount = _resolveEhAccount(_enabledAccounts));
    }
  }

  Widget _queueMenu() => PopupMenuButton<String>(
    tooltip: '队列管理',
    icon: const Icon(Icons.more_horiz_rounded),
    onSelected: _queueAction,
    itemBuilder: (_) => const [
      PopupMenuItem(
        value: 'pause_all',
        child: ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.pause_circle_outline),
          title: Text('全部暂停'),
        ),
      ),
      PopupMenuItem(
        value: 'resume_all',
        child: ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.play_circle_outline),
          title: Text('全部继续'),
        ),
      ),
      PopupMenuItem(
        value: 'retry_failed',
        child: ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.refresh_rounded),
          title: Text('重试全部失败任务'),
        ),
      ),
      PopupMenuDivider(),
      PopupMenuItem(
        value: 'clear_finished',
        child: ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.cleaning_services_outlined),
          title: Text('清空已结束任务'),
        ),
      ),
      PopupMenuItem(
        value: 'clear_all',
        child: ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.delete_sweep_outlined),
          title: Text('清空全部队列'),
        ),
      ),
    ],
  );

  List<ConvertTask> _filterTasks(List<ConvertTask> all) {
    return switch (_filter) {
      _QueueFilter.all => all,
      _QueueFilter.active =>
        all
            .where(
              (t) =>
                  t.state == TaskState.queued || t.state == TaskState.running,
            )
            .toList(growable: false),
      _QueueFilter.confirm =>
        all
            .where((t) => t.state == TaskState.awaitingConfirm)
            .toList(growable: false),
      _QueueFilter.paused =>
        all.where((t) => t.state == TaskState.paused).toList(growable: false),
      _QueueFilter.done =>
        all.where((t) => t.state == TaskState.done).toList(growable: false),
      _QueueFilter.failed =>
        all
            .where(
              (t) =>
                  t.state == TaskState.failed || t.state == TaskState.cancelled,
            )
            .toList(growable: false),
    };
  }

  @override
  Widget build(BuildContext context) {
    final state = AppState.instance;
    final tasks = state.tasks;
    final selectedTasks = tasks.where((t) => _selected.contains(t.id));
    final canPause = selectedTasks.any(
      (t) =>
          t.state == TaskState.queued ||
          (t.state == TaskState.running &&
              t.stage != 'building' &&
              t.stage != 'waiting_build') ||
          t.state == TaskState.awaitingConfirm,
    );
    final canResume = selectedTasks.any((t) => t.state == TaskState.paused);
    final canCancel = selectionHasCancellableTasks(selectedTasks);

    return LayoutBuilder(
      builder: (context, constraints) {
        final desktop = constraints.maxWidth >= AppBreakpoints.wide;
        final splitView =
            desktop ||
            (constraints.maxWidth >= AppBreakpoints.medium &&
                constraints.maxHeight < AppBreakpoints.shortHeight);

        return Scaffold(
          appBar: AppBar(
            title: const Text('图源工作台'),
            actions: [
              if (!splitView && tasks.isNotEmpty)
                TextButton.icon(
                  onPressed: _scrollToQueue,
                  icon: const Icon(
                    Icons.format_list_bulleted_rounded,
                    size: 18,
                  ),
                  label: Text('队列 ${tasks.length}'),
                ),
              if (!desktop)
                IconButton(
                  tooltip: '设置',
                  icon: const Icon(Icons.tune_rounded),
                  onPressed: () => _openPage(const SettingsPage()),
                ),
              const SizedBox(width: 4),
            ],
          ),
          body: desktop
              ? Row(
                  children: [
                    NavigationRail(
                      selectedIndex: 0,
                      minWidth: 76,
                      scrollable: true,
                      leading: Padding(
                        padding: const EdgeInsets.symmetric(vertical: 10),
                        child: SvgPicture.asset(
                          'assets/icons/small.svg',
                          width: 32,
                          height: 32,
                          excludeFromSemantics: true,
                        ),
                      ),
                      destinations: const [
                        NavigationRailDestination(
                          icon: Icon(Icons.dashboard_outlined),
                          selectedIcon: Icon(Icons.dashboard_rounded),
                          label: Text('工作台'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.travel_explore_outlined),
                          selectedIcon: Icon(Icons.travel_explore_rounded),
                          label: Text('图源'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.folder_open_outlined),
                          selectedIcon: Icon(Icons.folder_open_rounded),
                          label: Text('本地'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.tune_outlined),
                          selectedIcon: Icon(Icons.tune_rounded),
                          label: Text('设置'),
                        ),
                      ],
                      onDestinationSelected: (i) {
                        switch (i) {
                          case 1:
                            _pickSource();
                          case 2:
                            _pickLocalFolder();
                          case 3:
                            _openPage(const SettingsPage());
                        }
                      },
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(
                      child: _buildWorkspace(
                        state,
                        tasks,
                        desktop: true,
                        splitView: true,
                      ),
                    ),
                  ],
                )
              : _buildWorkspace(
                  state,
                  tasks,
                  desktop: false,
                  splitView: splitView,
                ),
          bottomNavigationBar: _selected.isEmpty
              ? null
              : SafeArea(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 4,
                    ),
                    decoration: BoxDecoration(
                      color: Theme.of(context).colorScheme.surfaceContainerHigh,
                      border: Border(
                        top: BorderSide(
                          color: Theme.of(context).colorScheme.outlineVariant,
                        ),
                      ),
                    ),
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          Text(
                            '已选 ${_selected.length} 项',
                            style: Theme.of(context).textTheme.labelLarge,
                          ),
                          const SizedBox(width: 6),
                          TextButton(
                            onPressed: () => setState(_selected.clear),
                            child: const Text('清除选择'),
                          ),
                          const SizedBox(width: 4),
                          IconButton(
                            tooltip: '批量暂停',
                            icon: const Icon(Icons.pause_circle_outline),
                            onPressed: canPause
                                ? () => _batchAction('pause')
                                : null,
                          ),
                          IconButton(
                            tooltip: '批量继续',
                            icon: const Icon(Icons.play_circle_outline),
                            onPressed: canResume
                                ? () => _batchAction('resume')
                                : null,
                          ),
                          if (canCancel)
                            IconButton(
                              tooltip: '批量取消任务',
                              icon: const Icon(Icons.close),
                              onPressed: () => _batchAction('cancel'),
                            ),
                          IconButton(
                            tooltip: '删除所选',
                            icon: const Icon(Icons.delete_outline),
                            onPressed: () => _batchAction('delete'),
                          ),
                        ],
                      ),
                    ),
                  ),
                ),
        );
      },
    );
  }

  Widget _buildWorkspace(
    AppState state,
    List<ConvertTask> tasks, {
    required bool desktop,
    required bool splitView,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    var active = 0;
    var awaiting = 0;
    var paused = 0;
    var done = 0;
    var failed = 0;
    for (final t in tasks) {
      switch (t.state) {
        case TaskState.queued:
        case TaskState.running:
          active++;
        case TaskState.awaitingConfirm:
          active++;
          awaiting++;
        case TaskState.paused:
          paused++;
        case TaskState.done:
          done++;
        case TaskState.failed:
        case TaskState.cancelled:
          failed++;
      }
    }

    final visibleTasks = _filterTasks(tasks);
    final allVisibleSelected =
        visibleTasks.isNotEmpty &&
        visibleTasks.every((t) => _selected.contains(t.id));

    final header = Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 10,
                  runSpacing: 4,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('任务队列', style: theme.textTheme.titleMedium),
                    Text(
                      '进行 $active · 完成 $done'
                      '${paused > 0 ? ' · 暂停 $paused' : ''}'
                      '${failed > 0 ? ' · 异常 $failed' : ''}',
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: colors.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
              if (visibleTasks.isNotEmpty)
                TextButton(
                  onPressed: () => _selectAll(visibleTasks),
                  child: Text(allVisibleSelected ? '取消全选' : '全选'),
                ),
              _queueMenu(),
            ],
          ),
          if (tasks.length > 1 &&
              (active > 0 ||
                  awaiting > 0 ||
                  paused > 0 ||
                  done > 0 ||
                  failed > 0))
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.only(top: 4, bottom: 2),
              child: Row(
                children: [
                  _filterChip('全部 (${tasks.length})', _QueueFilter.all),
                  if (active - awaiting > 0)
                    _filterChip(
                      '进行中 (${active - awaiting})',
                      _QueueFilter.active,
                    ),
                  if (awaiting > 0)
                    _filterChip('待确认 ($awaiting)', _QueueFilter.confirm),
                  if (paused > 0)
                    _filterChip('已暂停 ($paused)', _QueueFilter.paused),
                  if (done > 0) _filterChip('已完成 ($done)', _QueueFilter.done),
                  if (failed > 0)
                    _filterChip('异常 ($failed)', _QueueFilter.failed),
                ],
              ),
            ),
        ],
      ),
    );

    final workspacePane = _buildWorkspacePane(context);

    final queue = CustomScrollView(
      controller: splitView ? null : _mobileScrollController,
      slivers: [
        if (!splitView)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 16),
              child: workspacePane,
            ),
          ),
        SliverToBoxAdapter(
          child: splitView
              ? header
              : KeyedSubtree(key: _queueHeaderKey, child: header),
        ),
        if (visibleTasks.isEmpty)
          SliverToBoxAdapter(
            child: Card(
              margin: const EdgeInsets.only(top: 4, bottom: 16),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 26,
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      tasks.isEmpty
                          ? Icons.inbox_outlined
                          : Icons.filter_list_off_rounded,
                      size: 28,
                      color: colors.onSurfaceVariant,
                    ),
                    const SizedBox(height: 10),
                    Text(
                      tasks.isEmpty
                          ? (state.ready ? '队列空闲' : '正在启动')
                          : '当前筛选下无任务',
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      tasks.isEmpty
                          ? (state.ready ? '选择图源或导入本地文件夹后即可开始转换' : '正在恢复持久化队列…')
                          : '切换到「全部」查看其余 ${tasks.length} 个任务',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                        height: 1.5,
                      ),
                    ),
                    if (tasks.isNotEmpty && _filter != _QueueFilter.all) ...[
                      const SizedBox(height: 10),
                      TextButton(
                        onPressed: () =>
                            setState(() => _filter = _QueueFilter.all),
                        child: const Text('查看全部任务'),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          )
        else
          SliverPadding(
            padding: const EdgeInsets.only(bottom: 20),
            sliver: SliverList.builder(
              addAutomaticKeepAlives: false,
              itemCount: visibleTasks.length,
              itemBuilder: (_, i) {
                final task = visibleTasks[i];
                return _TaskCard(
                  key: ValueKey(task.id),
                  task: task,
                  selected: _selected.contains(task.id),
                  onSelectChanged: (v) => _toggleSelect(task.id, v),
                );
              },
            ),
          ),
      ],
    );

    return SafeArea(
      top: false,
      child: Align(
        alignment: Alignment.topCenter,
        child: ConstrainedBox(
          constraints: BoxConstraints(maxWidth: splitView ? 1520 : 760),
          child: Padding(
            padding: EdgeInsets.fromLTRB(
              desktop ? 24 : 12,
              12,
              desktop ? 24 : 12,
              0,
            ),
            child: splitView
                ? LayoutBuilder(
                    builder: (_, paneConstraints) {
                      final queueWidth = desktop
                          ? (paneConstraints.maxWidth * 0.36).clamp(
                              340.0,
                              460.0,
                            )
                          : (paneConstraints.maxWidth * 0.42).clamp(
                              260.0,
                              340.0,
                            );
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Expanded(
                            child: SingleChildScrollView(
                              primary: false,
                              padding: const EdgeInsets.only(bottom: 20),
                              child: workspacePane,
                            ),
                          ),
                          SizedBox(width: desktop ? 20 : 12),
                          SizedBox(width: queueWidth, child: queue),
                        ],
                      );
                    },
                  )
                : queue,
          ),
        ),
      ),
    );
  }

  Widget _filterChip(String label, _QueueFilter value) {
    final selected = _filter == value;
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ChoiceChip(
        label: Text(label),
        selected: selected,
        showCheckmark: false,
        onSelected: (_) => setState(() => _filter = value),
      ),
    );
  }

  Widget _buildWorkspacePane(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildSourceBar(context),
        if (_nativeSelected) ...[
          const SizedBox(height: 12),
          _buildNativeWorkspace(context),
        ] else if (_selectedSource != null) ...[
          const SizedBox(height: 12),
          _buildExternalSourceWorkspace(_selectedSource!),
        ],
        const SizedBox(height: 12),
        _buildSharedOutputCard(context),
      ],
    );
  }

  Widget _buildSourceBar(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    final localButton = OutlinedButton.icon(
      key: const ValueKey('pickLocalFolderButton'),
      onPressed: _pickingFolder ? null : _pickLocalFolder,
      icon: _pickingFolder
          ? const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.folder_open_rounded, size: 18),
      label: Text(_pickingFolder ? '正在打开目录…' : '本地文件夹'),
    );

    if (!_hasActiveSource) {
      final recent = _recentSources.take(3).toList(growable: false);
      return Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                children: [
                  Expanded(
                    child: Text(
                      '图源入口',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.titleMedium?.copyWith(height: 1.3),
                    ),
                  ),
                  if (recent.isNotEmpty) ...[
                    const SizedBox(width: 8),
                    Text(
                      '最近使用',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                        height: 1.35,
                      ),
                    ),
                  ],
                ],
              ),
              if (recent.isNotEmpty) ...[
                const SizedBox(height: 10),
                SingleChildScrollView(
                  key: const ValueKey('recentSourcesRow'),
                  scrollDirection: Axis.horizontal,
                  child: Row(
                    key: const ValueKey('recentSourcesList'),
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      for (var i = 0; i < recent.length; i++) ...[
                        if (i > 0) const SizedBox(width: 8),
                        _buildRecentSourceButton(recent[i]),
                      ],
                    ],
                  ),
                ),
              ],
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  OutlinedButton.icon(
                    key: const ValueKey('pickWorkspaceSourceButton'),
                    onPressed: _pickSource,
                    icon: const Icon(Icons.travel_explore_rounded, size: 18),
                    label: const Text('全部图源'),
                  ),
                  localButton,
                ],
              ),
            ],
          ),
        ),
      );
    }

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: colors.primaryContainer,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  alignment: Alignment.center,
                  child: Icon(
                    _nativeSelected
                        ? Icons.language_rounded
                        : Icons.auto_stories_rounded,
                    size: 19,
                    color: colors.onPrimaryContainer,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        _activeSourceLabel,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleMedium?.copyWith(
                          height: 1.3,
                        ),
                      ),
                      const SizedBox(height: 2),
                      Text(
                        _nativeSelected ? '内置图源' : '外部图源',
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                          height: 1.4,
                        ),
                      ),
                    ],
                  ),
                ),
                IconButton(
                  key: const ValueKey('clearWorkspaceSourceButton'),
                  tooltip: '返回图源入口',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.close_rounded, size: 20),
                  onPressed: _clearActiveSource,
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  key: const ValueKey('pickWorkspaceSourceButton'),
                  onPressed: _pickSource,
                  icon: const Icon(Icons.swap_horiz_rounded, size: 18),
                  label: const Text('切换图源'),
                ),
                localButton,
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildRecentSourceButton(VeneraSource? source) {
    final isNative = source == null;
    final label = isNative ? 'E-Hentai / ExHentai' : _sourceLabel(source);
    return FilledButton.tonalIcon(
      key: ValueKey(
        isNative
            ? 'recentSource:native'
            : 'recentSource:${source.key}:${source.scriptUrl}',
      ),
      onPressed: () {
        if (isNative) {
          _activateNativeSource();
        } else {
          _activateVeneraSource(source);
        }
      },
      icon: Icon(
        isNative ? Icons.language_rounded : Icons.auto_stories_rounded,
        size: 18,
      ),
      label: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 168),
        child: Text(label, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
  }

  Widget _buildSharedOutputCard(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final options = _home;
    final update = AppState.instance.updateHomeSettings;

    return Card(
      margin: EdgeInsets.zero,
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Text(
                  '导出设置',
                  style: theme.textTheme.titleSmall?.copyWith(height: 1.35),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '全图源与本地目录共用',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    textAlign: TextAlign.end,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 5,
                  ),
                  decoration: BoxDecoration(
                    color: colors.surfaceContainerHigh,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: colors.outlineVariant),
                  ),
                  child: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.picture_as_pdf_outlined,
                        size: 14,
                        color: colors.primary,
                      ),
                      const SizedBox(width: 4),
                      Text(
                        'PDF 必出',
                        style: theme.textTheme.labelMedium?.copyWith(
                          color: colors.onSurface,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                    ],
                  ),
                ),
                FilterChip(
                  label: const Text('导出 CBZ'),
                  selected: options.cbz,
                  onSelected: (v) => update(options.copyWith(cbz: v)),
                ),
                FilterChip(
                  label: const Text('保留封面'),
                  selected: options.cover,
                  onSelected: (v) => update(options.copyWith(cover: v)),
                ),
                FilterChip(
                  label: const Text('合成前校序'),
                  tooltip: '合成 PDF 前调整页面顺序',
                  selected: options.reviewPages,
                  onSelected: (v) => update(options.copyWith(reviewPages: v)),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildExternalSourceWorkspace(VeneraSource source) {
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: KeyedSubtree(
          key: ValueKey(source.key),
          child: SourcePanel(source: source),
        ),
      ),
    );
  }

  Widget _buildNativeWorkspace(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final options = _home;
    final mode = options.mode == 'archive' ? 'archive' : 'direct';
    final source = options.archiveSource == 'official' ? 'official' : 'aah';
    final update = AppState.instance.updateHomeSettings;
    final accounts = _enabledAccounts;
    final activeAccount = _resolveEhAccount(accounts);
    if (activeAccount != _ehAccount) {
      _ehAccount = activeAccount;
    }

    final modeRouteHint = switch (mode) {
      'archive' => source == 'official' ? '官方归档（可能消耗 GP）' : 'AAH 节点归档',
      _ => options.imageSize == 'original' ? '原图直连' : '1280px 重采样直连',
    };

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.enter, control: true):
            _submitEh,
        const SingleActivator(LogicalKeyboardKey.enter, meta: true): _submitEh,
      },
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (accounts.isEmpty)
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                  decoration: BoxDecoration(
                    color: colors.errorContainer.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Icon(
                        Icons.person_off_outlined,
                        size: 18,
                        color: colors.error,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '尚未启用 EH 账号，请先添加并启用账号',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: colors.error,
                            height: 1.45,
                          ),
                        ),
                      ),
                      TextButton(
                        onPressed: _openAccounts,
                        child: const Text('去配置'),
                      ),
                    ],
                  ),
                )
              else
                ChoiceField<String>(
                  key: ValueKey((
                    'eh_account',
                    activeAccount,
                    accounts.map((a) => a.name).join('\u0000'),
                  )),
                  isExpanded: true,
                  initialValue: activeAccount,
                  decoration: const InputDecoration(
                    labelText: 'EH 账号',
                    isDense: true,
                  ),
                  items: [
                    for (final a in accounts)
                      DropdownMenuItem(
                        value: a.name,
                        child: Text(
                          a.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: (v) {
                    if (v != null) {
                      setState(() => _ehAccount = v);
                    }
                  },
                ),
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilledButton.tonalIcon(
                    key: const ValueKey('ehBrowseFavoritesButton'),
                    onPressed: () => _openEhBrowse(initialKind: 'favorites'),
                    icon: const Icon(Icons.bookmarks_outlined, size: 17),
                    label: const Text('收藏夹'),
                  ),
                  FilledButton.tonalIcon(
                    key: const ValueKey('ehBrowseSearchButton'),
                    onPressed: () => _openEhBrowse(initialKind: 'search'),
                    icon: const Icon(Icons.search_rounded, size: 17),
                    label: const Text('站内搜索'),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('ehAccountsButton'),
                    onPressed: _openAccounts,
                    icon: const Icon(Icons.people_outline, size: 17),
                    label: const Text('账号管理'),
                  ),
                  OutlinedButton.icon(
                    key: const ValueKey('ehKeysButton'),
                    onPressed: () => _openPage(const KeysPage()),
                    icon: const Icon(Icons.key_outlined, size: 17),
                    label: const Text('归档密钥'),
                  ),
                ],
              ),
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 14),
                child: Divider(height: 1),
              ),
              OverflowBar(
                alignment: MainAxisAlignment.spaceBetween,
                spacing: 8,
                overflowSpacing: 6,
                children: [
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _urlController,
                    builder: (_, value, _) {
                      final parsed = parseEhGalleryInputs(value.text);
                      final hasErr = parsed.errors.isNotEmpty;
                      final hasAny = parsed.urls.isNotEmpty || hasErr;
                      return Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('画廊链接 / 标识', style: theme.textTheme.titleMedium),
                          if (hasAny) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 2,
                              ),
                              decoration: BoxDecoration(
                                color: hasErr
                                    ? colors.errorContainer
                                    : colors.primaryContainer,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                hasErr
                                    ? '${parsed.urls.length} 有效 · ${parsed.errors.length} 有误'
                                    : '${parsed.urls.length} 条',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: hasErr
                                      ? colors.onErrorContainer
                                      : colors.onPrimaryContainer,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ],
                        ],
                      );
                    },
                  ),
                  Wrap(
                    spacing: 4,
                    runSpacing: 4,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      ValueListenableBuilder<TextEditingValue>(
                        valueListenable: _urlController,
                        builder: (_, value, _) => value.text.isEmpty
                            ? const SizedBox.shrink()
                            : IconButton(
                                tooltip: '清空输入',
                                visualDensity: VisualDensity.compact,
                                icon: const Icon(Icons.clear_rounded, size: 18),
                                onPressed: () {
                                  _urlController.clear();
                                  if (_inputError != null) {
                                    setState(() => _inputError = null);
                                  }
                                },
                              ),
                      ),
                      OutlinedButton.icon(
                        onPressed: _pasteClipboard,
                        icon: const Icon(Icons.content_paste_rounded, size: 15),
                        label: const Text('粘贴'),
                      ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 12),
              TextField(
                key: const ValueKey('galleryUrlInput'),
                controller: _urlController,
                focusNode: _urlFocus,
                minLines: 3,
                maxLines: 6,
                style: theme.textTheme.bodyMedium?.copyWith(height: 1.5),
                onChanged: (_) {
                  if (_inputError != null) {
                    setState(() => _inputError = null);
                  }
                },
                decoration: InputDecoration(
                  hintText: '粘贴 E-Hentai / ExHentai 画廊、/s/ 图页链接或 gid/token（如 123456/0123456789），每行一条',
                  hintMaxLines: 2,
                  helperText: '支持批量提交，Ctrl/Cmd + Enter 快捷入队',
                  helperMaxLines: 2,
                  errorText: _inputError,
                  errorMaxLines: 4,
                ),
              ),
              const SizedBox(height: 14),
              _buildChoiceSection(
                context,
                title: '下载方式',
                labels: const {'direct': '直下', 'archive': '归档'},
                value: mode,
                onChanged: (v) => update(options.copyWith(mode: v)),
                trailingText: modeRouteHint,
              ),
              ChoiceSectionTransition(
                child: Column(
                  key: ValueKey(mode),
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (mode == 'direct') ...[
                      const SizedBox(height: 14),
                      _buildChoiceSection(
                        context,
                        title: '直下画质',
                        labels: const {
                          'resample': '重采样 1280px',
                          'original': '原图',
                        },
                        value: options.imageSize,
                        onChanged: (v) =>
                            update(options.copyWith(imageSize: v)),
                      ),
                    ],
                    if (mode == 'archive') ...[
                      const SizedBox(height: 14),
                      _buildChoiceSection(
                        context,
                        title: '归档来源',
                        labels: const {'aah': 'AAH', 'official': '官方'},
                        value: source,
                        onChanged: (v) =>
                            update(options.copyWith(archiveSource: v)),
                      ),
                      const SizedBox(height: 16),
                      ChoiceField<String>(
                        key: ValueKey(('eh_dltype', options.dltype, source)),
                        isExpanded: true,
                        initialValue: options.dltype,
                        decoration: InputDecoration(
                          labelText: '归档画质',
                          helperText: source == 'aah'
                              ? '重采样需节点返回对应画质地址，否则会失败'
                              : null,
                          helperMaxLines: 2,
                        ),
                        items: const [
                          DropdownMenuItem(value: 'org', child: Text('原图归档')),
                          DropdownMenuItem(value: 'res', child: Text('重采样归档')),
                        ],
                        onChanged: (v) {
                          if (v != null) {
                            update(options.copyWith(dltype: v));
                          }
                        },
                      ),
                      const SizedBox(height: 14),
                      _buildArchiveConcurrencySection(context),
                    ],
                  ],
                ),
              ),
              const SizedBox(height: 14),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  FilterChip(
                    label: const Text('下载前确认'),
                    tooltip: '下载前预览画廊信息与归档消耗',
                    selected: options.confirm,
                    onSelected: (v) => update(options.copyWith(confirm: v)),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: _urlController,
                builder: (_, value, _) => FilledButton.icon(
                  key: const ValueKey('submitDownloadButton'),
                  onPressed: value.text.trim().isEmpty ? null : _submitEh,
                  icon: const Icon(Icons.play_arrow_rounded),
                  label: const Text('开始转换'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildArchiveConcurrencySection(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final animationDuration = MediaQuery.disableAnimationsOf(context)
        ? Duration.zero
        : const Duration(milliseconds: 200);
    const animationCurve = Curves.easeOutCubic;
    final current = _clampConcurrency(
      _archiveConcurrencyDraft ?? _archiveConcurrency,
    );
    return Material(
      color: colors.surfaceContainerLow,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: colors.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          InkWell(
            key: const ValueKey('archiveConcurrencyToggle'),
            onTap: () => setState(
              () => _archiveAdvancedExpanded = !_archiveAdvancedExpanded,
            ),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  Icon(
                    Icons.tune_rounded,
                    size: 16,
                    color: colors.onSurfaceVariant,
                  ),
                  const SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '归档下载线程',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.labelLarge?.copyWith(height: 1.3),
                    ),
                  ),
                  if (_savingArchiveConcurrency) ...[
                    const SizedBox(
                      width: 14,
                      height: 14,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    ),
                    const SizedBox(width: 8),
                  ],
                  Text(
                    '$current 线程',
                    key: const ValueKey('archiveConcurrencyValue'),
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.primary,
                      fontWeight: FontWeight.w600,
                      height: 1.3,
                    ),
                  ),
                  const SizedBox(width: 4),
                  AnimatedRotation(
                    turns: _archiveAdvancedExpanded ? 0.5 : 0.0,
                    duration: animationDuration,
                    curve: animationCurve,
                    child: Icon(
                      Icons.expand_more_rounded,
                      size: 18,
                      color: colors.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
          ChoiceSectionTransition(
            duration: animationDuration,
            alignment: Alignment.topCenter,
            child: _archiveAdvancedExpanded
                ? Padding(
                    padding: const EdgeInsets.fromLTRB(8, 0, 8, 10),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: [
                        Divider(height: 1, color: colors.outlineVariant),
                        const SizedBox(height: 6),
                        Row(
                          children: [
                            IconButton(
                              key: const ValueKey(
                                'archiveConcurrencyDecrement',
                              ),
                              tooltip: '减少线程',
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.remove_rounded, size: 18),
                              onPressed:
                                  _savingArchiveConcurrency || current <= 1
                                  ? null
                                  : () =>
                                        _updateArchiveConcurrency(current - 1),
                            ),
                            Expanded(
                              child: Slider(
                                key: const ValueKey('archiveConcurrencySlider'),
                                value: current.toDouble(),
                                min: 1,
                                max: 16,
                                divisions: 15,
                                label: '$current',
                                onChanged: _savingArchiveConcurrency
                                    ? null
                                    : (v) => setState(
                                        () => _archiveConcurrencyDraft =
                                            _clampConcurrency(v.round()),
                                      ),
                                onChangeEnd: _savingArchiveConcurrency
                                    ? null
                                    : (v) =>
                                          _updateArchiveConcurrency(v.round()),
                              ),
                            ),
                            IconButton(
                              key: const ValueKey(
                                'archiveConcurrencyIncrement',
                              ),
                              tooltip: '增加线程',
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.add_rounded, size: 18),
                              onPressed:
                                  _savingArchiveConcurrency || current >= 16
                                  ? null
                                  : () =>
                                        _updateArchiveConcurrency(current + 1),
                            ),
                          ],
                        ),
                        Padding(
                          padding: const EdgeInsets.symmetric(horizontal: 6),
                          child: Text(
                            '仅用于归档下载（1–16），过高易触发限速',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: colors.onSurfaceVariant,
                              height: 1.4,
                            ),
                          ),
                        ),
                      ],
                    ),
                  )
                : const SizedBox.shrink(),
          ),
        ],
      ),
    );
  }

  Widget _buildChoiceSection(
    BuildContext context, {
    required String title,
    required Map<String, String> labels,
    required String value,
    required ValueChanged<String> onChanged,
    String? trailingText,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              title,
              style: theme.textTheme.labelLarge?.copyWith(height: 1.35),
            ),
            if (trailingText != null) ...[
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  trailingText,
                  textAlign: TextAlign.end,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colors.onSurfaceVariant,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 8),
        SegmentedButton<String>(
          segments: [
            for (final entry in labels.entries)
              ButtonSegment(
                value: entry.key,
                label: Text(
                  entry.value,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  textAlign: TextAlign.center,
                ),
              ),
          ],
          selected: {value},
          showSelectedIcon: false,
          onSelectionChanged: (values) => onChanged(values.first),
        ),
      ],
    );
  }
}

class _TaskCard extends StatelessWidget {
  const _TaskCard({
    super.key,
    required this.task,
    required this.selected,
    required this.onSelectChanged,
  });

  final ConvertTask task;
  final bool selected;
  final ValueChanged<bool?> onSelectChanged;

  String get _stateLabel => switch (task.state) {
    TaskState.queued => '等待中',
    TaskState.running => switch (task.stage) {
      'building' || 'packing' => '合成中',
      'parsing' => '解析中',
      'waiting_build' => '等待合成',
      _ => '下载中',
    },
    TaskState.awaitingConfirm => task.stage == 'review_pages' ? '待校序' : '待确认',
    TaskState.paused => '已暂停',
    TaskState.done => '已完成',
    TaskState.failed => '失败',
    TaskState.cancelled => '已取消',
  };

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final color = switch (task.state) {
      TaskState.failed => colors.error,
      TaskState.paused || TaskState.awaitingConfirm => colors.tertiary,
      TaskState.running || TaskState.done => colors.primary,
      _ => colors.secondary,
    };
    final title = task.displayTitle;
    final progress = task.progress.clamp(0.0, 1.0);
    final showProgress =
        task.state == TaskState.running || task.state == TaskState.paused;
    final isBuilding =
        task.state == TaskState.running &&
        (task.stage == 'building' || task.stage == 'packing');
    final hasProgress = isBuilding || task.frac != null || task.pageTotal > 0;

    // 合成阶段优先呈现真实的已处理页数与百分比进度
    String? statusLine;
    if (task.error == null) {
      if (task.state == TaskState.awaitingConfirm &&
          task.stage == 'review_pages') {
        statusLine =
            task.progressText ??
            (task.pageTotal > 0
                ? '共 ${task.pageTotal} 页待校序，确认后开始合成'
                : '等待校对页面顺序，确认后开始合成');
      } else if (isBuilding) {
        final pct = (progress * 100).round();
        statusLine =
            task.progressText ??
            (task.pageTotal > 0
                ? '正在转换 PDF：$pct%（${task.pageDone} / ${task.pageTotal}）'
                : '正在转换 PDF…');
      } else if (showProgress) {
        statusLine = task.progressText ?? task.message;
      } else if (task.state != TaskState.done &&
          task.message != null &&
          task.message!.isNotEmpty &&
          task.message != _stateLabel) {
        statusLine = task.message;
      } else if (task.state == TaskState.done &&
          task.message != null &&
          task.message != '完成') {
        statusLine = task.message;
      }
    }

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: selected ? colors.primary : colors.outlineVariant,
          width: selected ? 1.5 : 1,
        ),
      ),
      color: selected
          ? Color.alphaBlend(
              colors.primaryContainer.withValues(alpha: .36),
              colors.surfaceContainerLow,
            )
          : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 8, 10, 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Checkbox(
                  value: selected,
                  visualDensity: VisualDensity.compact,
                  onChanged: onSelectChanged,
                  semanticLabel: title,
                ),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleSmall,
                  ),
                ),
                const SizedBox(width: 6),
                DecoratedBox(
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: .12),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 7,
                      vertical: 2,
                    ),
                    child: Text(
                      _stateLabel,
                      style: theme.textTheme.labelSmall?.copyWith(
                        color: color,
                        fontWeight: FontWeight.w700,
                      ),
                    ),
                  ),
                ),
              ],
            ),
            if (showProgress)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 6, 2, 0),
                child: Row(
                  children: [
                    Expanded(
                      child: LinearProgressIndicator(
                        value: hasProgress || task.state == TaskState.paused
                            ? progress
                            : null,
                        minHeight: 4,
                        borderRadius: BorderRadius.circular(3),
                        color: color,
                        backgroundColor: colors.surfaceContainerHigh,
                      ),
                    ),
                    if (hasProgress)
                      Padding(
                        padding: const EdgeInsets.only(left: 8),
                        child: Text(
                          '${(progress * 100).round()}%',
                          style: theme.textTheme.labelMedium?.copyWith(
                            fontFeatures: const [FontFeature.tabularFigures()],
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ),
                  ],
                ),
              ),
            if (task.error != null && task.error!.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 6, 2, 0),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 10,
                    vertical: 8,
                  ),
                  decoration: BoxDecoration(
                    color: colors.errorContainer.withValues(alpha: 0.45),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: SelectableText(
                    task.error!,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.error,
                    ),
                  ),
                ),
              ),
            if (statusLine != null && statusLine.isNotEmpty)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 6, 2, 0),
                child: Text(
                  statusLine,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                    fontFeatures: const [FontFeature.tabularFigures()],
                  ),
                ),
              ),
            if (task.state == TaskState.done && task.outputPath != null)
              Padding(
                padding: const EdgeInsets.fromLTRB(10, 6, 2, 0),
                child: SelectableText(
                  'PDF: ${task.outputPath}${task.cbzPath != null ? '\nCBZ: ${task.cbzPath}' : ''}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            const SizedBox(height: 4),
            Align(
              alignment: Alignment.centerRight,
              child: _buildActions(context),
            ),
          ],
        ),
      ),
    );
  }

  Future<void> _open(BuildContext context, String path) async {
    try {
      if (await launchUrl(
        Uri.file(File(path).absolute.path),
        mode: LaunchMode.externalApplication,
      )) {
        return;
      }
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('打开文件失败')));
      }
    } catch (e) {
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('打开文件失败：$e')));
      }
    }
  }

  Widget _buildActions(BuildContext context) {
    final pause = IconButton(
      tooltip: '暂停',
      visualDensity: VisualDensity.compact,
      icon: const Icon(Icons.pause_circle_outline, size: 20),
      onPressed: () => AppState.instance.pause(task.id),
    );
    final resume = IconButton(
      tooltip: '继续',
      visualDensity: VisualDensity.compact,
      icon: const Icon(Icons.play_circle_outline, size: 20),
      onPressed: () => AppState.instance.resume(task.id),
    );
    final cancel = IconButton(
      tooltip: '取消',
      visualDensity: VisualDensity.compact,
      icon: const Icon(Icons.close, size: 20),
      onPressed: () async {
        final ok = await showEhConfirm(
          context,
          title: '取消任务？',
          content: task.state == TaskState.running
              ? '任务正在执行，取消将立即中止（已下载分片保留，可断点续传）。'
              : '取消该任务？',
          okText: '取消任务',
          danger: true,
        );
        if (ok) AppState.instance.cancel(task.id);
      },
    );
    final delete = IconButton(
      tooltip: '删除',
      visualDensity: VisualDensity.compact,
      icon: const Icon(Icons.delete_outline, size: 20),
      onPressed: () async {
        final r = await showEhDeleteConfirm(
          context,
          title: '删除任务',
          content: task.state == TaskState.running
              ? '任务正在执行，删除将立即中止任务。'
              : '从队列中删除该任务？',
        );
        if (r != null) {
          AppState.instance.removeTask(task.id, deleteFiles: r.deleteFiles);
        }
      },
    );
    final share = IconButton(
      tooltip: '分享',
      visualDensity: VisualDensity.compact,
      icon: const Icon(Icons.share_outlined, size: 20),
      onPressed: () async {
        final files = <XFile>[XFile(task.outputPath!)];
        if (task.cbzPath != null) files.add(XFile(task.cbzPath!));
        try {
          await SharePlus.instance.share(
            ShareParams(
              files: files,
              subject: task.meta?.title,
              sharePositionOrigin: null,
            ),
          );
        } catch (e) {
          if (context.mounted) {
            ScaffoldMessenger.of(context)
                .showSnackBar(SnackBar(content: Text('分享文件失败：$e')));
          }
        }
      },
    );
    final retry = FilledButton.tonalIcon(
      onPressed: () => AppState.instance.retryTask(task.id),
      icon: const Icon(Icons.refresh_rounded, size: 16),
      label: Text(task.retryCount == 0 ? '重试' : '重试(${task.retryCount})'),
    );
    return Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 2,
      children: [
        if (task.state == TaskState.awaitingConfirm &&
            task.stage == 'review_pages')
          FilledButton.tonalIcon(
            onPressed: () => Navigator.push<void>(
              context,
              MaterialPageRoute<void>(
                builder: (_) => PageOrderPage(task: task),
              ),
            ),
            icon: const Icon(Icons.reorder_rounded, size: 16),
            label: const Text('校对顺序'),
          )
        else if (task.state == TaskState.awaitingConfirm)
          TextButton(
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              builder: (_) => PreviewSheet(task: task),
            ),
            child: const Text('预览'),
          ),
        if ((task.state == TaskState.running ||
                task.state == TaskState.queued) &&
            task.stage != 'building' &&
            task.stage != 'packing' &&
            task.stage != 'waiting_build')
          pause,
        if (task.state == TaskState.paused) resume,
        if (task.state == TaskState.failed || task.state == TaskState.cancelled)
          retry,
        if (task.state == TaskState.done && task.outputPath != null)
          if (Platform.isAndroid)
            share
          else ...[
            FilledButton.tonalIcon(
              onPressed: () => _open(context, task.outputPath!),
              icon: const Icon(Icons.folder_open_rounded, size: 16),
              label: Text(task.cbzPath == null ? '打开' : '打开 PDF'),
            ),
            if (task.cbzPath != null)
              TextButton(
                onPressed: () => _open(context, task.cbzPath!),
                child: const Text('打开 CBZ'),
              ),
          ],
        if (task.state == TaskState.queued ||
            task.state == TaskState.running ||
            task.state == TaskState.awaitingConfirm ||
            task.state == TaskState.paused)
          cancel,
        delete,
      ],
    );
  }
}
