/// 主页工作台：批量 URL 提交、下载策略与输出配置、惰性任务队列及批量控制。
library;

import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_svg/flutter_svg.dart';
import 'package:share_plus/share_plus.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/local_folder.dart';
import '../state.dart';
import 'accounts_page.dart';
import 'adaptive.dart';
import 'browse_sheet.dart';
import 'confirm_dialog.dart';
import 'keys_page.dart';
import 'page_order_page.dart';
import 'preview_sheet.dart';
import 'settings_page.dart';
import 'source_library_page.dart';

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
  String _defaultArchiveSource = Config.load().settings.archiveSource;
  final Set<String> _selected = {};
  _QueueFilter _filter = _QueueFilter.all;

  HomeSettings get _home => AppState.instance.homeSettings;

  @override
  void initState() {
    super.initState();
    AppState.instance.addListener(_onState);
  }

  @override
  void dispose() {
    AppState.instance.removeListener(_onState);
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

  List<String> _parseInputUrls(String raw) => raw
      .split('\n')
      .map((e) => e.trim())
      .where((e) => e.isNotEmpty)
      .toList(growable: false);

  void _submit() {
    final urls = _parseInputUrls(_urlController.text);
    if (urls.isEmpty) {
      _snack('请输入至少一个图廊 URL');
      return;
    }
    final hasAccount = Config.load().accounts.any((a) => a.enabled);
    if (!hasAccount) {
      _snack('请先添加并启用账号');
      return;
    }
    AppState.instance.submitBatch(urls, _home.toOptions());
    _urlController.clear();
    _snack('已加入 ${urls.length} 个任务');
  }

  bool _pickingFolder = false;

  void _openSourceLibrary() {
    Navigator.push<void>(
      context,
      MaterialPageRoute<void>(builder: (_) => SourceLibraryPage()),
    );
  }

  Future<void> _pickLocalFolder() async {
    if (_pickingFolder) return;
    setState(() => _pickingFolder = true);
    try {
      final folder = await pickLocalFolder();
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

  Widget _buildSourceImports(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    Widget entryTile({
      required Key key,
      required IconData icon,
      required Color iconBg,
      required Color iconFg,
      required String title,
      required String subtitle,
      required VoidCallback? onTap,
      bool busy = false,
    }) {
      return Material(
        color: colors.surfaceContainerLow,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: colors.outlineVariant),
        ),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          key: key,
          onTap: onTap,
          child: Padding(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              mainAxisSize: MainAxisSize.min,
              children: [
                Row(
                  children: [
                    Container(
                      width: 24,
                      height: 24,
                      decoration: BoxDecoration(
                        color: iconBg,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      alignment: Alignment.center,
                      child: busy
                          ? SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: iconFg,
                              ),
                            )
                          : Icon(icon, size: 15, color: iconFg),
                    ),
                    const SizedBox(width: 7),
                    Expanded(
                      child: Text(
                        title,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.labelLarge?.copyWith(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: colors.onSurface,
                        ),
                      ),
                    ),
                    Icon(
                      Icons.chevron_right_rounded,
                      size: 16,
                      color: colors.onSurfaceVariant,
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Text(
                  subtitle,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: colors.onSurfaceVariant,
                    fontSize: 11,
                    height: 1.25,
                  ),
                ),
              ],
            ),
          ),
        ),
      );
    }

    final veneraTile = entryTile(
      key: const ValueKey('openSourceLibraryButton'),
      icon: Icons.auto_stories_rounded,
      iconBg: colors.primaryContainer,
      iconFg: colors.onPrimaryContainer,
      title: 'Venera 图源',
      subtitle: '浏览多站图源并导入',
      onTap: _openSourceLibrary,
    );
    final localTile = entryTile(
      key: const ValueKey('pickLocalFolderButton'),
      icon: Icons.folder_open_rounded,
      iconBg: colors.secondaryContainer,
      iconFg: colors.onSecondaryContainer,
      title: '本地文件夹',
      subtitle: _pickingFolder ? '正在打开目录选择器…' : '选图目录，校序转 PDF',
      onTap: _pickingFolder ? null : _pickLocalFolder,
      busy: _pickingFolder,
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Text(
              '更多来源',
              style: theme.textTheme.labelMedium?.copyWith(
                color: colors.onSurfaceVariant,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                '图源与本地目录无需 EH 账号',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: colors.onSurfaceVariant,
                  fontSize: 11,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 8),
        LayoutBuilder(
          builder: (_, constraints) {
            if (constraints.maxWidth < 300) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [veneraTile, const SizedBox(height: 8), localTile],
              );
            }
            return Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(child: veneraTile),
                const SizedBox(width: 8),
                Expanded(child: localTile),
              ],
            );
          },
        ),
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 10),
          child: Row(
            children: [
              Expanded(child: Divider(height: 1, color: colors.outlineVariant)),
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 8),
                child: Text(
                  'EH 链接',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
              Expanded(child: Divider(height: 1, color: colors.outlineVariant)),
            ],
          ),
        ),
      ],
    );
  }

  Future<void> _pasteClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
    if (!mounted) return;
    final text = data?.text?.trim() ?? '';
    if (text.isEmpty) {
      _snack('剪贴板中没有可用链接');
      return;
    }
    final current = _urlController.text.trim();
    _urlController.text = current.isEmpty ? text : '$current\n$text';
    _urlController.selection = TextSelection.collapsed(
      offset: _urlController.text.length,
    );
    _urlFocus.requestFocus();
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

  void _openImport() => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 980),
    builder: (_) => const BrowseSheet(),
  );

  Future<void> _openPage(Widget page) async {
    await Navigator.of(context)
        .push(MaterialPageRoute<void>(builder: (_) => page));
    if (mounted && page is SettingsPage) {
      setState(
        () => _defaultArchiveSource = Config.load().settings.archiveSource,
      );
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

  Widget _navigationMenu() => PopupMenuButton<String>(
    tooltip: '管理',
    icon: const Icon(Icons.more_vert_rounded),
    onSelected: (value) {
      switch (value) {
        case 'accounts':
          _openPage(const AccountsPage());
        case 'keys':
          _openPage(const KeysPage());
        case 'settings':
          _openPage(const SettingsPage());
      }
    },
    itemBuilder: (_) => const [
      PopupMenuItem(
        value: 'accounts',
        child: ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.people_outline),
          title: Text('账号管理'),
        ),
      ),
      PopupMenuItem(
        value: 'keys',
        child: ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.key_outlined),
          title: Text('归档密钥'),
        ),
      ),
      PopupMenuItem(
        value: 'settings',
        child: ListTile(
          dense: true,
          contentPadding: EdgeInsets.zero,
          leading: Icon(Icons.tune_rounded),
          title: Text('设置'),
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
        // 横屏短窗口（如 800×360）自动启用左右分栏，避免输入区占满首屏高度
        final splitView =
            desktop ||
            (constraints.maxWidth >= AppBreakpoints.medium &&
                constraints.maxHeight < AppBreakpoints.shortHeight);

        return Scaffold(
          appBar: AppBar(
            title: const Text('EH To PDF'),
            actions: [
              if (!desktop) _navigationMenu(),
              const SizedBox(width: 6),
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
                          icon: Icon(Icons.public_outlined),
                          selectedIcon: Icon(Icons.public_rounded),
                          label: Text('站点导入'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.people_outline),
                          selectedIcon: Icon(Icons.people_rounded),
                          label: Text('账号'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.key_outlined),
                          selectedIcon: Icon(Icons.key_rounded),
                          label: Text('密钥'),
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
                            _openImport();
                          case 2:
                            _openPage(const AccountsPage());
                          case 3:
                            _openPage(const KeysPage());
                          case 4:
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
      padding: const EdgeInsets.only(bottom: 6),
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
              padding: const EdgeInsets.only(top: 2, bottom: 2),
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

    final queue = CustomScrollView(
      slivers: [
        if (!splitView)
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: _buildComposer(desktop: desktop),
            ),
          ),
        SliverToBoxAdapter(child: header),
        if (visibleTasks.isEmpty)
          SliverToBoxAdapter(
            child: Card(
              margin: const EdgeInsets.only(top: 4, bottom: 12),
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 20,
                  vertical: 24,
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
                    const SizedBox(height: 8),
                    Text(
                      tasks.isEmpty
                          ? (state.ready ? '队列空闲' : '正在启动')
                          : '当前筛选下无任务',
                      style: theme.textTheme.titleSmall,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      tasks.isEmpty
                          ? (state.ready ? '输入画廊链接或从站点导入后即可开始转换' : '正在恢复持久化队列…')
                          : '切换到「全部」查看其余 ${tasks.length} 个任务',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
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
            padding: const EdgeInsets.only(bottom: 16),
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
          constraints: BoxConstraints(maxWidth: splitView ? 1480 : 720),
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
                      final leftWidth = desktop
                          ? (paneConstraints.maxWidth * .38).clamp(380.0, 480.0)
                          : (paneConstraints.maxWidth * .44).clamp(
                              300.0,
                              380.0,
                            );
                      return Row(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          SizedBox(
                            width: leftWidth,
                            child: SingleChildScrollView(
                              primary: false,
                              padding: const EdgeInsets.only(bottom: 12),
                              child: _buildComposer(desktop: desktop),
                            ),
                          ),
                          SizedBox(width: desktop ? 20 : 12),
                          Expanded(child: queue),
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

  Widget _buildComposer({required bool desktop}) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final options = _home;
    final source = options.archiveSource ?? _defaultArchiveSource;
    final update = AppState.instance.updateHomeSettings;

    final modeRouteHint = switch (options.mode) {
      'auto' => '直下重采样 → AAH 原图 → 官方原图',
      'archive' => switch (source) {
        'aah' => '仅 AAH 节点，失败不回退',
        'official' => '仅官方归档（可能消耗 GP）',
        _ => 'AAH → 官方归档 → 直下',
      },
      _ => options.imageSize == 'original' ? '原图优先，受限时降级' : '1280px 重采样直连',
    };

    Widget choiceSection(
      String title,
      Map<String, String> labels,
      String value,
      ValueChanged<String> change, {
      String? trailingText,
    }) => Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(child: Text(title, style: theme.textTheme.labelLarge)),
            if (trailingText != null) ...[
              const SizedBox(width: 8),
              Flexible(
                child: Text(
                  trailingText,
                  textAlign: TextAlign.right,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: colors.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ],
        ),
        const SizedBox(height: 6),
        SegmentedButton<String>(
          segments: [
            for (final entry in labels.entries)
              ButtonSegment(
                value: entry.key,
                label: Text(entry.value, textAlign: TextAlign.center),
              ),
          ],
          selected: {value},
          showSelectedIcon: false,
          onSelectionChanged: (values) => change(values.first),
        ),
      ],
    );

    return CallbackShortcuts(
      bindings: {
        const SingleActivator(LogicalKeyboardKey.enter, control: true): _submit,
        const SingleActivator(LogicalKeyboardKey.enter, meta: true): _submit,
      },
      child: Card(
        margin: EdgeInsets.zero,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              _buildSourceImports(context),
              OverflowBar(
                alignment: MainAxisAlignment.spaceBetween,
                spacing: 8,
                overflowSpacing: 6,
                children: [
                  ValueListenableBuilder<TextEditingValue>(
                    valueListenable: _urlController,
                    builder: (_, value, _) {
                      final count = _parseInputUrls(value.text).length;
                      return Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text('画廊链接', style: theme.textTheme.titleMedium),
                          if (count > 0) ...[
                            const SizedBox(width: 6),
                            Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 6,
                                vertical: 1,
                              ),
                              decoration: BoxDecoration(
                                color: colors.primaryContainer,
                                borderRadius: BorderRadius.circular(6),
                              ),
                              child: Text(
                                '$count 条',
                                style: theme.textTheme.labelSmall?.copyWith(
                                  color: colors.onPrimaryContainer,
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
                                onPressed: _urlController.clear,
                              ),
                      ),
                      OutlinedButton.icon(
                        onPressed: _pasteClipboard,
                        icon: const Icon(Icons.content_paste_rounded, size: 15),
                        label: const Text('粘贴'),
                      ),
                      if (!desktop)
                        TextButton.icon(
                          onPressed: _openImport,
                          icon: const Icon(Icons.public_rounded, size: 15),
                          label: const Text('站点导入'),
                        ),
                    ],
                  ),
                ],
              ),
              const SizedBox(height: 14),
              TextField(
                key: const ValueKey('galleryUrlInput'),
                controller: _urlController,
                focusNode: _urlFocus,
                minLines: 3,
                maxLines: 6,
                decoration: const InputDecoration(
                  hintText: '粘贴 E-Hentai / ExHentai 链接，每行一条',
                ),
              ),
              const SizedBox(height: 12),
              choiceSection(
                '下载方式',
                const {'auto': '自动', 'direct': '直下', 'archive': '归档'},
                options.mode,
                (v) => update(options.copyWith(mode: v)),
                trailingText: modeRouteHint,
              ),
              if (options.mode == 'archive') ...[
                const SizedBox(height: 12),
                choiceSection(
                  '归档来源',
                  const {'auto': '自动', 'aah': 'AAH', 'official': '官方'},
                  source,
                  (v) => update(options.copyWith(archiveSource: v)),
                ),
              ],
              if (options.mode == 'direct' || options.mode == 'archive') ...[
                const SizedBox(height: 18),
                DropdownButtonFormField<String>(
                  key: ValueKey((
                    options.mode,
                    options.imageSize,
                    options.dltype,
                  )),
                  isExpanded: true,
                  initialValue: options.mode == 'direct'
                      ? options.imageSize
                      : options.dltype,
                  decoration: InputDecoration(
                    labelText: '图片尺寸',
                    helperText: switch ((options.mode, source)) {
                      ('archive', 'auto') => '同时用于 AAH 与官方归档；AAH 不支持重采样时自动回退',
                      ('archive', 'aah') => '重采样需服务端返回含尺寸段的归档地址，不支持时报错',
                      _ => null,
                    },
                    helperMaxLines: 2,
                  ),
                  items:
                      (options.mode == 'direct'
                              ? const {
                                  'resample': '重采样 1280px',
                                  'original': '原图',
                                }
                              : const {'org': '原图归档', 'res': '重采样归档'})
                          .entries
                          .map(
                            (e) => DropdownMenuItem(
                              value: e.key,
                              child: Text(e.value),
                            ),
                          )
                          .toList(),
                  onChanged: (v) {
                    if (v != null) {
                      update(
                        options.mode == 'direct'
                            ? options.copyWith(imageSize: v)
                            : options.copyWith(dltype: v),
                      );
                    }
                  },
                ),
              ],
              const SizedBox(height: 14),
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
                    label: const Text('下载前确认'),
                    selected: options.confirm,
                    onSelected: (v) => update(options.copyWith(confirm: v)),
                  ),
                  FilterChip(
                    label: const Text('合成前校序'),
                    tooltip: '在线任务下载完成后、合成 PDF 前校对页面顺序与删页',
                    selected: options.reviewPages,
                    onSelected: (v) => update(options.copyWith(reviewPages: v)),
                  ),
                ],
              ),
              const SizedBox(height: 16),
              ValueListenableBuilder<TextEditingValue>(
                valueListenable: _urlController,
                builder: (_, value, _) => FilledButton.icon(
                  key: const ValueKey('submitDownloadButton'),
                  onPressed: value.text.trim().isEmpty ? null : _submit,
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
