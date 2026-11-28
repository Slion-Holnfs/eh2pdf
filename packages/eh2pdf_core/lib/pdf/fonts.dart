/// CJK 字体解析链:用户指定 → 系统常见路径 → 联网下载兜底(Droid Sans Fallback,
/// TrueType,Apache-2.0)。所有候选逐个试加载(pdf 包只吃 TrueType,失败自动跳过)。
library;

import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../client/eh.dart';
import 'emoji.dart';
import 'native_pdf.dart' show extractNativeGzip;

class FontResolver {
  FontResolver({
    this.extraCandidates = const [],
    this.dataDir,
    this.proxy,
    this.userAgent,
    this.allowDownload = true,
  });

  /// 系统常见 CJK 字体候选(跨平台)。
  static const List<String> systemCandidates = [
    '/usr/share/fonts/truetype/droid/DroidSansFallbackFull.ttf',
    '/usr/share/fonts/truetype/droid/DroidSansFallback.ttf',
    '/usr/share/fonts/truetype/wqy/wqy-microhei.ttc',
    r'C:\Windows\Fonts\msyh.ttc',
    r'C:\Windows\Fonts\msyh.ttf',
    r'C:\Windows\Fonts\simhei.ttf',
    r'C:\Windows\Fonts\simsun.ttc',
    '/System/Library/Fonts/PingFang.ttc',
    '/System/Library/Fonts/STHeiti Light.ttc',
  ];

  /// 兜底下载源(AOSP pie-release 分支,文件约 4.6MB)。
  static const String downloadUrl =
      'https://raw.githubusercontent.com/aosp-mirror/platform_frameworks_base/pie-release/data/fonts/DroidSansFallbackFull.ttf';

  final List<String> extraCandidates;

  /// 下载字体缓存目录(为空则不联网)。
  final String? dataDir;

  /// 全局代理/UA(与 EhClient 同栈,否则配置了代理的联网下载失败)。
  final String? proxy;
  final String? userAgent;
  final bool allowDownload;

  static File _bundledFont(String dir) =>
      File(p.join(dir, 'fonts', 'DroidSansFallback-bundled.ttf'));

  /// Make the Flutter asset available to pure Dart pack isolates. Atomic
  /// installation keeps simultaneous launches and interrupted writes safe.
  static Future<void> installBundledFont(
      String dataDir, Future<List<int>> Function() load, {bool gzipEncoded = false}) async {
    final file = _bundledFont(dataDir);
    if (await file.exists()) return;
    await _cacheFont(file.path, await load(), gzipEncoded: gzipEncoded);
  }

  /// CBDT/CBLC 位图字体由 pdf 包作为内嵌彩色图片绘制。
  /// 不使用 Apple/Windows 的其他彩色字体格式（pdf 不支持）。
  static const emojiCandidates = [
    '/system/fonts/NotoColorEmoji.ttf',
    '/usr/share/fonts/truetype/noto/NotoColorEmoji.ttf',
    '/usr/share/fonts/noto/NotoColorEmoji.ttf',
    '/usr/share/fonts/google-noto-emoji/NotoColorEmoji.ttf',
  ];

  static const emojiDownloadUrl =
      'https://raw.githubusercontent.com/googlefonts/noto-emoji/v2.047/fonts/NotoColorEmoji.ttf';

  Future<CoverEmojiFont?> resolveEmoji() async {
    for (final path in emojiCandidates) {
      final font = await _tryLoadEmoji(path);
      if (font != null) return font;
    }
    if (dataDir == null) return null;
    final target = p.join(dataDir!, 'fonts', 'NotoColorEmoji.ttf');
    final cached = await _tryLoadEmoji(target);
    if (cached != null) return cached;
    if (!allowDownload) return null;
    try {
      final dio = EhClient.buildDio(proxy: proxy, userAgent: userAgent);
      try {
        final response = await dio.get<List<int>>(
          emojiDownloadUrl,
          options: Options(responseType: ResponseType.bytes),
        );
        final bytes = Uint8List.fromList(response.data!);
        final font = CoverEmojiFont(ByteData.sublistView(bytes));
        await _cacheFont(target, bytes);
        return font;
      } finally {
        dio.close(force: true);
      }
    } catch (_) {
      return null;
    }
  }

  Future<CoverEmojiFont?> _tryLoadEmoji(String path) async {
    try {
      return CoverEmojiFont(
          ByteData.sublistView(await File(path).readAsBytes()));
    } catch (_) {
      return null;
    }
  }

  /// 解析一个可用的 CJK 字体;全部失败返回 null(调用方应降级为无封面)。
  Future<pw.Font?> resolve({String? configured}) async {
    final candidates = <String>[
      if (configured != null && configured.isNotEmpty) configured,
      ...systemCandidates,
      ...extraCandidates,
    ];
    for (final c in candidates) {
      final font = await _tryLoad(c);
      if (font != null) return font;
    }
    if (dataDir != null) {
      final target = p.join(dataDir!, 'fonts', 'DroidSansFallbackFull.ttf');
      var font = await _tryLoad(target);
      if (font != null) return font;
      font = await _tryLoad(_bundledFont(dataDir!).path);
      if (font != null || !allowDownload) return font;
      try {
        final dio = EhClient.buildDio(proxy: proxy, userAgent: userAgent);
        try {
          final resp = await dio.get<Uint8List>(downloadUrl,
              options: Options(responseType: ResponseType.bytes));
          final bytes = resp.data!;
          font = _parseFont(bytes);
          await _cacheFont(target, bytes);
          return font;
        } finally {
          dio.close(force: true);
        }
      } catch (_) {
        // 联网失败:留给调用方降级
      }
    }
    return null;
  }

  static Future<void> _cacheFont(String path, List<int> bytes, {bool gzipEncoded = false}) async {
    final parent = File(path).parent;
    await parent.create(recursive: true);
    final staging = await parent.createTemp('.eh2pdf-font-');
    try {
      final file = File(p.join(staging.path, 'font'));
      if (gzipEncoded) {
        final packed = bytes is Uint8List ? bytes : Uint8List.fromList(bytes);
        final transfer = TransferableTypedData.fromList([packed]);
        await _unpackFont(transfer, file.path);
      } else {
        await file.writeAsBytes(bytes, flush: true);
      }
      await file.rename(path);
    } finally {
      await staging.delete(recursive: true);
    }
  }

  static Future<void> _unpackFont(TransferableTypedData input, String output) =>
      Isolate.run(() => extractNativeGzip(input.materialize().asUint8List(),
        isPath: false, stagedOutput: output, maxTotalBytes: 64 << 20));

  pw.Font _parseFont(Uint8List bytes) {
    // Font.ttf 延迟解析；提前筛掉不支持的 TTC、CFF 和损坏的候选文件，
    // 避免正文全部处理完才在绘制封面时失败。
    final data = ByteData.sublistView(bytes);
    final parser = TtfParser(data);
    if (!parser.tableOffsets.containsKey('glyf') ||
        !parser.tableOffsets.containsKey('loca') ||
        parser.unitsPerEm <= 0) {
      throw const FormatException('需要 TrueType 轮廓字体');
    }
    return pw.Font.ttf(data);
  }

  Future<pw.Font?> _tryLoad(String path) async {
    try {
      final file = File(path);
      if (!file.existsSync()) return null;
      final bytes = await file.readAsBytes();
      return _parseFont(bytes);
    } catch (_) {
      return null;
    }
  }
}
