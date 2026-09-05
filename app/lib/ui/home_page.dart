/// 主页:批量 URL 输入 + 任务队列(暂停/继续、多选批量管理、确认后执行)。
library;

import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:share_plus/share_plus.dart';

import '../state.dart';
import 'accounts_page.dart';
import 'browse_sheet.dart';
import 'confirm_dialog.dart';
import 'keys_page.dart';
import 'preview_sheet.dart';
import 'settings_page.dart';
import 'adaptive.dart';

bool selectionHasCancellableTasks(Iterable<ConvertTask> tasks) => tasks.any(
  (t) =>
      t.state == TaskState.queued ||
      t.state == TaskState.running ||
      t.state == TaskState.awaitingConfirm ||
      t.state == TaskState.paused,
);

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _urlController = TextEditingController();
  final Set<String> _selected = {};

  /// 下载设置统一挂在 AppState.homeSettings(主页控件直接绑定;
  /// 收藏夹/搜索导入同样遵循它)。
  HomeSettings get _home => AppState.instance.homeSettings;

  @override
  void initState() {
    super.initState();
    AppState.instance.addListener(_onState);
  }

  @override
  void dispose() {
    AppState.instance.removeListener(_onState);
    _urlController.dispose();
    super.dispose();
  }

  void _onState() {
    if (mounted) {
      // 任务被删除后同步清理选中集
      final ids = AppState.instance.tasks.map((t) => t.id).toSet();
      _selected.removeWhere((id) => !ids.contains(id));
      setState(() {});
    }
  }

  void _snack(String msg) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  void _submit() {
    final urls = _urlController.text
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (urls.isEmpty) {
      _snack('请输入至少一个图廊 URL');
      return;
    }
    // 无启用账号时任务必然失败,提前拦截并给出指引
    final hasAccount = Config.load().accounts.any((a) => a.enabled);
    if (!hasAccount) {
      _snack('尚未配置可用的账号:请先在「账号管理」中导入 Cookie 并启用');
      return;
    }
    AppState.instance.submitBatch(urls, _home.toOptions());
    _urlController.clear();
    _snack('已加入 ${urls.length} 个任务');
  }

  Future<void> _pasteClipboard() async {
    final data = await Clipboard.getData(Clipboard.kTextPlain);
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
    if (mounted) setState(() {});
  }

  Future<void> _openDownloadOptions() => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 680),
    builder: (_) => _DownloadOptionsSheet(
      initial: _home,
      onChanged: AppState.instance.updateHomeSettings,
    ),
  );

  // ------------------------------------------------------------ 队列管理菜单

  Future<void> _queueAction(String action) async {
    final state = AppState.instance;
    switch (action) {
      case 'pause_all':
        final active = state.tasks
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
        // 暂停为非破坏性操作,不弹确认(与 JHenTai 下载页一致)
        state.pauseAll();
      case 'resume_all':
        final paused = state.tasks
            .where((t) => t.state == TaskState.paused)
            .length;
        if (paused == 0) {
          _snack('没有已暂停的任务');
          return;
        }
        state.resumeAll();
      case 'retry_failed':
        final failed = state.tasks
            .where((t) => t.state == TaskState.failed)
            .length;
        if (failed == 0) {
          _snack('没有失败的任务');
          return;
        }
        state.retryAllFailed();
        _snack('已重新尝试 $failed 个失败任务');
      case 'clear_finished':
        final finished = state.tasks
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
          title: '清空终态任务',
          content: '移除 $finished 个已完成/失败的任务?',
          okText: '清空',
        );
        if (ok) state.clearFinished();
      case 'clear_all':
        if (state.tasks.isEmpty) {
          _snack('队列为空');
          return;
        }
        final active = state.activeCount;
        final ok = await showEhConfirm(
          context,
          title: '清空全部队列',
          content: active > 0
              ? '将取消并移除全部任务(运行中的任务立即中止),确定?'
              : '移除全部 ${state.tasks.length} 个任务?',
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

  void _selectAll() {
    setState(() {
      final ids = AppState.instance.tasks.map((t) => t.id).toSet();
      if (_selected.length == ids.length && ids.isNotEmpty) {
        _selected.clear();
      } else {
        _selected.addAll(ids);
      }
    });
  }

  Future<void> _batchAction(String op) async {
    final ids = _selected.toList();
    if (ids.isEmpty) {
      _snack('请先勾选任务(任务卡左侧复选框)');
      return;
    }
    final n = ids.length;
    bool ok = true;
    bool deleteFiles = false;
    if (op == 'cancel') {
      ok = await showEhConfirm(
        context,
        title: '批量取消',
        content: '取消选中的 $n 个任务?',
        okText: '取消',
        danger: true,
      );
    } else if (op == 'delete') {
      final r = await showEhDeleteConfirm(
        context,
        title: '批量删除',
        content: '删除选中的 $n 个任务(运行中的会先取消)?',
      );
      if (r == null) {
        ok = false;
      } else {
        deleteFiles = r.deleteFiles;
      }
    }
    // pause/resume 为非破坏性操作,不弹确认(与 JHenTai 下载页一致)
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

  // ------------------------------------------------------------ UI

  void _openImport() => showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    constraints: const BoxConstraints(maxWidth: 980),
    builder: (_) => const BrowseSheet(),
  );

  void _openPage(Widget page) =>
      Navigator.of(context).push(MaterialPageRoute<void>(builder: (_) => page));

  Widget _queueMenu() => PopupMenuButton<String>(
    tooltip: '队列管理',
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
    tooltip: '管理与设置',
    icon: const Icon(Icons.menu_rounded),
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

  @override
  Widget build(BuildContext context) {
    final state = AppState.instance;
    final selectedTasks = state.tasks.where((t) => _selected.contains(t.id));
    final canPause = selectedTasks.any(
      (t) =>
          t.state == TaskState.queued ||
          t.state == TaskState.running ||
          t.state == TaskState.awaitingConfirm,
    );
    final canResume = selectedTasks.any((t) => t.state == TaskState.paused);
    final canCancel = selectionHasCancellableTasks(selectedTasks);
    return LayoutBuilder(
      builder: (context, constraints) {
        final desktop = constraints.maxWidth >= AppBreakpoints.wide;
        return Scaffold(
          appBar: AppBar(
            title: Row(
              children: [
                Container(
                  width: 34,
                  height: 34,
                  decoration: BoxDecoration(
                    color: Theme.of(context).colorScheme.primary,
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Icon(
                    Icons.picture_as_pdf_rounded,
                    color: Theme.of(context).colorScheme.onPrimary,
                    size: 20,
                  ),
                ),
                const SizedBox(width: 12),
                const Text('EH To PDF'),
              ],
            ),
            actions: [
              if (!desktop) ...[
                IconButton(
                  tooltip: '从站点导入',
                  icon: const Icon(Icons.travel_explore_rounded),
                  onPressed: _openImport,
                ),
                _navigationMenu(),
              ],
              _queueMenu(),
              const SizedBox(width: 8),
            ],
          ),
          body: desktop
              ? Row(
                  children: [
                    NavigationRail(
                      selectedIndex: 0,
                      leading: const SizedBox(height: 8),
                      destinations: const [
                        NavigationRailDestination(
                          icon: Icon(Icons.space_dashboard_outlined),
                          selectedIcon: Icon(Icons.space_dashboard_rounded),
                          label: Text('工作台'),
                        ),
                        NavigationRailDestination(
                          icon: Icon(Icons.travel_explore_outlined),
                          selectedIcon: Icon(Icons.travel_explore_rounded),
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
                      child: LayoutBuilder(
                        builder: (context, bodyConstraints) {
                          final sidePadding =
                              ((bodyConstraints.maxWidth - 1480) / 2).clamp(
                                0.0,
                                double.infinity,
                              );
                          return Padding(
                            padding: EdgeInsets.symmetric(
                              horizontal: sidePadding,
                            ),
                            child: _buildWorkspace(state, desktop: true),
                          );
                        },
                      ),
                    ),
                  ],
                )
              : _buildWorkspace(state, desktop: false),
          // 批量操作栏:有选中任务时显示
          bottomNavigationBar: _selected.isEmpty
              ? null
              : SafeArea(
                  child: Container(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 6,
                    ),
                    color: Theme.of(context)
                        .colorScheme
                        .surfaceContainerHighest,
                    child: SingleChildScrollView(
                      scrollDirection: Axis.horizontal,
                      child: Row(
                        children: [
                          TextButton.icon(
                            onPressed: _selectAll,
                            icon: const Icon(Icons.select_all),
                            label: Text(
                              _selected.length == state.tasks.length &&
                                      state.tasks.isNotEmpty
                                  ? '取消全选'
                                  : '全选',
                            ),
                          ),
                          const SizedBox(width: 12),
                          Text(
                            '已选 ${_selected.length} 个',
                            style: Theme.of(context).textTheme.bodyMedium,
                          ),
                          const SizedBox(width: 8),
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
                            tooltip: '批量删除',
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

  Widget _buildWorkspace(AppState state, {required bool desktop}) {
    if (!desktop) {
      return CustomScrollView(
        slivers: [
          SliverToBoxAdapter(
            child: Padding(
              padding: const EdgeInsets.fromLTRB(20, 18, 20, 24),
              child: _buildComposer(desktop: false),
            ),
          ),
          const SliverToBoxAdapter(child: Divider(height: 1)),
          SliverToBoxAdapter(child: _buildQueueHeader(state, desktop: false)),
          if (state.tasks.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: AppEmptyState(
                icon: state.ready ? Icons.inbox_outlined : Icons.sync_rounded,
                title: state.ready ? '队列还是空的' : '正在启动服务',
                message: state.ready ? '粘贴链接并开始转换，任务进度会显示在这里。' : '正在恢复任务与本地配置…',
              ),
            )
          else
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(12, 4, 12, 24),
              sliver: SliverList.builder(
                itemCount: state.tasks.length,
                itemBuilder: (_, i) {
                  final t = state.tasks[i];
                  return _TaskCard(
                    task: t,
                    selected: _selected.contains(t.id),
                    onSelectChanged: (v) => _toggleSelect(t.id, v),
                  );
                },
              ),
            ),
        ],
      );
    }

    final input = SingleChildScrollView(
      padding: const EdgeInsets.fromLTRB(28, 28, 28, 24),
      child: _buildComposer(desktop: true),
    );
    final queue = _buildQueue(state, desktop: true);
    return LayoutBuilder(
      builder: (context, constraints) {
        final inputWidth = (constraints.maxWidth * 0.38).clamp(420.0, 560.0);
        return Row(
          children: [
            SizedBox(width: inputWidth, child: input),
            const VerticalDivider(width: 1, indent: 20, endIndent: 20),
            Expanded(child: queue),
          ],
        );
      },
    );
  }

  Widget _buildQueue(AppState state, {required bool desktop}) {
    return Column(
      children: [
        _buildQueueHeader(state, desktop: desktop),
        Expanded(
          child: state.tasks.isEmpty
              ? AppEmptyState(
                  icon: state.ready ? Icons.inbox_outlined : Icons.sync_rounded,
                  title: state.ready ? '队列还是空的' : '正在启动服务',
                  message: state.ready
                      ? '粘贴一个或多个图廊链接，选择下载方式后加入队列。'
                      : '正在恢复任务与本地配置…',
                )
              : ListView.builder(
                  padding: EdgeInsets.fromLTRB(
                    desktop ? 24 : 12,
                    4,
                    desktop ? 24 : 12,
                    24,
                  ),
                  itemCount: state.tasks.length,
                  itemBuilder: (_, i) {
                    final t = state.tasks[i];
                    return _TaskCard(
                      task: t,
                      selected: _selected.contains(t.id),
                      onSelectChanged: (v) => _toggleSelect(t.id, v),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildQueueHeader(AppState state, {required bool desktop}) {
    final active = state.activeCount;
    final done = state.tasks.where((t) => t.state == TaskState.done).length;
    return Padding(
      padding: EdgeInsets.fromLTRB(
        desktop ? 24 : 16,
        22,
        desktop ? 24 : 16,
        12,
      ),
      child: SectionHeader(
        '任务队列',
        subtitle: state.tasks.isEmpty
            ? '下载与封装进度会显示在这里'
            : '${state.tasks.length} 个任务 · $active 个活动 · $done 个完成',
        trailing: state.tasks.isEmpty
            ? null
            : TextButton.icon(
                onPressed: _selectAll,
                icon: const Icon(Icons.done_all_rounded, size: 18),
                label: Text(
                  _selected.length == state.tasks.length ? '取消全选' : '全选',
                ),
              ),
      ),
    );
  }

  Widget _buildComposer({required bool desktop}) {
    final theme = Theme.of(context);
    return ConstrainedBox(
      constraints: const BoxConstraints(maxWidth: 560),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text('创建 PDF', style: theme.textTheme.headlineSmall),
          const SizedBox(height: 6),
          Text(
            '粘贴 EH / EX 图廊链接，每行一个。',
            style: theme.textTheme.bodyMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 24),
          TextField(
            key: const ValueKey('galleryUrlInput'),
            controller: _urlController,
            minLines: desktop ? 3 : 2,
            maxLines: 6,
            decoration: const InputDecoration(
              labelText: '图廊链接',
              hintText: 'https://e-hentai.org/g/…',
              prefixIcon: Icon(Icons.link_rounded),
              alignLabelWithHint: true,
            ),
          ),
          const SizedBox(height: 16),
          Material(
            color: theme.colorScheme.surfaceContainerLow,
            borderRadius: BorderRadius.circular(18),
            child: InkWell(
              key: const ValueKey('downloadOptionsButton'),
              borderRadius: BorderRadius.circular(18),
              onTap: _openDownloadOptions,
              child: Padding(
                padding: const EdgeInsets.symmetric(
                  horizontal: 16,
                  vertical: 14,
                ),
                child: Row(
                  children: [
                    Container(
                      width: 44,
                      height: 44,
                      decoration: BoxDecoration(
                        color: theme.colorScheme.secondaryContainer,
                        borderRadius: BorderRadius.circular(14),
                      ),
                      child: Icon(
                        _home.mode == 'archive'
                            ? Icons.archive_outlined
                            : _home.mode == 'direct'
                            ? Icons.download_outlined
                            : Icons.autorenew,
                        color: theme.colorScheme.onSecondaryContainer,
                      ),
                    ),
                    const SizedBox(width: 14),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            _home.label,
                            style: theme.textTheme.titleSmall?.copyWith(
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                          const SizedBox(height: 3),
                          Text(
                            _optionSummary,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.onSurfaceVariant,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const Icon(Icons.chevron_right_rounded),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(height: 20),
          Row(
            children: [
              IconButton.filledTonal(
                tooltip: '粘贴剪贴板',
                onPressed: _pasteClipboard,
                icon: const Icon(Icons.content_paste),
              ),
              const SizedBox(width: 10),
              IconButton.filledTonal(
                tooltip: '从站点导入',
                onPressed: _openImport,
                icon: const Icon(Icons.public),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: FilledButton.icon(
                  key: const ValueKey('submitDownloadButton'),
                  onPressed: _submit,
                  icon: const Icon(Icons.file_download),
                  label: const Text('开始转换'),
                ),
              ),
            ],
          ),
        ],
      ),
    );
  }

  String get _optionSummary {
    final extras = [
      if (_home.cover) '封面',
      if (_home.cbz) 'CBZ',
      if (_home.confirm) '下载前确认',
    ].join(' · ');
    return extras.isEmpty ? '点击配置下载方式与输出' : extras;
  }
}

class _DownloadOptionsSheet extends StatefulWidget {
  const _DownloadOptionsSheet({required this.initial, required this.onChanged});

  final HomeSettings initial;
  final ValueChanged<HomeSettings> onChanged;

  @override
  State<_DownloadOptionsSheet> createState() => _DownloadOptionsSheetState();
}

class _DownloadOptionsSheetState extends State<_DownloadOptionsSheet> {
  late HomeSettings value = widget.initial;

  void update(HomeSettings next) {
    setState(() => value = next);
    widget.onChanged(next);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final archiveSource = Config.load().settings.archiveSource;
    return SafeArea(
      child: FractionallySizedBox(
        heightFactor: 0.9,
        child: Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(24, 8, 16, 12),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text('下载配置', style: theme.textTheme.titleLarge),
                        const SizedBox(height: 3),
                        Text(
                          '调整本次转换',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(Icons.close_rounded),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ListView(
                padding: const EdgeInsets.fromLTRB(20, 4, 20, 24),
                children: [
                  Text('下载方式', style: theme.textTheme.labelLarge),
                  const SizedBox(height: 10),
                  _ModeChoice(
                    key: const ValueKey('mode-auto'),
                    icon: Icons.autorenew,
                    title: '自动（推荐）',
                    subtitle: '直下失败后自动尝试 AAH 与官方归档',
                    selected: value.mode == 'auto',
                    onTap: () => update(value.copyWith(mode: 'auto')),
                  ),
                  const SizedBox(height: 8),
                  _ModeChoice(
                    key: const ValueKey('mode-direct'),
                    icon: Icons.download_outlined,
                    title: '直下',
                    subtitle: '逐页下载，支持断点续传与尺寸选择',
                    selected: value.mode == 'direct',
                    onTap: () => update(value.copyWith(mode: 'direct')),
                  ),
                  const SizedBox(height: 8),
                  _ModeChoice(
                    key: const ValueKey('mode-archive'),
                    icon: Icons.archive_outlined,
                    title: '归档',
                    subtitle: '使用 AAH 或官方归档一次性获取',
                    selected: value.mode == 'archive',
                    onTap: () => update(value.copyWith(mode: 'archive')),
                  ),
                  const SizedBox(height: 24),
                  AnimatedSwitcher(
                    duration: const Duration(milliseconds: 180),
                    child: _buildModeOptions(archiveSource),
                  ),
                  const SizedBox(height: 24),
                  Text('输出选项', style: theme.textTheme.labelLarge),
                  const SizedBox(height: 8),
                  _OptionSwitch(
                    icon: Icons.book,
                    title: '生成封面页',
                    subtitle: '在 PDF 首页加入标题与图廊信息',
                    value: value.cover,
                    onChanged: (v) => update(value.copyWith(cover: v)),
                  ),
                  _OptionSwitch(
                    icon: Icons.archive,
                    title: '同时导出 CBZ',
                    subtitle: '保留适合漫画阅读器的归档文件',
                    value: value.cbz,
                    onChanged: (v) => update(value.copyWith(cbz: v)),
                  ),
                  _OptionSwitch(
                    icon: Icons.visibility,
                    title: '下载前确认',
                    subtitle: '解析元数据后先显示预览',
                    value: value.confirm,
                    onChanged: (v) => update(value.copyWith(confirm: v)),
                  ),
                ],
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(20, 10, 20, 16),
              child: SizedBox(
                width: double.infinity,
                child: FilledButton.icon(
                  onPressed: () => Navigator.pop(context),
                  icon: const Icon(Icons.check),
                  label: const Text('完成'),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildModeOptions(String archiveSource) {
    if (value.mode == 'direct') {
      return _OptionPanel(
        key: const ValueKey('direct-options'),
        title: '图片尺寸',
        subtitle: '重采样通常最长边为 1280px；小图可能与原图相同。',
        child: SegmentedButton<String>(
          segments: const [
            ButtonSegment(value: 'resample', label: Text('重采样 1280px')),
            ButtonSegment(value: 'original', label: Text('原图')),
          ],
          selected: {value.imageSize},
          showSelectedIcon: false,
          onSelectionChanged: (s) => update(value.copyWith(imageSize: s.first)),
        ),
      );
    }
    if (value.mode == 'archive') {
      final description = switch (archiveSource) {
        'aah' => '当前仅使用 AAH 密钥池，归档为原图。',
        'official' => '当前使用官方归档，可能消耗账号 GP。',
        _ => '按 AAH → 官方原图 → 官方重采样自动尝试。',
      };
      return _OptionPanel(
        key: const ValueKey('archive-options'),
        title: '归档来源',
        subtitle: description,
        child: archiveSource == 'official'
            ? SegmentedButton<String>(
                segments: const [
                  ButtonSegment(value: 'org', label: Text('原图归档')),
                  ButtonSegment(value: 'res', label: Text('重采样归档')),
                ],
                selected: {value.dltype},
                showSelectedIcon: false,
                onSelectionChanged: (s) =>
                    update(value.copyWith(dltype: s.first)),
              )
            : const SizedBox.shrink(),
      );
    }
    return const _OptionPanel(
      key: ValueKey('auto-options'),
      title: '智能回退',
      subtitle: '优先使用直下重采样；遇到配额、TLS 或站点错误时再切换归档渠道。',
      child: SizedBox.shrink(),
    );
  }
}

class _ModeChoice extends StatelessWidget {
  const _ModeChoice({
    super.key,
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.selected,
    required this.onTap,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: selected ? colors.primaryContainer : colors.surfaceContainerLow,
      borderRadius: BorderRadius.circular(18),
      child: InkWell(
        borderRadius: BorderRadius.circular(18),
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(14),
          child: Row(
            children: [
              Icon(icon, color: selected ? colors.onPrimaryContainer : null),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      title,
                      style: const TextStyle(fontWeight: FontWeight.w700),
                    ),
                    const SizedBox(height: 3),
                    Text(
                      subtitle,
                      style: Theme.of(context).textTheme.bodySmall
                          ?.copyWith(color: colors.onSurfaceVariant),
                    ),
                  ],
                ),
              ),
              Icon(
                selected ? Icons.check_circle_rounded : Icons.circle_outlined,
                color: selected ? colors.primary : colors.outline,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _OptionPanel extends StatelessWidget {
  const _OptionPanel({
    super.key,
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) => Column(
    crossAxisAlignment: CrossAxisAlignment.stretch,
    children: [
      Text(title, style: Theme.of(context).textTheme.labelLarge),
      const SizedBox(height: 5),
      Text(
        subtitle,
        style: Theme.of(context).textTheme.bodySmall
            ?.copyWith(color: Theme.of(context).colorScheme.onSurfaceVariant),
      ),
      if (child is! SizedBox) ...[const SizedBox(height: 12), child],
    ],
  );
}

class _OptionSwitch extends StatelessWidget {
  const _OptionSwitch({
    required this.icon,
    required this.title,
    required this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final IconData icon;
  final String title;
  final String subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) => SwitchListTile(
    contentPadding: const EdgeInsets.symmetric(horizontal: 4),
    secondary: Icon(icon),
    title: Text(title),
    subtitle: Text(subtitle),
    value: value,
    onChanged: onChanged,
  );
}

class _TaskCard extends StatelessWidget {
  const _TaskCard({
    required this.task,
    required this.selected,
    required this.onSelectChanged,
  });

  final ConvertTask task;
  final bool selected;
  final ValueChanged<bool?> onSelectChanged;

  IconData get _icon => switch (task.state) {
    TaskState.queued => Icons.hourglass_empty,
    TaskState.running => Icons.downloading,
    TaskState.awaitingConfirm => Icons.rate_review_outlined,
    TaskState.paused => Icons.pause_circle_outline,
    TaskState.done => Icons.check_circle_outline,
    TaskState.failed => Icons.error_outline,
    TaskState.cancelled => Icons.block,
  };

  Color _color(BuildContext context) => switch (task.state) {
    TaskState.done => Colors.green,
    TaskState.failed => Colors.red,
    TaskState.cancelled => Colors.grey,
    TaskState.paused => Colors.orange,
    _ => Theme.of(context).colorScheme.primary,
  };

  String get _stateLabel => switch (task.state) {
    TaskState.queued => '等待中',
    TaskState.running => '进行中',
    TaskState.awaitingConfirm => '待确认',
    TaskState.paused => '已暂停',
    TaskState.done => '已完成',
    TaskState.failed => '失败',
    TaskState.cancelled => '已取消',
  };

  @override
  Widget build(BuildContext context) {
    final title = task.meta?.title ?? task.url;
    final subtitle =
        task.error ??
        [
          if (task.stage.isNotEmpty && task.stage != 'queued')
            '${task.stage} · ',
          task.message ?? '',
        ].join();

    final color = _color(context);
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      color: selected
          ? Theme.of(context).colorScheme.primaryContainer
                .withValues(alpha: 0.38)
          : null,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(8, 10, 8, 12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Checkbox(
                  value: selected,
                  onChanged: onSelectChanged,
                  visualDensity: VisualDensity.compact,
                ),
                Container(
                  width: 36,
                  height: 36,
                  decoration: BoxDecoration(
                    color: color.withValues(alpha: 0.12),
                    borderRadius: BorderRadius.circular(11),
                  ),
                  child: Icon(_icon, color: color, size: 20),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(fontWeight: FontWeight.w600),
                      ),
                      const SizedBox(height: 3),
                      Text(
                        _stateLabel,
                        style: Theme.of(context).textTheme.labelSmall?.copyWith(
                          color: color,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ],
                  ),
                ),
                _buildActions(context),
              ],
            ),
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.only(left: 52, right: 8),
              child: Text(
                subtitle.isEmpty ? '排队中' : subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ),
            // 所有进行中状态(排队/运行/暂停/待确认)都有进度条:
            // 直下为页级进度,归档/AAH 为字节级进度(progressText 实时文案)
            if (task.state == TaskState.queued ||
                task.state == TaskState.running ||
                task.state == TaskState.awaitingConfirm ||
                task.state == TaskState.paused) ...[
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.only(left: 52, right: 8),
                child: Row(
                  children: [
                    Expanded(
                      child: LinearProgressIndicator(
                        value: task.progress <= 0 ? null : task.progress,
                      ),
                    ),
                    if (task.progressText != null) ...[
                      const SizedBox(width: 8),
                      Text(
                        task.progressText!,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ],
                  ],
                ),
              ),
            ],
            if (task.state == TaskState.done && task.outputPath != null) ...[
              const SizedBox(height: 4),
              Padding(
                padding: const EdgeInsets.only(left: 52, right: 8),
                child: SelectableText(
                  'PDF: ${task.outputPath}'
                  '${task.cbzPath != null ? '\nCBZ: ${task.cbzPath}' : ''}',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  /// 暂停/恢复不弹确认(与 JHenTai 下载页一致,非破坏性);
  /// 取消/删除仍先确认,删除可选是否连带删除已下载文件。
  Widget _buildActions(BuildContext context) {
    final pause = IconButton(
      tooltip: '暂停',
      icon: const Icon(Icons.pause_circle_outline),
      onPressed: () => AppState.instance.pause(task.id),
    );
    final resume = IconButton(
      tooltip: '继续',
      icon: const Icon(Icons.play_circle_outline),
      onPressed: () => AppState.instance.resume(task.id),
    );
    final cancel = IconButton(
      tooltip: '取消',
      icon: const Icon(Icons.close),
      onPressed: () async {
        final ok = await showEhConfirm(
          context,
          title: '取消任务',
          content: task.state == TaskState.running
              ? '任务正在下载,取消将立即中止(已下载 .part 保留,可断点续传)。'
              : '取消该任务?',
          okText: '取消',
          danger: true,
        );
        if (ok) AppState.instance.cancel(task.id);
      },
    );
    final delete = IconButton(
      tooltip: '删除任务',
      icon: const Icon(Icons.delete_outline),
      onPressed: () async {
        final r = await showEhDeleteConfirm(
          context,
          title: '删除任务',
          content: task.state == TaskState.running
              ? '任务正在下载,删除将立即中止(已下载 .part 保留)。'
              : '从队列中删除该任务?',
        );
        if (r != null) {
          AppState.instance.removeTask(task.id, deleteFiles: r.deleteFiles);
        }
      },
    );
    final share = IconButton(
      tooltip: '分享 PDF',
      icon: const Icon(Icons.share_outlined),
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
        } catch (_) {}
      },
    );
    final retry = FilledButton.tonalIcon(
      onPressed: () => AppState.instance.retryTask(task.id),
      icon: const Icon(Icons.refresh_rounded, size: 18),
      label: Text(task.retryCount == 0 ? '重试' : '重试(${task.retryCount})'),
    );
    return switch (task.state) {
      TaskState.awaitingConfirm => Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          TextButton(
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              builder: (_) => PreviewSheet(task: task),
            ),
            child: const Text('预览'),
          ),
          cancel,
          delete,
        ],
      ),
      TaskState.running || TaskState.queued => Row(
        mainAxisSize: MainAxisSize.min,
        children: [pause, cancel, delete],
      ),
      TaskState.paused => Row(
        mainAxisSize: MainAxisSize.min,
        children: [resume, cancel, delete],
      ),
      TaskState.done when task.outputPath != null && Platform.isAndroid => Row(
        mainAxisSize: MainAxisSize.min,
        children: [share, delete],
      ),
      TaskState.failed => Row(
        mainAxisSize: MainAxisSize.min,
        children: [retry, delete],
      ),
      TaskState.cancelled => Row(
        mainAxisSize: MainAxisSize.min,
        children: [retry, delete],
      ),
      TaskState.done => delete,
    };
  }
}
