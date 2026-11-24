import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../services/app_log.dart';
import 'adaptive.dart';
import 'confirm_dialog.dart';

class LogPage extends StatefulWidget {
  const LogPage({super.key});

  @override
  State<LogPage> createState() => _LogPageState();
}

class _LogPageState extends State<LogPage> {
  @override
  void initState() {
    super.initState();
    AppLog.instance.addListener(_refresh);
  }

  @override
  void dispose() {
    AppLog.instance.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _copy() async {
    final text = AppLog.instance.entries.reversed.map((e) => e.text).join('\n');
    await Clipboard.setData(ClipboardData(text: text));
    if (mounted) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('日志已复制')));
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
    if (ok) await AppLog.instance.clear();
  }

  @override
  Widget build(BuildContext context) {
    final log = AppLog.instance;
    final entries = log.entries;
    return Scaffold(
      appBar: AppBar(
        title: const Text('运行日志'),
        actions: [
          IconButton(
            tooltip: '复制全部日志',
            onPressed: entries.isEmpty ? null : _copy,
            icon: const Icon(Icons.copy_all_outlined),
          ),
          IconButton(
            tooltip: '清空日志',
            onPressed: entries.isEmpty ? null : _clear,
            icon: const Icon(Icons.delete_sweep_outlined),
          ),
        ],
      ),
      body: entries.isEmpty
          ? const AppEmptyState(
              icon: Icons.receipt_long_outlined,
              title: '暂无日志',
              message: '任务状态和错误会显示在这里。',
            )
          : Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 1000),
                child: Column(
                  children: [
                    Padding(
                      padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              '${entries.length} 条 · ${log.filePath}',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                          ),
                        ],
                      ),
                    ),
                    Expanded(
                      child: ListView.separated(
                        padding: const EdgeInsets.fromLTRB(12, 0, 12, 24),
                        itemCount: entries.length,
                        separatorBuilder: (_, _) => const SizedBox(height: 6),
                        itemBuilder: (_, index) {
                          final entry = entries[index];
                          final color = switch (entry.level) {
                            'error' => Theme.of(context).colorScheme.error,
                            'warning' => Colors.orange,
                            _ => Theme.of(context).colorScheme.primary,
                          };
                          return Card(
                            margin: EdgeInsets.zero,
                            child: ListTile(
                              dense: true,
                              contentPadding: const EdgeInsets.symmetric(
                                horizontal: 12,
                              ),
                              minVerticalPadding: 8,
                              minLeadingWidth: 10,
                              horizontalTitleGap: 10,
                              leading: Icon(
                                Icons.circle,
                                size: 10,
                                color: color,
                              ),
                              title: SelectableText(
                                entry.text,
                                style: Theme.of(context).textTheme.bodyMedium,
                              ),
                            ),
                          );
                        },
                      ),
                    ),
                  ],
                ),
              ),
            ),
    );
  }
}
