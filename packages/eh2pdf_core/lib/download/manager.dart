/// 下载编排:按 模式(mode)/来源(source)执行归档或直下,并实现回退链。
///
/// auto 回退链(首页「自动」):直下图廊 → AAH 密钥池(免费) → 官方归档
/// (最后手段,消耗账号 GP);全部失败时抛出最后一个错误。
/// 归档模式(首页「归档」):按 source 配置,auto=AAH 优先失败回退直下,
/// aah=仅密钥池,official=官方归档(需显式选择)。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../client/eh.dart';
import '../client/limiter.dart';
import '../client/session.dart';
import '../models.dart';
import '../parser.dart';
import '../pdf/cover.dart';
import 'aah.dart';
import 'direct.dart';
import 'interrupt.dart';
import 'keypool.dart';
import 'official_archive.dart';
import 'unpack.dart';

enum DownloadMode { auto, archive, direct }

class DownloadResult {
  const DownloadResult({required this.imagePaths, required this.provenance});

  final List<String> imagePaths;

  /// 实际使用的通道:direct / aah / official。
  final String provenance;
}

class DownloadManager {
  DownloadManager({
    required this.client,
    required this.direct,
    required this.session,
    required this.limiter,
    AahClient? aahClient,
    this.pool,
    OfficialArchiver? archiver,
    Duration networkTimeout = const Duration(minutes: 2),
  })  : aahClient = aahClient ??
            AahClient(
              connectTimeout: networkTimeout,
              receiveTimeout: networkTimeout,
            ),
        archiver = archiver ??
            OfficialArchiver(
              connectTimeout: networkTimeout,
              receiveTimeout: networkTimeout,
            );

  final EhClient client;
  final DirectDownloader direct;
  final EhSession session;
  final RateLimiter limiter;
  final AahClient aahClient;
  final OfficialArchiver archiver;
  final AahKeyPool? pool;

  Future<DownloadResult> download({
    required ParsedUrl u,
    required GalleryMeta meta,
    required String cacheRoot,
    required DownloadMode mode,
    required String source,
    required String dltype,
    String? imageSize,
    void Function(int done, int total)? onProgress,
    void Function(double frac, String text)? onArchiveProgress,
    CancelToken? cancelToken,
  }) async {
    if (mode == DownloadMode.direct) {
      final paths = await direct.downloadAll(u, meta, cacheRoot,
          imageSize: imageSize, onProgress: onProgress);
      return DownloadResult(imagePaths: paths, provenance: 'direct');
    }
    if (mode == DownloadMode.auto) {
      return _downloadAuto(u, meta, cacheRoot,
          imageSize: imageSize,
          onProgress: onProgress,
          onArchiveProgress: onArchiveProgress,
          cancelToken: cancelToken);
    }

    // archive:按设置页「归档来源」分派
    switch (source) {
      case 'aah':
        return _downloadAahOnly(u, meta, cacheRoot,
            onArchiveProgress: onArchiveProgress, cancelToken: cancelToken);
      case 'official':
        return _downloadOfficial(u, meta, cacheRoot, dltype,
            onArchiveProgress: onArchiveProgress, cancelToken: cancelToken);
      default: // 'auto':AAH → 官方原图 → 官方重采样(设置页归档-自动的专用逻辑,
        // 与首页「自动」(直下→AAH→官方)不同)
        return _downloadArchiveAuto(u, meta, cacheRoot, dltype,
            onArchiveProgress: onArchiveProgress, cancelToken: cancelToken);
    }
  }

  /// 字节进度 → 归档进度回调(1MiB 节流,避免每 chunk 刷屏事件)。
  void Function(int, int?)? _bytesReporter(
      void Function(double frac, String text)? onArchiveProgress) {
    if (onArchiveProgress == null) return null;
    var last = -1024 * 1024;
    var lastTotal = -1;
    return (received, total) {
      final t = total ?? -1;
      if (t != lastTotal) {
        last = -1024 * 1024; // 总大小变化(重定向/续传)→ 立即上报
        lastTotal = t;
      }
      if (received - last < 1024 * 1024 && (t <= 0 || received < t)) return;
      last = received;
      final frac = (t > 0) ? received / t : 0.0;
      onArchiveProgress(
        frac.clamp(0, 1),
        '${humanReadableSize(received)} / ${t > 0 ? humanReadableSize(t) : '?'}',
      );
    };
  }

  /// 仅 AAH 密钥池:失败直接重抛(不静默降级,与 JHenTai archive bot-only 语义一致)。
  Future<DownloadResult> _downloadAahOnly(
      ParsedUrl u,
      GalleryMeta meta,
      String cacheRoot, {
      void Function(double frac, String text)? onArchiveProgress,
      CancelToken? cancelToken,
    }) async {
    final aahKeys = pool?.keys ?? const <AahKey>[];
    if (aahKeys.any((k) => k.enabled)) {
      AahKey? used;
      try {
        used = await pool!.acquire();
        final res = await aahClient.parse(
          key: used.key,
          galleryId: u.gid,
          galleryKey: meta.token,
        );
        final zip = await _aahDownload(used, u, meta, res.archiveUrl, cacheRoot,
            onArchiveProgress: onArchiveProgress, cancelToken: cancelToken);
        final paths = await Unpacker().unpackToCache(
          zip,
          u.gid,
          cacheRoot,
          expectCount: meta.filecount,
        );
        _cleanupPart(cacheRoot, u.gid, '.aah.part');
        pool!.reportSuccess(used);
        return DownloadResult(
          imagePaths: paths,
          provenance:
              'aah(${res.cached ? '缓存命中' : '新解析'}${res.gpCost != null ? ',GP=${res.gpCost}' : ''})',
        );
      } on PoolExhaustedException {
        rethrow;
      } on AahException {
        if (used != null) pool!.reportFailure(used);
        rethrow;
      } catch (_) {
        if (used != null) pool!.release(used);
        rethrow;
      }
    }
    throw StateError('没有启用的 AAH 密钥(请在密钥管理中添加)');
  }

  /// 显式官方归档:失败重抛(让用户看到 GP 不足等真实站点错误)。
  Future<DownloadResult> _downloadOfficial(
      ParsedUrl u,
      GalleryMeta meta,
      String cacheRoot,
      String dltype, {
      void Function(double frac, String text)? onArchiveProgress,
      CancelToken? cancelToken,
    }) async {
    final zip = await archiver.download(
      session: session,
      limiter: limiter,
      gid: u.gid,
      token: meta.token,
      dltype: dltype,
      site: u.site,
      cancelToken: cancelToken,
      onBytes: _bytesReporter(onArchiveProgress),
      partPath: p.join(cacheRoot, '${u.gid}', '.official-$dltype.part'),
    );
    final paths = await Unpacker().unpackToCache(
      zip,
      u.gid,
      cacheRoot,
      expectCount: meta.filecount,
    );
    // 断点文件成功后清理(失败/取消时保留供续传)
    try {
      final part = File(p.join(cacheRoot, '${u.gid}', '.official-$dltype.part'));
      if (part.existsSync()) part.deleteSync();
    } catch (_) {}
    return DownloadResult(imagePaths: paths, provenance: 'official($dltype)');
  }

  /// 设置页「归档-自动」回退链:AAH → 官方原图(org) → 官方重采样(res)。
  ///
  /// 与首页「自动」(_downloadAuto:直下 → AAH → 官方)是不同的逻辑。
  /// 全部失败抛回退链错误(含最后原因)。
  Future<DownloadResult> _downloadArchiveAuto(
      ParsedUrl u,
      GalleryMeta meta,
      String cacheRoot,
      String dltype, {
      void Function(double frac, String text)? onArchiveProgress,
      CancelToken? cancelToken,
    }) async {
    final errors = <Object>[];
    // 1. AAH(免费额度)
    final aahKeys = pool?.keys ?? const <AahKey>[];
    if (aahKeys.any((k) => k.enabled)) {
      AahKey? used;
      try {
        used = await pool!.acquire();
        final res = await aahClient.parse(
          key: used.key,
          galleryId: u.gid,
          galleryKey: meta.token,
        );
        final zip = await _aahDownload(used, u, meta, res.archiveUrl, cacheRoot,
            onArchiveProgress: onArchiveProgress, cancelToken: cancelToken);
        final paths = await Unpacker().unpackToCache(
          zip,
          u.gid,
          cacheRoot,
          expectCount: meta.filecount,
        );
        _cleanupPart(cacheRoot, u.gid, '.aah.part');
        pool!.reportSuccess(used);
        return DownloadResult(
          imagePaths: paths,
          provenance:
              'aah(${res.cached ? '缓存命中' : '新解析'}${res.gpCost != null ? ',GP=${res.gpCost}' : ''})',
        );
      } on PoolExhaustedException catch (e) {
        errors.add(e);
      } on DownloadInterrupt {
        rethrow; // 取消/暂停:立即中止,不做回退降级
      } catch (e) {
        if (used != null) pool!.release(used);
        errors.add(e);
      }
    }
    // 2. 官方原图(耗 GP)
    try {
      return await _downloadOfficial(u, meta, cacheRoot, 'org',
          onArchiveProgress: onArchiveProgress, cancelToken: cancelToken);
    } on DownloadInterrupt {
      rethrow;
    } catch (e) {
      errors.add(e);
    }
    // 3. 官方重采样(耗 GP 更少)
    try {
      return await _downloadOfficial(u, meta, cacheRoot, 'res',
          onArchiveProgress: onArchiveProgress, cancelToken: cancelToken);
    } on DownloadInterrupt {
      rethrow;
    } catch (e) {
      errors.add(e);
    }
    throw StateError(
        '归档自动回退链全部失败(AAH → 官方原图 → 官方重采样): ${errors.last}');
  }

  /// AAH 归档下载:链接 404/410 过期时强制重解析获取新链接
  /// (JHenTai `_check410Or404Reason` 同款;force=true 会消耗 GP)。
  Future<Uint8List> _aahDownload(
      AahKey key,
      ParsedUrl u,
      GalleryMeta meta,
      String url,
      String cacheRoot, {
      void Function(double frac, String text)? onArchiveProgress,
      CancelToken? cancelToken,
    }) async {
    final onBytes = _bytesReporter(onArchiveProgress);
    // 断点文件:取消/暂停后保留,重新运行从既有字节续传;成功后清理
    final partPath = p.join(cacheRoot, '${u.gid}', '.aah.part');
    try {
      return await aahClient.downloadArchive(url,
          cancelToken: cancelToken, onBytes: onBytes, partPath: partPath);
    } on AahArchiveGoneException {
      final res = await aahClient.parse(
        key: key.key,
        galleryId: u.gid,
        galleryKey: meta.token,
        force: true,
      );
      return aahClient.downloadArchive(res.archiveUrl,
          cancelToken: cancelToken, onBytes: onBytes, partPath: partPath);
    }
  }

  /// 归档下载成功后清理断点文件(.aah.part / .official-*.part)。
  void _cleanupPart(String cacheRoot, Object seed, String name) {
    try {
      final f = File(p.join(cacheRoot, '$seed', name));
      if (f.existsSync()) f.deleteSync();
    } catch (_) {}
  }

  /// 自动回退链:直下 → AAH 归档 → 官方归档(耗 GP,最后手段)。
  ///
  /// 前一级失败(配额/峰值/站点错误/网络抖动)才尝试下一级;
  /// 全部失败时抛出最后一个错误(信息最接近真实失败原因)。
  Future<DownloadResult> _downloadAuto(
    ParsedUrl u,
    GalleryMeta meta,
    String cacheRoot, {
    String? imageSize,
    void Function(int done, int total)? onProgress,
    void Function(double frac, String text)? onArchiveProgress,
    CancelToken? cancelToken,
  }) async {
    final errors = <Object>[];

    // 1. 直下图廊(最省资源:不消耗密钥/GP,仅用账号限速配额)
    try {
      final paths = await direct.downloadAll(u, meta, cacheRoot,
          imageSize: imageSize, onProgress: onProgress);
      return DownloadResult(imagePaths: paths, provenance: 'direct');
    } on DownloadInterrupt {
      rethrow; // 取消/暂停:立即中止,不做回退降级
    } catch (e) {
      errors.add(e);
    }

    // 2. AAH 归档(密钥池免费额度)
    final aahKeys = pool?.keys ?? const <AahKey>[];
    if (aahKeys.any((k) => k.enabled)) {
      AahKey? used;
      try {
        used = await pool!.acquire();
        final res = await aahClient.parse(
          key: used.key,
          galleryId: u.gid,
          galleryKey: meta.token,
        );
        final zip = await _aahDownload(used, u, meta, res.archiveUrl, cacheRoot,
            onArchiveProgress: onArchiveProgress, cancelToken: cancelToken);
        final paths = await Unpacker().unpackToCache(
          zip,
          u.gid,
          cacheRoot,
          expectCount: meta.filecount,
        );
        _cleanupPart(cacheRoot, u.gid, '.aah.part');
        pool!.reportSuccess(used);
        return DownloadResult(
          imagePaths: paths,
          provenance:
              'aah(${res.cached ? '缓存命中' : '新解析'}${res.gpCost != null ? ',GP=${res.gpCost}' : ''})',
        );
      } on PoolExhaustedException catch (e) {
        errors.add(e);
      } on DownloadInterrupt {
        rethrow; // 取消/暂停:立即中止,不做回退降级
      } catch (e) {
        if (used != null) pool!.release(used);
        errors.add(e);
      }
    }

    // 3. 官方归档(最后手段;会消耗账号 GP)
    try {
      return await _downloadOfficial(u, meta, cacheRoot, 'org',
          onArchiveProgress: onArchiveProgress, cancelToken: cancelToken);
    } on DownloadInterrupt {
      rethrow;
    } catch (e) {
      errors.add(e);
    }

    throw StateError('自动回退链全部失败(直下 → AAH → 官方归档): ${errors.last}');
  }
}
