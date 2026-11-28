/// 归档 zip 解包:安全上限、文件名规范化、按 EH 页码编号重排。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;

import '../pdf/native_pdf.dart' show extractNativeZip, validateNativeZip;
import '../staged_files.dart';

/// 校验 ZIP 头与中央目录结构，不在下载线程中提前解压整包。
/// 条目 CRC 在紧接其后的解包流程中逐项校验，避免归档路径重复解压。
void validateZipStructure(Uint8List zipBytes) {
  validateNativeZip(zipBytes, isPath: false);
}

Future<void> validateZipFile(File part) => Isolate.run(() {
  validateNativeZip(utf8.encode(part.path), isPath: true);
});

/// 从归档文件名解析页码。
///
/// 归档来源的命名并不统一，常见形式包括 `001.jpg`、`01_hash.jpg`、
/// `image_1.jpg` 与 `1185166-1-title.jpg`。优先识别开头页码；若开头是
/// 当前画廊 ID，则取其后的数字；最后再从不超过预期页数的数字段中选择。
int? parsePageNumber(String filename, {int? galleryId, int? expectCount}) {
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
  }) => _unpack(
    null,
    TransferableTypedData.fromList([zipBytes]),
    Directory(p.join(cacheRoot, '$gid')),
    gid,
    expectCount,
    null,
  );

  Future<List<String>> unpackSourceFile(
    File zip,
    Directory directory, {
    int? galleryId,
    int? expectCount,
    void Function()? checkCancelled,
  }) => _unpack(
    zip.path,
    null,
    directory,
    galleryId,
    expectCount,
    checkCancelled,
  );

  Future<List<String>> _unpack(
    String? path,
    TransferableTypedData? payload,
    Directory directory,
    int? galleryId,
    int? expectCount,
    void Function()? checkCancelled,
  ) async {
    checkCancelled?.call();
    await directory.create(recursive: true);
    final staging = await directory.createTemp('.eh2pdf-unpack-');
    final marker = checkCancelled == null
        ? null
        : File(p.join(staging.path, 'cancel'));
    Timer? poll;
    Object? interruption;
    StackTrace? interruptedAt;
    void check() {
      final error = interruption;
      if (error != null) Error.throwWithStackTrace(error, interruptedAt!);
      checkCancelled?.call();
    }
    try {
      if (marker != null) {
        poll = Timer.periodic(const Duration(milliseconds: 100), (timer) {
          try {
            check();
          } catch (error, stack) {
            interruption = error;
            interruptedAt = stack;
            // Keep trying if a transient I/O error prevents signalling the
            // reader. The coordinator also checks before publishing.
            try {
              marker.createSync();
              timer.cancel();
            } on FileSystemException {
              return;
            }
          }
        });
      }
      final count = await _stagePages(
        path,
        payload,
        staging.path,
        galleryId,
        expectCount,
        maxTotalBytes,
        marker?.path,
      );
      check();
      final paths = await _publishPages(
        staging.path,
        directory.path,
        count,
        galleryId != null,
        marker?.path,
      );
      if (expectCount != null && paths.length != expectCount) {
        stderr.writeln('[警告] 归档内文件数(${paths.length})与图廊页数($expectCount)不一致');
      }
      return paths;
    } catch (_) {
      check();
      rethrow;
    } finally {
      poll?.cancel();
      await staging.delete(recursive: true);
    }
  }
}

Future<int> _stagePages(
  String? path,
  TransferableTypedData? payload,
  String staging,
  int? galleryId,
  int? expectCount,
  int limit,
  String? marker,
) => Isolate.run(() {
  final pages = Directory(p.join(staging, 'pages'))..createSync();
  final bytes = payload?.materialize().asUint8List();
  var sourcePath = path;
  // Large legacy callers already own the compressed bytes. Spooling their
  // snapshot avoids a further archive-sized allocation at the FFI boundary.
  if (bytes != null && bytes.length > (1 << 20)) {
    final source = File(p.join(staging, 'input.zip'))..writeAsBytesSync(bytes);
    sourcePath = source.path;
  }
  return extractNativeZip(
    sourcePath == null ? bytes! : utf8.encode(sourcePath),
    isPath: sourcePath != null,
    staging: pages.path,
    galleryId: galleryId,
    expectCount: expectCount,
    maxTotalBytes: limit,
    cancelMarker: marker,
  );
});

Future<List<String>> _publishPages(
  String staging,
  String destination,
  int count,
  bool numbered,
  String? marker,
) => Isolate.run(() {
  final pages = Directory(
    p.join(staging, 'pages'),
  ).listSync(followLinks: false);
  if (count <= 0 || count != pages.length)
    throw StateError('Incomplete staged archive');
  final ordered = List<String>.filled(count, '');
  final prefix = numbered ? '' : 'archive-';
  for (final page in pages) {
    final stem = p.basenameWithoutExtension(page.path);
    final number = stem.startsWith(prefix)
        ? int.tryParse(stem.substring(prefix.length))
        : null;
    if (page is! File ||
        number == null ||
        number < 1 ||
        number > count ||
        ordered[number - 1].isNotEmpty) {
      throw StateError('Invalid staged archive page');
    }
    ordered[number - 1] = page.path;
  }
  final files = [
    for (final path in ordered) (path, p.join(destination, p.basename(path))),
  ];
  final cancel = marker == null ? null : File(marker);
  publishStagedFiles(
    files,
    checkCancelled: cancel == null
        ? null
        : () {
            if (cancel.existsSync())
              throw StateError('Archive extraction cancelled');
          },
  );
  return [for (final pair in files) pair.$2];
});
