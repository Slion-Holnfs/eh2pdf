import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;

class CacheClearResult {
  const CacheClearResult(this.directories, this.bytes);

  final int directories;
  final int bytes;
}

/// 仅清理由本应用创建的数字 gid 子目录，避免自定义缓存路径误指向
/// 普通目录时删除用户的其他文件。
class CacheService {
  CacheService._();

  static Future<CacheClearResult> clearDownloadCache({String? rootPath}) async {
    final root = Directory(rootPath ?? Config().cacheRootDir);
    if (!await root.exists()) return const CacheClearResult(0, 0);
    var directories = 0;
    var bytes = 0;
    await for (final entity in root.list(followLinks: false)) {
      if (entity is! Directory) continue;
      final name = p.basename(entity.path);
      if (!RegExp(r'^\d+$').hasMatch(name)) continue;
      bytes += await _directoryBytes(entity);
      await entity.delete(recursive: true);
      directories++;
    }
    return CacheClearResult(directories, bytes);
  }

  static Future<int> _directoryBytes(Directory directory) async {
    var total = 0;
    await for (final entity in directory.list(
      recursive: true,
      followLinks: false,
    )) {
      if (entity is File) {
        try {
          total += await entity.length();
        } catch (_) {}
      }
    }
    return total;
  }
}
