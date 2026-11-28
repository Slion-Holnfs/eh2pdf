/// PDF 组装：封面页（可选）+ 图片页。
/// 默认以画廊众数尺寸为基准等比例规范化；页面方向始终跟随原图。
/// 普通 JPEG 直嵌(DCTDecode,不重压缩);非 JPEG 与超大图经 isolate 转 JPEG。
///
/// 性能要点:读文件与转码以有界窗口流水线并发提交,转码在 isolate 池中
/// 真并行执行(此前循环内逐张 await,多线程池被退化成串行,是大型画廊
/// 组装慢的主因);页序严格保持 [PdfBuilder.build] 的 imagePaths 顺序。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:avif_native/avif_native.dart' show AvifDecoder;
import 'package:dio/dio.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../download/cbz.dart';
import '../client/adaptive_source.dart';
import '../magic.dart';
import '../diagnostics.dart';
import '../models.dart';
import '../staged_files.dart';
import '../tags/db.dart';
import '../tasks/pools.dart';
import 'concurrency.dart';
import 'cover.dart';
import 'file_writer.dart';
import 'encryption.dart';
import 'fonts.dart';

export 'concurrency.dart';

part 'page_workers.dart';

/// PDF 规范允许的页面边长上限是 14,400pt；保留少量余量可兼容部分
/// 移动端查看器。超大图片仍保持原比例，只缩小页面的物理尺寸。
const double maxPdfPagePoints = 14000;

/// 查看器解码超大 JPEG 时常以纯红页/红叉代替内容。超过任一阈值时，
/// 在封装 worker 内转为常规 RGB JPEG，并按像素上限等比缩小。
const int maxPdfEmbeddedImageBytes = 16 * 1024 * 1024;
const int maxPdfRasterPixels = 32 * 1000 * 1000;
const int maxPdfRasterEdge = 10000;

bool shouldNormalizePdfImage({
  required int byteLength,
  required int width,
  required int height,
}) =>
    byteLength > maxPdfEmbeddedImageBytes ||
    width > maxPdfRasterEdge ||
    height > maxPdfRasterEdge ||
    width * height > maxPdfRasterPixels;

double _pdfRasterScale(int width, int height) {
  final byEdge = maxPdfRasterEdge / math.max(width, height);
  final byPixels = math.sqrt(maxPdfRasterPixels / (width * height));
  return math.min(1, math.min(byEdge, byPixels));
}

/// 读取图片显示尺寸(像素,含 EXIF 方向校正;JPEG 只读头部不解码像素)。
(int, int) imageDimensions(Uint8List bytes) {
  if (detectImageExt(bytes) == 'avif') {
    final decoder = AvifDecoder(bytes);
    try {
      return (decoder.width, decoder.height);
    } finally {
      decoder.dispose();
    }
  }
  final image = pw.MemoryImage(bytes);
  return (image.width!, image.height!);
}

/// 与图片页完全相同的 PDF 页面尺寸（96 dpi 像素换算为 72 dpi 点）。
PdfPageFormat imagePageFormat(Uint8List bytes) {
  final (width, height) = imageDimensions(bytes);
  return imagePageFormatForDimensions(width, height);
}

/// 由像素尺寸计算页面格式；超过 PDF/查看器兼容上限时等比收缩物理页面，
/// 不改变横竖方向和宽高比。
PdfPageFormat imagePageFormatForDimensions(int width, int height) {
  if (width <= 0 || height <= 0) {
    throw ArgumentError('图片尺寸必须大于 0: ${width}x$height');
  }
  final rawWidth = width * 72.0 / 96.0;
  final rawHeight = height * 72.0 / 96.0;
  final scale = math.min(
    1,
    maxPdfPagePoints / math.max(rawWidth, rawHeight),
  );
  return PdfPageFormat(rawWidth * scale, rawHeight * scale);
}

// 同一 isolate 内一次只执行一个转码，复用 Huffman/量化查找表。
final _jpegEncoder = img.JpegEncoder();

img.Image _decodeAvifPage(Uint8List bytes) {
  final decoder = AvifDecoder(bytes);
  try {
    final frame = decoder.getNextFrame();
    return img.Image.fromBytes(
      width: frame.width,
      height: frame.height,
      bytes: frame.rgba.buffer,
      bytesOffset: frame.rgba.offsetInBytes,
      numChannels: 4,
      order: img.ChannelOrder.rgba,
    );
  } finally {
    decoder.dispose();
  }
}

/// 顶层函数(供 isolate 执行):解码任意图片 → JPEG 字节。
Future<TransferableTypedData> _convertToJpeg(
  String path,
  int quality,
  ImagePixelSize target,
) async {
  final bytes = await File(path).readAsBytes();
  // A PDF page uses the first frame. Other formats (including animated WebP)
  // may need the decoder to composite a partial frame onto the full canvas.
  final decoded = switch (detectImageExt(bytes)) {
    'avif' => _decodeAvifPage(bytes),
    'gif' => img.decodeGif(bytes, frame: 0),
    'png' => img.decodePng(bytes, frame: 0),
    _ => img.decodeImage(bytes),
  };
  if (decoded == null) throw StateError('图片解码失败');
  final orientation = decoded.exif.imageIfd.orientation;
  var normalized = orientation == null || orientation == 1
      ? decoded
      : img.bakeOrientation(decoded);
  final (:width, :height) = target;
  if (normalized.width != width || normalized.height != height) {
    normalized = img.copyResize(
      normalized,
      width: width,
      height: height,
      interpolation: img.Interpolation.average,
    );
  }
  // 灰度/索引 PNG 直接交给部分 PDF 查看器时会显示红页。
  // 固定转为无调色板的 8-bit RGB，且不改变方向或宽高比。
  if (normalized.format != img.Format.uint8 ||
      normalized.numChannels != 3 ||
      normalized.hasPalette ||
      normalized.numFrames > 1) {
    normalized = normalized.convert(
      format: img.Format.uint8,
      numChannels: 3,
      noAnimation: true,
    );
  }
  _jpegEncoder.setQuality(quality);
  return TransferableTypedData.fromList([_jpegEncoder.encode(normalized)]);
}

typedef _PreparedPdfPage = ({Uint8List bytes, PdfPageFormat pageFormat});

typedef ImagePixelSize = ({int width, int height});

/// 画廊尺寸规范化计划。基准尺寸采用首次出现的众数，确保并列时结果稳定。
class GallerySizePlan {
  const GallerySizePlan({
    required this.base,
    required this.hasPortrait,
    required this.hasLandscape,
  });

  final ImagePixelSize base;
  final bool hasPortrait;
  final bool hasLandscape;
}

GallerySizePlan gallerySizePlan(Iterable<ImagePixelSize> sizes) {
  final list = sizes.toList(growable: false);
  if (list.isEmpty) throw ArgumentError('画廊至少需要一张图片');
  final counts = <ImagePixelSize, int>{};
  var hasPortrait = false;
  var hasLandscape = false;
  for (final size in list) {
    if (size.width <= 0 || size.height <= 0) {
      throw ArgumentError('图片尺寸必须大于 0：${size.width}x${size.height}');
    }
    counts[size] = (counts[size] ?? 0) + 1;
    hasPortrait |= size.height > size.width;
    hasLandscape |= size.width > size.height;
  }
  final bestCount = counts.values.reduce(math.max);
  final best = list.firstWhere((size) => counts[size] == bestCount);
  return GallerySizePlan(
    base: best,
    hasPortrait: hasPortrait,
    hasLandscape: hasLandscape,
  );
}

/// 返回保持原始宽高比与方向的规范尺寸。
ImagePixelSize normalizedGalleryImageSize(
  ImagePixelSize original,
  GallerySizePlan plan,
) {
  final shortSide = math.min(plan.base.width, plan.base.height);
  final longSide = math.max(plan.base.width, plan.base.height);
  if (original.width > original.height && plan.hasPortrait) {
    final width = shortSide;
    return (
      width: width,
      height: math.max(1, (width * original.height / original.width).round()),
    );
  }
  final targetWidth = original.width > original.height ? longSide : shortSide;
  final targetHeight = original.width > original.height ? shortSide : longSide;
  final scale = math.min(
    targetWidth / original.width,
    targetHeight / original.height,
  );
  return (
    width: math.max(1, (original.width * scale).round()),
    height: math.max(1, (original.height * scale).round()),
  );
}

// 单独作用域确保任务闭包只捕获可发送值。
Future<Uint8List> _submitTranscode(
    _RunPageJob run, String path, int quality, ImagePixelSize target) async {
  final result = await run(() => _convertToJpeg(path, quality, target));
  return result.materialize().asUint8List();
}

typedef _ImageHeader = ({ImagePixelSize size, bool jpeg});

Future<_ImageHeader> _readHeader(String path) async {
  final input = await File(path).open();
  try {
    final header = await input.read(8192);
    if (header.length >= 24 &&
        header[0] == 137 &&
        header[1] == 80 &&
        header[2] == 78 &&
        header[3] == 71) {
      final data = ByteData.sublistView(header);
      return (
        size: (width: data.getUint32(16), height: data.getUint32(20)),
        jpeg: false
      );
    }
    if (header.length >= 10 &&
        (header[0] == 0x47 && header[1] == 0x49 && header[2] == 0x46) &&
        (header[3] == 0x38 &&
            (header[4] == 0x39 || header[4] == 0x37) &&
            header[5] == 0x61)) {
      final data = ByteData.sublistView(header);
      return (
        size: (
          width: data.getUint16(6, Endian.little),
          height: data.getUint16(8, Endian.little)
        ),
        jpeg: false
      );
    }
    // JPEG 校验器在看到帧头和扫描头后即可识别。长 EXIF/ICC 头走完整读取。
    if (isJpeg(header) && img.JpegDecoder().isValidFile(header)) {
      final info = PdfJpegInfo(header);
      return (
        size: info.orientation.index < 4
            ? (width: info.width!, height: info.height)
            : (width: info.height, height: info.width!),
        jpeg: true
      );
    }
    final length = await input.length();
    if (length <= header.length) {
      final (width, height) = imageDimensions(header);
      return (size: (width: width, height: height), jpeg: isJpeg(header));
    }
    await input.setPosition(0);
    final (width, height) = imageDimensions(await input.read(length));
    return (size: (width: width, height: height), jpeg: isJpeg(header));
  } finally {
    await input.close();
  }
}

Future<List<_ImageHeader>?> _scanImageSizes(
    List<String> paths, bool normalize, int maxTotalInputBytes) async {
  // 在解码图片头、启动 CBZ 或分配转码内存之前检查整库大小。
  var bytes = 0;
  for (var i = 0; i < paths.length; i += 16) {
    final lengths = await Future.wait(paths
        .getRange(i, math.min(i + 16, paths.length))
        .map((path) => File(path).length()));
    for (final length in lengths) {
      bytes += length;
    }
    if (bytes > maxTotalInputBytes) {
      throw StateError('图像输入总量已超出限制（$maxTotalInputBytes 字节），请减少图片数量或拆分任务后重试。');
    }
  }
  if (!normalize || paths.isEmpty) return null;
  final sizes = <_ImageHeader>[];
  for (var i = 0; i < paths.length; i += 8) {
    sizes.addAll(await Future.wait(
        paths.getRange(i, math.min(i + 8, paths.length)).map(_readHeader)));
  }
  return sizes;
}

ImagePixelSize _applyRasterSafety(ImagePixelSize size) {
  final scale = _pdfRasterScale(size.width, size.height);
  if (scale >= 1) return size;
  return (
    width: math.max(1, (size.width * scale).round()),
    height: math.max(1, (size.height * scale).round()),
  );
}

/// CBZ 并行打包桥(封装 worker 内使用);File 不可跨 isolate,闭包返回路径。
/// [ns]/[tags] 为 EhTagTranslation 数据(空则 ComicInfo 标签不汉化)。
Future<String> _runCbz(
        _RunPageJob run,
        List<String> imagePaths,
        String outPath,
        GalleryMeta? meta,
        Map<String, String> ns,
        Map<String, String> tags,
        bool numberPages) =>
    run(() {
      final tagDb = (ns.isEmpty && tags.isEmpty)
          ? null
          : TagDb(namespaces: ns, tags: tags, version: '');
      return CbzExporter.export(
              imagePaths: imagePaths,
              outPath: outPath,
              meta: meta,
              numberPages: numberPages,
              tagDb: tagDb)
          .then((_) => outPath);
    });

Future<File> _submitPackWorker(IsolatePool pool, PdfBuildOptions options,
        SendPort jobs, PdfConcurrency limits, Future<void>? cancel) {
  final broker = SystemRoutes.broker;
  return pool.run(() {
    SystemRoutes.broker = broker;
    return _packWorker(options, jobs, limits);
  }, cancel: cancel);
}

class PdfBuilder {
  const PdfBuilder._();

  /// 组装 PDF。
  ///
  /// [imagePaths] 按页序;[coverPage] 作为第 1 页;[meta] 写入 PDF 元数据;
  /// [pool] 提供多线程转码(缺省使用本次构建独占的有界池);[compress] 为 false 时输出
  /// 未压缩对象流(便于测试断言)。
  ///
  /// 默认 [compress]=false:文档主体是 DCTDecode 直嵌的 JPEG(不可再压缩),
  /// 压缩对象流只是白白耗费 CPU——实测 JPEG 直嵌文档序列化快 ~43%,
  /// 输出体积几乎无差别(JPEG 主导,仅结构对象差 ~1KB)。
  static Future<File> build({
    required List<String> imagePaths,
    required String outPath,
    String? password,
    pw.Page? coverPage,
    GalleryMeta? meta,
    int quality = 95,
    IsolatePool? pool,
    bool compress = false,
    bool normalizeImageSize = true,
    void Function(int done, int total)? onProgress,
    int maxTotalInputBytes = 2 << 30, // 2GB:整库输入护栏
  }) async {
    final sizes = await _scanImageSizes(
        imagePaths, normalizeImageSize, maxTotalInputBytes);
    final transcoder =
        pool ?? IsolatePool(size: PdfConcurrency.current.pageWindow);
    try {
      return await _writePdf(
          imagePaths, outPath, sizes, transcoder.run, quality,
          password: password,
          coverPage: coverPage,
          meta: meta,
          compress: compress,
          window: PdfConcurrency.current.mobile
              ? math.min(PdfConcurrency.current.pageWindow, transcoder.size)
              : math.min(transcoder.size * 2, 8),
          onProgress: onProgress);
    } finally {
      if (pool == null) transcoder.dispose();
    }
  }

  /// 在 [packPool] 的 isolate 中完成整库封装(读文件/转码/封面/PDF save/CBZ),
  /// 返回输出文件。
  ///
  /// 与 [build] 的差异:
  ///  - 整个封装(含逐页写入与 CBZ zip)在池 worker 内执行,
  ///    调用方(coordinator)事件循环不被 CPU 阻塞;
  ///  - 多画廊经 [packPool](size= pack_concurrency)真正并行封装;
  ///  - 传入 [pagePool] 时所有图集共用转码和 CBZ 的线程配额;
  ///  - 封面在 worker 内重建(字体经 [PdfBuildOptions] 的路径参数解析,
  ///    参数全部可跨 isolate 发送)。
  static Future<File> buildInWorker({
    required IsolatePool packPool,
    required PdfBuildOptions options,
    IsolatePool? pagePool,
    PdfConcurrency? concurrency,
    void Function(int done, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    void checkCancelled() {
      if (cancelToken?.isCancelled ?? false) throw const IsolateTaskCancelled();
    }

    checkCancelled();
    if (identical(packPool, pagePool)) {
      throw ArgumentError('封装与转码需要独立的线程池');
    }
    final limits = concurrency ?? PdfConcurrency.current;
    final workers = pagePool ??
        IsolatePool(
            size: limits.pageWorkers, lifecyclePort: options.resourcePort);
    Diagnostics.log('debug', 'pdf',
        '开始封装 ${options.imagePaths.length} 页 · 转码并发 ${workers.size} · 窗口 ${limits.pageWindow}${options.cbzPath == null ? '' : ' · CBZ'}');
    final watch = Stopwatch()..start();
    final jobs = _ArchivePageJobs(workers);
    final progressPort = ReceivePort();
    progressPort.listen((message) {
      if (cancelToken?.isCancelled ?? false) return;
      if (message is String) {
        Diagnostics.log('warning', 'pdf', message);
      } else if (message is List) {
        onProgress?.call(message[0] as int, message[1] as int);
      }
    });
    Directory? staging;
    Directory? cbzStaging;
    try {
      final parent = File(options.outPath).parent;
      await parent.create(recursive: true);
      staging = await parent.createTemp('.eh2pdf-pack-');
      if (options.cbzPath != null) {
        if (p.equals(
            p.absolute(options.outPath), p.absolute(options.cbzPath!))) {
          throw ArgumentError('PDF 与 CBZ 不能使用相同的输出路径，请为两种格式分别指定不同的保存位置。');
        }
        final cbzParent = File(options.cbzPath!).parent;
        if (!p.equals(cbzParent.absolute.path, parent.absolute.path)) {
          await cbzParent.create(recursive: true);
          cbzStaging = await cbzParent.createTemp('.eh2pdf-pack-');
        }
      }
      checkCancelled();
      final workerOptions = options.withProgressPort(progressPort.sendPort,
          tagTags: {
            for (final raw in options.meta?.tags ?? const <String>[])
              if (options.tagTags[raw] case final String translated)
                raw: translated,
          },
          outPath: '${staging.path}/output.pdf',
          cbzPath: options.cbzPath == null
              ? null
              : '${(cbzStaging ?? staging).path}/output.cbz');
      await _submitPackWorker(packPool, workerOptions, jobs.requests.sendPort,
          limits, cancelToken?.whenCancel);
      checkCancelled();
      // 发布前不触碰原文件；同步发布不留取消操作插入的窗口。
      publishStagedFiles([
        (workerOptions.outPath, options.outPath),
        if (options.cbzPath != null) (workerOptions.cbzPath!, options.cbzPath!),
      ]);
      onProgress?.call(options.imagePaths.length, options.imagePaths.length);
      Diagnostics.log(
          'debug', 'pdf', '文件已写入 · ${watch.elapsedMilliseconds} ms');
      return File(options.outPath);
    } finally {
      await jobs.close();
      if (pagePool == null) workers.dispose();
      progressPort.close();
      for (final dir in [cbzStaging, staging].nonNulls) {
        if (await dir.exists()) await dir.delete(recursive: true);
      }
    }
  }
}

/// 封装 worker 的任务参数(全部字段可跨 isolate 发送)。
class PdfBuildOptions {
  const PdfBuildOptions({
    required this.imagePaths,
    required this.outPath,
    this.cbzPath,
    this.password,
    this.numberPages = false,
    this.meta,
    this.quality = 95,
    this.coverEnabled = false,
    this.normalizeImageSize = true,
    this.cjkFont,
    this.fontDataDir,
    this.proxy,
    this.userAgent,
    this.tagNamespaces = const {},
    this.tagTags = const {},
    this.maxTotalInputBytes = 2 << 30,
    this.progressPort,
    this.resourcePort,
  });

  /// 按页序的图片路径。
  final List<String> imagePaths;
  final String outPath;

  /// 非空时同时打包 CBZ(与 PDF 并行)。
  final String? cbzPath;
  final String? password;
  final bool numberPages;
  final GalleryMeta? meta;
  final int quality;

  /// 是否生成封面页(worker 内按需解析字体,失败则无封面)。
  final bool coverEnabled;
  final bool normalizeImageSize;
  final String? cjkFont;
  final String? fontDataDir;
  final String? proxy;
  final String? userAgent;

  /// EhTagTranslation 标签库(封面汉化标签)。
  final Map<String, String> tagNamespaces;
  final Map<String, String> tagTags;

  /// 输入总大小护栏(防御静默 OOM)。
  final int maxTotalInputBytes;
  final SendPort? progressPort;
  final SendPort? resourcePort;

  PdfBuildOptions withProgressPort(SendPort port,
          {SendPort? resourcePort,
          String? outPath,
          String? cbzPath,
          Map<String, String>? tagTags}) =>
      PdfBuildOptions(
        imagePaths: imagePaths,
        outPath: outPath ?? this.outPath,
        cbzPath: cbzPath ?? this.cbzPath,
        password: password,
        numberPages: numberPages,
        meta: meta,
        quality: quality,
        coverEnabled: coverEnabled,
        normalizeImageSize: normalizeImageSize,
        cjkFont: cjkFont,
        fontDataDir: fontDataDir,
        proxy: proxy,
        userAgent: userAgent,
        tagNamespaces: tagNamespaces,
        tagTags: tagTags ?? this.tagTags,
        maxTotalInputBytes: maxTotalInputBytes,
        progressPort: port,
        resourcePort: resourcePort ?? this.resourcePort,
      );
}

/// 封装 worker 主体(顶层函数,供 isolate 执行)。
Future<File> _packWorker(
    PdfBuildOptions o, SendPort jobs, PdfConcurrency limits) async {
  final transcoders = _RemotePageWorkers(jobs);
  final originalSizes = await _scanImageSizes(
      o.imagePaths, o.normalizeImageSize, o.maxTotalInputBytes);
  pw.Page Function(PdfPageFormat)? buildCover;
  // 封面(worker 内重建;字体解析失败则无封面,与 build 语义一致)
  if (o.coverEnabled && o.meta != null) {
    final resolver = FontResolver(
      dataDir: o.fontDataDir,
      proxy: o.proxy,
      userAgent: o.userAgent,
      allowDownload: o.meta!.comicInfo == null,
    );
    final font = await resolver.resolve(configured: o.cjkFont);
    if (font != null) {
      final tagDb = (o.tagNamespaces.isEmpty && o.tagTags.isEmpty)
          ? null
          : TagDb(
              namespaces: o.tagNamespaces,
              tags: o.tagTags,
              version: '',
            );
      final emojiFont = await resolver.resolveEmoji();
      buildCover = (format) => CoverBuilder.buildPage(
            meta: o.meta!,
            font: font,
            emojiFont: emojiFont,
            tagDb: tagDb,
            pageFormat: format,
            pageCount: o.imagePaths.length,
          );
    } else {
      o.progressPort?.send('未能载入正文字体，已跳过 PDF 扉页');
    }
  }

  Future<File> pdf() => _writePdf(
          o.imagePaths, o.outPath, originalSizes, transcoders.run, o.quality,
          meta: o.meta,
          password: o.password,
          buildCover: buildCover,
          window: limits.pageWindow, onProgress: (done, total) {
        if (done < total) o.progressPort?.send([done, total]);
      });
  if (o.cbzPath == null) return pdf();
  Future<String> cbz() => _runCbz(transcoders.run, o.imagePaths, o.cbzPath!,
      o.meta, o.tagNamespaces, o.tagTags, o.numberPages);
  if (limits.mobile) {
    final out = await pdf();
    await cbz();
    return out;
  }
  // 立即订阅两个结果，错误返回前等待同批文件操作全部收尾。
  await Future.wait<Object>([pdf(), cbz()]);
  return File(o.outPath);
}

Future<File> _writePdf(List<String> paths, String outPath,
    List<_ImageHeader>? headers, _RunPageJob run, int quality,
    {required int window,
    String? password,
    pw.Page? coverPage,
    pw.Page Function(PdfPageFormat)? buildCover,
    GalleryMeta? meta,
    bool compress = false,
    void Function(int, int)? onProgress}) async {
  final plan = headers == null
      ? null
      : gallerySizePlan(headers.map((header) => header.size));
  final doc = pw.Document(
      title: meta?.title,
      author: meta?.uploader,
      subject: meta == null || meta.tags.isEmpty ? null : meta.tags.join(', '),
      creator: 'eh2pdf',
      compress: compress);
  if (password != null)
    doc.document.encryption = GalleryPdfEncryption(doc.document, password);
  if (coverPage != null) doc.addPage(coverPage);

  Future<_PreparedPdfPage> prepare(int index) async {
    final path = paths[index];
    final header = headers == null ? await _readHeader(path) : headers[index];
    final original = header.size;
    final target = _applyRasterSafety(
        plan == null ? original : normalizedGalleryImageSize(original, plan));
    final pageSize = plan == null ? original : target;
    final format =
        imagePageFormatForDimensions(pageSize.width, pageSize.height);
    if (header.jpeg && original == target) {
      final raw = await File(path).readAsBytes();
      if (!shouldNormalizePdfImage(
          byteLength: raw.length,
          width: original.width,
          height: original.height)) {
        return (bytes: raw, pageFormat: format);
      }
    }
    return (
      bytes: await _submitTranscode(run, path, quality, target),
      pageFormat: format
    );
  }

  final out = File(outPath);
  await out.parent.create(recursive: true);
  final staging = await out.parent.createTemp('.eh2pdf-pdf-');
  final pending = Queue<Future<_PreparedPdfPage>>();
  try {
    final temp = File('${staging.path}/output.pdf');
    final file = await temp.open(mode: FileMode.write);
    try {
      final writer = GalleryPdfWriter(doc, file);
      var firstPageFormat = PdfPageFormat.a4;
      var next = 0;
      for (var done = 0; done < paths.length; done++) {
        while (next < paths.length && pending.length < window) {
          final page = prepare(next++);
          page.ignore(); // 后页可先失败；按页序 await 时仍会收到原始错误。
          pending.add(page);
        }
        final page = await pending.removeFirst();
        if (done == 0) firstPageFormat = page.pageFormat;
        writer.addImage(page.bytes, page.pageFormat);
        onProgress?.call(done + 1, paths.length);
      }
      if (buildCover != null) {
        final base = plan == null ? null : _applyRasterSafety(plan.base);
        coverPage = buildCover(base == null
            ? firstPageFormat
            : imagePageFormatForDimensions(base.width, base.height));
        doc.addPage(coverPage, index: 0);
      }
      writer.finish(coverPage);
      await file.flush();
    } finally {
      await file.close();
    }
    return await temp.rename(out.path);
  } finally {
    await Future.wait([
      for (final page in pending)
        page.then<void>((_) {}, onError: (Object _) {})
    ]);
    await staging.delete(recursive: true);
  }
}
