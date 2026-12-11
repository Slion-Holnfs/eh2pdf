/// 主页图源平级工作台：中性首页与图源切换、共享输出/校序配置、本地导入及任务队列。
library;

import 'dart:async';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';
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

List<String> _idsForFilter(TaskQueueMeta meta, _QueueFilter filter) =>
    switch (filter) {
      _QueueFilter.all => meta.allIds,
      _QueueFilter.active => meta.activeIds,
      _QueueFilter.confirm => meta.confirmIds,
      _QueueFilter.paused => meta.pausedIds,
      _QueueFilter.done => meta.doneIds,
      _QueueFilter.failed => meta.failedIds,
    };

bool _sameStringList(List<String> a, List<String> b) {
  if (identical(a, b)) return true;
  if (a.length != b.length) return false;
  for (var i = 0; i < a.length; i++) {
    if (a[i] != b[i]) return false;
  }
  return true;
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _mobileScrollController = ScrollController();
  final _queueHeaderKey = GlobalKey();
  final ValueNotifier<_QueueFilter> _filterNotifier =
      ValueNotifier<_QueueFilter>(_QueueFilter.all);
  final ValueNotifier<Set<String>> _selectedNotifier =
      ValueNotifier<Set<String>>(const <String>{});
  final ValueNotifier<bool> _hasSelectionNotifier = ValueNotifier<bool>(false);

  bool _pickingFolder = false;
  VeneraSource? _selectedSource;
  List<VeneraSource> _recentSources = const [];
  StreamSubscription<({VeneraSource source, String message})>? _dailyNoticeSub;

  HomeSettings get _home => AppState.instance.homeSettings;

  String get _activeSourceLabel {
    final src = _selectedSource;
    return src == null ? '' : _sourceLabel(src);
  }

  @override
  void initState() {
    super.initState();
    AppState.instance.queueMetaListenable.addListener(_pruneSelection);
    _refreshRecentSources(notify: false);
    _subscribeDailyNotices();
  }

  @override
  void dispose() {
    unawaited(_dailyNoticeSub?.cancel());
    _dailyNoticeSub = null;
    AppState.instance.queueMetaListenable.removeListener(_pruneSelection);
    _filterNotifier.dispose();
    _selectedNotifier.dispose();
    _hasSelectionNotifier.dispose();
    _mobileScrollController.dispose();
    super.dispose();
  }

  void _setSelection(Set<String> next) {
    final frozen = Set<String>.unmodifiable(next);
    _selectedNotifier.value = frozen;
    _hasSelectionNotifier.value = frozen.isNotEmpty;
  }

  void _pruneSelection() {
    final current = _selectedNotifier.value;
    if (current.isEmpty) return;
    final next = current
        .where((id) => AppState.instance.taskById(id) != null)
        .toSet();
    if (next.length != current.length) {
      _setSelection(next);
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
        final confirmedTasks = <String, TaskState>{
          for (final t in allTasks)
            if (t.state == TaskState.done ||
                t.state == TaskState.failed ||
                t.state == TaskState.cancelled)
              t.id: t.state,
        };
        if (confirmedTasks.isEmpty) {
          _snack('没有已完成/失败的任务');
          return;
        }
        final doneCount = confirmedTasks.values
            .where((s) => s == TaskState.done)
            .length;
        final hasDone = doneCount > 0;
        final hasOther = doneCount < confirmedTasks.length;
        final choice = await showEhDeleteConfirm(
          context,
          title: '清空已结束任务',
          content: !hasDone
              ? '将删除 ${confirmedTasks.length} 个失败/已取消的任务记录。'
              : hasOther
              ? '将删除 ${confirmedTasks.length} 个已结束任务记录（其中 $doneCount 项已完成任务将一并清理本地图片缓存）。'
              : '将删除 $doneCount 个已完成任务的记录及本地图片缓存。',
          okText: '清空',
          completed: hasDone,
        );
        if (choice != null && mounted) {
          state.clearFinished(
            confirmedTasks,
            deleteCache: choice.deleteCache,
            deleteFiles: choice.deleteFiles,
          );
        }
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
    final next = Set<String>.of(_selectedNotifier.value);
    if (v == true) {
      next.add(id);
    } else {
      next.remove(id);
    }
    _setSelection(next);
  }

  void _selectAllVisible(List<String> visibleIds) {
    if (visibleIds.isEmpty) return;
    final next = Set<String>.of(_selectedNotifier.value);
    final ids = visibleIds.toSet();
    if (ids.every(next.contains)) {
      next.removeAll(ids);
    } else {
      next.addAll(ids);
    }
    _setSelection(next);
  }

  void _clearSelection() {
    if (_selectedNotifier.value.isNotEmpty) {
      _setSelection(const <String>{});
    }
  }

  void _setFilter(_QueueFilter value) {
    _filterNotifier.value = value;
  }

  void _resetFilter() {
    _filterNotifier.value = _QueueFilter.all;
  }

  Future<void> _batchAction(String op) async {
    final ids = _selectedNotifier.value.toList();
    if (ids.isEmpty) {
      _snack('请先选择任务');
      return;
    }
    final n = ids.length;
    bool ok = true;
    bool deleteFiles = false;
    bool deleteCache = false;
    List<String> doneIds = const [];
    List<String> otherIds = const [];
    if (op == 'cancel') {
      ok = await showEhConfirm(
        context,
        title: '批量取消',
        content: '取消所选 $n 个任务？',
        okText: '取消任务',
        danger: true,
      );
    } else if (op == 'delete') {
      doneIds = [
        for (final id in ids)
          if (AppState.instance.taskById(id)?.state == TaskState.done) id,
      ];
      otherIds = [
        for (final id in ids)
          if (AppState.instance.taskById(id)?.state != TaskState.done) id,
      ];
      final completed = doneIds.isNotEmpty;
      final mixed = completed && otherIds.isNotEmpty;
      final r = await showEhDeleteConfirm(
        context,
        title: '删除所选任务？',
        content: mixed
            ? '将删除所选 $n 项任务记录（其中 ${doneIds.length} 项已完成任务将一并清理本地图片缓存）。运行中的任务会先取消。'
            : completed
            ? '将删除所选 $n 项已完成任务的记录及本地图片缓存。'
            : '删除所选 $n 个任务？运行中的任务会先取消。',
        completed: completed,
      );
      if (r == null) {
        ok = false;
      } else {
        deleteFiles = r.deleteFiles;
        deleteCache = r.deleteCache;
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
        if (doneIds.isNotEmpty && otherIds.isNotEmpty && !deleteFiles) {
          state.batchRemove(doneIds, deleteFiles: false, deleteCache: true);
          state.batchRemove(otherIds, deleteFiles: false, deleteCache: false);
        } else {
          state.batchRemove(
            ids,
            deleteFiles: deleteFiles,
            deleteCache: deleteCache,
          );
        }
    }
    _setSelection(Set<String>.of(_selectedNotifier.value)..removeAll(ids));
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

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final desktop = constraints.maxWidth >= AppBreakpoints.wide;
        final splitView =
            desktop ||
            (constraints.maxWidth >= AppBreakpoints.medium &&
                constraints.maxHeight < AppBreakpoints.shortHeight);

        final body = desktop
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
                    child: _buildWorkspace(desktop: true, splitView: true),
                  ),
                ],
              )
            : _buildWorkspace(desktop: false, splitView: splitView);

        return ValueListenableBuilder<bool>(
          valueListenable: _hasSelectionNotifier,
          child: body,
          builder: (context, hasSelection, child) => Scaffold(
            appBar: AppBar(
              title: const Text('图源工作台'),
              actions: [
                if (!splitView) _AppBarQueueButton(onPressed: _scrollToQueue),
                if (!desktop)
                  IconButton(
                    tooltip: '设置',
                    icon: const Icon(Icons.tune_rounded),
                    onPressed: () => _openPage(const SettingsPage()),
                  ),
                const SizedBox(width: 4),
              ],
            ),
            body: child,
            bottomNavigationBar: hasSelection
                ? _SelectionActionBar(
                    selectedListenable: _selectedNotifier,
                    filterListenable: _filterNotifier,
                    onClearSelection: _clearSelection,
                    onBatchAction: _batchAction,
                  )
                : null,
          ),
        );
      },
    );
  }

  Widget _buildWorkspace({required bool desktop, required bool splitView}) {
    final header = _QueueHeader(
      filterListenable: _filterNotifier,
      selectedListenable: _selectedNotifier,
      onFilterChanged: _setFilter,
      onSelectAllVisible: _selectAllVisible,
      queueMenu: _queueMenu(),
    );

    final workspacePane = _buildWorkspacePane(context);

    final queue = CustomScrollView(
      controller: splitView ? null : _mobileScrollController,
      slivers: [
        if (!splitView)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: workspacePane,
            ),
          ),
        SliverToBoxAdapter(
          child: splitView
              ? header
              : KeyedSubtree(key: _queueHeaderKey, child: header),
        ),
        _TaskQueueBodySliver(
          filterListenable: _filterNotifier,
          selectedListenable: _selectedNotifier,
          onSelectChanged: _toggleSelect,
          onResetFilter: _resetFilter,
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

  Widget _buildWorkspacePane(BuildContext context) {
    final selectedSource = _selectedSource;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        if (selectedSource == null)
          _buildSourceBar(context)
        else
          _buildActiveSourceCard(context, selectedSource),
        const SizedBox(height: 10),
        const _SharedOutputCard(),
      ],
    );
  }

  Widget _buildSourceBar(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final recent = _recentSources.take(3).toList(growable: false);

    final pickSourceButton = FilledButton.tonalIcon(
      key: const ValueKey('pickWorkspaceSourceButton'),
      onPressed: _pickSource,
      icon: const Icon(Icons.travel_explore_rounded, size: 18),
      label: const Text(
        '全部图源',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );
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
      label: Text(
        _pickingFolder ? '正在打开目录…' : '本地文件夹',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );

    return Card(
      margin: EdgeInsets.zero,
      child: LayoutBuilder(
        builder: (_, constraints) {
          final compact = constraints.maxWidth < 460;
          return Padding(
            padding: EdgeInsets.all(compact ? 12 : 16),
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
                        style: theme.textTheme.titleMedium?.copyWith(
                          height: 1.3,
                        ),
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
                  SizedBox(height: compact ? 8 : 10),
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
                SizedBox(height: compact ? 10 : 12),
                if (compact && constraints.maxWidth >= 240)
                  Row(
                    children: [
                      Expanded(child: pickSourceButton),
                      const SizedBox(width: 8),
                      Expanded(child: localButton),
                    ],
                  )
                else
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [pickSourceButton, localButton],
                  ),
              ],
            ),
          );
        },
      ),
    );
  }

  Widget _buildActiveSourceCard(BuildContext context, VeneraSource source) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          ColoredBox(
            color: colors.surfaceContainer.withValues(alpha: 0.45),
            child: LayoutBuilder(
              builder: (_, constraints) {
                final compact = constraints.maxWidth < 420;
                return Padding(
                  padding: EdgeInsets.fromLTRB(
                    compact ? 12 : 16,
                    compact ? 6 : 8,
                    compact ? 4 : 8,
                    compact ? 6 : 8,
                  ),
                  child: Row(
                    children: [
                      Container(
                        width: 32,
                        height: 32,
                        decoration: BoxDecoration(
                          color: colors.primaryContainer,
                          borderRadius: BorderRadius.circular(9),
                        ),
                        alignment: Alignment.center,
                        child: Icon(
                          Icons.auto_stories_rounded,
                          size: 17,
                          color: colors.onPrimaryContainer,
                        ),
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          _activeSourceLabel,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium?.copyWith(
                            height: 1.3,
                          ),
                        ),
                      ),
                      TextButton.icon(
                        key: const ValueKey('pickWorkspaceSourceButton'),
                        style: compact
                            ? TextButton.styleFrom(
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 8,
                                  vertical: 8,
                                ),
                              )
                            : null,
                        onPressed: _pickSource,
                        icon: const Icon(Icons.swap_horiz_rounded, size: 17),
                        label: Text(compact ? '切换' : '切换图源'),
                      ),
                      IconButton(
                        key: const ValueKey('pickLocalFolderButton'),
                        tooltip: _pickingFolder ? '正在打开目录…' : '导入本地文件夹',
                        onPressed: _pickingFolder ? null : _pickLocalFolder,
                        icon: _pickingFolder
                            ? const SizedBox(
                                width: 16,
                                height: 16,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.folder_open_rounded, size: 19),
                      ),
                      IconButton(
                        key: const ValueKey('clearWorkspaceSourceButton'),
                        tooltip: '返回图源入口',
                        icon: const Icon(Icons.close_rounded, size: 19),
                        onPressed: _clearActiveSource,
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
          Divider(
            height: 1,
            color: colors.outlineVariant.withValues(alpha: 0.8),
          ),
          _buildSourceWorkspace(source),
        ],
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

  Widget _buildSourceWorkspace(VeneraSource source) {
    return KeyedSubtree(
      key: ValueKey('${source.key}:${source.identityUrl}'),
      child: SourcePanel(source: source, embedded: true),
    );
  }
}

class _SharedOutputCard extends StatefulWidget {
  const _SharedOutputCard();

  @override
  State<_SharedOutputCard> createState() => _SharedOutputCardState();
}

class _SharedOutputCardState extends State<_SharedOutputCard> {
  late HomeSettings _options;
  bool _tickersEnabled = true;
  bool _dirtyWhileHidden = false;

  @override
  void initState() {
    super.initState();
    _options = AppState.instance.homeSettings;
    AppState.instance.homeSettingsListenable.addListener(_onSettingsChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    final resumed = enabled && !_tickersEnabled;
    _tickersEnabled = enabled;
    if (resumed && _dirtyWhileHidden) {
      _dirtyWhileHidden = false;
      _options = AppState.instance.homeSettings;
    }
  }

  @override
  void dispose() {
    AppState.instance.homeSettingsListenable.removeListener(_onSettingsChanged);
    super.dispose();
  }

  void _onSettingsChanged() {
    if (!mounted) return;
    final next = AppState.instance.homeSettings;
    if (next == _options) return;
    if (!_tickersEnabled) {
      _dirtyWhileHidden = true;
      return;
    }
    setState(() => _options = next);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final options = _options;
    final update = AppState.instance.updateHomeSettings;

    return Card(
      margin: EdgeInsets.zero,
      child: LayoutBuilder(
        builder: (_, constraints) {
          final compact = constraints.maxWidth < 460;
          final chipDensity = compact
              ? VisualDensity.compact
              : VisualDensity.standard;
          return Padding(
            padding: EdgeInsets.all(compact ? 12 : 14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  children: [
                    Text(
                      '导出设置',
                      style: theme.textTheme.titleSmall?.copyWith(height: 1.35),
                    ),
                    const Spacer(),
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: colors.surfaceContainerHigh,
                        borderRadius: BorderRadius.circular(999),
                        border: Border.all(
                          color: colors.outlineVariant.withValues(alpha: 0.7),
                        ),
                      ),
                      child: Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.picture_as_pdf_outlined,
                            size: 13,
                            color: colors.primary,
                          ),
                          const SizedBox(width: 4),
                          Text(
                            '默认含 PDF',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: colors.onSurfaceVariant,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                SizedBox(height: compact ? 8 : 10),
                Wrap(
                  spacing: compact ? 6 : 8,
                  runSpacing: compact ? 6 : 8,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    FilterChip(
                      visualDensity: chipDensity,
                      label: const Text('导出 CBZ'),
                      selected: options.cbz,
                      onSelected: (v) => update(options.copyWith(cbz: v)),
                    ),
                    FilterChip(
                      visualDensity: chipDensity,
                      label: const Text('添加作品信息页'),
                      tooltip: '在 PDF 正文前添加信息页，显示作品标题、作者、标签等信息',
                      selected: options.cover,
                      onSelected: (v) => update(options.copyWith(cover: v)),
                    ),
                    FilterChip(
                      visualDensity: chipDensity,
                      label: const Text('合成前校序'),
                      tooltip: '合成 PDF 前调整页面顺序',
                      selected: options.reviewPages,
                      onSelected: (v) =>
                          update(options.copyWith(reviewPages: v)),
                    ),
                    FilterChip(
                      visualDensity: chipDensity,
                      label: const Text('转换前确认'),
                      tooltip: '在线作品下载前核对信息',
                      selected: options.confirm,
                      onSelected: (v) => update(options.copyWith(confirm: v)),
                    ),
                  ],
                ),
              ],
            ),
          );
        },
      ),
    );
  }
}

class _AppBarQueueButton extends StatefulWidget {
  const _AppBarQueueButton({required this.onPressed});

  final VoidCallback onPressed;

  @override
  State<_AppBarQueueButton> createState() => _AppBarQueueButtonState();
}

class _AppBarQueueButtonState extends State<_AppBarQueueButton> {
  late int _total;
  bool _tickersEnabled = true;
  bool _dirtyWhileHidden = false;

  @override
  void initState() {
    super.initState();
    _total = AppState.instance.queueMetaListenable.value.total;
    AppState.instance.queueMetaListenable.addListener(_onMetaChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    final resumed = enabled && !_tickersEnabled;
    _tickersEnabled = enabled;
    if (resumed && _dirtyWhileHidden) {
      _dirtyWhileHidden = false;
      _total = AppState.instance.queueMetaListenable.value.total;
    }
  }

  @override
  void dispose() {
    AppState.instance.queueMetaListenable.removeListener(_onMetaChanged);
    super.dispose();
  }

  void _onMetaChanged() {
    if (!mounted) return;
    final nextTotal = AppState.instance.queueMetaListenable.value.total;
    if (nextTotal == _total) return;
    if (!_tickersEnabled) {
      _dirtyWhileHidden = true;
      return;
    }
    setState(() => _total = nextTotal);
  }

  @override
  Widget build(BuildContext context) {
    if (_total <= 0) return const SizedBox.shrink();
    return TextButton.icon(
      onPressed: widget.onPressed,
      icon: const Icon(Icons.format_list_bulleted_rounded, size: 18),
      label: Text('队列 $_total'),
    );
  }
}

typedef _SelectionBarSnapshot = ({
  int selectedCount,
  int selectedVisibleCount,
  bool hasHiddenSelected,
  bool canPause,
  bool canResume,
  bool canCancel,
});

class _SelectionActionBar extends StatefulWidget {
  const _SelectionActionBar({
    required this.selectedListenable,
    required this.filterListenable,
    required this.onClearSelection,
    required this.onBatchAction,
  });

  final ValueListenable<Set<String>> selectedListenable;
  final ValueListenable<_QueueFilter> filterListenable;
  final VoidCallback onClearSelection;
  final Future<void> Function(String op) onBatchAction;

  @override
  State<_SelectionActionBar> createState() => _SelectionActionBarState();
}

class _SelectionActionBarState extends State<_SelectionActionBar> {
  late _SelectionBarSnapshot _snapshot;
  bool _tickersEnabled = true;
  bool _dirtyWhileHidden = false;

  _SelectionBarSnapshot _computeSnapshot() {
    final selected = widget.selectedListenable.value;
    final meta = AppState.instance.queueMetaListenable.value;
    final filter = widget.filterListenable.value;
    final visibleIds = _idsForFilter(meta, filter);
    var selectedVisibleCount = 0;
    for (final id in visibleIds) {
      if (selected.contains(id)) selectedVisibleCount++;
    }
    final selectedTasks = <ConvertTask>[
      for (final id in selected) ?AppState.instance.taskById(id),
    ];
    return (
      selectedCount: selected.length,
      selectedVisibleCount: selectedVisibleCount,
      hasHiddenSelected: selected.length > selectedVisibleCount,
      canPause: selectedTasks.any(taskIsBatchPausable),
      canResume: selectedTasks.any((t) => t.state == TaskState.paused),
      canCancel: selectionHasCancellableTasks(selectedTasks),
    );
  }

  @override
  void initState() {
    super.initState();
    _snapshot = _computeSnapshot();
    AppState.instance.queueMetaListenable.addListener(_onChanged);
    AppState.instance.taskActionStateVersion.addListener(_onChanged);
    widget.selectedListenable.addListener(_onChanged);
    widget.filterListenable.addListener(_onChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    final resumed = enabled && !_tickersEnabled;
    _tickersEnabled = enabled;
    if (resumed && _dirtyWhileHidden) {
      _dirtyWhileHidden = false;
      _snapshot = _computeSnapshot();
    }
  }

  @override
  void didUpdateWidget(covariant _SelectionActionBar oldWidget) {
    super.didUpdateWidget(oldWidget);
    var changed = false;
    if (oldWidget.selectedListenable != widget.selectedListenable) {
      oldWidget.selectedListenable.removeListener(_onChanged);
      widget.selectedListenable.addListener(_onChanged);
      changed = true;
    }
    if (oldWidget.filterListenable != widget.filterListenable) {
      oldWidget.filterListenable.removeListener(_onChanged);
      widget.filterListenable.addListener(_onChanged);
      changed = true;
    }
    if (changed) {
      _snapshot = _computeSnapshot();
    }
  }

  @override
  void dispose() {
    AppState.instance.queueMetaListenable.removeListener(_onChanged);
    AppState.instance.taskActionStateVersion.removeListener(_onChanged);
    widget.selectedListenable.removeListener(_onChanged);
    widget.filterListenable.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    final next = _computeSnapshot();
    if (next == _snapshot) return;
    if (!_tickersEnabled) {
      _dirtyWhileHidden = true;
      return;
    }
    setState(() => _snapshot = next);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final s = _snapshot;
    final selectionSummary = s.hasHiddenSelected
        ? '已选 ${s.selectedCount} 项（本页 ${s.selectedVisibleCount}）'
        : '已选 ${s.selectedCount} 项';

    return Material(
      color: colors.surfaceContainerHigh,
      child: DecoratedBox(
        decoration: BoxDecoration(
          border: Border(top: BorderSide(color: colors.outlineVariant)),
        ),
        child: SafeArea(
          top: false,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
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
                    Text(selectionSummary, style: theme.textTheme.labelLarge),
                    TextButton(
                      onPressed: widget.onClearSelection,
                      child: Text(s.hasHiddenSelected ? '清空全部已选' : '清除选择'),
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
                      onPressed: s.canPause
                          ? () => widget.onBatchAction('pause')
                          : null,
                    ),
                    IconButton(
                      tooltip: '批量继续',
                      icon: const Icon(Icons.play_circle_outline),
                      onPressed: s.canResume
                          ? () => widget.onBatchAction('resume')
                          : null,
                    ),
                    if (s.canCancel)
                      IconButton(
                        tooltip: '批量取消任务',
                        style: IconButton.styleFrom(
                          foregroundColor: colors.error,
                        ),
                        icon: const Icon(Icons.close),
                        onPressed: () => widget.onBatchAction('cancel'),
                      ),
                    IconButton(
                      tooltip: '删除所选',
                      style: IconButton.styleFrom(
                        foregroundColor: colors.error,
                      ),
                      icon: const Icon(Icons.delete_outline),
                      onPressed: () => widget.onBatchAction('delete'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

typedef _QueueHeaderSnapshot = ({
  int total,
  int active,
  int awaiting,
  int paused,
  int done,
  int failed,
  _QueueFilter filter,
  bool hasVisible,
  bool allVisibleSelected,
  bool hasHiddenSelected,
});

class _QueueHeader extends StatefulWidget {
  const _QueueHeader({
    required this.filterListenable,
    required this.selectedListenable,
    required this.onFilterChanged,
    required this.onSelectAllVisible,
    required this.queueMenu,
  });

  final ValueListenable<_QueueFilter> filterListenable;
  final ValueListenable<Set<String>> selectedListenable;
  final ValueChanged<_QueueFilter> onFilterChanged;
  final ValueChanged<List<String>> onSelectAllVisible;
  final Widget queueMenu;

  @override
  State<_QueueHeader> createState() => _QueueHeaderState();
}

class _QueueHeaderState extends State<_QueueHeader> {
  late _QueueHeaderSnapshot _snapshot;
  bool _tickersEnabled = true;
  bool _dirtyWhileHidden = false;

  _QueueHeaderSnapshot _computeSnapshot() {
    final meta = AppState.instance.queueMetaListenable.value;
    final filter = widget.filterListenable.value;
    final selected = widget.selectedListenable.value;
    final visibleIds = _idsForFilter(meta, filter);
    var selectedVisibleCount = 0;
    for (final id in visibleIds) {
      if (selected.contains(id)) selectedVisibleCount++;
    }
    return (
      total: meta.total,
      active: meta.active,
      awaiting: meta.awaiting,
      paused: meta.paused,
      done: meta.done,
      failed: meta.failed,
      filter: filter,
      hasVisible: visibleIds.isNotEmpty,
      allVisibleSelected:
          visibleIds.isNotEmpty && selectedVisibleCount == visibleIds.length,
      hasHiddenSelected: selected.length > selectedVisibleCount,
    );
  }

  @override
  void initState() {
    super.initState();
    _snapshot = _computeSnapshot();
    AppState.instance.queueMetaListenable.addListener(_onChanged);
    widget.filterListenable.addListener(_onChanged);
    widget.selectedListenable.addListener(_onChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    final resumed = enabled && !_tickersEnabled;
    _tickersEnabled = enabled;
    if (resumed && _dirtyWhileHidden) {
      _dirtyWhileHidden = false;
      _snapshot = _computeSnapshot();
    }
  }

  @override
  void didUpdateWidget(covariant _QueueHeader oldWidget) {
    super.didUpdateWidget(oldWidget);
    var changed = false;
    if (oldWidget.filterListenable != widget.filterListenable) {
      oldWidget.filterListenable.removeListener(_onChanged);
      widget.filterListenable.addListener(_onChanged);
      changed = true;
    }
    if (oldWidget.selectedListenable != widget.selectedListenable) {
      oldWidget.selectedListenable.removeListener(_onChanged);
      widget.selectedListenable.addListener(_onChanged);
      changed = true;
    }
    if (changed) {
      _snapshot = _computeSnapshot();
    }
  }

  @override
  void dispose() {
    AppState.instance.queueMetaListenable.removeListener(_onChanged);
    widget.filterListenable.removeListener(_onChanged);
    widget.selectedListenable.removeListener(_onChanged);
    super.dispose();
  }

  void _onChanged() {
    if (!mounted) return;
    final next = _computeSnapshot();
    if (next == _snapshot) return;
    if (!_tickersEnabled) {
      _dirtyWhileHidden = true;
      return;
    }
    setState(() => _snapshot = next);
  }

  Widget _filterChip(String label, _QueueFilter value) {
    return Padding(
      padding: const EdgeInsets.only(right: 6),
      child: ChoiceChip(
        visualDensity: VisualDensity.compact,
        label: Text(label),
        selected: _snapshot.filter == value,
        showCheckmark: false,
        onSelected: (_) => widget.onFilterChanged(value),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final s = _snapshot;
    final showHeaderSelectToggle =
        s.hasVisible && (!s.allVisibleSelected || s.hasHiddenSelected);
    final headerSelectLabel = s.allVisibleSelected
        ? '取消本页选中'
        : (s.filter == _QueueFilter.all ? '全选' : '全选本页');
    final statsText =
        '进行 ${s.active} · 完成 ${s.done}'
        '${s.paused > 0 ? ' · 暂停 ${s.paused}' : ''}'
        '${s.failed > 0 ? ' · 异常 ${s.failed}' : ''}';

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              Expanded(
                child: Wrap(
                  spacing: 8,
                  runSpacing: 2,
                  crossAxisAlignment: WrapCrossAlignment.center,
                  children: [
                    Text('任务队列', style: theme.textTheme.titleMedium),
                    Text(
                      statsText,
                      style: theme.textTheme.labelMedium?.copyWith(
                        fontFeatures: const [FontFeature.tabularFigures()],
                        color: colors.onSurfaceVariant,
                        height: 1.4,
                      ),
                    ),
                  ],
                ),
              ),
              if (showHeaderSelectToggle)
                TextButton(
                  onPressed: () => widget.onSelectAllVisible(
                    _idsForFilter(
                      AppState.instance.queueMetaListenable.value,
                      widget.filterListenable.value,
                    ),
                  ),
                  child: Text(headerSelectLabel),
                ),
              widget.queueMenu,
            ],
          ),
          if (s.total > 1 &&
              (s.active > 0 ||
                  s.awaiting > 0 ||
                  s.paused > 0 ||
                  s.done > 0 ||
                  s.failed > 0))
            SingleChildScrollView(
              scrollDirection: Axis.horizontal,
              padding: const EdgeInsets.only(top: 4, bottom: 2),
              child: Row(
                children: [
                  _filterChip('全部 (${s.total})', _QueueFilter.all),
                  if (s.active - s.awaiting > 0)
                    _filterChip(
                      '进行中 (${s.active - s.awaiting})',
                      _QueueFilter.active,
                    ),
                  if (s.awaiting > 0)
                    _filterChip('待确认 (${s.awaiting})', _QueueFilter.confirm),
                  if (s.paused > 0)
                    _filterChip('已暂停 (${s.paused})', _QueueFilter.paused),
                  if (s.done > 0)
                    _filterChip('已完成 (${s.done})', _QueueFilter.done),
                  if (s.failed > 0)
                    _filterChip('异常 (${s.failed})', _QueueFilter.failed),
                ],
              ),
            ),
        ],
      ),
    );
  }
}

class _TaskQueueBodySliver extends StatefulWidget {
  const _TaskQueueBodySliver({
    required this.filterListenable,
    required this.selectedListenable,
    required this.onSelectChanged,
    required this.onResetFilter,
  });

  final ValueListenable<_QueueFilter> filterListenable;
  final ValueListenable<Set<String>> selectedListenable;
  final void Function(String id, bool? value) onSelectChanged;
  final VoidCallback onResetFilter;

  @override
  State<_TaskQueueBodySliver> createState() => _TaskQueueBodySliverState();
}

class _TaskQueueBodySliverState extends State<_TaskQueueBodySliver> {
  late List<String> _visibleIds;
  late int _totalCount;
  late _QueueFilter _filter;
  Map<String, int> _indexById = const <String, int>{};
  bool _tickersEnabled = true;
  bool _dirtyWhileHidden = false;

  @override
  void initState() {
    super.initState();
    final meta = AppState.instance.queueMetaListenable.value;
    final filter = widget.filterListenable.value;
    _applySnapshot(_idsForFilter(meta, filter), meta.total, filter);
    AppState.instance.queueMetaListenable.addListener(_onChanged);
    widget.filterListenable.addListener(_onChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    final resumed = enabled && !_tickersEnabled;
    _tickersEnabled = enabled;
    if (resumed && _dirtyWhileHidden) {
      _dirtyWhileHidden = false;
      final meta = AppState.instance.queueMetaListenable.value;
      final filter = widget.filterListenable.value;
      _applySnapshot(_idsForFilter(meta, filter), meta.total, filter);
    }
  }

  @override
  void didUpdateWidget(covariant _TaskQueueBodySliver oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.filterListenable != widget.filterListenable) {
      oldWidget.filterListenable.removeListener(_onChanged);
      widget.filterListenable.addListener(_onChanged);
      _dirtyWhileHidden = false;
      final meta = AppState.instance.queueMetaListenable.value;
      final filter = widget.filterListenable.value;
      _applySnapshot(_idsForFilter(meta, filter), meta.total, filter);
    }
  }

  @override
  void dispose() {
    AppState.instance.queueMetaListenable.removeListener(_onChanged);
    widget.filterListenable.removeListener(_onChanged);
    super.dispose();
  }

  void _applySnapshot(
    List<String> visibleIds,
    int totalCount,
    _QueueFilter filter,
  ) {
    _visibleIds = visibleIds;
    _totalCount = totalCount;
    _filter = filter;
    _indexById = <String, int>{
      for (var i = 0; i < visibleIds.length; i++) visibleIds[i]: i,
    };
  }

  int? _findChildIndex(Key key) {
    if (key is ValueKey<String>) {
      return _indexById[key.value];
    }
    return null;
  }

  void _onChanged() {
    if (!mounted) return;
    final meta = AppState.instance.queueMetaListenable.value;
    final nextFilter = widget.filterListenable.value;
    final nextVisibleIds = _idsForFilter(meta, nextFilter);
    final listChanged = !_sameStringList(_visibleIds, nextVisibleIds);
    final emptyStateChanged =
        nextVisibleIds.isEmpty &&
        (_totalCount != meta.total || _filter != nextFilter);
    if (!listChanged && !emptyStateChanged) {
      _totalCount = meta.total;
      _filter = nextFilter;
      return;
    }
    if (!_tickersEnabled) {
      _dirtyWhileHidden = true;
      return;
    }
    setState(() => _applySnapshot(nextVisibleIds, meta.total, nextFilter));
  }

  @override
  Widget build(BuildContext context) {
    if (_visibleIds.isEmpty) {
      return SliverToBoxAdapter(
        child: _EmptyQueueCard(
          totalTasks: _totalCount,
          filter: _filter,
          onResetFilter: widget.onResetFilter,
        ),
      );
    }
    return SliverPadding(
      padding: const EdgeInsets.only(bottom: 20),
      sliver: SliverList.builder(
        addAutomaticKeepAlives: false,
        findChildIndexCallback: _findChildIndex,
        itemCount: _visibleIds.length,
        itemBuilder: (_, i) {
          final taskId = _visibleIds[i];
          return _TaskCardHost(
            key: ValueKey<String>(taskId),
            taskId: taskId,
            selectedListenable: widget.selectedListenable,
            onSelectChanged: widget.onSelectChanged,
          );
        },
      ),
    );
  }
}

class _EmptyQueueCard extends StatelessWidget {
  const _EmptyQueueCard({
    required this.totalTasks,
    required this.filter,
    required this.onResetFilter,
  });

  final int totalTasks;
  final _QueueFilter filter;
  final VoidCallback onResetFilter;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final noTasks = totalTasks == 0;

    return Card(
      margin: const EdgeInsets.only(top: 4, bottom: 16),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              noTasks ? Icons.inbox_outlined : Icons.filter_list_off_rounded,
              size: 28,
              color: colors.onSurfaceVariant,
            ),
            const SizedBox(height: 10),
            if (noTasks)
              ValueListenableBuilder<bool>(
                valueListenable: AppState.instance.readyListenable,
                builder: (_, ready, _) => Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Text(
                      ready ? '队列空闲' : '正在启动',
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 6),
                    Text(
                      ready ? '选择图源或导入本地文件夹后即可开始转换' : '正在恢复持久化队列…',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                        height: 1.5,
                      ),
                    ),
                  ],
                ),
              )
            else ...[
              Text('当前筛选下无任务', style: theme.textTheme.titleSmall),
              const SizedBox(height: 6),
              Text(
                '切换到「全部」查看其余 $totalTasks 个任务',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                  height: 1.5,
                ),
              ),
              if (filter != _QueueFilter.all) ...[
                const SizedBox(height: 10),
                TextButton(
                  onPressed: onResetFilter,
                  child: const Text('查看全部任务'),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _TaskCardHost extends StatefulWidget {
  const _TaskCardHost({
    super.key,
    required this.taskId,
    required this.selectedListenable,
    required this.onSelectChanged,
  });

  final String taskId;
  final ValueListenable<Set<String>> selectedListenable;
  final void Function(String id, bool? value) onSelectChanged;

  @override
  State<_TaskCardHost> createState() => _TaskCardHostState();
}

class _TaskCardHostState extends State<_TaskCardHost> {
  late ValueListenable<ConvertTask?> _taskListenable;
  ConvertTask? _task;
  bool _selected = false;
  bool _selectionMode = false;
  bool _tickersEnabled = true;
  bool _dirtyWhileHidden = false;
  _TaskCard? _card;

  void _syncState() {
    _task = _taskListenable.value;
    final selected = widget.selectedListenable.value;
    _selected = selected.contains(widget.taskId);
    _selectionMode = selected.isNotEmpty;
  }

  @override
  void initState() {
    super.initState();
    _taskListenable = AppState.instance.taskListenable(widget.taskId);
    _syncState();
    _taskListenable.addListener(_onTaskChanged);
    widget.selectedListenable.addListener(_onSelectionChanged);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final enabled = TickerMode.valuesOf(context).enabled;
    final resumed = enabled && !_tickersEnabled;
    _tickersEnabled = enabled;
    if (resumed && _dirtyWhileHidden) {
      _dirtyWhileHidden = false;
      _syncState();
    }
  }

  @override
  void didUpdateWidget(covariant _TaskCardHost oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.taskId != widget.taskId) {
      _taskListenable.removeListener(_onTaskChanged);
      _taskListenable = AppState.instance.taskListenable(widget.taskId);
      _taskListenable.addListener(_onTaskChanged);
    }
    if (oldWidget.selectedListenable != widget.selectedListenable) {
      oldWidget.selectedListenable.removeListener(_onSelectionChanged);
      widget.selectedListenable.addListener(_onSelectionChanged);
    }
    if (oldWidget.taskId != widget.taskId ||
        oldWidget.selectedListenable != widget.selectedListenable) {
      _dirtyWhileHidden = false;
      _syncState();
    }
  }

  @override
  void dispose() {
    _card = null;
    _taskListenable.removeListener(_onTaskChanged);
    widget.selectedListenable.removeListener(_onSelectionChanged);
    super.dispose();
  }

  void _onTaskChanged() {
    if (!mounted) return;
    if (!_tickersEnabled) {
      _dirtyWhileHidden = true;
      return;
    }
    setState(() => _task = _taskListenable.value);
  }

  void _onSelectionChanged() {
    if (!mounted) return;
    final selected = widget.selectedListenable.value;
    final nextSelected = selected.contains(widget.taskId);
    final nextSelectionMode = selected.isNotEmpty;
    if (nextSelected == _selected && nextSelectionMode == _selectionMode) {
      return;
    }
    if (!_tickersEnabled) {
      _dirtyWhileHidden = true;
      return;
    }
    setState(() {
      _selected = nextSelected;
      _selectionMode = nextSelectionMode;
    });
  }

  void _handleSelectChanged(bool? value) =>
      widget.onSelectChanged(widget.taskId, value);

  @override
  Widget build(BuildContext context) {
    final task = _task;
    if (task == null) {
      _card = null;
      return const SizedBox.shrink();
    }
    final cached = _card;
    if (cached != null &&
        identical(cached.task, task) &&
        cached.selected == _selected &&
        cached.selectionMode == _selectionMode) {
      return cached;
    }
    final card = _TaskCard(
      task: task,
      selected: _selected,
      selectionMode: _selectionMode,
      onSelectChanged: _handleSelectChanged,
    );
    _card = card;
    return card;
  }
}

class _TaskCard extends StatelessWidget {
  const _TaskCard({
    required this.task,
    required this.selected,
    required this.selectionMode,
    required this.onSelectChanged,
  });

  final ConvertTask task;
  final bool selected;
  final bool selectionMode;
  final ValueChanged<bool?> onSelectChanged;

  String get _stateLabel => switch (task.state) {
    TaskState.queued => '等待中',
    TaskState.running => switch (task.stage) {
      'queued' => '准备中',
      'building' || 'packing' => '合成中',
      'parsing' => '解析中',
      'scanning' => '扫描中',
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
        padding: const EdgeInsets.fromLTRB(6, 6, 10, 6),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                Checkbox(
                  visualDensity: VisualDensity.compact,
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

  void _clearRouteFocusHistory(BuildContext context) {
    final routeScope = FocusScope.of(context);
    final scopesToClear = <FocusScopeNode>[];
    FocusScopeNode? current = routeScope;
    while (current != null) {
      scopesToClear.add(current);
      final child = current.focusedChild;
      current = child is FocusScopeNode ? child : null;
    }

    final primary = FocusManager.instance.primaryFocus;
    if (primary != null && primary is! FocusScopeNode) {
      final primaryScope = primary.enclosingScope;
      if (primaryScope != null &&
          (primaryScope == routeScope ||
              primaryScope.ancestors.contains(routeScope))) {
        primary.unfocus();
        FocusManager.instance.applyFocusChangesIfNeeded();
      }
    }

    for (final scope in scopesToClear.reversed) {
      if (scope.focusedChild == null ||
          !scope.canRequestFocus ||
          !scope.descendantsAreFocusable) {
        continue;
      }
      final probe = FocusNode(skipTraversal: true)..attach(context);
      try {
        scope.requestFocus(probe);
        FocusManager.instance.applyFocusChangesIfNeeded();
        probe.unfocus();
        FocusManager.instance.applyFocusChangesIfNeeded();
      } finally {
        probe.dispose();
      }
    }
  }

  Future<void> _openTaskOverlay(
    BuildContext context,
    Future<void> Function() open,
  ) {
    _clearRouteFocusHistory(context);
    return open();
  }

  Widget _buildActions(BuildContext context) {
    final dangerStyle = IconButton.styleFrom(
      foregroundColor: Theme.of(context).colorScheme.error,
    );
    final actions = <Widget>[
      if (task.state == TaskState.awaitingConfirm &&
          task.stage == 'review_pages')
        FilledButton.tonalIcon(
          onPressed: () => _openTaskOverlay(
            context,
            () => Navigator.push<void>(
              context,
              MaterialPageRoute<void>(
                builder: (_) => PageOrderPage(task: task),
              ),
            ),
          ),
          icon: const Icon(Icons.reorder_rounded, size: 16),
          label: const Text('校对顺序'),
        )
      else if (task.state == TaskState.awaitingConfirm &&
          task.stage == 'pdf_password')
        _PdfPasswordActionButton(task: task)
      else if (task.state == TaskState.awaitingConfirm)
        TextButton(
          onPressed: () => _openTaskOverlay(
            context,
            () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              builder: (_) => PreviewSheet(task: task),
            ),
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
              completed: task.state == TaskState.done,
              content: task.state == TaskState.running
                  ? '任务正在执行，删除将立即中止任务。'
                  : task.state == TaskState.done
                  ? '将删除该任务记录及本地图片缓存。'
                  : '从队列中删除该任务？',
            );
            if (r != null) {
              AppState.instance.removeTask(
                task.id,
                deleteCache: r.deleteCache,
                deleteFiles: r.deleteFiles,
              );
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
