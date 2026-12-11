import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';

import '../services/app_log.dart';
import 'adaptive.dart';
import 'choice_field.dart';
import 'confirm_dialog.dart';

const _levels = {'error': '错误', 'warning': '警告', 'info': '信息', 'debug': '调试'};

class LogPage extends StatefulWidget {
  const LogPage({super.key});

  @override
  State<LogPage> createState() => _LogPageState();
}

class _LogPageState extends State<LogPage> {
  final _search = TextEditingController();
  String? _level;
  bool _clearing = false;

  @override
  void dispose() {
    _search.dispose();
    super.dispose();
  }

  void _reset() => setState(() {
    _search.clear();
    _level = null;
  });

  void _toast(String text) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(text)));
  }

  Future<void> _copy(Iterable<AppLogEntry> list) async {
    try {
      final text = list.map((e) => e.text).join('\n');
      await Clipboard.setData(ClipboardData(text: text));
      _toast('已复制 ${list.length} 条日志');
    } catch (e) {
      _toast('复制失败：$e');
    }
  }

  Future<void> _clear() async {
    final ok = await showEhConfirm(
      context,
      title: '清空日志',
      content: '确定清空全部日志？',
      okText: '清空',
      danger: true,
    );
    if (!ok || !mounted) return;
    setState(() => _clearing = true);
    try {
      await AppLog.instance.clear();
      _toast('日志已清空');
    } catch (e) {
      _toast('清空日志失败：$e');
    } finally {
      if (mounted) setState(() => _clearing = false);
    }
  }

  Future<void> _showDetail(AppLogEntry e) {
    final scope = e.scope.isEmpty ? '' : ' · 模块：${e.scope}';
    final body = [
      '时间：${_formatTime(e.time, full: true)}',
      '等级：${_label(e.level)} (${e.level})$scope',
      if (e.taskId?.isNotEmpty ?? false) '任务：${e.taskId}',
      '\n${e.message}',
      if (e.stackTrace?.isNotEmpty ?? false) '\n堆栈：\n${e.stackTrace}',
    ].join('\n');
    return showDialog<void>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text('${_label(e.level)}日志详情'),
        content: SizedBox(
          width: 600,
          child: SingleChildScrollView(child: SelectableText(body)),
        ),
        actions: [
          TextButton(onPressed: () => _copy([e]), child: const Text('复制')),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
  }

  Widget _header(int shown, int total, bool filtered, ColorScheme cs) {
    final log = AppLog.instance;
    final caption = Theme.of(context).textTheme.bodySmall;
    final err = log.storageError;
    final count = filtered ? '匹配 $shown / $total 条' : '共 $total 条';
    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 8),
      child: Column(
        spacing: 6,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            spacing: 8,
            children: [
              Expanded(
                child: TextField(
                  controller: _search,
                  textInputAction: TextInputAction.search,
                  decoration: const InputDecoration(
                    isDense: true,
                    hintText: '搜索消息、模块、任务或堆栈',
                    prefixIcon: Icon(Icons.search, size: 20),
                  ),
                  onChanged: (_) => setState(() {}),
                ),
              ),
              ChoiceField<String?>(
                value: _level,
                isExpanded: false,
                compact: true,
                items: [
                  const DropdownMenuItem(value: null, child: Text('全部等级')),
                  for (final e in _levels.entries)
                    DropdownMenuItem(value: e.key, child: Text('仅${e.value}')),
                ],
                onChanged: (v) => setState(() => _level = v),
              ),
            ],
          ),
          Row(
            children: [
              Expanded(
                child: Tooltip(
                  message: log.filePath,
                  child: Text(
                    '$count · 记录等级：${_label(log.minimumLevel)} · ${log.filePath}',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: caption,
                  ),
                ),
              ),
              if (filtered)
                TextButton(onPressed: _reset, child: const Text('重置筛选')),
            ],
          ),
          if (err != null && err.isNotEmpty)
            Text(
              '日志写入失败（仍可查看内存日志）：$err',
              style: caption?.copyWith(color: cs.error),
            ),
        ],
      ),
    );
  }

  Widget _buildRow(AppLogEntry e, ColorScheme cs) {
    final meta = [
      '${_label(e.level)} · ${_formatTime(e.time)}',
      if (e.scope.isNotEmpty) e.scope,
      if (e.taskId?.isNotEmpty ?? false) '任务 ${e.taskId}',
      if (e.stackTrace?.isNotEmpty ?? false) '含堆栈',
    ].join(' · ');
    return Card(
      margin: const EdgeInsets.only(bottom: 6),
      child: ListTile(
        dense: true,
        onTap: () => _showDetail(e),
        minLeadingWidth: 10,
        textColor: e.level == 'error' ? cs.error : null,
        leading: Icon(Icons.circle, size: 10, color: _levelColor(cs, e.level)),
        title: Text(e.message, maxLines: 2, overflow: TextOverflow.ellipsis),
        subtitle: Text(meta, maxLines: 1, overflow: TextOverflow.ellipsis),
      ),
    );
  }

  Widget _buildPage(BuildContext context, Widget? _) {
    final entries = AppLog.instance.entries;
    final q = _search.text.trim().toLowerCase();
    final filtered = _level != null || q.isNotEmpty;
    final visible = filtered
        ? entries.where((e) => _matches(e, _level, q)).toList()
        : entries;
    final cs = Theme.of(context).colorScheme;
    final empty = entries.isEmpty;
    return Scaffold(
      appBar: AppBar(
        title: const Text('运行日志'),
        actions: [
          IconButton(
            tooltip: '复制当前日志',
            onPressed: visible.isEmpty ? null : () => _copy(visible.reversed),
            icon: const Icon(Icons.copy_all_outlined),
          ),
          IconButton(
            tooltip: '清空日志',
            onPressed:
                (empty && AppLog.instance.storageError == null) || _clearing
                ? null
                : _clear,
            icon: const Icon(Icons.delete_sweep_outlined),
          ),
        ],
      ),
      body: Center(
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 1000),
          child: CustomScrollView(
            slivers: [
              SliverToBoxAdapter(
                child: _header(visible.length, entries.length, filtered, cs),
              ),
              if (visible.isEmpty)
                SliverFillRemaining(
                  hasScrollBody: false,
                  child: AppEmptyState(
                    icon: empty
                        ? Icons.receipt_long_outlined
                        : Icons.filter_list_off_outlined,
                    title: empty ? '暂无日志' : '没有匹配的日志',
                    message: empty ? '任务状态和错误会显示在这里。' : '请调整筛选条件或重置筛选。',
                  ),
                )
              else
                SliverPadding(
                  padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
                  sliver: SliverList.builder(
                    itemCount: visible.length,
                    itemBuilder: (_, i) => _buildRow(visible[i], cs),
                  ),
                ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) =>
      ListenableBuilder(listenable: AppLog.instance, builder: _buildPage);
}

String _label(String level) => _levels[level] ?? level;

bool _matches(AppLogEntry e, String? level, String q) {
  if (level != null && e.level != level) return false;
  if (q.isEmpty) return true;
  return [
    e.message,
    e.scope,
    e.taskId,
    e.level,
    _label(e.level),
    e.stackTrace,
  ].any((s) => s != null && s.toLowerCase().contains(q));
}

Color _levelColor(ColorScheme cs, String level) => switch (level) {
  'error' => cs.error,
  'warning' => cs.tertiary,
  'info' => cs.primary,
  _ => cs.onSurfaceVariant,
};

String _formatTime(DateTime time, {bool full = false}) {
  final t = time.toLocal();
  String p(int n, [int w = 2]) => n.toString().padLeft(w, '0');
  final d = '${p(t.month)}-${p(t.day)}';
  final h = '${p(t.hour)}:${p(t.minute)}:${p(t.second)}';
  return full ? '${t.year}-$d $h.${p(t.millisecond, 3)}' : '$d $h';
}
