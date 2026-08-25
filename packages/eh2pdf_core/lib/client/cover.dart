/// 画廊封面/缩略图抓取器:复用 EhClient.buildDio 的代理/域名前置/Cookie 栈,
/// 带进程内内存缓存(LRU 按插入序淘汰,总容量上限)。
///
/// 镜像 JHenTai 的 eh_cache_manager:收藏夹/搜索缩略图与详情封面都需要
/// 登录态 Cookie(exhentai 强制),且需经过用户配置的代理。
library;

import 'dart:typed_data';

import 'package:dio/dio.dart';

import 'eh.dart';

class CoverFetcher {
  CoverFetcher({
    String? cookie,
    String? proxy,
    String? userAgent,
    bool domainFronting = false,
  }) : _dio = EhClient.buildDio(
          cookie: cookie,
          proxy: proxy,
          userAgent: userAgent,
          domainFronting: domainFronting,
        );

  final Dio _dio;

  static final Map<String, Uint8List> _cache = <String, Uint8List>{};
  static final Map<String, Future<Uint8List?>> _inflight =
      <String, Future<Uint8List?>>{};
  static int _cacheBytes = 0;

  /// 缓存总量上限(约 32MB)与单图上限(2MB,大于此值视为非缩略图不缓存)。
  static const int _maxCacheBytes = 32 * 1024 * 1024;
  static const int _maxEntryBytes = 2 * 1024 * 1024;

  /// 拉取图片字节;失败返回 null(UI 显示占位图,不影响主流程)。
  Future<Uint8List?> fetch(String url) {
    final hit = _cache.remove(url);
    if (hit != null) {
      // 访问刷新时效(LRU):移到队尾,淘汰时优先逐出最久未用的
      _cache[url] = hit;
      return Future.value(hit);
    }
    final inflight = _inflight[url];
    if (inflight != null) return inflight;
    // 注意:whenComplete 回调若返回 Future 会被等待——remove 返回被移除的
    // Future 会造成自等待死锁,故用块体丢弃返回值。
    final future = _doFetch(url);
    _inflight[url] = future;
    future.whenComplete(() {
      _inflight.remove(url);
    });
    return future;
  }

  Future<Uint8List?> _doFetch(String url) async {
    final resp = await _dio.get<dynamic>(
      url,
      options: Options(
        responseType: ResponseType.bytes,
        followRedirects: true,
        validateStatus: (s) => s != null && s >= 200 && s < 300,
      ),
    );
    final data = resp.data;
    if (data is! List<int> || data.isEmpty) return null;
    final bytes = Uint8List.fromList(data);
    if (bytes.length > _maxEntryBytes) return null;
    _cache[url] = bytes;
    _cacheBytes += bytes.length;
    while (_cacheBytes > _maxCacheBytes && _cache.isNotEmpty) {
      final first = _cache.keys.first;
      _cacheBytes -= _cache[first]!.length;
      _cache.remove(first);
    }
    return bytes;
  }

  /// 测试用:清空缓存。
  static void clearCache() {
    _cache.clear();
    _inflight.clear();
    _cacheBytes = 0;
  }
}
