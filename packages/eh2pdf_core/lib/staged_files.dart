import 'dart:io';

/// 各临时文件须在目标文件系统的独占暂存目录内。全部发布成功后，
/// 调用方删除暂存目录；重命名中途出错则恢复本批已替换的文件。
void publishStagedFiles(List<(String, String)> files, {void Function()? checkCancelled}) {
  final backups = <(String, String)>[];
  final published = <String>[];
  try {
    for (var i = 0; i < files.length; i++) {
      checkCancelled?.call();
      final (source, destination) = files[i];
      if (File(destination).existsSync()) {
        final backup = '${File(source).parent.path}/backup-$i';
        File(destination).renameSync(backup);
        backups.add((backup, destination));
      }
      File(source).renameSync(destination);
      published.add(destination);
    }
    checkCancelled?.call();
  } catch (_) {
    for (final path in published) {
      File(path).deleteSync();
    }
    for (final (backup, destination) in backups.reversed) {
      File(backup).renameSync(destination);
    }
    rethrow;
  }
}
