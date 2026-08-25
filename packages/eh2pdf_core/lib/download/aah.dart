/// Archive at Home 第三方归档客户端。
/// 文档:https://archive-at-home.org/api/
library;

import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../client/url_policy.dart';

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
  AahClient({
    Dio? dio,
    Duration connectTimeout = const Duration(seconds: 10),
    Duration receiveTimeout = const Duration(minutes: 2),
    Future<List<InternetAddress>> Function(String host)? hostResolver,
  })  : _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: connectTimeout,
              receiveTimeout: receiveTimeout,
            )),
        _hostResolver = hostResolver ?? InternetAddress.lookup;

  static const String baseUrl = 'https://api.archive-at-home.org';
  final Dio _dio;
  final Future<List<InternetAddress>> Function(String host) _hostResolver;

  static const int maxArchiveBytes = 2 << 30;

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

  /// 下载归档 zip 字节。
  Future<Uint8List> downloadArchive(String url) async {
    final parsed = Uri.tryParse(url);
    if (parsed == null || !await _isPublicHttpsUri(parsed)) {
      throw AahException('归档下载地址异常(仅允许 https 公网地址): $url');
    }
    var current = parsed;
    for (var hop = 0; hop < 6; hop++) {
      if (!await _isPublicHttpsUri(current)) {
        throw AahException('归档重定向到了非公网 HTTPS 地址: $current');
      }
      final resp = await _dio.get<ResponseBody>(
        current.toString(),
        options: Options(
          responseType: ResponseType.stream,
          followRedirects: false,
          validateStatus: (s) => s != null && s >= 200 && s < 400,
        ),
      );
      final status = resp.statusCode ?? 0;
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
      if (status != 200) {
        final body = resp.data;
        if (body == null) throw AahException('归档响应为空');
        await _drain(body);
        throw AahException('归档下载 HTTP $status');
      }
      final body = resp.data;
      if (body == null) throw AahException('归档响应为空');
      if (body.contentLength > maxArchiveBytes) {
        await _drain(body);
        throw AahException('归档超过安全大小上限');
      }
      final bytes = await _readCapped(body);
      if (bytes.length < 4 || bytes[0] != 0x50 || bytes[1] != 0x4B) {
        throw AahException('归档下载内容不是 ZIP');
      }
      return bytes;
    }
    throw AahException('归档重定向次数过多: $url');
  }

  Future<bool> _isPublicHttpsUri(Uri uri) async {
    if (!isSecureHttpsUri(uri)) return false;
    final literal = InternetAddress.tryParse(uri.host);
    if (literal != null) return !_isPrivateAddress(literal);
    try {
      final addresses = await _hostResolver(uri.host).timeout(
        const Duration(seconds: 5),
        onTimeout: () => const <InternetAddress>[],
      );
      return addresses.isNotEmpty && addresses.every(_isPublicAddress);
    } catch (_) {
      return false;
    }
  }

  bool _isPublicAddress(InternetAddress address) => !_isPrivateAddress(address);

  bool _isPrivateAddress(InternetAddress address) {
    if (address.isLoopback || address.isLinkLocal || address.isMulticast) {
      return true;
    }
    final raw = address.rawAddress;
    if (address.type == InternetAddressType.IPv4 && raw.length >= 4) {
      final a = raw[0], b = raw[1];
      return a == 0 ||
          a == 10 ||
          (a == 100 && b >= 64 && b <= 127) ||
          (a == 127) ||
          (a == 169 && b == 254) ||
          (a == 172 && b >= 16 && b <= 31) ||
          (a == 192 && b == 0) ||
          (a == 192 && b == 168) ||
          (a == 198 && (b == 18 || b == 19));
    }
    if (address.type == InternetAddressType.IPv6 && raw.length >= 16) {
      final uniqueLocal = (raw[0] & 0xfe) == 0xfc;
      final mappedV4 = raw.sublist(0, 10).every((v) => v == 0) &&
          raw[10] == 0xff &&
          raw[11] == 0xff;
      if (uniqueLocal) return true;
      if (mappedV4) {
        return _isPrivateAddress(
            InternetAddress(raw.sublist(12, 16).join('.')));
      }
    }
    return false;
  }

  Future<Uint8List> _readCapped(ResponseBody body) async {
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in body.stream) {
      total += chunk.length;
      if (total > maxArchiveBytes) {
        throw AahException('归档超过安全大小上限');
      }
      builder.add(chunk);
    }
    final bytes = builder.takeBytes();
    if (bytes.isEmpty) throw AahException('归档下载失败(空响应)');
    return bytes;
  }

  Future<void> _drain(ResponseBody body) async {
    await for (final _ in body.stream) {}
  }
}
