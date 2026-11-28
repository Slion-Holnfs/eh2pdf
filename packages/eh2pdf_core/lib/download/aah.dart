/// Archive at Home 第三方归档客户端。
/// 文档:https://archive-at-home.org/api/
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../client/adaptive_source.dart';
import '../client/request_cancellation.dart';
import '../client/url_policy.dart';
import '../diagnostics.dart';
import 'interrupt.dart';
import 'archive_http.dart';
import 'parallel_archive.dart';

class AahException implements Exception {
  AahException(this.message);
  final String message;
  @override
  String toString() => 'AahException: $message';
}

/// 余额不足/限流(429)。
class AahRateLimitedException extends AahException {
  AahRateLimitedException() : super('rate limited');
}

/// 密钥无效(401)。
class AahAuthException extends AahException {
  AahAuthException() : super('API Key 无效');
}

/// 归档链接已过期/不存在(404/410)——需要重新解析(force=true)获取新链接,
/// 与 JHenTai `_check410Or404Reason` 语义一致。
class AahArchiveGoneException extends AahException {
  AahArchiveGoneException() : super('归档下载链接已过期(404/410)');
}

class _AahArchivePolicyException extends AahException {
  _AahArchivePolicyException(super.message);
}

class AahParseResult {
  const AahParseResult({
    required this.cached,
    required this.archiveUrl,
    this.gpCost,
  });

  final bool cached;
  final int? gpCost;
  final String archiveUrl;

  String downloadUrl(String dltype) {
    if (dltype == 'org') return archiveUrl;
    if (dltype != 'res') throw ArgumentError.value(dltype, 'dltype');
    final uri = Uri.parse(archiveUrl);
    final segments = uri.pathSegments.toList();
    if (segments.isEmpty || !{'2', '3'}.contains(segments.last)) {
      throw AahException('该节点返回的地址没有重采样归档入口');
    }
    segments[segments.length - 1] = '3';
    final query = Map<String, dynamic>.from(uri.queryParametersAll)
      ..remove('autostart');
    query.putIfAbsent('start', () => '1');
    return uri
        .replace(pathSegments: segments, queryParameters: query)
        .toString();
  }
}

class AahClient {
  AahClient({
    Dio? dio,
    String? proxy,
    String? userAgent,
    Duration connectTimeout = const Duration(seconds: 10),
    Duration receiveTimeout = const Duration(minutes: 2),
  }) : _dio =
           dio ??
           sourceDio(
             connectTimeout: connectTimeout,
             receiveTimeout: receiveTimeout,
             proxy: proxy,
             userAgent: userAgent,
           );

  static const String baseUrl = 'https://api.archive-at-home.org';
  final Dio _dio;
  void close({bool force = false}) => _dio.close(force: force);

  static const int maxArchiveBytes = 2 << 30;

  /// 下载断流重试上限(指数退避 2/4/8/16s);配合 Range 续传避免重复传输。
  static const int _maxDownloadRetries = 4;

  Map<String, String> _headers(String key) => {
        'Authorization': 'Bearer $key',
        'X-Client': 'app/eh2pdf',
        'Accept': 'application/json',
      };

  Options _opts(Map<String, String> headers) => Options(
        headers: headers,
        responseType: ResponseType.plain,
        // API 不跟随重定向:3xx 会被 statusCode != 200 分支捕获,
        // 避免 Authorization: Bearer <key> 随跳转被转发到其他主机
        followRedirects: false,
        validateStatus: (s) => s != null && s < 500,
      );

  /// 解析图廊归档链接;命中 7 天缓存时 cached=true 且不消耗 GP。
  Future<AahParseResult> parse({
    required String key,
    required int galleryId,
    required String galleryKey,
    bool force = false,
    CancelToken? cancelToken,
  }) async {
    if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
    final Response<dynamic> resp;
    try {
      resp = await withRequestCancellation(
        cancelToken,
        (token) => _dio.post(
          '$baseUrl/api/v1/parse',
          data: {
            'gallery_id': '$galleryId',
            'gallery_key': galleryKey,
            'force': force,
          },
          options: _opts(_headers(key)),
          cancelToken: token,
        ),
      );
    } on DioException catch (e) {
      if (e.type == DioExceptionType.cancel) throw const DownloadInterrupt();
      rethrow;
    }
    if (resp.statusCode == 429) throw AahRateLimitedException();
    if (resp.statusCode == 401 || resp.statusCode == 403) {
      throw AahAuthException();
    }
    if (resp.statusCode != 200) {
      throw AahException('parse HTTP ${resp.statusCode}: ${resp.data}');
    }
    final body = jsonDecode(resp.data as String) as Map<String, dynamic>;
    final url = body['archive_url'] as String?;
    if (url == null || url.isEmpty) {
      throw AahException('parse 响应缺少 archive_url');
    }
    return AahParseResult(
      cached: body['cached'] == true,
      gpCost: (body['gp_cost'] as num?)?.toInt(),
      archiveUrl: url,
    );
  }

  /// 查询密钥令牌余额。
  Future<int> balance(String key) async {
    final resp = await _dio.get(
      '$baseUrl/api/v1/me/balance',
      options: _opts(_headers(key)),
    );
    if (resp.statusCode != 200) {
      throw AahException('balance HTTP ${resp.statusCode}: ${resp.data}');
    }
    final body = jsonDecode(resp.data as String) as Map<String, dynamic>;
    return (body['balance'] as num?)?.toInt() ?? 0;
  }

  /// 下载归档 zip 字节。
  ///
  /// 参考 JHenTai(j_downloader)采用断点续传:hath 归档节点支持
  /// `Accept-Ranges: bytes`,连接中断后带 `Range` 头从已下载字节续传,
  /// 不再从头重来(实测 198.18 假 DNS 环境中 126MB 归档易被沙箱代理
  /// 中途断流,无续传时必然失败)。重试上限 [_maxDownloadRetries],指数退避。
  ///
  /// [cancelToken] 取消时立即中止在途请求([DownloadInterrupt],.part 保留);
  /// [onBytes] 上报字节进度(供任务进度条;total 未知时为 null)。
  /// [partPath] 为断点文件:传了则中断时保留(取消/暂停后重新运行续传),
  /// 成功返回后由调用方清理;未传则用临时文件并在结束时删除。
  Future<Uint8List> downloadArchive(
    String url, {
    CancelToken? cancelToken,
    void Function(int received, int? total)? onBytes,
    String? partPath,
    int concurrency = 1,
  }) => readDownloadedArchive(partPath, (part) => downloadArchiveToFile(
        url,
        part: part,
        cancelToken: cancelToken,
        onBytes: onBytes,
        concurrency: concurrency,
      ));

  Future<File> downloadArchiveToFile(
    String url, {
    required File part,
    CancelToken? cancelToken,
    void Function(int received, int? total)? onBytes,
    int concurrency = 1,
  }) async {
    final parsed = Uri.tryParse(url);
    if (parsed == null || !_isDownloadableUri(parsed)) {
      throw AahException('归档下载地址异常(仅允许 https 地址): $url');
    }
    await part.parent.create(recursive: true);
    if (concurrency > 1) {
      try {
        return await downloadParallelArchiveToFile(
          dio: _dio,
          initial: parsed,
          part: part,
          concurrency: concurrency,
          maxBytes: maxArchiveBytes,
          headersFor: (_) => const {},
          isAllowed: _isDownloadableUri,
          cancelToken: cancelToken,
          onBytes: onBytes,
        );
      } on ParallelArchiveUnsupported {
        // 不支持 HEAD/Range 的节点继续使用单流断点续传。
      } on ParallelArchiveGoneException {
        throw AahArchiveGoneException();
      }
    }
    // 断点续传:已存在的分片大小作为起始偏移(修复:此前恒为 0,
    // 恢复任务时未带 Range,整包重下,断点续传实测失效)
    await restoreArchivePrefix(part);
    int? total;
    var attempt = 0;
    Object? lastError;
    while (attempt < _maxDownloadRetries) {
      attempt++;
      final downloaded = await part.exists() ? await part.length() : 0;
      try {
        final result = await _downloadOnce(
            parsed, part, downloaded, total, cancelToken, onBytes);
        total = result.total;
        if (result.done) {
          if (!hasZipSignature(part)) {
            throw AahException('归档下载内容不是 ZIP');
          }
          return part;
        }
      } on DownloadInterrupt {
        rethrow; // 取消/暂停:立即中止,.part 保留供续传
      } on AahArchiveGoneException {
        // 过期链接不是瞬时断流；立即交给上层重新 parse，避免对同一
        // 404/410 地址进行 2/4/8 秒的无意义重试。
        rethrow;
      } on _AahArchivePolicyException {
        rethrow;
      } catch (e, st) {
        lastError = e;
        if (attempt >= _maxDownloadRetries) rethrow;
        Diagnostics.log('warning', 'download/aah',
            '重试归档下载 ${attempt + 1}/$_maxDownloadRetries',
            error: e, stackTrace: st);
        // 退避后继续:已下载字节保留在 part,下轮带 Range 续传
        await _cancelableDelay(
          Duration(seconds: (2 << (attempt - 1)).clamp(2, 16)),
          cancelToken,
        );
      }
    }
    throw AahException('归档下载失败: $lastError');
  }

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

  /// 单次下载尝试:处理重定向与 Range 续传。
  /// [downloaded]/[total] 为本轮开始时的进度;[result.done] 为 true 时完整。
  Future<({int? total, bool done})> _downloadOnce(
      Uri initial,
      File tmp,
      int downloaded,
      int? total,
      CancelToken? cancelToken,
      void Function(int received, int? total)? onBytes) async {
    var current = initial;
    int? rangeEnd;
    for (var hop = 0; hop < 8; hop++) {
      if (!_isDownloadableUri(current)) {
        throw _AahArchivePolicyException('归档重定向到了非预期 HTTPS 地址: $current');
      }
      final Response<ResponseBody> resp;
      try {
        resp = await archiveGet(
          _dio,
          current.toString(),
          options: Options(
            responseType: ResponseType.stream,
            followRedirects: false,
            // 404/410 放行到业务分支:归档链接过期,交由上层强制重解析
            validateStatus: (s) =>
                s != null &&
                ((s >= 200 && s < 400) || s == 404 || s == 410 || s == 416),
            headers: {
              'Accept-Encoding': 'identity',
              if (downloaded > 0) 'Cache-Control': 'no-cache',
              if (downloaded > 0)
                'Range': 'bytes=$downloaded-${rangeEnd ?? ''}',
            },
          ),
          cancelToken: cancelToken,
        );
      } on DioException catch (e) {
        if (e.type == DioExceptionType.cancel) {
          throw const DownloadInterrupt();
        }
        rethrow;
      }
      final status = resp.statusCode ?? 0;
      if (status == 416 && downloaded > 0) {
        final serverTotal = int.tryParse(RegExp(r'^bytes\s+\*/(\d+)$')
                .firstMatch(resp.headers.value('content-range') ?? '')
                ?.group(1) ??
            '');
        if (resp.data != null) await _drain(resp.data!);
        if (serverTotal == downloaded) {
          return (total: downloaded, done: true);
        }
        throw const ArchiveResumeException('服务器拒绝已有归档断点（HTTP 416）');
      }
      if (status >= 300 && status < 400) {
        final location = resp.headers.value('location');
        final body = resp.data;
        if (body == null) throw AahException('归档响应为空');
        await _drain(body);
        if (location == null || location.isEmpty) {
          throw AahException('归档重定向缺少目标地址');
        }
        current = current.resolve(location);
        continue;
      }
      if (status != 200 && status != 206) {
        final body = resp.data;
        if (body == null) throw AahException('归档响应为空');
        await _drain(body);
        // JHenTai 语义:404/410 = 链接过期,交由上层强制重解析换新链接
        if (status == 404 || status == 410) {
          throw AahArchiveGoneException();
        }
        throw AahException('归档下载 HTTP $status');
      }
      final body = resp.data;
      if (body == null) throw AahException('归档响应为空');

      // 200(服务器忽略 Range→从头)/206(续传)统一处理
      if (status == 200) {
        if (downloaded > 0) {
          final length = body.contentLength;
          await _drain(body);
          if (rangeEnd == null && length > downloaded) {
            // 部分节点只接受带结束位置的 Range，取消整包响应后再试一次。
            rangeEnd = length - 1;
            continue;
          }
          throw const ArchiveResumeException('服务器忽略续传 Range（HTTP 200），已阻止从头下载');
        }
        total = body.contentLength;
      } else {
        // Content-Range: bytes {start}-{end}/{total}
        final cr = resp.headers.value('content-range');
        final m = RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+)$').firstMatch(cr ?? '');
        if (m == null ||
            int.parse(m.group(1)!) != downloaded ||
            int.parse(m.group(2)!) < downloaded ||
            int.parse(m.group(2)!) >= int.parse(m.group(3)!)) {
          await _drain(body);
          throw const ArchiveResumeException('续传 Content-Range 与本地断点不一致');
        }
        total = int.parse(m.group(3)!);
      }
      if (total > maxArchiveBytes) {
        await _drain(body);
        throw _AahArchivePolicyException('归档超过安全大小上限');
      }

      // 流式写入临时文件(206 时追加;200 从头时截断)
      final sink = tmp.openSync(
          mode:
              downloaded == 0 ? FileMode.writeOnly : FileMode.writeOnlyAppend);
      try {
        onBytes?.call(downloaded, total);
        await for (final chunk in body.stream) {
          if (cancelToken?.isCancelled ?? false) {
            throw const DownloadInterrupt();
          }
          downloaded += chunk.length;
          if (downloaded > maxArchiveBytes) {
            throw _AahArchivePolicyException('归档超过安全大小上限');
          }
          if (total > 0 && downloaded > total) {
            throw AahException('归档下载内容超过声明大小');
          }
          sink.writeFromSync(chunk);
          onBytes?.call(downloaded, total);
        }
      } finally {
        sink.closeSync();
      }
      // 完成判定:声明大小有效时按大小;否则视为读到流结束即完成
      final done = total > 0 ? downloaded >= total : downloaded > 0;
      return (total: total, done: done);
    }
    throw _AahArchivePolicyException('归档重定向次数过多: $initial');
  }

  /// 归档下载地址校验(参考 JHenTai:不做 DNS 解析校验——DNS 结果受
  /// 客户端网络环境影响,如本次事故中真实 hath.network 节点被环境解析为
  /// 198.18/15 基准段 IP 而误杀):
  ///  - 仅 https、无用户信息、默认端口(与 URL 白名单策略一致);
  ///  - host 为字面 IP 时拒绝回环/私网/基准段(防 API 被注入内网裸地址);
  ///  - 域名放行(归档节点域名由 AAH 服务端下发,与 JHenTai 一致),
  ///    仅排除明确的本地命名(localhost/.local 等)防本地 SSRF。
  bool _isDownloadableUri(Uri uri) {
    if (!isSecureHttpsUri(uri)) return false;
    final host = uri.host.toLowerCase();
    final literal = InternetAddress.tryParse(host);
    if (literal != null) return isPublicNetworkAddress(literal);
    if (_isLocalHostname(host)) return false;
    return true;
  }

  bool _isLocalHostname(String host) =>
      host == 'localhost' ||
      host.endsWith('.localhost') ||
      host.endsWith('.local') ||
      host.endsWith('.internal') ||
      host.endsWith('.home.arpa');

  Future<void> _drain(ResponseBody body) async {
    await cancelArchiveBody(body);
  }
}
