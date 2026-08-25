/// CJK 字体解析链:用户指定 → 系统常见路径 → 联网下载兜底(Droid Sans Fallback,
/// TrueType,Apache-2.0)。所有候选逐个试加载(pdf 包只吃 TrueType,失败自动跳过)。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;
import 'package:pdf/widgets.dart' as pw;

import '../client/eh.dart';

class FontResolver {
  FontResolver({
    this.extraCandidates = const [],
    this.dataDir,
    this.proxy,
    this.userAgent,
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
      try {
        final dio = EhClient.buildDio(proxy: proxy, userAgent: userAgent);
        final resp = await dio.get(
          downloadUrl,
          options: Options(responseType: ResponseType.bytes),
        );
        final bytes = resp.data as Uint8List;
        await Directory(p.dirname(target)).create(recursive: true);
        await File(target).writeAsBytes(bytes, flush: true);
        font = await _tryLoad(target);
        if (font != null) return font;
      } catch (_) {
        // 联网失败:留给调用方降级
      }
    }
    return null;
  }

  Future<pw.Font?> _tryLoad(String path) async {
    try {
      final file = File(path);
      if (!file.existsSync()) return null;
      final bytes = await file.readAsBytes();
      return pw.Font.ttf(ByteData.sublistView(bytes));
    } catch (_) {
      return null;
    }
  }
}
