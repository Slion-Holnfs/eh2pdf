/// 通用确认对话框(镜像 JHenTai 的 EHDialog:标题 + 内容 + 取消/确定,
/// 确定返回 true)。暂停/取消/删除等破坏性操作统一走这里先确认后执行。
library;

import 'package:material_ui/material_ui.dart';

Future<bool> showEhConfirm(
  BuildContext context, {
  required String title,
  String? content,
  String okText = '确定',
  bool danger = false,
}) async {
  final result = await showDialog<bool>(
    context: context,
    builder: (ctx) => AlertDialog(
      title: Text(title),
      content: content == null ? null : Text(content),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(ctx).pop(false),
          child: const Text('取消'),
        ),
        FilledButton(
          style: danger
              ? FilledButton.styleFrom(
                  backgroundColor: Theme.of(ctx).colorScheme.error,
                  foregroundColor: Theme.of(ctx).colorScheme.onError,
                )
              : null,
          onPressed: () => Navigator.of(ctx).pop(true),
          child: Text(okText),
        ),
      ],
    ),
  );
  return result == true;
}

/// 删除确认对话框:可选「同时删除已下载文件」。
///
/// 镜像 JHenTai 下载页长按菜单的 deleteTask(仅删任务)/
/// deleteTaskAndImages(任务+图片)两项——这里用复选框等价表达。
/// 取消返回 null。
Future<({bool deleteCache, bool deleteFiles})?> showEhDeleteConfirm(
  BuildContext context, {
  required String title,
  required String content,
  String okText = '删除',
  bool deleteFilesDefault = false,
  bool completed = false,
}) {
  var deleteFiles = deleteFilesDefault;
  return showDialog<({bool deleteCache, bool deleteFiles})>(
    context: context,
    builder: (ctx) => StatefulBuilder(
      builder: (ctx, setState) => AlertDialog(
        scrollable: true,
        title: Text(title),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(content),
            const SizedBox(height: 8),
            CheckboxListTile(
              contentPadding: EdgeInsets.zero,
              dense: true,
              controlAffinity: ListTileControlAffinity.leading,
              value: deleteFiles,
              title: Text(
                completed ? '同时删除已导出的 PDF 和 CBZ' : '同时删除已下载文件（缓存图片、PDF 和 CBZ）',
              ),
              onChanged: (v) => setState(() => deleteFiles = v ?? false),
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(null),
            child: const Text('取消'),
          ),
          FilledButton(
            style: FilledButton.styleFrom(
              backgroundColor: Theme.of(ctx).colorScheme.error,
              foregroundColor: Theme.of(ctx).colorScheme.onError,
            ),
            onPressed: () => Navigator.of(ctx).pop((
              deleteCache: completed || deleteFiles,
              deleteFiles: deleteFiles,
            )),
            child: Text(okText),
          ),
        ],
      ),
    ),
  );
}
