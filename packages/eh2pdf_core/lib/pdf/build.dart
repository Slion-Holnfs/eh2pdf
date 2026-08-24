/// PDF 组装:封面页(可选,第 1 页)+ 图片页。
/// 每页尺寸 = 图片显示尺寸(96dpi 换算点)→ 页面方向自动跟随图片(需求 5)。
/// JPEG 直嵌(DCTDecode,不重压缩);非 JPEG 经 isolate 池转 JPEG(多线程)。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../models.dart';
import '../tasks/pools.dart';

/// 读取图片显示尺寸(像素,含 EXIF 方向校正;JPEG 只读头部不解码像素)。
(int, int) imageDimensions(Uint8List bytes) {
  final image = pw.MemoryImage(bytes);
  return (image.width!, image.height!);
}

bool _isJpeg(Uint8List b) => b.length > 2 && b[0] == 0xFF && b[1] == 0xD8;

/// 顶层函数(供 isolate 发送):解码任意图片 → JPEG 字节。
Future<Uint8List> _convertToJpeg(Uint8List bytes, int quality) async {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) throw StateError('图片解码失败');
  final oriented = img.bakeOrientation(decoded);
  return Uint8List.fromList(img.encodeJpg(oriented, quality: quality));
}

class PdfBuilder {
  const PdfBuilder._();

  /// 组装 PDF。
  ///
  /// [imagePaths] 按页序;[coverPage] 作为第 1 页;[meta] 写入 PDF 元数据;
  /// [pool] 提供多线程转码(缺省退化为顺序执行);[compress] 为 false 时输出
  /// 未压缩对象流(便于测试断言)。
  static Future<File> build({
    required List<String> imagePaths,
    required String outPath,
    pw.Page? coverPage,
    GalleryMeta? meta,
    int quality = 95,
    IsolatePool? pool,
    bool compress = true,
  }) async {
    final doc = pw.Document(
      title: meta?.title,
      author: meta?.uploader,
      subject:
          meta == null || meta.tags.isEmpty ? null : meta.tags.join(', '),
      creator: 'eh2pdf',
      compress: compress,
    );

    if (coverPage != null) doc.addPage(coverPage);

    for (final path in imagePaths) {
      var bytes = await File(path).readAsBytes();
      if (!_isJpeg(bytes)) {
        // CPU 密集:丢进 isolate 池并行转码
        final q = quality;
        bytes = pool != null
            ? await pool.run(() => _convertToJpeg(bytes, q))
            : await _convertToJpeg(bytes, q);
      }
      final image = pw.MemoryImage(bytes); // JPEG → DCTDecode 直嵌(无损)
      final pageWidth = image.width! * 72.0 / 96.0;
      final pageHeight = image.height! * 72.0 / 96.0;
      doc.addPage(pw.Page(
        pageFormat: PdfPageFormat(pageWidth, pageHeight),
        margin: pw.EdgeInsets.zero,
        build: (ctx) => pw.Image(image, fit: pw.BoxFit.fill),
      ));
    }

    final out = File(outPath);
    await out.parent.create(recursive: true);
    await out.writeAsBytes(await doc.save(), flush: true);
    return out;
  }
}
