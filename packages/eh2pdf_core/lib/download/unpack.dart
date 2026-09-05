/// 归档 zip 解包:安全上限、文件名规范化、按 EH 页码编号重排。
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:archive/archive.dart' as ar;
import 'package:path/path.dart' as p;

import '../magic.dart';

/// 校验 ZIP 头与中央目录结构，不在下载线程中提前解压整包。
/// 条目 CRC 在紧接其后的解包流程中逐项校验，避免归档路径重复解压。
void validateZipStructure(Uint8List zipBytes) {
  final archive = ar.ZipDecoder().decodeBytes(zipBytes);
  if (archive.files.where((entry) => entry.isFile).isEmpty) {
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
          transfer.materialize().asUint8List(),
          gid,
          cacheRoot,
          expectCount,
          maxTotalBytes,
        ));
  }
}

Future<List<String>> _unpackArchive(
  Uint8List zipBytes,
  int gid,
  String cacheRoot,
  int? expectCount,
  int maxTotalBytes,
) async {
  final archive = ar.ZipDecoder().decodeBytes(zipBytes);
  final entries = <({int index, int? page, ar.ArchiveFile file})>[];
  var total = 0;
  for (final f in archive.files) {
    if (!f.isFile) continue;
    total += f.size;
    if (total > maxTotalBytes) {
      throw StateError('归档解压后超出安全上限(${maxTotalBytes >> 30}GB)');
    }
    final content = f.content;
    if (f.crc32 != null && ar.getCrc32(content) != f.crc32) {
      throw StateError('归档校验失败：${f.name} CRC-32 不一致');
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
    if (!isImageMagic(content)) continue;
    entries.add((
      index: entries.length,
      page: parsePageNumber(
        f.name,
        galleryId: gid,
        expectCount: expectCount,
      ),
      file: f,
    ));
  }
  if (entries.isEmpty) throw StateError('归档内没有文件');
  if (expectCount != null && entries.length != expectCount) {
    stderr.writeln('[警告] 归档内文件数(${entries.length})与图廊页数($expectCount)不一致');
  }

  entries.sort((a, b) {
    final an = a.page, bn = b.page;
    if (an != null && bn != null) {
      final byPage = an.compareTo(bn);
      return byPage != 0 ? byPage : a.index.compareTo(b.index);
    }
    if (an == null && bn == null) return a.file.name.compareTo(b.file.name);
    return an == null ? 1 : -1;
  });

  final dir = Directory(p.join(cacheRoot, '$gid'));
  await dir.create(recursive: true);
  final out = <String>[];
  final writes = <({String path, List<int> bytes})>[];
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
    out.add(dest);
    writes.add((path: dest, bytes: bytes));
  }
  // 移动端外部存储逐页 flush 会触发数十/数百次昂贵 fsync。普通文件
  // close 已足够保证后续 PDF 读取可见；用少量并行 worker 提升吞吐，
  // 又避免一次性打开全部页面造成句柄/内存峰值。
  var next = 0;
  final workerCount = writes.length.clamp(1, 4);
  await Future.wait(List.generate(workerCount, (_) async {
    while (true) {
      final index = next++;
      if (index >= writes.length) return;
      final write = writes[index];
      await File(write.path).writeAsBytes(write.bytes, flush: false);
    }
  }));
  return out;
}
