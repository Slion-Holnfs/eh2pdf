/// 直下图廊:画廊页枚举 → 图页解析(移植自 JHenTai:原图链接/哈希/509 检测)→
/// 逐图限速下载(.part 续传)→ 下载字节错误页识别(EHImageExceptionMatcher)。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html_parser;
import 'package:path/path.dart' as p;

import '../client/eh.dart';
import '../client/limiter.dart';
import '../client/request_cancellation.dart';
import '../client/retry.dart';
import '../diagnostics.dart';
import '../exceptions.dart';
import '../magic.dart';
import '../models.dart';
import '../parser.dart';
import 'archive_http.dart';
import 'error_page.dart';
import 'interrupt.dart';
import 'manifest.dart';
import '../client/url_policy.dart';

/// 单页处理结果:复用缓存(已计入起始进度)还是新完成。
enum PageOutcome { reused, completed }

/// 清单条目能否用于当前图片尺寸。
///
/// 旧清单没有 [ManifestPage.size]，无法区分尺寸，因此不再复用；新清单按
/// 请求尺寸严格匹配，避免把 original 标记成 resample（或反之）。
bool isManifestEntryCompatible(ManifestPage entry, String imageSize) =>
    (entry.requestedSize ?? entry.size) == imageSize;

/// 按所选图片尺寸生成下载候选(移植 JHenTai 语义:图页 #img 显示图即
/// 大图的 1280px 重采样,「Download original」为 fullimg 原图链接)。
///  - resample(默认):下载 JHenTai 默认获取的显示图,字节与 /r/<sha1>
///    重采样令牌一致;
///  - original:优先原图,过大/高峰画廊回退重采样图。
List<({String url, String? hash})> pickDownloadCandidates(
    ImagePageInfo info, String imageSize) {
  if (imageSize == 'original') {
    return [
      if (info.originalUrl != null)
        (url: info.originalUrl!, hash: info.originalHash),
      (url: info.url, hash: info.resampleHash),
    ];
  }
  return [(url: info.url, hash: info.resampleHash)];
}

class DirectDownloader {
  DirectDownloader({
    required this.client,
    this.concurrency = 2,
    this.retries = 5, // 与 JHenTai _maxRetryTimes 一致
    this.pageDelayMs = 800,
    this.pageDelayMinMs,
    this.pageDelayMaxMs,
    this.imageSize = 'resample',
    this.cancelToken,
  });

  final EhClient client;

  /// 图片下载并发路数(单 isolate 内 async 并发)。
  final int concurrency;
  final int retries;

  /// 下载图片尺寸:resample(默认,1280x 重采样)| original(原图)。
  final String imageSize;

  /// 每张图页之间的随机延迟基数(ms),防风控。
  final int pageDelayMs;
  final int? pageDelayMinMs;
  final int? pageDelayMaxMs;

  /// 任务级取消令牌:取消/暂停时 coordinator 取消它 → 在途图片请求立即中止,
  /// .part 断点保留(参考 JHenTai cancelToken 语义)。
  final CancelToken? cancelToken;

  final Random _rand = Random();
  late final RateLimiter? _pageFetchLimiter = _buildPageFetchLimiter();

  /// 统一走 client 的 dio:代理/域名前置/超时/拦截器与页面请求一致。
  Dio get _dio => client.dio;

  ({int min, int max}) _pageDelayBounds() {
    final minMs = (pageDelayMinMs ?? pageDelayMs ~/ 2)
        .clamp(0, Duration.millisecondsPerHour);
    final maxMs = (pageDelayMaxMs ?? pageDelayMs)
        .clamp(minMs, Duration.millisecondsPerHour);
    return (min: minMs, max: maxMs);
  }

  RateLimiter? _buildPageFetchLimiter() {
    final bounds = _pageDelayBounds();
    if (bounds.max <= 0) return null;
    // 仅对并发 /s/ 图页解析做轻量错峰（上限 80ms），避免瞬时脉冲同时
    // 保证多路并发图片真正同时下载（此前走账号 3s 串行限速器导致直下多线程失效）。
    final staggerMs = min(bounds.min > 0 ? bounds.min : bounds.max, 80);
    if (staggerMs <= 0) return null;
    return RateLimiter(
      minInterval: Duration(milliseconds: staggerMs),
      jitter: 0.2,
    );
  }

  /// 收集全部图页链接(跨画廊分页)。
  Future<List<(String, int)>> collectImagePages(
    ParsedUrl u,
    GalleryMeta meta, {
    CancelToken? requestToken,
  }) async {
    final token = requestToken ?? cancelToken;
    final all = <(String, int)>[];
    final seen = <int>{};
    var page = 0;
    final bounds = _pageDelayBounds();
    final galleryStepDelay = bounds.max <= 0
        ? Duration.zero
        : Duration(
            milliseconds: min(bounds.min > 0 ? bounds.min : bounds.max, 300),
          );
    while (true) {
      if (token?.isCancelled ?? false) throw const DownloadInterrupt();
      if (page > 0 && galleryStepDelay > Duration.zero) {
        await _wait(galleryStepDelay, requestToken: token);
      }
      final String html;
      try {
        html = await retry(
          () => client.galleryPageHtml(
            u,
            meta.token,
            page: page,
            cancelToken: token,
            throttled: false,
          ),
          maxAttempts: retries.clamp(1, 5),
          retryIf: EhClient.isTransientError,
          cancelToken: token,
        );
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) throw const DownloadInterrupt();
        rethrow;
      }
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
    final expected = meta.filecount;
    if (expected != null &&
        expected > 0 &&
        (seen.length != expected || seen.any((n) => n < 1 || n > expected))) {
      throw StateError('图页枚举不完整：应有 $expected 页，实际找到 ${seen.length} 页');
    }
    return all;
  }

  /// 解析图页:显示图/原图链接/哈希(509 配额页抛 EHParseException)。
  /// 抓取按 JHenTai 惯例重试 5 次(仅瞬态网络错误)。
  Future<ImagePageInfo> extractImagePage(
    String pagePath, {
    String? reloadKey,
    CancelToken? requestToken,
  }) async {
    final token = requestToken ?? cancelToken;
    if (token?.isCancelled ?? false) throw const DownloadInterrupt();
    try {
      await _pageFetchLimiter?.acquire(cancelToken: token);
      final html = await retry(
        () => client.imagePageHtml(
          pagePath,
          reloadKey: reloadKey,
          cancelToken: token,
          throttled: false,
        ),
        maxAttempts: 5,
        retryIf: EhClient.isTransientError,
        cancelToken: token,
      );
      return client.extractImagePage(html);
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) throw const DownloadInterrupt();
      rethrow;
    }
  }

  /// 下载全部图片到 cacheRoot/{gid}/,返回按页码排序的文件路径列表。
  ///
  /// 哈希校验 + 增量复用(等价于 JHenTai 的"图片哈希服务端校验",但纯本地):
  ///  - 原图下载后用图页 /r/<sha1> 校验字节(SHA-1 内容寻址);
  ///  - 每页写入 {gid}/manifest.json;再次转换时清单命中且文件 sha1
  ///    一致 → 直接复用缓存文件,不发任何请求。
  ///
  /// 断点进度:起始 done 取 manifest 已完成页数(暂停/恢复、应用重启后
  /// 进度不再归零),复用页不重复计数,新完成页继续累加。
  Future<List<String>> downloadAll(
    ParsedUrl u,
    GalleryMeta meta,
    String cacheRoot, {
    String? imageSize,
    void Function(int done, int total)? onProgress,
    void Function(int received)? onBytes,
    CancelToken? cancelToken,
  }) async {
    final effectiveCancel = cancelToken ?? this.cancelToken;
    if (effectiveCancel?.isCancelled ?? false) throw const DownloadInterrupt();
    final size = imageSize ?? this.imageSize;
    final groupToken = CancelToken();
    var finished = false;
    effectiveCancel?.whenCancel.then((_) {
      if (!finished && !groupToken.isCancelled) {
        groupToken.cancel('cancelled');
      }
    });
    final pages =
        await collectImagePages(u, meta, requestToken: groupToken);
    if (pages.isEmpty) throw StateError('未在画廊页中找到任何图片');
    pages.sort((a, b) => a.$2.compareTo(b.$2));
    final dir = Directory(p.join(cacheRoot, '${meta.gid}'));
    await dir.create(recursive: true);
    final manifest =
        GalleryManifest.load(cacheRoot, meta.gid, token: meta.token);

    final queue = Queue<int>.from(List.generate(pages.length, (i) => i));
    final pageUrls = {for (final (path, n) in pages) n: path};
    final counted = manifest.pages.entries
        .where((entry) =>
            pageUrls[entry.key] == entry.value.url &&
            isManifestEntryCompatible(entry.value, size))
        .map((entry) => entry.key)
        .toSet();
    final total = pages.length;
    final bounds = _pageDelayBounds();
    var fatal = false;
    var received = 0;
    var manifestDirty = false;
    var lastManifestSave = DateTime.fromMillisecondsSinceEpoch(0);
    ({Object error, StackTrace stack})? firstError;

    void markManifestDirty() {
      manifestDirty = true;
      final now = DateTime.now();
      if (now.difference(lastManifestSave) >= const Duration(seconds: 1)) {
        manifest.save(cacheRoot);
        manifestDirty = false;
        lastManifestSave = now;
      }
    }

    // 立即汇报断点进度(UI 进度条在恢复时从既有进度继续)
    onProgress?.call(counted.length, total);

    // 单页处理结果:复用缓存(已计入起始进度)还是新完成。
    Future<void> worker() async {
      while (queue.isNotEmpty && !fatal && !groupToken.isCancelled) {
        final i = queue.removeFirst();
        final (pagePath, n) = pages[i];
        final pageStarted = DateTime.now();
        final PageOutcome outcome;
        try {
          outcome = await _downloadOne(
            pagePath,
            dir.path,
            n,
            manifest,
            imageSize: size,
            requestToken: groupToken,
            onPageDone: markManifestDirty,
            onChunk: (bytes) {
              received += bytes;
              onBytes?.call(received);
            },
          );
          if (counted.add(n)) {
            onProgress?.call(counted.length, total);
          }
        } catch (e, st) {
          // 一个 worker 遭遇不可恢复错误或取消信号 → 立即取消同组令牌，
          // 终止其余 worker 的在途请求和等待，并保留首个触发错误。
          firstError ??= (error: e, stack: st);
          fatal = true;
          if (!groupToken.isCancelled) groupToken.cancel('worker failed');
          return;
        }
        if (outcome == PageOutcome.completed &&
            queue.isNotEmpty &&
            !fatal &&
            !groupToken.isCancelled &&
            bounds.max > 0) {
          final span = max(1, bounds.max - bounds.min + 1);
          final targetMs = bounds.min + _rand.nextInt(span);
          final elapsedMs = DateTime.now().difference(pageStarted).inMilliseconds;
          final remainingMs = targetMs - elapsedMs;
          if (remainingMs > 0) {
            try {
              await _wait(
                Duration(milliseconds: remainingMs),
                requestToken: groupToken,
              );
            } catch (e, st) {
              firstError ??= (error: e, stack: st);
              fatal = true;
              if (!groupToken.isCancelled) groupToken.cancel('wait cancelled');
              return;
            }
          }
        }
      }
    }

    final workerCount = min(concurrency.clamp(1, 16), pages.length);
    try {
      await Future.wait(List.generate(workerCount, (_) => worker()));
    } finally {
      finished = true;
      if (manifestDirty) {
        manifest.save(cacheRoot);
        manifestDirty = false;
      }
    }
    final err = firstError;
    if (err != null) {
      Error.throwWithStackTrace(err.error, err.stack);
    }
    if (effectiveCancel?.isCancelled ?? false) throw const DownloadInterrupt();
    manifest.save(cacheRoot);

    final out = <String>[];
    for (final (_, n) in pages) {
      // 以清单记录为唯一输出来源，不能再按扩展名顺序扫描。尺寸切换时
      // 旧 original.jpg 与新 resample.webp 可能短暂共存，扫描会误选旧原图。
      final entry = manifest.pages[n];
      if (entry != null &&
          entry.file != null &&
          isManifestEntryCompatible(entry, size)) {
        final f = File(p.join(dir.path, entry.file!));
        if (f.existsSync()) out.add(f.path);
      }
    }
    if (out.length != pages.length) {
      throw StateError('下载不完整: ${out.length}/${pages.length}');
    }
    return out;
  }

  Future<PageOutcome> _downloadOne(
    String pagePath,
    String dir,
    int n,
    GalleryManifest manifest, {
    required String imageSize,
    CancelToken? requestToken,
    required void Function() onPageDone,
    void Function(int bytes)? onChunk,
  }) async {
    final token = requestToken ?? cancelToken;
    if (token?.isCancelled ?? false) throw const DownloadInterrupt();
    // 1. 清单命中:文件存在且 sha1 一致 → 复用,不发请求(增量更新)。
    // 尺寸不一致(如从原图改为重采样)时不命中,按当前尺寸重新下载。
    final entry = manifest.pages[n];
    if (entry != null &&
        entry.file != null &&
        entry.url == pagePath &&
        isManifestEntryCompatible(entry, imageSize)) {
      final f = File(p.join(dir, entry.file!));
      if (await f.exists() && await _fileDigest(f) == entry.sha1) {
        return PageOutcome.reused;
      }
    }

    // 没有尺寸清单的旧缓存无法判断是原图还是重采样，必须重新下载，不能
    // 根据当前选择给旧文件补标签，否则会造成“选择重采样却拿到原图”。

    // 3. 图页解析 → 按所选尺寸下载(默认重采样 1280x;原图失败时
    //    GP/高峰画廊自动回退重采样,见下方降级分支)
    var info = await extractImagePage(pagePath, requestToken: token);
    final part = p.join(dir, '${n.toString().padLeft(3, '0')}.part');
    var candidates = pickDownloadCandidates(info, imageSize);
    final lastError = <Object>[];
    StackTrace? lastStack;
    for (var attempt = 0; attempt < retries; attempt++) {
      try {
        final cand = candidates.first;
        final candUri = Uri.tryParse(cand.url);
        if (candUri == null || !isAllowedImageUri(candUri)) {
          throw StateError('图片 URL 不在 HTTPS 图片服务白名单内: ${cand.url}');
        }
        final streamedDigest = await _downloadWithResume(
          candUri,
          part,
          client.session.headers(),
          requestToken: token,
          onChunk: onChunk,
        );
        final partFile = File(part);
        final input = await partFile.open();
        final Uint8List header;
        try {
          header = await input.read(8192);
        } finally {
          await input.close();
        }
        if (!isImageMagic(header)) {
          // 非图片内容 → 按 JHenTai 规则识别错误页
          final err = EHImageExceptionMatcher.match(_bytesAsText(header));
          // GP 不足(高峰/老图廊)且存在显示图回退 → 降级下载重采样图
          // (原图模式才可能有多候选;重采样模式本身即回退终点)
          await File(part).delete();
          if ((err.type == EHImageExceptionType.peakHours ||
                  err.type == EHImageExceptionType.oldGallery) &&
              candidates.length > 1) {
            candidates.removeAt(0);
            attempt = -1; // 新候选从零计算网络重试次数。
            continue;
          }
          throw err;
        }
        // 原图哈希校验(/r/<sha1> 内容寻址):不符 = 损坏或被替换
        final expected = cand.hash;
        final digest = streamedDigest ?? await _fileDigest(partFile);
        if (expected != null && digest != expected) {
          await File(part).delete();
          throw EHImageException(
            type: EHImageExceptionType.serverError,
            message: '图片哈希校验失败:下载内容与站点寻址 SHA-1 不一致(文件可能损坏或被替换)',
            operation: EHImageExceptionAfterOperation.reParse,
          );
        }
        final ext = detectImageExt(header);
        final stem = n.toString().padLeft(3, '0');
        final dest = p.join(dir, '$stem.$ext');
        // 清理同页旧尺寸/旧格式。最终输出虽以清单为准，移除旧文件还能
        // 避免 CBZ、人工浏览缓存目录及旧版本客户端误取错误尺寸。
        await partFile.rename(dest);
        for (final oldExt in const [
          'jpg',
          'png',
          'gif',
          'webp',
          'avif',
          'bmp',
          'tiff'
        ]) {
          final old = File(p.join(dir, '$stem.$oldExt'));
          if (old.path != dest && old.existsSync()) await old.delete();
        }
        final actualSize =
            cand.url == info.originalUrl ? 'original' : 'resample';
        manifest.pages[n] = ManifestPage(
          page: n,
          sha1: digest,
          file: p.basename(dest),
          fshash: info.originalHash,
          size: actualSize,
          requestedSize: imageSize,
          url: pagePath,
        );
        onPageDone();
        return PageOutcome.completed;
      } on EHImageException catch (err, st) {
        if (err.operation == EHImageExceptionAfterOperation.reParse &&
            attempt + 1 < retries) {
          Diagnostics.log(
            'warning',
            'download/direct',
            '第 $n 页节点异常，重新解析切换节点 (${attempt + 2}/$retries)',
            error: err,
            stackTrace: st,
          );
          await _wait(_retryDelay(attempt), requestToken: token);
          info = await extractImagePage(
            pagePath,
            reloadKey: info.reloadKey,
            requestToken: token,
          );
          candidates = pickDownloadCandidates(info, imageSize);
          final partFile = File(part);
          if (await partFile.exists()) await partFile.delete();
          continue;
        }
        rethrow; // 不可恢复类型化错误直接上抛,不进入盲重试
      } on EHParseException {
        rethrow;
      } on DownloadInterrupt {
        rethrow; // 取消/暂停:立即中止,不重试
      } catch (e, st) {
        if (e is DioException) {
          if (e.type == DioExceptionType.cancel) {
            throw const DownloadInterrupt();
          }
          if (!EhClient.isTransientError(e)) rethrow;
        }
        lastError.add(e);
        lastStack = st;
        if (attempt + 1 < retries) {
          Diagnostics.log(
              'warning', 'download/direct', '第 $n 页重试 ${attempt + 2}/$retries',
              error: e, stackTrace: st);
          await _wait(_retryDelay(attempt), requestToken: token);
          final partFile = File(part);
          final hasPart =
              await partFile.exists() && await partFile.length() > 0;
          if (info.reloadKey != null &&
              info.reloadKey!.isNotEmpty &&
              (!hasPart || attempt >= 1)) {
            try {
              final previousUrl = candidates.first.url;
              final reloaded = await extractImagePage(
                pagePath,
                reloadKey: info.reloadKey,
                requestToken: token,
              );
              info = reloaded;
              candidates = pickDownloadCandidates(info, imageSize);
              if (candidates.first.url != previousUrl &&
                  await partFile.exists()) {
                await partFile.delete();
              }
            } on DownloadInterrupt {
              rethrow;
            } catch (_) {
              // 节点重解析失败时沿用旧候选继续重试
            }
          }
        }
      }
    }
    final tls = lastError.any((e) =>
        e is HandshakeException ||
        e is DioException && e.error is HandshakeException);
    final message = tls
        ? 'TLS 握手被远端中断，已自动重试 $retries 次；下载分片已保留，可稍后继续或降低直下并发数'
        : '第 $n 页下载失败：${lastError.map(diagnosticError).join(' / ')}';
    Error.throwWithStackTrace(
        StateError(message), lastStack ?? StackTrace.current);
  }

  Duration _retryDelay(int attempt) {
    final exponentialMs = min(30000, 1000 * (1 << attempt));
    return Duration(milliseconds: exponentialMs + _rand.nextInt(750));
  }

  Future<void> _wait(Duration delay, {CancelToken? requestToken}) {
    final token = requestToken ?? cancelToken;
    if (delay <= Duration.zero && token?.isCancelled != true) {
      return Future<void>.value();
    }
    if (token?.isCancelled ?? false) {
      return Future<void>.error(const DownloadInterrupt());
    }
    return withRequestCancellation(token, (request) async {
      final done = Completer<void>();
      final timer = Timer(delay, () {
        if (!done.isCompleted) done.complete();
      });
      try {
        await Future.any<void>([
          done.future,
          if (request != null)
            request.whenCancel.then<void>((_) => throw const DownloadInterrupt()),
        ]);
      } finally {
        timer.cancel();
      }
    });
  }

  Future<String> _fileDigest(File file) async =>
      (await sha1.bind(file.openRead()).single).toString();

  String _bytesAsText(List<int> bytes) {
    try {
      return utf8.decode(bytes, allowMalformed: true);
    } catch (_) {
      return String.fromCharCodes(bytes);
    }
  }

  /// 手动跟随图片重定向并支持 Range 续传。
  ///
  /// Dio.download 默认以覆盖模式写文件且 deleteOnError=true，暂停/崩溃后
  /// 的 .part 因此既没有真正续传，也会在瞬态错误时丢失。这里改为流式写入，
  /// 仅在服务器确认 206 时追加；服务器忽略 Range 返回 200 时安全重写。
  Future<String?> _downloadWithResume(
      Uri initial, String part, Map<String, String> baseHeaders,
      {CancelToken? requestToken, void Function(int bytes)? onChunk}) async {
    final token = requestToken ?? cancelToken;
    var current = initial;
    var offset = File(part).existsSync() ? File(part).lengthSync() : 0;
    var restarted = false;
    for (var hop = 0; hop < 6; hop++) {
      if (token?.isCancelled ?? false) throw const DownloadInterrupt();
      if (!isAllowedImageUri(current)) {
        throw StateError('图片重定向目标不在白名单内: $current');
      }
      final headers = {...baseHeaders};
      if (!isAllowedEhSiteUri(current)) headers.remove('Cookie');
      if (offset > 0) headers['Range'] = 'bytes=$offset-';
      // 图片 CDN 传输由图片 worker 数限制，使用独立请求级取消避免误取消整组任务。
      final Response<ResponseBody> response;
      try {
        response = await archiveGet(
          _dio,
          current.toString(),
          options: Options(
            headers: headers,
            responseType: ResponseType.stream,
            followRedirects: false,
            validateStatus: (s) =>
                s != null && ((s >= 200 && s < 400) || s == 416),
          ),
          cancelToken: token,
        );
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) throw const DownloadInterrupt();
        rethrow;
      }
      final status = response.statusCode ?? 0;
      if (status >= 300 && status < 400) {
        final location = response.headers.value('location');
        final body = response.data;
        if (body == null) throw StateError('图片重定向响应为空');
        await _drain(body);
        if (location == null || location.isEmpty) {
          throw StateError('图片响应缺少重定向地址');
        }
        current = current.resolve(location);
        continue;
      }
      if (status == 416 && offset > 0 && !restarted) {
        if (response.data != null) await _drain(response.data!);
        await File(part).writeAsBytes(const [], flush: true);
        offset = 0;
        restarted = true;
        current = initial;
        continue;
      }
      if (status < 200 || status >= 300) {
        final body = response.data;
        if (body != null) await _drain(body);
        throw StateError('图片下载 HTTP $status');
      }
      final isPartial = status == 206;
      int? rangeEnd;
      int? rangeTotal;
      if (isPartial) {
        final match = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+)$')
            .firstMatch(response.headers.value('content-range') ?? '');
        if (match != null) {
          rangeEnd = int.tryParse(match.group(2)!);
          rangeTotal = int.tryParse(match.group(3)!);
        }
        if (match == null ||
            int.tryParse(match.group(1)!) != offset ||
            rangeEnd == null ||
            rangeTotal == null ||
            rangeEnd < offset ||
            rangeEnd >= rangeTotal ||
            rangeTotal > _maxImageBytes) {
          if (response.data != null) await _drain(response.data!);
          throw StateError('图片续传响应的 Content-Range 与本地分片不一致');
        }
      }
      if (offset > 0 && status == 200) {
        await File(part).writeAsBytes(const [], flush: true);
        offset = 0;
      } else if (offset > 0 && !isPartial) {
        final body = response.data;
        if (body != null) await _drain(body);
        throw StateError('图片续传响应未返回 206');
      }
      final body = response.data;
      if (body == null) throw StateError('图片响应为空');
      final declared = body.contentLength;
      if (declared >= 0 && offset + declared > _maxImageBytes) {
        await _drain(body);
        throw StateError('图片超过安全大小上限');
      }
      final sink = File(part)
          .openWrite(mode: offset > 0 ? FileMode.append : FileMode.write);
      var written = offset;
      Digest? digest;
      // The bytes already on disk need a complete verification pass on resume.
      // For a fresh page compute the same SHA-1 while streaming to the file.
      final hasher = offset == 0
          ? sha1.startChunkedConversion(
              ChunkedConversionSink<Digest>.withCallback(
                (result) => digest = result.single,
              ),
            )
          : null;
      try {
        await sink.addStream(
          body.stream.map((chunk) {
            if (token?.isCancelled ?? false) {
              throw const DownloadInterrupt();
            }
            if (rangeEnd != null && written + chunk.length > rangeEnd + 1) {
              throw StateError('图片分段内容超过声明范围');
            }
            written += chunk.length;
            onChunk?.call(chunk.length);
            if (written > _maxImageBytes) {
              throw StateError('图片超过安全大小上限');
            }
            hasher?.add(chunk);
            return chunk;
          }),
        );
      } finally {
        await sink.close();
      }
      if ((rangeTotal != null && written != rangeTotal) ||
          (declared >= 0 && written - offset != declared)) {
        throw StateError('图片下载不完整，已保留断点');
      }
      hasher?.close();
      return digest?.toString();
    }
    throw StateError('图片重定向次数过多: $initial');
  }

  Future<void> _drain(ResponseBody body) async {
    await cancelArchiveBody(body);
  }

  static const int _maxImageBytes = 2 << 30;
}
