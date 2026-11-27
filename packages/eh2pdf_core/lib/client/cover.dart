/// 画廊封面/缩略图抓取器:复用 EhClient.buildDio 的代理/域名前置/Cookie 栈,
/// 带进程内内存缓存(LRU 按插入序淘汰,总容量上限)。
///
/// 镜像 JHenTai 的 eh_cache_manager:收藏夹/搜索缩略图与详情封面都需要
/// 登录态 Cookie(exhentai 强制),且需经过用户配置的代理。
library;

import 'dart:convert';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'package:dio/dio.dart';

import '../models.dart';
import 'eh.dart';
import 'url_policy.dart';

class CoverFetcher {
  CoverFetcher({
    String? cookie,
    String? proxy,
    String? userAgent,
    bool domainFronting = false,
    DirectDnsProvider? directDns,
    bool ehViewerDirect = false,
  })  : _cookie = cookie,
        _createDio = (() => EhClient.buildDio(
              proxy: proxy,
              userAgent: userAgent,
              domainFronting: domainFronting,
              directDns: directDns,
              ehViewerDirect: ehViewerDirect,
            ));

  final Dio Function() _createDio;
  final String? _cookie;

  static final _cache = <(String, String), Uint8List>{};
  static final _inflight = <(String, String), Future<Uint8List?>>{};
  static int _cacheBytes = 0;

  /// 缓存总量上限(约 32MB)与单图上限(2MB,大于此值视为非缩略图不缓存)。
  static const int _maxCacheBytes = 32 * 1024 * 1024;
  static const int _maxEntryBytes = 2 * 1024 * 1024;

  /// 拉取图片字节;失败返回 null(UI 显示占位图,不影响主流程)。
  Future<Uint8List?> fetch(String url) {
    final uri = Uri.tryParse(url);
    if (uri == null || !isAllowedImageUri(uri)) return Future.value(null);
    final key = (
      url,
      _cookie == null ? '' : sha256.convert(utf8.encode(_cookie)).toString()
    );
    final hit = _cache.remove(key);
    if (hit != null) {
      _cache[key] = hit;
      return Future.value(hit);
    }
    return _inflight.putIfAbsent(key, () => _load(key, uri));
  }

  Future<Uint8List?> _load((String, String) key, Uri uri) async {
    final dio = _createDio();
    try {
      final bytes = await _doFetch(uri, dio);
      if (bytes != null) {
        _cache[key] = bytes;
        _cacheBytes += bytes.length;
        while (_cacheBytes > _maxCacheBytes) {
          _cacheBytes -= _cache.remove(_cache.keys.first)!.length;
        }
      }
      return bytes;
    } on DioException {
      return null;
    } finally {
      dio.close(force: true);
      _inflight.remove(key);
    }
  }

  Future<Uint8List?> _doFetch(Uri parsed, Dio dio) async {
    var current = parsed;
    Response<ResponseBody>? response;
    for (var hop = 0; hop < 6; hop++) {
      final headers = <String, String>{};
      if (_cookie != null &&
          _cookie.isNotEmpty &&
          isAllowedEhSiteUri(current)) {
        headers['Cookie'] = _cookie;
      }
      response = await dio.get<ResponseBody>(
        current.toString(),
        options: Options(
          headers: headers,
          responseType: ResponseType.stream,
          followRedirects: false,
          validateStatus: (s) => s != null && s >= 200 && s < 400,
        ),
      );
      final status = response.statusCode ?? 0;
      if (status >= 300 && status < 400) {
        final location = response.headers.value('location');
        final body = response.data;
        if (body == null) return null;
        await _drain(body);
        if (location == null || location.isEmpty) return null;
        final next = current.resolve(location);
        if (!isAllowedImageUri(next)) return null;
        current = next;
        continue;
      }
      break;
    }
    if (response == null || response.statusCode != 200) return null;
    final body = response.data;
    if (body == null) return null;
    final length = body.contentLength;
    if (length > _maxEntryBytes) return null;
    final builder = BytesBuilder(copy: false);
    var total = 0;
    await for (final chunk in body.stream) {
      total += chunk.length;
      if (total > _maxEntryBytes) return null;
      builder.add(chunk);
    }
    final bytes = builder.takeBytes();
    return bytes.isEmpty ? null : bytes;
  }

  Future<void> _drain(ResponseBody body) async {
    await for (final _ in body.stream) {}
  }

  /// 测试用:清空缓存。
  static void clearCache() {
    _cache.clear();
    _cacheBytes = 0;
  }
}
