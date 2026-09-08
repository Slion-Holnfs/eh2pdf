/// PDF 组装：封面页（可选）+ 图片页。
/// 默认以画廊众数尺寸为基准等比例规范化；页面方向始终跟随原图。
/// 普通 JPEG 直嵌(DCTDecode,不重压缩);非 JPEG 与超大图经 isolate 转 JPEG。
///
/// 性能要点:读文件与转码以有界窗口流水线并发提交,转码在 isolate 池中
/// 真并行执行(此前循环内逐张 await,多线程池被退化成串行,是大型画廊
/// 组装慢的主因);页序严格保持 [PdfBuilder.build] 的 imagePaths 顺序。
library;

import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../download/cbz.dart';
import '../magic.dart';
import '../models.dart';
import '../tags/db.dart';
import '../tasks/pools.dart';
import 'cover.dart';
import 'fonts.dart';

/// 进程级共享转码线程池:调用方未显式传入 pool 时使用(worker 懒启动,
/// 多次组装复用同一批 isolate)。
final IsolatePool _sharedTranscodePool = IsolatePool(
  size: Platform.isAndroid ? 2 : math.min(4, Platform.numberOfProcessors),
);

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

/// 顶层函数(供 isolate 执行):解码任意图片 → JPEG 字节。
Future<Uint8List> _convertToJpeg(
  Uint8List bytes,
  int quality, [
  int? targetWidth,
  int? targetHeight,
]) async {
  final decoded = img.decodeImage(bytes);
  if (decoded == null) throw StateError('图片解码失败');
  var normalized = img.bakeOrientation(decoded);
  final safetyScale = _pdfRasterScale(normalized.width, normalized.height);
  final width =
      targetWidth ?? math.max(1, (normalized.width * safetyScale).round());
  final height =
      targetHeight ?? math.max(1, (normalized.height * safetyScale).round());
  if (normalized.width != width || normalized.height != height) {
    normalized = img.copyResize(
      normalized,
      width: width,
      height: height,
      interpolation: img.Interpolation.average,
    );
  }
  // 灰度/索引 PNG（bug.zip 样本）直接交给部分 PDF 查看器时会显示红页。
  // 固定转为无调色板的 8-bit RGB，且不改变方向或宽高比。
  normalized = normalized.convert(
    format: img.Format.uint8,
    numChannels: 3,
    noAnimation: true,
  );
  return Uint8List.fromList(img.encodeJpg(normalized, quality: quality));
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

void _addImagePage(pw.Document doc, _PreparedPdfPage prepared) {
  final image = pw.MemoryImage(prepared.bytes);
  doc.addPage(pw.Page(
    pageFormat: prepared.pageFormat,
    margin: pw.EdgeInsets.zero,
    build: (ctx) => pw.Image(image, fit: pw.BoxFit.fill),
  ));
}

/// 提交转码任务的顶层桥函数。
///
/// 任务闭包必须在这里创建:若在 build() 作用域内直接创建闭包提交给池,
/// 其上下文父链会拖住持有 ReceivePort 的池实例,跨 isolate 发送会被拒
/// (Illegal argument: object is unsendable)。此函数的上下文只含
/// raw / quality 等可发送值。
Future<Uint8List> _submitTranscode(IsolatePool pool, Uint8List raw, int quality,
    [int? width, int? height]) {
  final q = quality;
  final w = width;
  final h = height;
  return pool.run(() => _convertToJpeg(raw, q, w, h));
}

/// 池化转码桥(封装 worker 内使用):闭包在顶层函数中创建,
/// 只捕获转码参数 —— 若在流水线闭包内创建闭包,上下文链会
/// 捕获 inflight 等含 Future 的不可发送状态(实测 unsendable 崩溃)。
Future<Uint8List> _runTranscode(IsolatePool pool, Uint8List raw, int quality,
        [int? width, int? height]) =>
    _submitTranscode(pool, raw, quality, width, height);

Future<List<ImagePixelSize>> _scanImageSizes(List<String> paths) async {
  final sizes = <ImagePixelSize>[];
  for (final path in paths) {
    final input = await File(path).open();
    try {
      final header = await input.read(24);
      if (header.length == 24 &&
          header[0] == 137 &&
          header[1] == 80 &&
          header[2] == 78 &&
          header[3] == 71) {
        final data = ByteData.sublistView(header);
        sizes.add((width: data.getUint32(16), height: data.getUint32(20)));
        continue;
      }
    } finally {
      await input.close();
    }
    final (width, height) = imageDimensions(await File(path).readAsBytes());
    sizes.add((width: width, height: height));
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
        IsolatePool pool,
        List<String> imagePaths,
        String outPath,
        GalleryMeta? meta,
        Map<String, String> ns,
        Map<String, String> tags) =>
    pool.run(() {
      final tagDb = (ns.isEmpty && tags.isEmpty)
          ? null
          : TagDb(namespaces: ns, tags: tags, version: '');
      return CbzExporter.export(
              imagePaths: imagePaths,
              outPath: outPath,
              meta: meta,
              tagDb: tagDb)
          .then((_) => outPath);
    });

Future<File> _submitPackWorker(
        IsolatePool pool, PdfBuildOptions options, Future<void>? cancel) =>
    pool.run(() => _packWorker(options), cancel: cancel);

class PdfBuilder {
  const PdfBuilder._();

  /// 组装 PDF。
  ///
  /// [imagePaths] 按页序;[coverPage] 作为第 1 页;[meta] 写入 PDF 元数据;
  /// [pool] 提供多线程转码(缺省用进程级共享池);[compress] 为 false 时输出
  /// 未压缩对象流(便于测试断言)。
  ///
  /// 默认 [compress]=false:文档主体是 DCTDecode 直嵌的 JPEG(不可再压缩),
  /// 压缩对象流只是白白耗费 CPU——实测 JPEG 直嵌文档序列化快 ~43%,
  /// 输出体积几乎无差别(JPEG 主导,仅结构对象差 ~1KB)。
  static Future<File> build({
    required List<String> imagePaths,
    required String outPath,
    pw.Page? coverPage,
    GalleryMeta? meta,
    int quality = 95,
    IsolatePool? pool,
    bool compress = false,
    bool normalizeImageSize = true,
    void Function(int done, int total)? onProgress,
    int maxTotalInputBytes = 2 << 30, // 2GB:整库输入护栏
  }) async {
    final doc = pw.Document(
      title: meta?.title,
      author: meta?.uploader,
      subject: meta == null || meta.tags.isEmpty ? null : meta.tags.join(', '),
      creator: 'eh2pdf',
      compress: compress,
    );

    if (coverPage != null) doc.addPage(coverPage);

    final transcoder = pool ?? _sharedTranscodePool;
    final originalSizes = normalizeImageSize && imagePaths.isNotEmpty
        ? await _scanImageSizes(imagePaths)
        : null;
    final sizePlan =
        originalSizes == null ? null : gallerySizePlan(originalSizes);

    // 单页预备:读文件 + 非 JPEG 转码(isolate 池内真并行)。
    // 转码闭包经顶层桥函数创建(见 _submitTranscode 注释)。
    Future<_PreparedPdfPage> prepare(int index) async {
      final path = imagePaths[index];
      final raw = await File(path).readAsBytes();
      final provider = pw.MemoryImage(raw);
      final original = originalSizes?[index] ??
          (width: provider.width!, height: provider.height!);
      final target = sizePlan == null
          ? original
          : _applyRasterSafety(
              normalizedGalleryImageSize(original, sizePlan),
            );
      final pageFormat =
          imagePageFormatForDimensions(target.width, target.height);
      final bytes = isJpeg(raw) &&
              target == original &&
              !shouldNormalizePdfImage(
                byteLength: raw.length,
                width: provider.width!,
                height: provider.height!,
              )
          ? raw
          : await _submitTranscode(
              transcoder,
              raw,
              quality,
              target.width,
              target.height,
            );
      return (bytes: bytes, pageFormat: pageFormat);
    }

    // 有界窗口流水线:窗口大小 ≈ 2×池容量,保证 worker 不断粮的同时
    // 限制在途任务数(每个任务的解码位图可达 ~10MB 级,不宜无界提交)。
    final window = math.max(transcoder.size * 2, 4);
    final inflight = <Future<_PreparedPdfPage>>[];
    var next = 0;
    var totalInputBytes = 0;
    void fill() {
      while (next < imagePaths.length && inflight.length < window) {
        final index = next++;
        final path = imagePaths[index];
        // 内存护栏:pdf 包在 save() 前持有整文档全部图片字节 + 拷贝,
        // 超大图库会导致静默 OOM;超过护栏给出明确错误而非崩溃
        // 先同步累计文件元数据再启动异步预取，避免窗口内后续 Future
        // 提前失败形成未处理异步异常。
        totalInputBytes += File(path).lengthSync();
        if (totalInputBytes > maxTotalInputBytes) {
          throw StateError(
              '图片总大小 ${(totalInputBytes / (1 << 30)).toStringAsFixed(1)}GB '
              '超出 PDF 组装内存护栏 ${(maxTotalInputBytes / (1 << 30)).toStringAsFixed(1)}GB,'
              '请分成多个画廊或降低图片尺寸');
        }
        inflight.add(prepare(index));
      }
    }

    try {
      fill();
      var completed = 0;
      while (inflight.isNotEmpty) {
        final prepared = await inflight.removeAt(0);
        fill(); // 边消费边补位,保持窗口常满
        _addImagePage(doc, prepared);
        completed++;
        onProgress?.call(completed, imagePaths.length);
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

  /// 在 [packPool] 的 isolate 中完成整库封装(读文件/转码/封面/PDF save/CBZ),
  /// 返回输出文件。
  ///
  /// 与 [build] 的差异:
  ///  - 整个封装(含 `doc.save()` 序列化与 CBZ zip)在池 worker 内执行,
  ///    调用方(coordinator)事件循环不被 CPU 阻塞;
  ///  - 多画廊经 [packPool](size= pack_concurrency)真正并行封装;
  ///  - 非 JPEG 转码复用每个封装任务的转码池，移动端 2 页、桌面端 4 页在途;
  ///  - 封面在 worker 内重建(字体经 [PdfBuildOptions] 的路径参数解析,
  ///    参数全部可跨 isolate 发送)。
  static Future<File> buildInWorker({
    required IsolatePool packPool,
    required PdfBuildOptions options,
    void Function(int done, int total)? onProgress,
    CancelToken? cancelToken,
  }) async {
    void checkCancelled() {
      if (cancelToken?.isCancelled ?? false) throw const IsolateTaskCancelled();
    }

    checkCancelled();
    final progressPort = ReceivePort();
    final resourcePort = ReceivePort();
    final children = <int, Isolate>{};
    final exits = <int, Completer<void>>{};
    final exited = <int>{};
    var closing = false;
    final progressSub = progressPort.listen((message) {
      if (!(cancelToken?.isCancelled ?? false) &&
          message is List &&
          message.length == 2) {
        onProgress?.call(message[0] as int, message[1] as int);
      }
    });
    final resourceSub = resourcePort.listen((message) {
      if (message is! List || message.length < 2) return;
      final id = message[1] as int;
      if (message[0] == 'spawn') {
        final iso = message[2] as Isolate;
        children[id] = iso;
        final done = exits.putIfAbsent(id, () => Completer<void>());
        if (exited.contains(id) && !done.isCompleted) done.complete();
        if (closing || (cancelToken?.isCancelled ?? false)) {
          iso.kill(priority: Isolate.immediate);
        }
      } else if (message[0] == 'exit') {
        exited.add(id);
        final done = exits[id];
        if (done != null && !done.isCompleted) done.complete();
      }
    });
    cancelToken?.whenCancel.then((_) {
      for (final iso in children.values) {
        iso.kill(priority: Isolate.immediate);
      }
    });
    Directory? staging;
    try {
      final parent = File(options.outPath).parent;
      await parent.create(recursive: true);
      staging = await parent.createTemp('.eh2pdf-pack-');
      checkCancelled();
      final workerOptions = options.withProgressPort(progressPort.sendPort,
          resourcePort: resourcePort.sendPort,
          outPath: '${staging.path}/output.pdf',
          cbzPath:
              options.cbzPath == null ? null : '${staging.path}/output.cbz');
      await _submitPackWorker(
          packPool, workerOptions, cancelToken?.whenCancel.then((_) {}));
      checkCancelled();
      // 发布前不触碰原文件；同步发布不留取消操作插入的窗口。
      _publishPack(workerOptions, options, staging);
      onProgress?.call(options.imagePaths.length, options.imagePaths.length);
      return File(options.outPath);
    } finally {
      closing = true;
      for (final iso in children.values) {
        iso.kill(priority: Isolate.immediate);
      }
      // 根 worker 已退出/返回，接收其已发出的子 worker 注册消息，再清理文件。
      await Future<void>.delayed(Duration.zero);
      await Future.wait(exits.values.map((done) => done.future));
      await progressSub.cancel();
      await resourceSub.cancel();
      progressPort.close();
      resourcePort.close();
      if (staging != null && await staging.exists()) {
        await staging.delete(recursive: true);
      }
    }
  }
}

void _publishPack(
    PdfBuildOptions staged, PdfBuildOptions target, Directory temp) {
  final files = [
    (staged.outPath, target.outPath),
    if (staged.cbzPath != null && target.cbzPath != null)
      (staged.cbzPath!, target.cbzPath!)
  ];
  final backups = <(String, String)>[];
  final published = <String>[];
  try {
    for (var i = 0; i < files.length; i++) {
      final (source, destination) = files[i];
      File(destination).parent.createSync(recursive: true);
      if (File(destination).existsSync()) {
        final backup = '${temp.path}/backup-$i';
        File(destination).renameSync(backup);
        backups.add((backup, destination));
      }
      File(source).renameSync(destination);
      published.add(destination);
    }
  } catch (_) {
    for (final path in published) {
      File(path).deleteSync();
    }
    for (final (backup, destination) in backups.reversed) {
      File(backup).renameSync(destination);
    }
    rethrow;
  }
}

/// 封装并发策略。Android 上限制为单任务，避免多个大型 [pw.Document]
/// 同时驻留内存并争抢闪存；桌面端继续使用用户配置的并发数。
int effectivePdfPackConcurrency(int configured, {bool? android}) {
  final bounded = configured.clamp(1, 16);
  return (android ?? Platform.isAndroid) ? 1 : bounded;
}

/// 封装 worker 的任务参数(全部字段可跨 isolate 发送)。
class PdfBuildOptions {
  const PdfBuildOptions({
    required this.imagePaths,
    required this.outPath,
    this.cbzPath,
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
          {SendPort? resourcePort, String? outPath, String? cbzPath}) =>
      PdfBuildOptions(
        imagePaths: imagePaths,
        outPath: outPath ?? this.outPath,
        cbzPath: cbzPath ?? this.cbzPath,
        meta: meta,
        quality: quality,
        coverEnabled: coverEnabled,
        normalizeImageSize: normalizeImageSize,
        cjkFont: cjkFont,
        fontDataDir: fontDataDir,
        proxy: proxy,
        userAgent: userAgent,
        tagNamespaces: tagNamespaces,
        tagTags: tagTags,
        maxTotalInputBytes: maxTotalInputBytes,
        progressPort: port,
        resourcePort: resourcePort ?? this.resourcePort,
      );
}

/// 封装 worker 主体(顶层函数,供 isolate 执行)。
Future<File> _packWorker(PdfBuildOptions o) async {
  final pool = IsolatePool(
      size: Platform.isAndroid ? 2 : 4, lifecyclePort: o.resourcePort);
  try {
    return await _packWorkerBody(o, pool);
  } finally {
    pool.dispose();
  }
}

Future<File> _packWorkerBody(PdfBuildOptions o, IsolatePool transcoders) async {
  final mobileOptimized = Platform.isAndroid;
  final originalSizes = o.normalizeImageSize && o.imagePaths.isNotEmpty
      ? await _scanImageSizes(o.imagePaths)
      : null;
  final sizePlan =
      originalSizes == null ? null : gallerySizePlan(originalSizes);
  final doc = pw.Document(
    title: o.meta?.title,
    author: o.meta?.uploader,
    subject:
        o.meta == null || o.meta!.tags.isEmpty ? null : o.meta!.tags.join(', '),
    creator: 'eh2pdf',
    compress: false,
  );

  // 封面(worker 内重建;字体解析失败则无封面,与 build 语义一致)
  if (o.coverEnabled && o.meta != null) {
    final resolver = FontResolver(
      dataDir: o.fontDataDir,
      proxy: o.proxy,
      userAgent: o.userAgent,
    );
    final font = await resolver.resolve(configured: o.cjkFont);
    if (font != null) {
      final coverPageFormat = o.imagePaths.isEmpty
          ? PdfPageFormat.a4
          : sizePlan == null
              ? imagePageFormat(await File(o.imagePaths.first).readAsBytes())
              : imagePageFormatForDimensions(
                  sizePlan.base.width,
                  sizePlan.base.height,
                );
      final tagDb = (o.tagNamespaces.isEmpty && o.tagTags.isEmpty)
          ? null
          : TagDb(
              namespaces: o.tagNamespaces,
              tags: o.tagTags,
              version: '',
            );
      doc.addPage(CoverBuilder.buildPage(
        meta: o.meta!,
        font: font,
        emojiFont: await resolver.resolveEmoji(),
        tagDb: tagDb,
        pageFormat: coverPageFormat,
      ));
    }
  }

  // CBZ 与 PDF 并行(CBZ 在临时 isolate 中执行;File 不可跨 isolate,
  // 闭包返回路径字符串)
  // Android 闪存与内存带宽有限，PDF 和 CBZ 同时读取整库反而会显著变慢；
  // 桌面端仍保持并行打包。
  final cbzF = o.cbzPath == null || mobileOptimized
      ? null
      : _runCbz(transcoders, o.imagePaths, o.cbzPath!, o.meta, o.tagNamespaces,
          o.tagTags);

  // 复用转码 isolate，避免逐页启动；移动端限制为 2 页，桌面端 4 页在途。
  final window = mobileOptimized ? 2 : 4;
  final inflight = <Future<_PreparedPdfPage>>[];
  var next = 0;
  var totalInputBytes = 0;
  void fill() {
    while (next < o.imagePaths.length && inflight.length < window) {
      final index = next++;
      final path = o.imagePaths[index];
      inflight.add(() async {
        final f = await File(path).length();
        totalInputBytes += f;
        if (totalInputBytes > o.maxTotalInputBytes) {
          throw StateError(
              '图片总大小 ${(totalInputBytes / (1 << 30)).toStringAsFixed(1)}GB '
              '超出 PDF 组装内存护栏 ${(o.maxTotalInputBytes / (1 << 30)).toStringAsFixed(1)}GB,'
              '请分成多个画廊或降低图片尺寸');
        }
        final raw = await File(path).readAsBytes();
        final dimensions = originalSizes == null ? imageDimensions(raw) : null;
        final original = originalSizes?[index] ??
            (width: dimensions!.$1, height: dimensions.$2);
        final target = sizePlan == null
            ? original
            : _applyRasterSafety(
                normalizedGalleryImageSize(original, sizePlan),
              );
        final pageFormat =
            imagePageFormatForDimensions(target.width, target.height);
        if (isJpeg(raw) &&
            target == original &&
            !shouldNormalizePdfImage(
              byteLength: raw.length,
              width: original.width,
              height: original.height,
            )) {
          return (bytes: raw, pageFormat: pageFormat);
        }
        final bytes = await _runTranscode(
          transcoders,
          raw,
          o.quality,
          target.width,
          target.height,
        );
        return (bytes: bytes, pageFormat: pageFormat);
      }());
    }
  }

  fill();
  var completed = 0;
  try {
    while (inflight.isNotEmpty) {
      final prepared = await inflight.removeAt(0);
      fill(); // 边消费边补位,保持窗口常满
      _addImagePage(doc, prepared);
      completed++;
      if (completed < o.imagePaths.length) {
        o.progressPort?.send([completed, o.imagePaths.length]);
      }
    }
  } catch (_) {
    // 消化其余在途 Future 与 CBZ 的错误,避免「未处理异步错误」掩盖真实异常
    for (final f in inflight) {
      unawaited(f.then((_) {}, onError: (_) {}));
    }
    if (cbzF != null) unawaited(cbzF.then((_) {}, onError: (_) {}));
    rethrow;
  }

  final out = File(o.outPath);
  await out.parent.create(recursive: true);
  await out.writeAsBytes(await doc.save(), flush: true);
  if (mobileOptimized && o.cbzPath != null) {
    final tagDb = (o.tagNamespaces.isEmpty && o.tagTags.isEmpty)
        ? null
        : TagDb(
            namespaces: o.tagNamespaces,
            tags: o.tagTags,
            version: '',
          );
    await CbzExporter.export(
      imagePaths: o.imagePaths,
      outPath: o.cbzPath!,
      meta: o.meta,
      tagDb: tagDb,
    );
  } else if (cbzF != null) {
    await cbzF;
  }
  return out;
}
