/// 归档 zip 解包:安全上限、文件名规范化、按 EH 页码编号重排。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' as ar;
import 'package:path/path.dart' as p;

import '../magic.dart';

/// 从归档文件名解析页码(EH 约定:2-4 位数字前缀 + 下划线,如 01_xxx.jpg)。
int? parsePageNumber(String filename) {
  final base = p.basename(filename);
  final m = RegExp(r'^(\d{1,4})[_\.]').firstMatch(base);
  if (m != null) return int.parse(m.group(1)!);
  return null;
}

class Unpacker {
  Unpacker({this.maxTotalBytes = 8 << 30});

  /// 解压后总字节数上限(防 zip 炸弹),默认 8GB。
  final int maxTotalBytes;

  /// 解压 zip 到 cacheRoot/{gid}/,输出按页码排序的文件路径列表。
  ///
  /// 文件名统一为 {n:03d}.{ext}(扩展名按魔数检测);[expectCount] 仅作警告性校验。
  Future<List<String>> unpackToCache(
    Uint8List zipBytes,
    int gid,
    String cacheRoot, {
    int? expectCount,
  }) async {
    final archive = ar.ZipDecoder().decodeBytes(zipBytes);
    final entries = <({int? page, ar.ArchiveFile file})>[];
    var total = 0;
    for (final f in archive.files) {
      if (!f.isFile) continue;
      total += f.size;
      if (total > maxTotalBytes) {
        throw StateError('归档解压后超出安全上限(${maxTotalBytes >> 30}GB)');
      }
      // ComicInfo.xml、目录文件等不是页面，不能计入页数或落盘成伪图片。
      final name = f.name.toLowerCase();
      if (!(name.endsWith('.jpg') ||
          name.endsWith('.jpeg') ||
          name.endsWith('.png') ||
          name.endsWith('.gif') ||
          name.endsWith('.webp') ||
          name.endsWith('.avif') ||
          name.endsWith('.bmp') ||
          name.endsWith('.tif') ||
          name.endsWith('.tiff'))) {
        continue;
      }
      final content = f.content;
      if (content is! Uint8List || !isImageMagic(content)) continue;
      entries.add((page: parsePageNumber(f.name), file: f));
    }
    if (entries.isEmpty) throw StateError('归档内没有文件');
    if (expectCount != null && entries.length != expectCount) {
      stderr.writeln('[警告] 归档内文件数(${entries.length})与图廊页数($expectCount)不一致');
    }

    entries.sort((a, b) {
      final an = a.page, bn = b.page;
      if (an != null && bn != null) return an.compareTo(bn);
      if (an == null && bn == null) return a.file.name.compareTo(b.file.name);
      return an == null ? 1 : -1;
    });

    final dir = Directory(p.join(cacheRoot, '$gid'));
    await dir.create(recursive: true);
    final out = <String>[];
    var actualTotal = 0;
    for (var n = 1; n <= entries.length; n++) {
      final bytes = entries[n - 1].file.content;
      // 中央目录声明的尺寸不可信(zip 炸弹可虚报),按实际解压字节二次校验
      actualTotal += bytes.length;
      if (actualTotal > maxTotalBytes) {
        throw StateError('归档实际解压内容超出安全上限(${maxTotalBytes >> 30}GB)');
      }
      final ext = detectImageExt(bytes);
      final dest = p.join(dir.path, '${n.toString().padLeft(3, '0')}.$ext');
      await File(dest).writeAsBytes(bytes, flush: true);
      out.add(dest);
    }
    return out;
  }
}
