/// 官方归档(archiver.php):表单提交、3xx 跳转跟随、错误识别。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../client/limiter.dart';
import '../client/session.dart';
import '../client/url_policy.dart';
import '../models.dart';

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
        validateStatus: (s) => s != null && s < 400,
      );

  /// 请求官方归档,成功返回 zip 字节。
  ///
  /// [dltype]:org=原图,res=1280px 重采样。
  /// 注意:可能消耗账号 GP/免费配额(20 GP/MiB,见 ehwiki Archives)。
  Future<Uint8List> download({
    required EhSession session,
    required RateLimiter limiter,
    required int gid,
    required String token,
    required String dltype,
    EhSite site = EhSite.ehentai,
  }) async {
    await limiter.acquire();
    final url = 'https://${site.host}/archiver.php?gid=$gid&token=$token';
    final initial = Uri.parse(url);
    if (!isAllowedEhSiteUri(initial)) {
      throw OfficialArchiveException('官方归档地址不在 EH/EX HTTPS 白名单内');
    }
    final resp = await _dio.post(
      url,
      data: FormData.fromMap({
        'dltype': dltype,
        'dlcheck': dltype == 'org'
            ? 'Download Original Archive'
            : 'Download Resample Archive',
      }),
      options: _opts(session.headers()),
    );

    var bytes = await _readOrEmpty(resp.data);
    // 归档就绪后可能 3xx 跳转到真实下载地址
    var hops = 0;
    var current = resp;
    var currentUri = initial;
    while ((current.statusCode ?? 0) >= 300 &&
        (current.statusCode ?? 0) < 400 &&
        hops < 5) {
      final loc = current.headers.value('location');
      if (loc == null || loc.isEmpty) break;
      final next = currentUri.resolve(loc);
      // 归档重定位到 *.hath.network(H@H 节点,实测 /archive/ 路径);
      // 与图片服务同策略:EH 自有域名 + HTTPS,端口不限
      if (!isAllowedImageUri(next)) {
        throw OfficialArchiveException('官方归档重定向到了非预期地址: $next');
      }
      await limiter.acquire();
      final r2 = await _dio.get(
        next.toString(),
        options: _opts(_headersFor(session, next)),
      );
      // 必须把循环条件与 location 更新为跳转后的响应,
      // 否则单跳链会重复下载同一 zip、多跳链永远拿不到文件
      current = r2;
      bytes = await _readOrEmpty(r2.data);
      currentUri = next;
      hops++;
    }

    if (bytes is Uint8List &&
        bytes.length > 2 &&
        bytes[0] == 0x50 &&
        bytes[1] == 0x4B) {
      return bytes; // PK.. zip
    }
    final text = _extractErrorText(bytes);
    throw OfficialArchiveException(text.isEmpty ? '官方归档失败(未知原因)' : text);
  }

  Map<String, String> _headersFor(EhSession session, Uri uri) {
    final headers = session.headers();
    if (!isEhSiteHost(uri.host)) headers.remove('Cookie');
    return headers;
  }

  Future<Uint8List> _readOrEmpty(ResponseBody body) async {
    if (body.contentLength > maxArchiveBytes) {
      await _drain(body);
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

  Future<void> _drain(ResponseBody body) async {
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
