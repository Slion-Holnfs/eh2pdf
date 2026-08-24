/// 主页:批量 URL 输入 + 任务队列。
library;

import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:share_plus/share_plus.dart';

import '../state.dart';
import 'accounts_page.dart';
import 'browse_sheet.dart';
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
  String _mode = 'auto';
  String _source = 'auto';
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
    if (mounted) setState(() {});
  }

  void _submit() {
    final urls = _urlController.text
        .split('\n')
        .map((e) => e.trim())
        .where((e) => e.isNotEmpty)
        .toList();
    if (urls.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请输入至少一个图廊 URL')),
      );
      return;
    }
    AppState.instance.submitBatch(
      urls,
      ConvertOptions(
        mode: _mode,
        source: _source,
        cover: _cover,
        cbz: _cbz,
        requireConfirm: _confirm,
      ),
    );
    _urlController.clear();
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text('已加入 ${urls.length} 个任务')),
    );
  }

  @override
  Widget build(BuildContext context) {
    final state = AppState.instance;
    return Scaffold(
      appBar: AppBar(
        title: const Text('eh2pdf'),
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
                MaterialPageRoute<void>(builder: (_) => const AccountsPage())),
          ),
          IconButton(
            tooltip: '归档密钥',
            icon: const Icon(Icons.key_outlined),
            onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const KeysPage())),
          ),
          IconButton(
            tooltip: '设置',
            icon: const Icon(Icons.settings_outlined),
            onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const SettingsPage())),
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
                    itemBuilder: (_, i) =>
                        _TaskCard(task: state.tasks[i]),
                  ),
          ),
        ],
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
                items: const [
                  DropdownMenuItem(value: 'auto', child: Text('模式: 自动')),
                  DropdownMenuItem(value: 'archive', child: Text('模式: 归档')),
                  DropdownMenuItem(value: 'direct', child: Text('模式: 直下')),
                ],
                onChanged: (v) => setState(() => _mode = v ?? 'auto'),
              ),
              DropdownButton<String>(
                value: _source,
                items: const [
                  DropdownMenuItem(value: 'auto', child: Text('来源: 自动')),
                  DropdownMenuItem(value: 'aah', child: Text('来源: AAH')),
                  DropdownMenuItem(
                      value: 'official', child: Text('来源: 官方(耗GP)')),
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
  const _TaskCard({required this.task});

  final ConvertTask task;

  IconData get _icon => switch (task.state) {
        TaskState.queued => Icons.hourglass_empty,
        TaskState.running => Icons.downloading,
        TaskState.awaitingConfirm => Icons.rate_review_outlined,
        TaskState.done => Icons.check_circle_outline,
        TaskState.failed => Icons.error_outline,
        TaskState.cancelled => Icons.block,
      };

  Color get _color => switch (task.state) {
        TaskState.done => Colors.green,
        TaskState.failed => Colors.red,
        TaskState.cancelled => Colors.grey,
        _ => ThemeData().colorScheme.primary,
      };

  @override
  Widget build(BuildContext context) {
    final title = task.meta?.title ?? task.url;
    final subtitle = task.error ??
        [
          if (task.stage.isNotEmpty && task.stage != 'queued')
            '${task.stage} · ',
          task.message ?? '',
        ].join();

    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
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
            Text(
              subtitle.isEmpty ? '排队中' : subtitle,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (task.state == TaskState.running ||
                task.state == TaskState.awaitingConfirm) ...[
              const SizedBox(height: 6),
              LinearProgressIndicator(
                value: task.progress == 0 ? null : task.progress,
              ),
            ],
            if (task.state == TaskState.done &&
                task.outputPath != null) ...[
              const SizedBox(height: 4),
              SelectableText(
                'PDF: ${task.outputPath}'
                '${task.cbzPath != null ? '\nCBZ: ${task.cbzPath}' : ''}',
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildActions(BuildContext context) {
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
            IconButton(
              tooltip: '取消',
              icon: const Icon(Icons.close),
              onPressed: () => AppState.instance.cancel(task.id),
            ),
          ],
        ),
      TaskState.running || TaskState.queued => IconButton(
          tooltip: '取消',
          icon: const Icon(Icons.close),
          onPressed: () => AppState.instance.cancel(task.id),
        ),
      TaskState.done when task.outputPath != null && Platform.isAndroid =>
        IconButton(
          tooltip: '分享 PDF',
          icon: const Icon(Icons.share_outlined),
          onPressed: () async {
            final files = <XFile>[XFile(task.outputPath!)];
            if (task.cbzPath != null) files.add(XFile(task.cbzPath!));
            try {
              await SharePlus.instance.share(ShareParams(
                files: files,
                subject: task.meta?.title,
                sharePositionOrigin: null,
              ));
            } catch (_) {}
          },
        ),
      _ => const SizedBox.shrink(),
    };
  }
}
