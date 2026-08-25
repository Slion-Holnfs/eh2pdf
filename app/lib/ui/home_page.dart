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
  String _mode = 'direct';
  String _source = 'auto';
  String _imageSize = 'resample';
  bool _cover = true;
  bool _cbz = false;
  bool _confirm = true;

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
    AppState.instance.submitBatch(
      urls,
      ConvertOptions(
        mode: _mode,
        source: _source,
        imageSize: _imageSize,
        cover: _cover,
        cbz: _cbz,
        requireConfirm: _confirm,
      ),
    );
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
              ? '将取消并移除全部任务(运行中的任务在阶段边界停止),确定?'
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
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 12, 12, 8),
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
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              DropdownButton<String>(
                value: _mode,
                // 顺序与默认值一致:直下(默认)→ 自动 → 归档
                items: const [
                  DropdownMenuItem(value: 'direct', child: Text('模式: 直下')),
                  DropdownMenuItem(value: 'auto', child: Text('模式: 自动')),
                  DropdownMenuItem(value: 'archive', child: Text('模式: 归档')),
                ],
                onChanged: (v) => setState(() => _mode = v ?? 'direct'),
              ),
              DropdownButton<String>(
                value: _imageSize,
                items: const [
                  DropdownMenuItem(
                    value: 'resample',
                    child: Text('尺寸: 重采样(默认)'),
                  ),
                  DropdownMenuItem(value: 'original', child: Text('尺寸: 原图')),
                ],
                onChanged: (v) => setState(() => _imageSize = v ?? 'resample'),
              ),
              DropdownButton<String>(
                value: _source,
                items: const [
                  DropdownMenuItem(value: 'auto', child: Text('来源: 自动')),
                  DropdownMenuItem(value: 'aah', child: Text('来源: AAH')),
                  DropdownMenuItem(
                    value: 'official',
                    child: Text('来源: 官方(耗GP)'),
                  ),
                ],
                onChanged: (v) => setState(() => _source = v ?? 'auto'),
              ),
              FilterChip(
                label: const Text('封面页'),
                selected: _cover,
                onSelected: (v) => setState(() => _cover = v),
              ),
              FilterChip(
                label: const Text('CBZ'),
                selected: _cbz,
                onSelected: (v) => setState(() => _cbz = v),
              ),
              FilterChip(
                label: const Text('确认后开始'),
                selected: _confirm,
                onSelected: (v) => setState(() => _confirm = v),
              ),
              FilledButton.icon(
                onPressed: _submit,
                icon: const Icon(Icons.add),
                label: const Text('加入队列'),
              ),
            ],
          ),
        ],
      ),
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
            if (task.state == TaskState.running ||
                task.state == TaskState.awaitingConfirm) ...[
              const SizedBox(height: 6),
              Padding(
                padding: const EdgeInsets.only(left: 12),
                child: LinearProgressIndicator(
                  value: task.progress == 0 ? null : task.progress,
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
              ? '任务正在下载,取消将在当前页面完成后生效(已下载 .part 保留)。'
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
              ? '任务正在下载,删除将同时取消(在阶段边界生效)。'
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
