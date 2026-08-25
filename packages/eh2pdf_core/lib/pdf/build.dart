/// PDF 组装:封面页(可选,第 1 页)+ 图片页。
/// 每页尺寸 = 图片显示尺寸(96dpi 换算点)→ 页面方向自动跟随图片(需求 5)。
/// JPEG 直嵌(DCTDecode,不重压缩);非 JPEG 经 isolate 池转 JPEG。
///
/// 性能要点:读文件与转码以有界窗口流水线并发提交,转码在 isolate 池中
/// 真并行执行(此前循环内逐张 await,多线程池被退化成串行,是大型画廊
/// 组装慢的主因);页序严格保持 [PdfBuilder.build] 的 imagePaths 顺序。
library;

import 'dart:async';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../magic.dart';
import '../models.dart';
import '../tasks/pools.dart';

/// 进程级共享转码线程池:调用方未显式传入 pool 时使用(worker 懒启动,
/// 多次组装复用同一批 isolate)。
final IsolatePool _sharedTranscodePool = IsolatePool();

/// 读取图片显示尺寸(像素,含 EXIF 方向校正;JPEG 只读头部不解码像素)。
(int, int) imageDimensions(Uint8List bytes) {
  final image = pw.MemoryImage(bytes);
  return (image.width!, image.height!);
}

/// 顶层函数(供 isolate 执行):解码任意图片 → JPEG 字节。
Future<Uint8List> _convertToJpeg(Uint8List bytes, int quality) async {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) throw StateError('图片解码失败');
  final oriented = img.bakeOrientation(decoded);
  return Uint8List.fromList(img.encodeJpg(oriented, quality: quality));
}

/// 提交转码任务的顶层桥函数。
///
/// 任务闭包必须在这里创建:若在 build() 作用域内直接创建闭包提交给池,
/// 其上下文父链会拖住持有 ReceivePort 的池实例,跨 isolate 发送会被拒
/// (Illegal argument: object is unsendable)。此函数的上下文只含
/// raw / quality 等可发送值。
Future<Uint8List> _submitTranscode(IsolatePool pool, Uint8List raw, int quality) {
  final q = quality;
  return pool.run(() => _convertToJpeg(raw, q));
}

class PdfBuilder {
  const PdfBuilder._();

  /// 组装 PDF。
  ///
  /// [imagePaths] 按页序;[coverPage] 作为第 1 页;[meta] 写入 PDF 元数据;
  /// [pool] 提供多线程转码(缺省用进程级共享池);[compress] 为 false 时输出
  /// 未压缩对象流(便于测试断言)。
  static Future<File> build({
    required List<String> imagePaths,
    required String outPath,
    pw.Page? coverPage,
    GalleryMeta? meta,
    int quality = 95,
    IsolatePool? pool,
    bool compress = true,
    int maxTotalInputBytes = 2 << 30, // 2GB:整库输入护栏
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

    final transcoder = pool ?? _sharedTranscodePool;

    // 单页预备:读文件 + 非 JPEG 转码(isolate 池内真并行)。
    // 转码闭包经顶层桥函数创建(见 _submitTranscode 注释)。
    Future<Uint8List> prepare(String path) async {
      final raw = await File(path).readAsBytes();
      if (isJpeg(raw)) return raw;
      return _submitTranscode(transcoder, raw, quality);
    }

    // 有界窗口流水线:窗口大小 ≈ 2×池容量,保证 worker 不断粮的同时
    // 限制在途任务数(每个任务的解码位图可达 ~10MB 级,不宜无界提交)。
    final window = math.max(transcoder.size * 2, 4);
    final inflight = <Future<Uint8List>>[];
    var next = 0;
    var totalInputBytes = 0;
    void fill() {
      while (next < imagePaths.length && inflight.length < window) {
        final path = imagePaths[next++];
        // 内存护栏:pdf 包在 save() 前持有整文档全部图片字节 + 拷贝,
        // 超大图库会导致静默 OOM;超过护栏给出明确错误而非崩溃
        inflight.add(() async {
          final f = await File(path).length();
          totalInputBytes += f;
          if (totalInputBytes > maxTotalInputBytes) {
            throw StateError(
                '图片总大小 ${(totalInputBytes / (1 << 30)).toStringAsFixed(1)}GB '
                '超出 PDF 组装内存护栏 ${(maxTotalInputBytes / (1 << 30)).toStringAsFixed(1)}GB,'
                '请分成多个画廊或降低图片尺寸');
          }
          return prepare(path);
        }());
      }
    }

    fill();
    try {
      while (inflight.isNotEmpty) {
        final bytes = await inflight.removeAt(0);
        fill(); // 边消费边补位,保持窗口常满
        final image = pw.MemoryImage(bytes); // JPEG → DCTDecode 直嵌(无损)
        final pageWidth = image.width! * 72.0 / 96.0;
        final pageHeight = image.height! * 72.0 / 96.0;
        doc.addPage(pw.Page(
          pageFormat: PdfPageFormat(pageWidth, pageHeight),
          margin: pw.EdgeInsets.zero,
          build: (ctx) => pw.Image(image, fit: pw.BoxFit.fill),
        ));
      }
    } catch (_) {
      // 消化其余在途 Future 的错误,避免「未处理异步错误」掩盖真实异常
      for (final f in inflight) {
        unawaited(f.then((_) {}, onError: (_) {}));
      }
      rethrow;
    }

    final out = File(outPath);
    await out.parent.create(recursive: true);
    await out.writeAsBytes(await doc.save(), flush: true);
    return out;
  }
}
