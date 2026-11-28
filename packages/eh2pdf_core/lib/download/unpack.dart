/// 归档 zip 解包:安全上限、文件名规范化、按 EH 页码编号重排。
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart' as ar;
import 'package:path/path.dart' as p;

import '../magic.dart';
import '../staged_files.dart';
import 'archive_crc.dart';

/// 校验 ZIP 头与中央目录结构，不在下载线程中提前解压整包。
/// 条目 CRC 在紧接其后的解包流程中逐项校验，避免归档路径重复解压。
void validateZipStructure(Uint8List zipBytes) {
  _checkEntries(ar.ZipDecoder().decodeBytes(zipBytes));
}

Future<void> validateZipFile(File part) => Isolate.run(() {
  final input = ar.InputFileStream(part.path);
  try {
    _checkEntries(ar.ZipDecoder().decodeStream(input));
  } finally {
    input.closeSync();
  }
});

void _checkEntries(ar.Archive archive) {
  if (!archive.files.any((entry) => entry.isFile)) {
    throw StateError('归档内没有文件');
  }
}

/// 从归档文件名解析页码。
///
/// 归档来源的命名并不统一，常见形式包括 `001.jpg`、`01_hash.jpg`、
/// `image_1.jpg` 与 `1185166-1-title.jpg`。优先识别开头页码；若开头是
/// 当前画廊 ID，则取其后的数字；最后再从不超过预期页数的数字段中选择。
int? parsePageNumber(
  String filename, {
  int? galleryId,
  int? expectCount,
}) {
  final stem = p.basenameWithoutExtension(filename);
  final matches = RegExp(r'\d+').allMatches(stem).toList(growable: false);
  if (matches.isEmpty) return null;
  final values = [for (final m in matches) int.tryParse(m.group(0)!)];
  bool pageLike(int? value) =>
      value != null &&
      value > 0 &&
      (expectCount == null || value <= expectCount);

  final first = values.first;
  // A lone page number can coincide with the gallery ID (e.g. page 0042
  // of gallery 42). Only disambiguate an ID prefix when another number exists.
  if (values.length == 1) return pageLike(first) ? first : null;
  if (pageLike(first) && matches.first.start == 0 && first != galleryId) {
    return first;
  }
  if (galleryId != null && first == galleryId) {
    for (final value in values.skip(1)) {
      if (pageLike(value)) return value;
    }
  }
  for (final value in values.reversed) {
    if (pageLike(value) && value != galleryId) return value;
  }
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
    // ZIP 解码是明显的 CPU 峰值；TransferableTypedData 避免大归档跨
    // isolate 再复制一份，并防止解包阻塞任务协调/界面事件。
    final transfer = TransferableTypedData.fromList([zipBytes]);
    return Isolate.run(() => _unpackArchive(
        ar.ZipDecoder().decodeBytes(transfer.materialize().asUint8List()),
        Directory(p.join(cacheRoot, '$gid')),
        gid,
        expectCount,
        maxTotalBytes));
  }

  /// Reads a source archive from disk and writes only generated image names.
  Future<List<String>> unpackSourceFile(File zip, Directory directory, {
    int? galleryId,
    int? expectCount,
  }) {
    final limit = maxTotalBytes;
    return Isolate.run(() async {
      final stream = ar.InputFileStream(zip.path);
      try {
        return await _unpackArchive(ar.ZipDecoder().decodeStream(stream),
            directory, galleryId, expectCount, limit);
      } finally {
        stream.closeSync();
      }
    });
  }
}

Future<List<String>> _unpackArchive(ar.Archive archive, Directory dir, int? gid,
    int? expectCount, int maxTotalBytes) async {
  final entries = <({int index, int? page, ar.ArchiveFile file})>[];
  var declaredTotal = 0;
  for (final file in archive.files.where((f) => f.isFile)) {
    declaredTotal += file.size;
    if (declaredTotal > maxTotalBytes) {
      throw StateError('归档解压后超出安全上限(${maxTotalBytes >> 30}GB)');
    }
    entries.add((
      index: entries.length,
      page:
          parsePageNumber(file.name, galleryId: gid, expectCount: expectCount),
      file: file
    ));
  }
  entries.sort((a, b) {
    final an = a.page, bn = b.page;
    if (an != null && bn != null) {
      final byPage = an.compareTo(bn);
      return byPage != 0 ? byPage : a.index.compareTo(b.index);
    }
    if (an == null && bn == null) {
      final byName = a.file.name.compareTo(b.file.name);
      return byName != 0 ? byName : a.index.compareTo(b.index);
    }
    return an == null ? 1 : -1;
  });

  await dir.create(recursive: true);
  final staging = await dir.createTemp('.eh2pdf-unpack-');
  final files = <(String, String)>[];
  var actualTotal = 0;
  const imageExtensions = {
    '.jpg',
    '.jpeg',
    '.png',
    '.gif',
    '.webp',
    '.avif',
    '.bmp',
    '.tif',
    '.tiff'
  };
  try {
    // 每批最多四张解压页；验证完成前不替换缓存中的任何一页。
    for (var i = 0; i < entries.length; i += 4) {
      await Future.wait(entries.skip(i).take(4).map((entry) async {
        final file = entry.file;
        try {
          final bytes = file.content;
          actualTotal += bytes.length;
          if (actualTotal > maxTotalBytes) {
            throw StateError('归档实际解压内容超出安全上限(${maxTotalBytes >> 30}GB)');
          }
          if (file.crc32 != null && archiveCrc32(bytes) != file.crc32) {
            throw StateError('归档校验失败：${file.name} CRC-32 不一致');
          }
          if (!imageExtensions.contains(p.extension(file.name).toLowerCase()) ||
              !isImageMagic(bytes)) return;
          final n = files.length + 1;
          final stem = gid == null
              ? 'archive-${n.toString().padLeft(6, '0')}'
              : n.toString().padLeft(3, '0');
          final name = '$stem.${detectImageExt(bytes)}';
          final staged = p.join(staging.path, name);
          files.add((staged, p.join(dir.path, name)));
          await File(staged).writeAsBytes(bytes);
        } finally {
          file.clear();
        }
      }));
    }
    if (files.isEmpty) throw StateError('归档内没有图片');
    if (expectCount != null && files.length != expectCount) {
      stderr.writeln('[警告] 归档内文件数(${files.length})与图廊页数($expectCount)不一致');
    }
    publishStagedFiles(files);
    return [for (final pair in files) pair.$2];
  } finally {
    await staging.delete(recursive: true);
  }
}
