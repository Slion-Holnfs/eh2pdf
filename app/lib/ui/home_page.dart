/// 主页图源平级工作台：中性首页与图源切换、共享输出/校序配置、本地导入及任务队列。
library;

import 'dart:async';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/venera_library.dart';
import '../state.dart';
import 'adaptive.dart';
import 'confirm_dialog.dart';
import 'folder_picker_page.dart';
import 'page_order_page.dart';
import 'pdf_password_sheet.dart';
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
  final _mobileScrollController = ScrollController();
  final _queueHeaderKey = GlobalKey();
  final Set<String> _selected = {};
  _QueueFilter _filter = _QueueFilter.all;

  bool _pickingFolder = false;
  VeneraSource? _selectedSource;
  List<VeneraSource> _recentSources = const [];
  StreamSubscription<({VeneraSource source, String message})>? _dailyNoticeSub;

  HomeSettings get _home => AppState.instance.homeSettings;
  bool get _hasActiveSource => _selectedSource != null;

  String get _activeSourceLabel {
    final src = _selectedSource;
    return src == null ? '' : _sourceLabel(src);
  }

  @override
  void initState() {
    super.initState();
    AppState.instance.addListener(_onState);
    _refreshRecentSources(notify: false);
    _subscribeDailyNotices();
  }

  @override
  void dispose() {
    unawaited(_dailyNoticeSub?.cancel());
    _dailyNoticeSub = null;
    AppState.instance.removeListener(_onState);
    _mobileScrollController.dispose();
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

  void _subscribeDailyNotices() {
    try {
      _dailyNoticeSub = VeneraLibrary.instance.dailyNotices.listen(
        _onDailyNotice,
      );
    } catch (_) {
      _dailyNoticeSub = null;
    }
  }

  void _onDailyNotice(({VeneraSource source, String message}) notice) {
    if (!mounted) return;
    final message = notice.message.trim();
    if (message.isEmpty) return;
    final label = _sourceLabel(notice.source).trim();
    _snack(label.isEmpty ? message : '$label：$message');
  }

  List<VeneraSource> _readRecentSources() {
    try {
      return List<VeneraSource>.unmodifiable(
        VeneraLibrary.instance.recentSources().take(3),
      );
    } catch (_) {
      return const [];
    }
  }

  bool _sameRecentSources(List<VeneraSource> a, List<VeneraSource> b) {
    if (a.length != b.length) return false;
    for (var i = 0; i < a.length; i++) {
      final x = a[i];
      final y = b[i];
      if (x.key != y.key ||
          x.identityUrl != y.identityUrl ||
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

  void _rememberSource(VeneraSource source) {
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

  void _activateSource(VeneraSource source) {
    _rememberSource(source);
    setState(() {
      _selectedSource = source;
    });
  }

  void _clearActiveSource() {
    final recent = _readRecentSources();
    setState(() {
      _selectedSource = null;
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
    _activateSource(picked.source);
  }

  Future<void> _pickSource() async {
    final picked = await pickWorkspaceSource(context);
    if (!mounted) return;
    if (picked != null) {
      _applyWorkspaceChoice(picked);
    }
    _refreshRecentSources();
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
    } catch (e, stackTrace) {
      Diagnostics.handled('home', '导入本地文件夹', e, stackTrace);
      if (!mounted) return;
      _snack('导入本地文件夹失败：$e');
    } finally {
      if (mounted) {
        setState(() => _pickingFolder = false);
      }
    }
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

  Future<void> _openPage(Widget page) async {
    await Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => page));
    if (!mounted) return;
    _refreshRecentSources();
  }

  Widget _queueMenu() => PopupMenuButton<String>(
    tooltip: '队列管理',
    icon: const Icon(Icons.more_horiz_rounded),
    onSelected: _queueAction,
    itemBuilder: (ctx) {
      final dangerColor = Theme.of(ctx).colorScheme.error;
      return <PopupMenuEntry<String>>[
        const PopupMenuItem(
          value: 'pause_all',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.pause_circle_outline),
            title: Text('全部暂停'),
          ),
        ),
        const PopupMenuItem(
          value: 'resume_all',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.play_circle_outline),
            title: Text('全部继续'),
          ),
        ),
        const PopupMenuItem(
          value: 'retry_failed',
          child: ListTile(
            dense: true,
            contentPadding: EdgeInsets.zero,
            leading: Icon(Icons.refresh_rounded),
            title: Text('重试全部失败任务'),
          ),
        ),
        const PopupMenuDivider(),
        const PopupMenuItem(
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
            leading: Icon(Icons.delete_sweep_outlined, color: dangerColor),
            title: Text('清空全部队列', style: TextStyle(color: dangerColor)),
          ),
        ),
      ];
    },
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
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final state = AppState.instance;
    final tasks = state.tasks;
    final visibleTasks = _filterTasks(tasks);
    final visibleIds = visibleTasks.map((t) => t.id).toSet();
    final selectedVisibleCount = visibleIds.where(_selected.contains).length;
    final hasHiddenSelected = _selected.length > selectedVisibleCount;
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
    final selectionSummary = hasHiddenSelected
        ? '已选 ${_selected.length} 项（本页 $selectedVisibleCount）'
        : '已选 ${_selected.length} 项';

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
                          icon: Icon(Icons.tune_outlined),
                          selectedIcon: Icon(Icons.tune_rounded),
                          label: Text('设置'),
                        ),
                      ],
                      onDestinationSelected: (i) {
                        if (i == 1) {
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
              : Material(
                  color: colors.surfaceContainerHigh,
                  child: DecoratedBox(
                    decoration: BoxDecoration(
                      border: Border(
                        top: BorderSide(color: colors.outlineVariant),
                      ),
                    ),
                    child: SafeArea(
                      top: false,
                      child: Padding(
                        padding: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 8,
                        ),
                        child: Wrap(
                          spacing: 8,
                          runSpacing: 4,
                          alignment: WrapAlignment.spaceBetween,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Wrap(
                              spacing: 6,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
                                Text(
                                  selectionSummary,
                                  style: theme.textTheme.labelLarge,
                                ),
                                TextButton(
                                  onPressed: () => setState(_selected.clear),
                                  child: Text(
                                    hasHiddenSelected ? '清空全部已选' : '清除选择',
                                  ),
                                ),
                              ],
                            ),
                            Wrap(
                              spacing: 4,
                              runSpacing: 4,
                              crossAxisAlignment: WrapCrossAlignment.center,
                              children: [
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
                                    style: IconButton.styleFrom(
                                      foregroundColor: colors.error,
                                    ),
                                    icon: const Icon(Icons.close),
                                    onPressed: () => _batchAction('cancel'),
                                  ),
                                IconButton(
                                  tooltip: '删除所选',
                                  style: IconButton.styleFrom(
                                    foregroundColor: colors.error,
                                  ),
                                  icon: const Icon(Icons.delete_outline),
                                  onPressed: () => _batchAction('delete'),
                                ),
                              ],
                            ),
                          ],
                        ),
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
    final visibleIds = visibleTasks.map((t) => t.id).toSet();
    final selectedVisibleCount = visibleIds.where(_selected.contains).length;
    final allVisibleSelected =
        visibleIds.isNotEmpty && selectedVisibleCount == visibleIds.length;
    final hasHiddenSelected = _selected.length > selectedVisibleCount;
    final selectionMode = _selected.isNotEmpty;
    final showHeaderSelectToggle =
        visibleTasks.isNotEmpty && (!allVisibleSelected || hasHiddenSelected);
    final headerSelectLabel = allVisibleSelected
        ? '取消本页选中'
        : (_filter == _QueueFilter.all ? '全选' : '全选本页');

    final header = Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Wrap(
            spacing: 8,
            runSpacing: 4,
            alignment: WrapAlignment.spaceBetween,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Wrap(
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
              Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (showHeaderSelectToggle)
                    TextButton(
                      onPressed: () => _selectAll(visibleTasks),
                      child: Text(headerSelectLabel),
                    ),
                  _queueMenu(),
                ],
              ),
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
                  selectionMode: selectionMode,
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
    final selectedSource = _selectedSource;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        _buildSourceBar(context),
        if (selectedSource != null) ...[
          const SizedBox(height: 12),
          _buildSourceWorkspace(selectedSource),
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
                    Icons.auto_stories_rounded,
                    size: 19,
                    color: colors.onPrimaryContainer,
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _activeSourceLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(height: 1.3),
                  ),
                ),
                IconButton(
                  key: const ValueKey('clearWorkspaceSourceButton'),
                  tooltip: '返回图源入口',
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

  Widget _buildRecentSourceButton(VeneraSource source) {
    final label = _sourceLabel(source);
    return FilledButton.tonalIcon(
      key: ValueKey('recentSource:${source.key}:${source.identityUrl}'),
      onPressed: () => _activateSource(source),
      icon: const Icon(Icons.auto_stories_rounded, size: 18),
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
                  label: const Text('添加作品信息页'),
                  tooltip: '在 PDF 正文前添加信息页，显示作品标题、作者、标签等信息',
                  selected: options.cover,
                  onSelected: (v) => update(options.copyWith(cover: v)),
                ),
                FilterChip(
                  label: const Text('合成前校序'),
                  tooltip: '合成 PDF 前调整页面顺序',
                  selected: options.reviewPages,
                  onSelected: (v) => update(options.copyWith(reviewPages: v)),
                ),
                if (_selectedSource != null && !_selectedSource!.isEhGallery)
                  FilterChip(
                    label: const Text('下载前确认'),
                    tooltip: '开始下载前预览任务信息并确认',
                    selected: options.confirm,
                    onSelected: (v) => update(options.copyWith(confirm: v)),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSourceWorkspace(VeneraSource source) {
    return KeyedSubtree(
      key: ValueKey('${source.key}:${source.identityUrl}'),
      child: SourcePanel(source: source),
    );
  }
}

class _TaskCard extends StatelessWidget {
  const _TaskCard({
    super.key,
    required this.task,
    required this.selected,
    this.selectionMode = false,
    required this.onSelectChanged,
  });

  final ConvertTask task;
  final bool selected;
  final bool selectionMode;
  final ValueChanged<bool?> onSelectChanged;

  String get _stateLabel => switch (task.state) {
    TaskState.queued => '等待中',
    TaskState.running => switch (task.stage) {
      'building' || 'packing' => '合成中',
      'parsing' => '解析中',
      'waiting_build' => '等待合成',
      _ => '下载中',
    },
    TaskState.awaitingConfirm => switch (task.stage) {
      'review_pages' => '待校序',
      'pdf_password' => '待设密码',
      _ => '待确认',
    },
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
      } else if (task.state == TaskState.awaitingConfirm &&
          task.stage == 'pdf_password') {
        statusLine =
            (task.progressText != null && task.progressText!.isNotEmpty)
            ? task.progressText
            : '已开启 PDF 加密，设置密码后开始合成';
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
    } catch (e, stackTrace) {
      Diagnostics.handled('home', '打开输出文件', e, stackTrace);
      if (context.mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('打开文件失败：$e')));
      }
    }
  }

  Widget _buildActions(BuildContext context) {
    final dangerStyle = IconButton.styleFrom(
      foregroundColor: Theme.of(context).colorScheme.error,
    );
    final actions = <Widget>[
      if (task.state == TaskState.awaitingConfirm &&
          task.stage == 'review_pages')
        FilledButton.tonalIcon(
          onPressed: () => Navigator.push<void>(
            context,
            MaterialPageRoute<void>(builder: (_) => PageOrderPage(task: task)),
          ),
          icon: const Icon(Icons.reorder_rounded, size: 16),
          label: const Text('校对顺序'),
        )
      else if (task.state == TaskState.awaitingConfirm &&
          task.stage == 'pdf_password')
        _PdfPasswordActionButton(task: task)
      else if (task.state == TaskState.awaitingConfirm)
        TextButton(
          onPressed: () => showModalBottomSheet<void>(
            context: context,
            isScrollControlled: true,
            builder: (_) => PreviewSheet(task: task),
          ),
          child: const Text('预览'),
        ),
      if (!selectionMode &&
          (task.state == TaskState.running || task.state == TaskState.queued) &&
          task.stage != 'building' &&
          task.stage != 'packing' &&
          task.stage != 'waiting_build')
        IconButton(
          tooltip: '暂停',
          icon: const Icon(Icons.pause_circle_outline, size: 20),
          onPressed: () => AppState.instance.pause(task.id),
        ),
      if (!selectionMode && task.state == TaskState.paused)
        IconButton(
          tooltip: '继续',
          icon: const Icon(Icons.play_circle_outline, size: 20),
          onPressed: () => AppState.instance.resume(task.id),
        ),
      if (task.state == TaskState.failed || task.state == TaskState.cancelled)
        FilledButton.tonalIcon(
          onPressed: () => AppState.instance.retryTask(task.id),
          icon: const Icon(Icons.refresh_rounded, size: 16),
          label: Text(task.retryCount == 0 ? '重试' : '重试(${task.retryCount})'),
        ),
      if (task.state == TaskState.done && task.outputPath != null)
        if (Platform.isAndroid)
          IconButton(
            tooltip: '分享',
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
              } catch (e, stackTrace) {
                Diagnostics.handled('home', '分享输出文件', e, stackTrace);
                if (context.mounted) {
                  ScaffoldMessenger.of(context)
                      .showSnackBar(SnackBar(content: Text('分享文件失败：$e')));
                }
              }
            },
          )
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
      if (!selectionMode &&
          (task.state == TaskState.queued ||
              task.state == TaskState.running ||
              task.state == TaskState.awaitingConfirm ||
              task.state == TaskState.paused))
        IconButton(
          tooltip: '取消',
          style: dangerStyle,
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
        ),
      if (!selectionMode)
        IconButton(
          tooltip: '删除',
          style: dangerStyle,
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
        ),
    ];
    if (actions.isEmpty) {
      return const SizedBox.shrink();
    }
    return Wrap(
      alignment: WrapAlignment.end,
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 2,
      runSpacing: 4,
      children: actions,
    );
  }
}

class _PdfPasswordActionButton extends StatefulWidget {
  const _PdfPasswordActionButton({required this.task});

  final ConvertTask task;

  @override
  State<_PdfPasswordActionButton> createState() =>
      _PdfPasswordActionButtonState();
}

class _PdfPasswordActionButtonState extends State<_PdfPasswordActionButton> {
  static final Set<Object> _activeTaskIds = <Object>{};
  Object? _lockedTaskId;

  bool get _busy => _activeTaskIds.contains(widget.task.id);

  @override
  void dispose() {
    final locked = _lockedTaskId;
    if (locked != null) {
      _activeTaskIds.remove(locked);
      _lockedTaskId = null;
    }
    super.dispose();
  }

  Future<void> _onPressed() async {
    final taskId = widget.task.id;
    if (!_activeTaskIds.add(taskId)) return;
    _lockedTaskId = taskId;
    if (mounted) setState(() {});
    final messenger = ScaffoldMessenger.maybeOf(context);
    try {
      final password = await showPdfPasswordSheet(context);
      if (password == null || password.isEmpty) return;
      await AppState.instance.setPdfPassword(taskId, password);
    } catch (_) {
      if (messenger != null && messenger.mounted) {
        messenger.showSnackBar(
          const SnackBar(content: Text('设置 PDF 密码失败，请重试')),
        );
      }
    } finally {
      _activeTaskIds.remove(taskId);
      if (_lockedTaskId == taskId) {
        _lockedTaskId = null;
      }
      if (mounted) setState(() {});
    }
  }

  @override
  Widget build(BuildContext context) {
    return FilledButton.tonalIcon(
      onPressed: _busy ? null : _onPressed,
      icon: const Icon(Icons.lock_outline_rounded, size: 16),
      label: const Text('设置 PDF 密码'),
    );
  }
}
