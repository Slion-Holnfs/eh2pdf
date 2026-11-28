/// 官方归档(archiver.php)下载:手动跟随重定向 + 流式写 .part + 断点续传。
///
/// 与 AAH/直下通道一致:
///  - 取消/暂停经任务级 CancelToken 立即中止在途请求(DownloadInterrupt),
///    已写入的 .part 保留,下次运行带 Range 续传;
///  - [onBytes] 上报字节进度(任务进度条用)。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html_parser;

import '../client/adaptive_source.dart';
import '../client/limiter.dart';
import '../client/request_cancellation.dart';
import '../client/session.dart';
import '../client/url_policy.dart';
import '../models.dart';
import 'interrupt.dart';
import 'archive_http.dart';
import 'parallel_archive.dart';

class OfficialArchiveException implements Exception {
  OfficialArchiveException(this.message);
  final String message;
  @override
  String toString() => 'OfficialArchiveException: $message';
}

class OfficialArchiver {
  OfficialArchiver({
    Dio? dio,
    Duration connectTimeout = const Duration(seconds: 10),
    Duration receiveTimeout = const Duration(minutes: 2),
    this.preparePollInterval = const Duration(seconds: 1),
    this.maxPrepareAttempts = 120,
  }) : _dio =
           dio ??
           sourceDio(
             connectTimeout: connectTimeout,
             receiveTimeout: receiveTimeout,
           );

  final Dio _dio;
  final Duration preparePollInterval;
  final int maxPrepareAttempts;
  static const int maxArchiveBytes = 2 << 30;

  Options _opts(Map<String, String> headers) => Options(
        headers: headers,
        responseType: ResponseType.stream,
        followRedirects: false,
        // 416 = Range 分片无效(文件变化/分片已完整),交由业务分支处理
        validateStatus: (s) => s != null && (s < 400 || s == 416),
      );

  /// 请求官方归档,成功返回 zip 字节。
  ///
  /// [dltype]:org=原图,res=1280px 重采样。
  /// 注意:可能消耗账号 GP/免费配额(20 GP/MiB,见 ehwiki Archives)。
  /// [partPath] 为断点文件:存在时带 Range 续传(206 追加;200 忽略
  /// Range 时截断重写);成功返回后由调用方决定是否删除。
  /// [cancelToken] 取消 → [DownloadInterrupt](.part 保留);
  /// [onBytes] 上报字节进度。
  Future<Uint8List> download({
    required EhSession session,
    required RateLimiter limiter,
    required int gid,
    required String token,
    required String dltype,
    EhSite site = EhSite.ehentai,
    CancelToken? cancelToken,
    void Function(int received, int? total)? onBytes,
    String? partPath,
    int concurrency = 1,
  }) => readDownloadedArchive(partPath, (part) => downloadToFile(
        session: session,
        limiter: limiter,
        gid: gid,
        token: token,
        dltype: dltype,
        site: site,
        cancelToken: cancelToken,
        onBytes: onBytes,
        part: part,
        concurrency: concurrency,
      ));

  Future<File> downloadToFile({
    required EhSession session,
    required RateLimiter limiter,
    required int gid,
    required String token,
    required String dltype,
    EhSite site = EhSite.ehentai,
    CancelToken? cancelToken,
    void Function(int received, int? total)? onBytes,
    required File part,
    int concurrency = 1,
  }) async {
    final url = 'https://${site.host}/archiver.php?gid=$gid&token=$token';
    final initial = Uri.parse(url);
    if (!isAllowedEhSiteUri(initial)) {
      throw OfficialArchiveException('官方归档地址不在 EH/EX HTTPS 白名单内');
    }
    await part.parent.create(recursive: true);
    // 旧版本可能把 "Locating archive server..." 准备页写进 .part。
    // 这种文件绝不能拿来发 Range，否则新的任务也会被同一缓存持续污染。
    await _discardInvalidPart(part);
    var offset = part.existsSync() ? part.lengthSync() : 0;
    try {
      // 416 或罕见的准备页回流最多重建 3 次；站点自身的归档准备轮询在
      // _locateDownloadUri 内完成，不占用这三次文件续传重试。
      for (var round = 0; round < 3; round++) {
        final downloadUri = await _locateDownloadUri(
          initial: initial,
          session: session,
          limiter: limiter,
          dltype: dltype,
          cancelToken: cancelToken,
        );
        if (concurrency > 1) {
          try {
            return await downloadParallelArchiveToFile(
              dio: _dio,
              initial: downloadUri,
              part: part,
              concurrency: concurrency,
              maxBytes: maxArchiveBytes,
              headersFor: (uri) => _headersFor(session, uri),
              isAllowed: isAllowedImageUri,
              cancelToken: cancelToken,
              onBytes: onBytes,
            );
          } on ParallelArchiveUnsupported {
            // 服务器没有可靠的 HEAD/Range 时回退现有单流续传。
          }
        }
        await restoreArchivePrefix(part);
        offset = await part.exists() ? await part.length() : 0;
        var current = await _get(
          downloadUri,
          _headersFor(session, downloadUri),
          offset,
          cancelToken,
        );
        var currentUri = downloadUri;
        var hops = 0;
        while ((current.statusCode ?? 0) >= 300 &&
            (current.statusCode ?? 0) < 400 &&
            hops < 8) {
          final loc = current.headers.value('location');
          await _drainOrNull(current.data);
          if (loc == null || loc.isEmpty) break;
          final next = currentUri.resolve(loc);
          if (!isAllowedImageUri(next)) {
            throw OfficialArchiveException('官方归档重定向到了非预期地址: $next');
          }
          await limiter.acquire(cancelToken: cancelToken);
          current = await _get(
            next,
            _headersFor(session, next),
            offset,
            cancelToken,
          );
          currentUri = next;
          hops++;
        }
        final status = current.statusCode ?? 0;
        if (status >= 300 && status < 400) {
          throw OfficialArchiveException('官方归档重定向次数过多');
        }

        // 2. 非 2xx/416 分支:错误页(GP 不足等)→ 文本化上抛
        if (status != 200 && status != 206 && status != 416) {
          final bytes = await _readOrEmpty(current.data);
          throw OfficialArchiveException(_extractErrorText(bytes).isEmpty
              ? '官方归档失败(HTTP $status)'
              : _extractErrorText(bytes));
        }
        // 3. 416:Range 分片无效
        if (status == 416 && offset > 0) {
          final cr = current.headers.value('content-range');
          final m = RegExp(r'/(\d+)$').firstMatch(cr ?? '');
          final serverTotal = m == null ? null : int.parse(m.group(1)!);
          await _drainOrNull(current.data);
          if (serverTotal != null && offset == serverTotal) {
            // 分片已完整(恰好等于总大小):直接收尾
            return _finalize(part, offset, onBytes);
          }
          throw const ArchiveResumeException('服务器拒绝已有归档断点（HTTP 416）');
        }
        // 4. 正常 200/206:写入 .part(206 追加;200 全量重写)
        final body = current.data;
        if (body == null) throw OfficialArchiveException('官方归档响应为空');
        if (offset > 0 && status == 200) {
          await _drainOrNull(body);
          throw const ArchiveResumeException('服务器忽略续传 Range（HTTP 200），已阻止从头下载');
        } else if (offset > 0 && status != 206) {
          await _drainOrNull(body);
          throw OfficialArchiveException('官方归档续传响应未返回 206');
        }
        final declared = body.contentLength;
        int? total;
        if (status == 206) {
          final cr = current.headers.value('content-range');
          final m = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+)$').firstMatch(cr ?? '');
          if (m == null ||
              int.parse(m.group(1)!) != offset ||
              int.parse(m.group(2)!) < offset ||
              int.parse(m.group(2)!) >= int.parse(m.group(3)!)) {
            await _drainOrNull(body);
            throw const ArchiveResumeException('续传 Content-Range 与本地断点不一致');
          }
          total = int.parse(m.group(3)!);
        } else {
          total = declared >= 0 ? declared : null;
        }
        if (total != null && total > maxArchiveBytes) {
          await _drainOrNull(body);
          throw OfficialArchiveException('官方归档超过安全大小上限');
        }
        final sink =
            part.openWrite(mode: offset > 0 ? FileMode.append : FileMode.write);
        var written = offset;
        try {
          onBytes?.call(written, total);
          await for (final chunk in body.stream) {
            if (cancelToken?.isCancelled ?? false) {
              throw const DownloadInterrupt();
            }
            written += chunk.length;
            if (written > maxArchiveBytes) {
              throw OfficialArchiveException('官方归档超过安全大小上限');
            }
            sink.add(chunk);
            onBytes?.call(written, total);
          }
        } finally {
          await sink.close();
        }
        if (total != null && total > 0 && written < total) {
          throw OfficialArchiveException('官方归档下载不完整($written/$total)');
        }
        try {
          return _finalize(part, written, onBytes, total: total);
        } on _ArchivePreparing {
          // 不保留 HTML 准备页；重新获取一次可下载地址。
          offset = 0;
          await part.writeAsBytes(const [], flush: true);
          await _cancelableDelay(preparePollInterval, cancelToken);
        }
      }
      throw OfficialArchiveException('官方归档下载失败(Range 重试次数过多)');
    } on DioException catch (error) {
      // 响应头之后的流式取消也要归一为控制信号，不能被自动模式当作换源失败。
      if (error.type == DioExceptionType.cancel)
        throw const DownloadInterrupt();
      rethrow;
    }
  }

  /// 官方站点并不会总是立即 302 到文件：正常流程通常是 POST 后先
  /// 返回准备页，待 `#continue > a` 出现后再打开下载页，并从
  /// `#db > p > a` 取得真正的文件地址。
  Future<Uri> _locateDownloadUri({
    required Uri initial,
    required EhSession session,
    required RateLimiter limiter,
    required String dltype,
    CancelToken? cancelToken,
  }) async {
    for (var attempt = 0; attempt < maxPrepareAttempts; attempt++) {
      if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
      await limiter.acquire(cancelToken: cancelToken);
      final response = await _post(
        initial,
        FormData.fromMap({
          'dltype': dltype,
          'dlcheck': dltype == 'org'
              ? 'Download Original Archive'
              : 'Download Resample Archive',
        }),
        session.headers(),
        cancelToken,
      );
      final status = response.statusCode ?? 0;

      // 兼容站点/测试环境直接重定向到下载文件的路径。
      if (status >= 300 && status < 400) {
        final location = response.headers.value('location');
        await _drainOrNull(response.data);
        if (location == null || location.isEmpty) {
          throw OfficialArchiveException('官方归档重定向缺少地址');
        }
        final uri = initial.resolve(location);
        _ensureAllowedArchiveUri(uri);
        return uri;
      }
      if (status != 200) {
        final bytes = await _readOrEmpty(response.data);
        final text = _extractErrorText(bytes);
        throw OfficialArchiveException(
          text.isEmpty ? '官方归档失败(HTTP $status)' : text,
        );
      }

      final bytes = await _readOrEmpty(response.data);
      final html = utf8.decode(bytes, allowMalformed: true);
      final document = html_parser.parse(html);
      final continuePath =
          document.querySelector('#continue > a')?.attributes['href'];
      if (continuePath == null || continuePath.isEmpty) {
        if (!_isPreparingPage(html)) {
          final text = _extractErrorText(bytes);
          throw OfficialArchiveException(
            text.isEmpty ? '官方归档准备页格式异常' : text,
          );
        }
        await _cancelableDelay(preparePollInterval, cancelToken);
        continue;
      }

      final pageUri = initial.resolve(continuePath);
      if (!isAllowedEhSiteUri(pageUri)) {
        throw OfficialArchiveException('官方归档下载页地址不在 EH/EX HTTPS 白名单内');
      }
      await limiter.acquire(cancelToken: cancelToken);
      final page =
          await _get(pageUri, _headersFor(session, pageUri), 0, cancelToken);
      if (page.statusCode != 200) {
        final pageBytes = await _readOrEmpty(page.data);
        final text = _extractErrorText(pageBytes);
        throw OfficialArchiveException(
          text.isEmpty ? '官方归档下载页失败(HTTP ${page.statusCode})' : text,
        );
      }
      final pageBytes = await _readOrEmpty(page.data);
      final pageHtml = utf8.decode(pageBytes, allowMalformed: true);
      final path = html_parser
          .parse(pageHtml)
          .querySelector('#db > p > a')
          ?.attributes['href'];
      if (path == null || path.isEmpty) {
        if (_isPreparingPage(pageHtml)) {
          await _cancelableDelay(preparePollInterval, cancelToken);
          continue;
        }
        final text = _extractErrorText(pageBytes);
        throw OfficialArchiveException(
          text.isEmpty ? '官方归档下载地址解析失败' : text,
        );
      }
      final rawDownload = pageUri.resolve(path);
      final query = Map<String, String>.from(rawDownload.queryParameters)
        ..remove('autostart')
        ..putIfAbsent('start', () => '1');
      final downloadUri = rawDownload.replace(queryParameters: query);
      _ensureAllowedArchiveUri(downloadUri);
      return downloadUri;
    }
    throw OfficialArchiveException('官方归档准备超时，请稍后重试');
  }

  void _ensureAllowedArchiveUri(Uri uri) {
    if (!isAllowedImageUri(uri)) {
      throw OfficialArchiveException('官方归档地址不在 EH/H@H HTTPS 白名单内: $uri');
    }
  }

  bool _isPreparingPage(String html) =>
      html.contains('Locating archive server') ||
      html.contains('preparing file for download');

  Future<void> _cancelableDelay(Duration delay, CancelToken? token) async {
    if (token == null) {
      await Future<void>.delayed(delay);
      return;
    }
    if (token.isCancelled) throw const DownloadInterrupt();
    await withRequestCancellation(token, (request) async {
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

  Future<void> _discardInvalidPart(File part) async {
    if (!await part.exists()) return;
    final length = await part.length();
    if (length == 0) return;
    final input = await part.open();
    late final List<int> prefix;
    try {
      prefix = await input.read(2);
    } finally {
      await input.close();
    }
    if (prefix.length < 2 || prefix[0] != 0x50 || prefix[1] != 0x4B) {
      await part.writeAsBytes(const [], flush: true);
    }
  }

  File _finalize(
      File part, int written, void Function(int received, int? total)? onBytes,
      {int? total}) {
    onBytes?.call(written, total ?? written);
    if (!hasZipSignature(part)) {
      // A node can return an arbitrarily large error body in place of a ZIP.
      final bytes = archivePrefix(part, 256 * 1024);
      final raw = utf8.decode(bytes, allowMalformed: true);
      if (_isPreparingPage(raw)) throw const _ArchivePreparing();
      final text = _extractErrorText(bytes);
      throw OfficialArchiveException(text.isEmpty ? '官方归档失败(未知原因)' : text);
    }
    return part;
  }

  Future<Response<ResponseBody>> _post(Uri uri, Object data,
      Map<String, String> headers, CancelToken? token) async {
    try {
      return await _dio.post<ResponseBody>(
        uri.toString(),
        data: data,
        options: _opts(headers),
        cancelToken: token,
      );
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) throw const DownloadInterrupt();
      rethrow;
    }
  }

  Future<Response<ResponseBody>> _get(
      Uri uri, Map<String, String> headers, int rangeOffset, CancelToken? token,
      {int? rangeEnd}) async {
    try {
      final response = await archiveGet(
        _dio,
        uri.toString(),
        options: _opts({
          ...headers,
          'Accept-Encoding': 'identity',
          if (rangeOffset > 0) 'Cache-Control': 'no-cache',
          if (rangeOffset > 0) 'Range': 'bytes=$rangeOffset-${rangeEnd ?? ''}',
        }),
        cancelToken: token,
      );
      final length = response.data?.contentLength ?? -1;
      if (rangeOffset > 0 &&
          rangeEnd == null &&
          response.statusCode == 200 &&
          length > rangeOffset) {
        await _drainOrNull(response.data);
        return await _get(uri, headers, rangeOffset, token,
            rangeEnd: length - 1);
      }
      return response;
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) throw const DownloadInterrupt();
      rethrow;
    }
  }

  Map<String, String> _headersFor(EhSession session, Uri uri) {
    final headers = session.headers();
    if (!isEhSiteHost(uri.host)) headers.remove('Cookie');
    return headers;
  }

  Future<Uint8List> _readOrEmpty(ResponseBody? body) async {
    if (body == null) return Uint8List(0);
    if (body.contentLength > maxArchiveBytes) {
      await _drainOrNull(body);
      throw OfficialArchiveException('官方归档超过安全大小上限');
    }
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in body.stream) {
      total += chunk.length;
      if (total > maxArchiveBytes) {
        throw OfficialArchiveException('官方归档超过安全大小上限');
      }
      builder.add(chunk);
    }
    return builder.takeBytes();
  }

  Future<void> _drainOrNull(ResponseBody? body) async {
    await cancelArchiveBody(body);
  }

  String _extractErrorText(dynamic bytes) {
    var raw = '';
    if (bytes is Uint8List) raw = utf8.decode(bytes, allowMalformed: true);
    if (bytes is String) raw = bytes;
    // 去掉标签,压缩空白,取前 200 字符
    final text = raw
        .replaceAll(RegExp(r'<[^>]+>'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    return text.length > 200 ? text.substring(0, 200) : text;
  }
}

class _ArchivePreparing implements Exception {
  const _ArchivePreparing();
}
