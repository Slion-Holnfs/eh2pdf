/// 官方归档(archiver.php)下载:手动跟随重定向 + 流式写 .part + 断点续传。
///
/// 与 AAH/直下通道一致:
///  - 取消/暂停经任务级 CancelToken 立即中止在途请求(DownloadInterrupt),
///    已写入的 .part 保留,下次运行带 Range 续传;
///  - [onBytes] 上报字节进度(任务进度条用)。
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../client/limiter.dart';
import '../client/session.dart';
import '../client/url_policy.dart';
import '../models.dart';
import 'interrupt.dart';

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
  }) : _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: connectTimeout,
              receiveTimeout: receiveTimeout,
            ));

  final Dio _dio;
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
  }) async {
    await limiter.acquire();
    final url = 'https://${site.host}/archiver.php?gid=$gid&token=$token';
    final initial = Uri.parse(url);
    if (!isAllowedEhSiteUri(initial)) {
      throw OfficialArchiveException('官方归档地址不在 EH/EX HTTPS 白名单内');
    }
    final part = File(partPath ??
        '${Directory.systemTemp.path}/eh2pdf_official_${DateTime.now().microsecondsSinceEpoch}.part');
    if (partPath != null) part.parent.createSync(recursive: true);
    var offset = part.existsSync() ? part.lengthSync() : 0;
    try {
      // 最多 3 轮:Range 被拒(416)需要清空分片从头;正常路径 1 轮结束。
      for (var round = 0; round < 3; round++) {
        // 1. POST 生成归档,手动跟随 3xx 得到最终 2xx(带 Range 时整条链
        //    都携带,最终文件 hop 直接续传)
        var current = await _post(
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
        var currentUri = initial;
        var hops = 0;
        while ((current.statusCode ?? 0) >= 300 &&
            (current.statusCode ?? 0) < 400 &&
            hops < 8) {
          final loc = current.headers.value('location');
          await _drainOrNull(current.data);
          if (loc == null || loc.isEmpty) break;
          final next = currentUri.resolve(loc);
          // 归档重定位到 *.hath.network(H@H 节点,实测 /archive/ 路径);
          // 与图片服务同策略:EH 自有域名 + HTTPS,端口不限
          if (!isAllowedImageUri(next)) {
            throw OfficialArchiveException('官方归档重定向到了非预期地址: $next');
          }
          await limiter.acquire();
          current =
              await _get(next, _headersFor(session, next), offset, cancelToken);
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
          if (serverTotal != null && offset >= serverTotal) {
            // 分片已完整(恰好等于总大小):直接收尾
            return _finalize(part, offset, onBytes);
          }
          // 文件内容变化 → 清空分片,从零重来
          offset = 0;
          await part.writeAsBytes(const [], flush: true);
          continue;
        }
        // 4. 正常 200/206:写入 .part(206 追加;200 全量重写)
        final body = current.data;
        if (body == null) throw OfficialArchiveException('官方归档响应为空');
        if (offset > 0 && status == 200) {
          // 服务器忽略 Range → 从头写
          offset = 0;
        } else if (offset > 0 && status != 206) {
          await _drainOrNull(body);
          throw OfficialArchiveException('官方归档续传响应未返回 206');
        }
        final declared = body.contentLength;
        int? total;
        if (status == 206) {
          final cr = current.headers.value('content-range');
          final m = RegExp(r'/(\d+)$').firstMatch(cr ?? '');
          if (m != null) total = int.parse(m.group(1)!);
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
        return _finalize(part, written, onBytes, total: total);
      }
      throw OfficialArchiveException('官方归档下载失败(Range 重试次数过多)');
    } finally {
      // 未传 partPath 的临时缓冲:用后即删(显式 partPath = 断点文件,保留)
      if (partPath == null && part.existsSync()) {
        try {
          part.deleteSync();
        } catch (_) {}
      }
    }
  }

  /// 读 .part 校验 ZIP 魔数并返回字节;非 ZIP 时按错误页文本上抛。
  Uint8List _finalize(
      File part, int written, void Function(int received, int? total)? onBytes,
      {int? total}) {
    final bytes = part.readAsBytesSync();
    onBytes?.call(bytes.length, total ?? bytes.length);
    if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) {
      final text = _extractErrorText(bytes);
      throw OfficialArchiveException(text.isEmpty ? '官方归档失败(未知原因)' : text);
    }
    return bytes;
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

  Future<Response<ResponseBody>> _get(Uri uri, Map<String, String> headers,
      int rangeOffset, CancelToken? token) async {
    try {
      return await _dio.get<ResponseBody>(
        uri.toString(),
        options: _opts({
          ...headers,
          if (rangeOffset > 0) 'Range': 'bytes=$rangeOffset-',
        }),
        cancelToken: token,
      );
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
    if (body == null) return;
    await for (final _ in body.stream) {}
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
