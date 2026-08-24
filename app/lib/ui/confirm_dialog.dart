/// 通用确认对话框(镜像 JHenTai 的 EHDialog:标题 + 内容 + 取消/确定,
/// 确定返回 true)。暂停/取消/删除等破坏性操作统一走这里先确认后执行。
library;

import 'package:flutter/material.dart';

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
