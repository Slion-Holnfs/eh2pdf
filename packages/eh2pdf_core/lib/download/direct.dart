/// 直下图廊:画廊页枚举 → 图页解析(移植自 JHenTai:原图链接/哈希/509 检测)→
/// 逐图限速下载(.part 续传)→ 下载字节错误页识别(EHImageExceptionMatcher)。
library;

import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:path/path.dart' as p;

import '../client/eh.dart';
import '../client/retry.dart';
import '../exceptions.dart';
import '../magic.dart';
import '../models.dart';
import '../parser.dart';
import 'error_page.dart';

class DirectDownloader {
  DirectDownloader({
    required this.client,
    this.concurrency = 2,
    this.retries = 5, // 与 JHenTai _maxRetryTimes 一致
    this.pageDelayMs = 800,
  });

  final EhClient client;

  /// 图片下载并发路数(单 isolate 内 async 并发)。
  final int concurrency;
  final int retries;

  /// 每张图页之间的随机延迟基数(ms),防风控。
  final int pageDelayMs;

  final Random _rand = Random();

  /// 统一走 client 的 dio:代理/域名前置/超时/拦截器与页面请求一致。
  Dio get _dio => client.dio;

  /// 收集全部图页链接(跨画廊分页)。
  Future<List<(String, int)>> collectImagePages(
      ParsedUrl u, GalleryMeta meta) async {
    final all = <(String, int)>[];
    final seen = <int>{};
    var page = 0;
    while (true) {
      final html = await client.galleryPageHtml(u, meta.token, page: page);
      final links =
          client.extractImagePageLinks(html_parser.parse(html), u.gid);
      var added = 0;
      for (final (path, n) in links) {
        if (seen.add(n)) {
          all.add((path, n));
          added++;
        }
      }
      if (added == 0) break; // 空页 → 枚举结束
      if (meta.filecount != null && seen.length >= meta.filecount!) break;
      page++;
      if (page > 2000) break; // 防御性上限
    }
    return all;
  }

  /// 解析图页:显示图/原图链接/哈希(509 配额页抛 EHParseException)。
  /// 抓取按 JHenTai 惯例重试 5 次(仅瞬态网络错误)。
  Future<ImagePageInfo> extractImagePage(String pagePath) async {
    final html = await retry(
      () => client.imagePageHtml(pagePath),
      maxAttempts: 5,
      retryIf: EhClient.isTransientError,
    );
    return client.extractImagePage(html);
  }

  /// 下载全部图片到 cacheRoot/{gid}/,返回按页码排序的文件路径列表。
  Future<List<String>> downloadAll(
    ParsedUrl u,
    GalleryMeta meta,
    String cacheRoot, {
    void Function(int done, int total)? onProgress,
  }) async {
    final pages = await collectImagePages(u, meta);
    if (pages.isEmpty) throw StateError('未在画廊页中找到任何图片');
    pages.sort((a, b) => a.$2.compareTo(b.$2));
    final dir = Directory(p.join(cacheRoot, '${meta.gid}'));
    await dir.create(recursive: true);

    final queue = Queue<int>.from(List.generate(pages.length, (i) => i));
    var done = 0;
    var total = pages.length;

    Future<void> worker() async {
      while (queue.isNotEmpty) {
        final i = queue.removeFirst();
        final (pagePath, n) = pages[i];
        await _downloadOne(pagePath, dir.path, n);
        done++;
        onProgress?.call(done, total);
        if (queue.isNotEmpty) {
          await Future<void>.delayed(Duration(
              milliseconds: pageDelayMs ~/ 2 + _rand.nextInt(pageDelayMs)));
        }
      }
    }

    await Future.wait(List.generate(concurrency, (_) => worker()));

    final out = <String>[];
    for (final (_, n) in pages) {
      for (final ext in const ['jpg', 'png', 'gif', 'webp']) {
        final f = File(p.join(dir.path, '${n.toString().padLeft(3, '0')}.$ext'));
        if (f.existsSync()) {
          out.add(f.path);
          break;
        }
      }
    }
    if (out.length != pages.length) {
      throw StateError('下载不完整: ${out.length}/${pages.length}');
    }
    return out;
  }

  Future<void> _downloadOne(String pagePath, String dir, int n) async {
    // 已完成(任一扩展名存在)→ 跳过,实现断点续传。
    for (final ext in const ['jpg', 'png', 'gif', 'webp']) {
      if (File(p.join(dir, '${n.toString().padLeft(3, '0')}.$ext')).existsSync()) {
        return;
      }
    }

    final info = await extractImagePage(pagePath);
    final part = p.join(dir, '${n.toString().padLeft(3, '0')}.part');
    var candidates = <String>[
      // 原图优先(#i6 原图锚点),缺省回退 #img 显示图
      if (info.originalUrl != null) info.originalUrl!,
      info.url,
    ];
    var lastError = <Object?>[];
    for (var attempt = 0; attempt < retries; attempt++) {
      try {
        await _dio.download(
          candidates.first,
          part,
          options: Options(headers: client.session.headers()),
        );
        final bytes = await File(part).readAsBytes();
        if (isImageMagic(bytes)) {
          final ext = detectImageExt(bytes);
          final dest = p.join(dir, '${n.toString().padLeft(3, '0')}.$ext');
          await File(part).rename(dest);
          return;
        }
        // 非图片内容 → 按 JHenTai 规则识别错误页
        final err = EHImageExceptionMatcher.match(_bytesAsText(bytes));
        // GP 不足(高峰/老图廊)且存在显示图回退 → 降级下载重采样图
        if ((err.type == EHImageExceptionType.peakHours ||
                err.type == EHImageExceptionType.oldGallery) &&
            candidates.length > 1) {
          candidates = candidates.sublist(1);
          continue;
        }
        throw err;
      } on EHImageException {
        rethrow; // 类型化错误直接上抛,不进入盲重试
      } on EHParseException {
        rethrow;
      } catch (e) {
        lastError.add(e);
        await Future<void>.delayed(Duration(seconds: 2 << attempt)); // 2/4/8/16s
      }
    }
    throw StateError('下载失败($pagePath): $lastError');
  }

  String _bytesAsText(List<int> bytes) {
    try {
      return utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      return String.fromCharCodes(bytes);
    }
  }

}
