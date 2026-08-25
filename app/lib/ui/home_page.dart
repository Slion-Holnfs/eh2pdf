/// 主页:批量 URL 输入 + 任务队列(暂停/继续、多选批量管理、确认后执行)。
library;

import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../state.dart';
import 'accounts_page.dart';
import 'browse_sheet.dart';
import 'confirm_dialog.dart';
import 'keys_page.dart';
import 'preview_sheet.dart';
import 'settings_page.dart';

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

  @override
  Widget build(BuildContext context) {
    final state = AppState.instance;
    return Scaffold(
      appBar: AppBar(
        title: const Text('EH To PDF'),
        actions: [
          IconButton(
            tooltip: '收藏夹/搜索导入',
            icon: const Icon(Icons.collections_bookmark_outlined),
            onPressed: () => showModalBottomSheet<void>(
              context: context,
              isScrollControlled: true,
              builder: (_) => const BrowseSheet(),
            ),
          ),
          IconButton(
            tooltip: '账号',
            icon: const Icon(Icons.person_outline),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const AccountsPage()),
            ),
          ),
          IconButton(
            tooltip: '归档密钥',
            icon: const Icon(Icons.key_outlined),
            onPressed: () => Navigator.of(
              context,
            ).push(MaterialPageRoute<void>(builder: (_) => const KeysPage())),
          ),
          IconButton(
            tooltip: '设置',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute<void>(builder: (_) => const SettingsPage()),
            ),
          ),
          PopupMenuButton<String>(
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
                value: 'clear_finished',
                child: ListTile(
                  dense: true,
                  contentPadding: EdgeInsets.zero,
                  leading: Icon(Icons.cleaning_services_outlined),
                  title: Text('清空已完成/失败'),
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
          ),
        ],
      ),
      body: Column(
        children: [
          _buildInputCard(),
          const Divider(height: 1),
          Expanded(
            child: state.tasks.isEmpty
                ? Center(
                    child: Text(
                      state.ready ? '暂无任务\n粘贴图廊 URL 开始转换' : '启动中...',
                      textAlign: TextAlign.center,
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.all(8),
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
      ),
      // 批量操作栏:有选中任务时显示
      bottomNavigationBar: _selected.isEmpty
          ? null
          : SafeArea(
              child: Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 6,
                ),
                color: Theme.of(context).colorScheme.surfaceContainerHighest,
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
                    const Spacer(),
                    Text(
                      '已选 ${_selected.length} 个',
                      style: Theme.of(context).textTheme.bodyMedium,
                    ),
                    const SizedBox(width: 8),
                    IconButton(
                      tooltip: '批量暂停',
                      icon: const Icon(Icons.pause_circle_outline),
                      onPressed: () => _batchAction('pause'),
                    ),
                    IconButton(
                      tooltip: '批量继续',
                      icon: const Icon(Icons.play_circle_outline),
                      onPressed: () => _batchAction('resume'),
                    ),
                    IconButton(
                      tooltip: '批量取消',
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
    );
  }

  Widget _buildInputCard() {
    return Card(
      margin: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            TextField(
              controller: _urlController,
              minLines: 2,
              maxLines: 4,
              decoration: const InputDecoration(
                border: OutlineInputBorder(),
                hintText: '每行一个 E-Hentai/ExHentai 图廊 URL,支持批量队列',
                prefixIcon: Icon(Icons.link),
              ),
            ),
            const SizedBox(height: 16),
            const _GroupLabel('下载方式'),
            const SizedBox(height: 6),
            SegmentedButton<String>(
              segments: const [
                ButtonSegment(
                  value: 'auto',
                  label: Text('自动(推荐)'),
                  icon: Icon(Icons.auto_awesome),
                ),
                ButtonSegment(
                  value: 'direct',
                  label: Text('直下'),
                  icon: Icon(Icons.download_outlined),
                ),
                ButtonSegment(
                  value: 'archive',
                  label: Text('归档'),
                  icon: Icon(Icons.archive_outlined),
                ),
              ],
              selected: {_home.mode},
              showSelectedIcon: false,
              onSelectionChanged: (s) => AppState.instance
                  .updateHomeSettings(_home.copyWith(mode: s.first)),
            ),
            const SizedBox(height: 10),
            // 条件联动:仅显示与所选方式相关的选项(不相关的选项不出现)
            AnimatedSwitcher(
              duration: const Duration(milliseconds: 150),
              child: switch (_home.mode) {
                'direct' => _ConditionRow(
                    key: const ValueKey('size'),
                    label: '图片尺寸',
                    hint: '重采样体积小、受风控影响小;原图清晰但更慢',
                    child: SegmentedButton<String>(
                      segments: const [
                        ButtonSegment(
                            value: 'resample', label: Text('重采样 1280px')),
                        ButtonSegment(
                            value: 'original', label: Text('原图')),
                      ],
                      selected: {_home.imageSize},
                      showSelectedIcon: false,
                      onSelectionChanged: (s) => AppState.instance
                          .updateHomeSettings(_home.copyWith(imageSize: s.first)),
                    ),
                  ),
                'archive' => _ArchiveSourceRow(
                    key: const ValueKey('archivesrc'),
                    // 设置页「归档来源」= official 时,归档类型由首页选择;
                    // auto/AAH 时类型由自动链/AAH 原图决定,不显示选择器
                    archiveSource:
                        Config.load().settings.archiveSource,
                    dltype: _home.dltype,
                    onDltypeChanged: (v) => AppState.instance
                        .updateHomeSettings(_home.copyWith(dltype: v)),
                  ),
                _ => _ConditionRow(
                    key: const ValueKey('auto'),
                    label: '自动',
                    child: const Text(
                      '按 直下 → AAH 归档 → 官方归档 依次尝试;'
                      '前一级失败(配额/峰值等)自动升级下一级',
                      style: TextStyle(fontSize: 13),
                    ),
                  ),
              },
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                FilterChip(
                  label: const Text('封面页'),
                  selected: _home.cover,
                  onSelected: (v) => AppState.instance
                      .updateHomeSettings(_home.copyWith(cover: v)),
                ),
                FilterChip(
                  label: const Text('CBZ'),
                  selected: _home.cbz,
                  onSelected: (v) => AppState.instance
                      .updateHomeSettings(_home.copyWith(cbz: v)),
                ),
                FilterChip(
                  label: const Text('确认后开始'),
                  selected: _home.confirm,
                  onSelected: (v) => AppState.instance
                      .updateHomeSettings(_home.copyWith(confirm: v)),
                ),
              ],
            ),
            const SizedBox(height: 10),
            Align(
              alignment: Alignment.centerRight,
              child: FilledButton.icon(
                onPressed: _submit,
                icon: const Icon(Icons.add),
                label: const Text('加入队列'),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

/// 输入卡内的分组小标题。
class _GroupLabel extends StatelessWidget {
  const _GroupLabel(this.text);
  final String text;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Text(
      text,
      style: theme.textTheme.labelMedium?.copyWith(
        color: theme.colorScheme.primary,
        fontWeight: FontWeight.w600,
      ),
    );
  }
}

/// 归档模式的条件行:按设置页「归档来源」联动。
///
/// - official:显示归档类型选择(原图/重采样),由首页控制;
/// - auto:不显示类型,自动链(AAH → 官方原图 → 官方重采样);
/// - aah:不显示类型,仅密钥池(AAH 只支持原图归档)。
class _ArchiveSourceRow extends StatelessWidget {
  const _ArchiveSourceRow({
    super.key,
    required this.archiveSource,
    required this.dltype,
    required this.onDltypeChanged,
  });

  final String archiveSource;
  final String dltype;
  final ValueChanged<String> onDltypeChanged;

  @override
  Widget build(BuildContext context) {
    switch (archiveSource) {
      case 'official':
        return _ConditionRow(
          label: '归档类型',
          hint: '下载源为官方归档,会消耗账号 GP(约 20 GP/MiB)',
          child: SegmentedButton<String>(
            segments: const [
              ButtonSegment(value: 'org', label: Text('原图')),
              ButtonSegment(value: 'res', label: Text('重采样 1280px')),
            ],
            selected: {dltype},
            showSelectedIcon: false,
            onSelectionChanged: (s) => onDltypeChanged(s.first),
          ),
        );
      case 'aah':
        return const _ConditionRow(
          label: '归档',
          child: Text(
            '仅使用 AAH 密钥池(AAH 只支持原图归档,不耗 GP)',
            style: TextStyle(fontSize: 13),
          ),
        );
      default: // auto
        return const _ConditionRow(
          label: '归档',
          child: Text(
            '按设置自动升级:AAH 密钥池 → 官方原图 → 官方重采样(后两级耗 GP)',
            style: TextStyle(fontSize: 13),
          ),
        );
    }
  }
}

/// 条件联动行:标签 + 控件 + 一行小字说明。
class _ConditionRow extends StatelessWidget {
  const _ConditionRow({
    super.key,
    required this.label,
    required this.child,
    this.hint,
  });

  final String label;
  final Widget child;
  final String? hint;

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          crossAxisAlignment: CrossAxisAlignment.center,
          children: [
            SizedBox(
              width: 88,
              child: Text(label, style: const TextStyle(fontSize: 13)),
            ),
            Expanded(child: child),
          ],
        ),
        if (hint != null)
          Padding(
            padding: const EdgeInsets.only(left: 88, top: 4),
            child: Text(
              hint!,
              style: TextStyle(
                fontSize: 12,
                color: Theme.of(context).colorScheme.outline,
              ),
            ),
          ),
      ],
    );
  }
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

  Color get _color => switch (task.state) {
    TaskState.done => Colors.green,
    TaskState.failed => Colors.red,
    TaskState.cancelled => Colors.grey,
    TaskState.paused => Colors.orange,
    _ => ThemeData().colorScheme.primary,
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

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 8),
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
                Icon(_icon, color: _color, size: 20),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w500),
                  ),
                ),
                _buildActions(context),
              ],
            ),
            const SizedBox(height: 6),
            Padding(
              padding: const EdgeInsets.only(left: 12),
              child: Text(
                subtitle.isEmpty ? '排队中' : subtitle,
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
                style: Theme.of(context).textTheme.bodySmall,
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
                padding: const EdgeInsets.only(left: 12),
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
                padding: const EdgeInsets.only(left: 12),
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
      TaskState.done || TaskState.failed || TaskState.cancelled => delete,
    };
  }
}
