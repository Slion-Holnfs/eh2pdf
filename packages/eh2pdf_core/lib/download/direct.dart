/// 直下图廊:画廊页枚举 → 图页 URL 提取 → 逐图限速下载(.part 续传)。
library;

import 'dart:collection';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:path/path.dart' as p;

import '../client/eh.dart';
import '../magic.dart';
import '../models.dart';
import '../parser.dart';

class DirectDownloader {
  DirectDownloader({
    required this.client,
    this.concurrency = 2,
    this.retries = 3,
    this.pageDelayMs = 800,
  });

  final EhClient client;

  /// 图片下载并发路数(单 isolate 内 async 并发)。
  final int concurrency;
  final int retries;

  /// 每张图页之间的随机延迟基数(ms),防风控。
  final int pageDelayMs;

  final Dio _dio = Dio();
  final Random _rand = Random();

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

  /// 从图页提取原图 URL(<img id="img">)。
  Future<String?> extractImageUrl(String pagePath) async {
    final html = await client.imagePageHtml(pagePath);
    final doc = html_parser.parse(html);
    final img = doc.querySelector('img#img');
    return img?.attributes['src'];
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

    final imgUrl = await extractImageUrl(pagePath);
    if (imgUrl == null || imgUrl.isEmpty) {
      throw StateError('图页中未找到原图: $pagePath');
    }

    final part = p.join(dir, '${n.toString().padLeft(3, '0')}.part');
    Object? lastError;
    for (var attempt = 0; attempt < retries; attempt++) {
      try {
        await _dio.download(
          imgUrl,
          part,
          options: Options(headers: client.session.headers()),
        );
        final ext = detectImageExt(await File(part).readAsBytes());
        final dest = p.join(dir, '${n.toString().padLeft(3, '0')}.$ext');
        await File(part).rename(dest);
        return;
      } catch (e) {
        lastError = e;
        await Future<void>.delayed(Duration(seconds: 2 << attempt)); // 2/4/8s
      }
    }
    throw StateError('下载失败($imgUrl): $lastError');
  }

}
