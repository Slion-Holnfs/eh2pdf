/// PDF 组装：封面页（可选）+ 图片页。
/// 默认以画廊众数尺寸为基准等比例规范化；页面方向始终跟随原图。
/// Rust 默认直接嵌入普通 JPEG。工作线程并行转码其他页面，按 imagePaths
/// 的顺序写入暂存文件，最后与封面共用同一棵页面树。
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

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
import 'native_pdf.dart';

export 'concurrency.dart';

part 'page_workers.dart';

/// PDF 规范允许的页面边长上限是 14,400pt；保留少量余量可兼容部分
/// 移动端查看器。超大图片仍保持原比例，只缩小页面的物理尺寸。
const double maxPdfPagePoints = 14000;

/// 查看器解码超大 JPEG 时常以纯红页/红叉代替内容。超过任一阈值时，
/// 在封装 worker 内解码，超过像素上限时等比缩小。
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
  final type = detectImageExt(bytes);
  if (type == 'avif') {
    final page = readAvifPage(bytes);
    return (page.width, page.height);
  }
  // These formats can carry EXIF orientation. Use the same header decoder
  // as the file-based gallery size plan; ordinary JPEGs need no data copy.
  if (type == 'tiff' || type == 'webp' || type == 'png') {
    try {
      final size = probePdfBytes(bytes).size;
      return (size.width, size.height);
    } on UnsupportedPdfRaster {
      // The public image API also accepts variants outside the native codecs.
    }
  }
  return _compatibilityDimensions(bytes);
}

(int, int) _compatibilityDimensions(Uint8List bytes) {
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

typedef _PreparedPdfPage = ({
  String file,
  PdfImageObject object,
  PdfPageFormat format,
  PdfObjectOffsets? offsets,
});

typedef _EncodedJpeg = ({String jpeg, String? archiveExtension});

typedef ImagePixelSize = PdfRasterSize;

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

// Each submitted closure captures only data that can cross isolate boundaries.
Future<PdfObjectOffsets> _submitRaster(
  _RunPageJob run,
  String input,
  String fragment,
  PdfImageKind kind,
  PdfImageObject page,
  PdfRasterSize target,
) => run(
  () => _decodeRaster(
    input,
    kind,
    target,
    lossless: true,
    native: () => page.write(fragment, input: input, target: target),
    avif: (bytes) => writeAvifPdfPage(bytes, page, fragment, target),
    pixels: (rgba, w, h, bits, icc) =>
        page.writePixels(fragment, rgba, w, h, target, bits: bits, icc: icc),
  ),
);

Future<_EncodedJpeg> _submitJpeg(
  _RunPageJob run,
  String input,
  String output,
  PdfImageKind kind,
  PdfRasterTarget target,
  bool canKeepOriginal, {
  required bool checkAnimation,
}) => run(() async {
  final archiveExtension = checkAnimation && kind != PdfImageKind.jpeg
      ? animatedArchiveExtension(input)
      : null;
  final jpeg = await _decodeRaster(
    input,
    kind,
    (width: target.width, height: target.height),
    lossless: false,
    native: () =>
        encodePdfJpeg(input, output, target, canKeepOriginal: canKeepOriginal),
    avif: (bytes) {
      encodeAvifPdfJpeg(bytes, output, target);
      return output;
    },
    pixels: (rgba, w, h, _, _) {
      encodePdfPixelsJpeg(output, rgba, w, h, target);
      return output;
    },
  );
  return (jpeg: jpeg, archiveExtension: archiveExtension);
});

Future<T> _decodeRaster<T>(
  String input,
  PdfImageKind kind,
  PdfRasterSize target, {
  required bool lossless,
  required T Function() native,
  required T Function(Uint8List) avif,
  required T Function(Uint8List, int, int, int, Uint8List?) pixels,
}) async {
  if (kind == PdfImageKind.avif) {
    return avif(await File(input).readAsBytes());
  }
  if (kind != PdfImageKind.other) {
    try {
      return native();
    } on UnsupportedPdfRaster {
      // Continue with the compatibility decoder only for unsupported variants.
    }
  }
  final source = await File(input).readAsBytes();
  final decoded = switch (detectImageExt(source)) {
    'gif' => img.decodeGif(source, frame: 0),
    'png' => img.decodePng(source, frame: 0),
    _ => img.decodeImage(source),
  };
  if (decoded == null) throw StateError('图片解码失败');
  final orientation = decoded.exif.imageIfd.orientation;
  var first = orientation == null || orientation == 1
      ? decoded
      : img.bakeOrientation(decoded);
  // Limit the compatibility decoder's extra RGBA transfer for oversized
  // inputs. Other images reach Rust at their original pixel dimensions.
  if (first.width * first.height > maxPdfRasterPixels &&
      (first.width != target.width || first.height != target.height)) {
    first = img.copyResize(
      first,
      width: target.width,
      height: target.height,
      // Keep straight alpha attached to its color through the transfer.
      interpolation: first.hasAlpha
          ? img.Interpolation.nearest
          : img.Interpolation.average,
    );
  }
  final format = first.palette?.format ?? first.format;
  final highDepth = lossless && img.formatSize[format]! > 1;
  final rgba = first
      .convert(
        format: highDepth ? img.Format.uint16 : img.Format.uint8,
        numChannels: 4,
        noAnimation: true,
      )
      .getBytes(order: img.ChannelOrder.rgba);
  final icc = lossless ? await _compatibilityIcc(first.iccProfile) : null;
  return pixels(rgba, first.width, first.height, highDepth ? 16 : 8, icc);
}

Future<Uint8List?> _compatibilityIcc(img.IccProfile? profile) async {
  if (profile == null) return null;
  final data = profile.data;
  if (profile.compression == img.IccProfileCompression.none) return data;
  // The PNG compatibility decoder exposes its iCCP chunk still compressed.
  // Bound both each inflate step and the total additional metadata allocation.
  const limit = 16 * 1024 * 1024;
  final chunks = Stream.fromIterable(
    Iterable.generate(
      (data.length + 4095) ~/ 4096,
      (i) => Uint8List.sublistView(
        data,
        i * 4096,
        math.min((i + 1) * 4096, data.length),
      ),
    ),
  );
  final profileBytes = BytesBuilder(copy: false);
  try {
    await for (final chunk in zlib.decoder.bind(chunks)) {
      if (chunk.length > limit - profileBytes.length) return null;
      profileBytes.add(chunk);
    }
  } on FormatException {
    return null;
  }
  return profileBytes.takeBytes();
}

Future<PdfImageHeader> _readHeader(String path) async {
  var kind = PdfImageKind.other;
  try {
    final info = probePdfImage(path);
    kind = info.kind;
    if (kind != PdfImageKind.avif && kind != PdfImageKind.other) return info;
  } on UnsupportedPdfRaster {
    // Retry the original format detector for variants unsupported by Rust.
  }
  final bytes = await File(path).readAsBytes();
  final (width, height) = kind == PdfImageKind.avif
      ? imageDimensions(bytes)
      : _compatibilityDimensions(bytes);
  return (
    size: (width: width, height: height),
    kind: kind,
    bytes: bytes.length,
  );
}

Future<PdfImageHeader> _submitHeader(_RunPageJob run, String path) =>
    run(() => _readHeader(path));

Future<List<PdfImageHeader>?> _submitScan(
  _RunPageJob run,
  List<String> paths,
  bool normalize,
  int maxBytes,
) => run(() => _scanImageSizes(paths, normalize, maxBytes));

Future<List<PdfImageHeader>?> _scanImageSizes(
  List<String> paths,
  bool normalize,
  int maxTotalInputBytes,
) async {
  // 在解码图片头、启动 CBZ 或分配转码内存之前检查整库大小。
  var bytes = 0;
  for (var i = 0; i < paths.length; i += 16) {
    final lengths = await Future.wait(
      paths
          .getRange(i, math.min(i + 16, paths.length))
          .map((path) => File(path).length()),
    );
    for (final length in lengths) {
      bytes += length;
    }
    if (bytes > maxTotalInputBytes) {
      throw StateError('图像输入总量已超出限制（$maxTotalInputBytes 字节），请减少图片数量或拆分任务后重试。');
    }
  }
  if (!normalize || paths.isEmpty) return null;
  final sizes = <PdfImageHeader>[];
  for (var i = 0; i < paths.length; i += 8) {
    sizes.addAll(
      await Future.wait(
        paths.getRange(i, math.min(i + 8, paths.length)).map(_readHeader),
      ),
    );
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

String _animationEntryName(String path, String extension) {
  final name = p.basename(path);
  final original = p.extension(name).toLowerCase();
  if (original == extension ||
      (original == '.apng' && extension == '.png') ||
      (original == '.tif' && extension == '.tiff') ||
      (original == '.heif' && extension == '.heic')) {
    return name;
  }
  return p.setExtension(name, extension);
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
  bool numberPages, {
  List<String>? entryNames,
  String? cancelMarker,
}) => run(() async {
  final tagDb = (ns.isEmpty && tags.isEmpty)
      ? null
      : TagDb(namespaces: ns, tags: tags, version: '');
  return writeCbzInWorker(
    imagePaths: imagePaths,
    entryNames: entryNames,
    outPath: outPath,
    numberPages: numberPages,
    comicInfo: meta == null
        ? null
        : buildComicInfoXml(meta: meta, pageCount: imagePaths.length, tagDb: tagDb),
    cancelMarker: cancelMarker,
  );
});

Future<File> _submitPackWorker(IsolatePool pool, PdfBuildOptions options,
    SendPort jobs, PdfConcurrency limits, Future<void>? cancel, String? cbzCancelMarker) {
  final broker = SystemRoutes.broker;
  return pool.run(() {
    SystemRoutes.broker = broker;
    return _packWorker(options, jobs, limits, cbzCancelMarker);
  }, cancel: cancel);
}

class PdfBuilder {
  const PdfBuilder._();

  /// 组装 PDF。
  ///
  /// [imagePaths] 按页序;[coverPage] 作为第 1 页;[meta] 写入 PDF 元数据;
  /// [pool] 提供多线程转码(缺省使用本次构建独占的有界池);[compress] 为 false 时输出
  /// 未压缩对象流(便于测试断言)。
  /// [compressImages] 开启时按 [quality] 编码 JPEG。关闭时直接嵌入兼容的
  /// JPEG，其余页面使用无损像素流，尺寸规范化只改变 PDF 排版。
  static Future<File> build({
    required List<String> imagePaths,
    required String outPath,
    String? password,
    pw.Page? coverPage,
    GalleryMeta? meta,
    int? quality,
    IsolatePool? pool,
    bool compress = false,
    bool compressImages = false,
    bool normalizeImageSize = true,
    void Function(int done, int total)? onProgress,
    int maxTotalInputBytes = 2 << 30, // 2GB:整库输入护栏
  }) async {
    final transcoder =
        pool ?? IsolatePool(size: PdfConcurrency.current.pageWindow);
    try {
      final sizes = imagePaths.isEmpty
          ? null
          : await _submitScan(
              transcoder.run,
              imagePaths,
              normalizeImageSize,
              maxTotalInputBytes,
            );
      return await _writePdf(
        imagePaths,
        outPath,
        sizes,
        transcoder.run,
        quality ?? (compressImages ? AppSettings.defaultImageCompressionQuality : 95),
        inPackWorker: false,
        password: password,
        coverPage: coverPage,
        meta: meta,
        compress: compress,
        compressImages: compressImages,
        window: PdfConcurrency.current.mobile
            ? math.min(PdfConcurrency.current.pageWindow, transcoder.size)
            : math.min(transcoder.size * 2, 8),
        onProgress: onProgress,
      );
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
    String? cbzCancelMarker;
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
      if (workerOptions.cbzPath != null && cancelToken != null) {
        cbzCancelMarker = '${workerOptions.cbzPath}.cancelled';
      }
      await _submitPackWorker(packPool, workerOptions, jobs.requests.sendPort,
          limits, cancelToken?.whenCancel, cbzCancelMarker);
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
      if (cbzCancelMarker != null && (cancelToken?.isCancelled ?? false)) {
        // An isolate in a synchronous native call observes kill on return.
        // Let the writer stop at its next chunk before waiting for its exit.
        try {
          File(cbzCancelMarker).createSync();
        } on FileSystemException catch (error, stack) {
          Diagnostics.handled('cbz', '取消打包', error, stack);
        }
      }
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
    int? quality,
    this.compressImages = false,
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
  }) : quality = quality ??
           (compressImages ? AppSettings.defaultImageCompressionQuality : 95);

  /// 按页序的图片路径。
  final List<String> imagePaths;
  final String outPath;

  /// 非空时同时打包 CBZ(与 PDF 并行)。
  final String? cbzPath;
  final String? password;
  final bool numberPages;
  final GalleryMeta? meta;
  final int quality;
  final bool compressImages;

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
        compressImages: compressImages,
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
    PdfBuildOptions o, SendPort jobs, PdfConcurrency limits,
    String? cbzCancelMarker) async {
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

  Future<String> cbz(List<String> images, [List<String>? names]) => _runCbz(
    transcoders.run,
    images,
    o.cbzPath!,
    o.meta,
    o.tagNamespaces,
    o.tagTags,
    o.numberPages,
    entryNames: names,
    cancelMarker: cbzCancelMarker,
  );
  Future<File> pdf() => _writePdf(
    o.imagePaths,
    o.outPath,
    originalSizes,
    transcoders.run,
    o.quality,
    meta: o.meta,
    password: o.password,
    buildCover: buildCover,
    compressImages: o.compressImages,
    writeCompressedCbz: o.compressImages && o.cbzPath != null ? cbz : null,
    window: limits.pageWindow,
    onProgress: (done, total) {
      if (done < total) o.progressPort?.send([done, total]);
    },
  );
  if (o.cbzPath == null || o.compressImages) return pdf();
  if (limits.mobile) {
    final out = await pdf();
    await cbz(o.imagePaths);
    return out;
  }
  // 立即订阅两个结果，错误返回前等待同批文件操作全部收尾。
  await Future.wait<Object>([pdf(), cbz(o.imagePaths)]);
  return File(o.outPath);
}

({PdfObjectOffsets offsets, int base}) _appendPrepared(
  _PreparedPdfPage page,
  String output,
) {
  final offsets = page.offsets;
  if (offsets == null) {
    return (offsets: page.object.write(output, input: page.file), base: 0);
  }
  final base = appendPdfFragment(page.file, output);
  File(page.file).deleteSync();
  return (offsets: offsets, base: base);
}

Future<({PdfObjectOffsets offsets, int base})> _submitAppend(
  _RunPageJob run,
  _PreparedPdfPage page,
  String output,
) => run(() async => _appendPrepared(page, output));

Future<File> _writePdf(
  List<String> paths,
  String outPath,
  List<PdfImageHeader>? headers,
  _RunPageJob run,
  int quality, {
  required int window,
  bool inPackWorker = true,
  String? password,
  pw.Page? coverPage,
  pw.Page Function(PdfPageFormat)? buildCover,
  GalleryMeta? meta,
  bool compress = false,
  required bool compressImages,
  Future<String> Function(List<String>, List<String>)? writeCompressedCbz,
  void Function(int, int)? onProgress,
}) async {
  final plan = headers == null
      ? null
      : gallerySizePlan(headers.map((header) => header.size));
  final doc = pw.Document(
    title: meta?.title,
    author: meta?.uploader,
    subject: meta == null || meta.tags.isEmpty ? null : meta.tags.join(', '),
    creator: 'eh2pdf',
    compress: compress,
  );
  final encryption = password == null
      ? null
      : GalleryPdfEncryption(doc.document, password);
  doc.document.encryption = encryption;
  if (coverPage != null) doc.addPage(coverPage);
  final out = File(outPath);
  await out.parent.create(recursive: true);
  final staging = await out.parent.createTemp('.eh2pdf-pdf-');
  final pending = <int, Future<_PreparedPdfPage>>{};
  final cbzImages = writeCompressedCbz == null ? null : List.of(paths);
  final cbzNames = writeCompressedCbz == null
      ? null
      : [for (final path in paths) p.setExtension(p.basename(path), '.jpg')];

  ImagePixelSize pageSizeFor(ImagePixelSize original) => plan == null
      ? original
      : _applyRasterSafety(normalizedGalleryImageSize(original, plan));

  bool canEmbed(PdfImageHeader header, ImagePixelSize target) =>
      header.kind == PdfImageKind.jpeg &&
      header.size == target &&
      !shouldNormalizePdfImage(
        byteLength: header.bytes,
        width: header.size.width,
        height: header.size.height,
      );

  Future<_PreparedPdfPage> prepare(int index, GalleryPdfWriter writer) async {
    final path = paths[index];
    final header = headers != null
        ? headers[index]
        : inPackWorker
        ? await _readHeader(path)
        : await _submitHeader(run, path);
    final original = header.size;
    final pageSize = pageSizeFor(original);
    // The PDF placement matrix handles layout independently of sample density.
    final target = compressImages && plan != null
        ? pageSize
        : _applyRasterSafety(original);
    final format = imagePageFormatForDimensions(
      pageSize.width,
      pageSize.height,
    );
    final needsLosslessRaster = !compressImages && !canEmbed(header, target);
    final object = PdfImageObject(
      writer.reservePage(losslessRaster: needsLosslessRaster),
      format.width,
      format.height,
      compress,
      encryption?.fileEncryptionKey,
    );
    if (compressImages) {
      Future<_EncodedJpeg> encode(
        ImagePixelSize size,
        String name, {
        bool checkAnimation = false,
      }) => _submitJpeg(
        run,
        path,
        p.join(staging.path, '$index-$name.jpg'),
        header.kind,
        (width: size.width, height: size.height, quality: quality),
        canEmbed(header, size),
        checkAnimation: checkAnimation,
      );
      final encoded = await encode(
        target,
        'pdf',
        checkAnimation: cbzImages != null,
      );
      if (cbzImages != null) {
        if (encoded.archiveExtension case final String extension) {
          // A JPEG contains only the first frame. The CBZ keeps the sequence.
          cbzNames![index] = _animationEntryName(path, extension);
        } else {
          final archiveSize = _applyRasterSafety(original);
          // Both variants read the original if PDF normalization resizes it.
          cbzImages[index] = archiveSize == target
              ? encoded.jpeg
              : (await encode(archiveSize, 'cbz')).jpeg;
        }
      }
      return (
        file: encoded.jpeg,
        object: object,
        format: format,
        offsets: null,
      );
    }
    if (!needsLosslessRaster) {
      return (file: path, object: object, format: format, offsets: null);
    }
    final fragment = p.join(staging.path, '$index.part');
    final offsets = await _submitRaster(
      run,
      path,
      fragment,
      header.kind,
      object,
      target,
    );
    return (file: fragment, object: object, format: format, offsets: offsets);
  }

  try {
    final temp = File(p.join(staging.path, 'output.pdf'));
    final writer = GalleryPdfWriter(doc, temp);
    var firstPageFormat = PdfPageFormat.a4;
    var next = 0;
    for (var done = 0; done < paths.length; done++) {
      // An embeddable JPEG has no preparation job. Look ahead for the next
      // transcode without retaining passthrough pages or running extra workers.
      while (next < paths.length && pending.length < window) {
        final index = next++;
        final header = headers?[index];
        if (!compressImages &&
            header != null &&
            canEmbed(header, header.size)) {
          continue;
        }
        final page = prepare(index, writer);
        page.ignore();
        pending[index] = page;
      }
      final page = await (pending.remove(done) ?? prepare(done, writer));
      if (done == 0) firstPageFormat = page.format;
      final position = inPackWorker
          ? _appendPrepared(page, temp.path)
          : await _submitAppend(run, page, temp.path);
      if (compressImages &&
          page.file != paths[done] &&
          page.file != cbzImages?[done]) {
        File(page.file).deleteSync();
      }
      writer.addPage(
        page.object.ids,
        page.format,
        position.offsets,
        position.base,
      );
      onProgress?.call(done + 1, paths.length);
    }
    if (buildCover != null) {
      final base = plan == null ? null : _applyRasterSafety(plan.base);
      coverPage = buildCover(
        base == null
            ? firstPageFormat
            : imagePageFormatForDimensions(base.width, base.height),
      );
      doc.addPage(coverPage, index: 0);
    }
    writer.finish(coverPage);
    if (writeCompressedCbz != null)
      await writeCompressedCbz(cbzImages!, cbzNames!);
    return await temp.rename(out.path);
  } finally {
    await Future.wait([
      for (final page in pending.values)
        page.then<void>((_) {}, onError: (Object _) {}),
    ]);
    await staging.delete(recursive: true);
  }
}
