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
      if (p.basename(entity.path) == 'venera') {
        await for (final entry in entity.list(followLinks: false)) {
          if (entry is! Directory) continue;
          var clearedGallery = false;
          if (RegExp(r'^\d+-\d+$').hasMatch(p.basename(entry.path))) {
            await for (final gallery in entry.list(followLinks: false)) {
              if (gallery is! Directory) continue;
              final freed = await clearGalleryCache(gallery);
              if (freed != null) {
                bytes += freed;
                directories++;
                clearedGallery = true;
              }
            }
          }
          final freed = await clearSourcePages(entry);
          if (freed != null) {
            bytes += freed;
            directories++;
          } else if (clearedGallery &&
              await entry.exists() &&
              await entry.list(followLinks: false).isEmpty) {
            try {
              await entry.delete();
            } on FileSystemException {
              // 目录被并发重建时保留。
            }
          }
        }
        continue;
      }
      final cleared = await clearGalleryCache(entity);
      if (cleared == null) continue;
      bytes += cleared;
      directories++;
    }
    return CacheClearResult(directories, bytes);
  }
}
