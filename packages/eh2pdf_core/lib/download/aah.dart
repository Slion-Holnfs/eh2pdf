/// Archive at Home 第三方归档客户端。
/// 文档:https://archive-at-home.org/api/
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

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

class AahParseResult {
  const AahParseResult({
    required this.cached,
    required this.archiveUrl,
    this.gpCost,
  });

  final bool cached;
  final int? gpCost;
  final String archiveUrl;
}

class AahClient {
  AahClient({Dio? dio}) : _dio = dio ?? Dio();

  static const String baseUrl = 'https://api.archive-at-home.org';
  final Dio _dio;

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
  }) async {
    final resp = await _dio.post(
      '$baseUrl/api/v1/parse',
      data: {
        'gallery_id': '$galleryId',
        'gallery_key': galleryKey,
        'force': force,
      },
      options: _opts(_headers(key)),
    );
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

  /// 归档 URL 的 host 禁止本机/私网地址(SSRF 防御);仅允许 https。
  static final RegExp _privateHostRe = RegExp(
    r'^(localhost|127\.|10\.|192\.168\.|172\.(1[6-9]|2\d|3[01])\.|0\.|169\.254\.|\[::1\]|::1)',
    caseSensitive: false,
  );

  /// 下载归档 zip 字节。
  Future<Uint8List> downloadArchive(String url) async {
    final u = Uri.tryParse(url);
    if (u == null ||
        u.scheme != 'https' ||
        u.host.isEmpty ||
        _privateHostRe.hasMatch(u.host.toLowerCase())) {
      throw AahException('归档下载地址异常(仅允许 https 公网地址): $url');
    }
    final resp = await _dio.get(
      url,
      options: Options(responseType: ResponseType.bytes),
    );
    final data = resp.data;
    if (data is! Uint8List || data.isEmpty) {
      throw AahException('归档下载失败(空响应)');
    }
    return data;
  }
}
