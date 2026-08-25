/// 下载编排:按 模式(mode)/来源(source)执行归档或直下,并实现回退链。
///
/// auto 回退链:AAH 密钥池(免费额度)→ 直下图廊。
/// 官方归档(消耗 GP)仅在 source=official 显式指定时使用。
library;

import '../client/eh.dart';
import '../client/limiter.dart';
import '../client/session.dart';
import '../models.dart';
import '../parser.dart';
import 'aah.dart';
import 'direct.dart';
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
  }) async {
    if (mode == DownloadMode.direct) {
      final paths = await direct.downloadAll(u, meta, cacheRoot,
          imageSize: imageSize, onProgress: onProgress);
      return DownloadResult(imagePaths: paths, provenance: 'direct');
    }

    // archive / auto → 先试 AAH(有密钥时)
    final aahKeys = pool?.keys ?? const <AahKey>[];
    final tryAah = (source == 'aah' || source == 'auto') && aahKeys.isNotEmpty;
    if (tryAah) {
      AahKey? used;
      try {
        used = await pool!.acquire();
        final res = await aahClient.parse(
          key: used.key,
          galleryId: u.gid,
          galleryKey: meta.token,
        );
        final zip = await aahClient.downloadArchive(res.archiveUrl);
        final paths = await Unpacker().unpackToCache(
          zip,
          u.gid,
          cacheRoot,
          expectCount: meta.filecount,
        );
        pool!.reportSuccess(used);
        return DownloadResult(
          imagePaths: paths,
          provenance:
              'aah(${res.cached ? '缓存命中' : '新解析'}${res.gpCost != null ? ',GP=${res.gpCost}' : ''})',
        );
      } on AahException catch (e) {
        if (used != null)
          pool!.reportFailure(used, auth: e is AahAuthException);
        if (source == 'aah') rethrow;
        // auto:落回回退链
      } on PoolExhaustedException {
        if (source == 'aah') rethrow;
      } catch (_) {
        // AAH API 网络抖动(DioException)/解析失败(FormatException)/
        // 解包失败(StateError)等瞬态异常:auto 落回直下兜底,避免整次失败;
        // source=aah 时显式重抛,让用户看到真实错误
        if (used != null) pool!.release(used);
        if (source == 'aah') rethrow;
      }
    }

    // 官方归档:仅显式 source=official
    if (source == 'official') {
      try {
        final zip = await archiver.download(
          session: session,
          limiter: limiter,
          gid: u.gid,
          token: meta.token,
          dltype: dltype,
          site: u.site,
        );
        final paths = await Unpacker().unpackToCache(
          zip,
          u.gid,
          cacheRoot,
          expectCount: meta.filecount,
        );
        return DownloadResult(
            imagePaths: paths, provenance: 'official($dltype)');
      } on OfficialArchiveException {
        rethrow; // 显式要求官方时不静默降级,让用户看到站点错误(如 GP 不足)
      }
    }

    // 兜底:直下图廊
    final paths = await direct.downloadAll(u, meta, cacheRoot,
        imageSize: imageSize, onProgress: onProgress);
    return DownloadResult(imagePaths: paths, provenance: 'direct(fallback)');
  }
}
