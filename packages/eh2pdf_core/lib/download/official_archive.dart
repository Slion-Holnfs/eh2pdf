/// 官方归档(archiver.php):表单提交、3xx 跳转跟随、错误识别。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../client/limiter.dart';
import '../client/session.dart';
import '../models.dart';

class OfficialArchiveException implements Exception {
  OfficialArchiveException(this.message);
  final String message;
  @override
  String toString() => 'OfficialArchiveException: $message';
}

class OfficialArchiver {
  OfficialArchiver({Dio? dio}) : _dio = dio ?? Dio();

  final Dio _dio;

  Options _opts(Map<String, String> headers) => Options(
        headers: headers,
        responseType: ResponseType.bytes,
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

    var bytes = resp.data;
    // 归档就绪后可能 3xx 跳转到真实下载地址
    var hops = 0;
    var current = resp;
    while ((current.statusCode ?? 0) >= 300 &&
        (current.statusCode ?? 0) < 400 &&
        hops < 5) {
      final loc = current.headers.value('location');
      if (loc == null || loc.isEmpty) break;
      await limiter.acquire();
      final r2 = await _dio.get(
        Uri.parse(url).resolve(loc).toString(),
        options: _opts(session.headers()),
      );
      // 必须把循环条件与 location 更新为跳转后的响应,
      // 否则单跳链会重复下载同一 zip、多跳链永远拿不到文件
      current = r2;
      bytes = r2.data;
      hops++;
    }

    if (bytes is Uint8List && bytes.length > 2 && bytes[0] == 0x50 && bytes[1] == 0x4B) {
      return bytes; // PK.. zip
    }
    final text = _extractErrorText(bytes);
    throw OfficialArchiveException(text.isEmpty ? '官方归档失败(未知原因)' : text);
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
