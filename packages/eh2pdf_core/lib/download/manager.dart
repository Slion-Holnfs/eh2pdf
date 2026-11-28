/// 下载编排:按显式指定的模式(mode)和归档来源(source)执行直下、AAH 归档
/// 或官方归档，不再自动跨通道静默回退，避免意外消耗账号 GP 或 AAH 额度。
library;

import '../storage/credential_vault.dart';
import 'dart:io';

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

enum DownloadMode { archive, direct }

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
    this.archiveConcurrency = 1,
  }) {
    final archiveDio = client.dio.clone(
        options: client.dio.options.copyWith(
      connectTimeout: networkTimeout,
      receiveTimeout: networkTimeout,
    ));
    this.aahClient = aahClient ?? AahClient(dio: archiveDio);
    this.archiver = archiver ?? OfficialArchiver(dio: archiveDio);
  }

  final EhClient client;
  final DirectDownloader direct;
  final EhSession session;
  final RateLimiter limiter;
  late final AahClient aahClient;
  late final OfficialArchiver archiver;
  final AahKeyPool? pool;
  final int archiveConcurrency;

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
    void Function(String text)? onSpeed,
    CancelToken? cancelToken,
    String? resumeId,
  }) async {
    if (mode == DownloadMode.direct) {
      final paths = await direct.downloadAll(
        u,
        meta,
        cacheRoot,
        imageSize: imageSize,
        onProgress: onProgress,
        onBytes: _speedReporter(onSpeed),
        cancelToken: cancelToken,
      );
      return DownloadResult(imagePaths: paths, provenance: 'direct');
    }

    // archive:仅执行显式选定的归档来源(official / aah)，失败直接重抛不跨源回退。
    if (source == 'official') {
      return _downloadOfficial(
        u,
        meta,
        cacheRoot,
        dltype,
        onArchiveProgress: onArchiveProgress,
        cancelToken: cancelToken,
      );
    }
    return _downloadAahOnly(
      u,
      meta,
      cacheRoot,
      dltype: dltype,
      onArchiveProgress: onArchiveProgress,
      cancelToken: cancelToken,
      resumeId: resumeId,
    );
  }

  /// 字节进度 → 归档进度回调(1MiB 节流,避免每 chunk 刷屏事件)。
  void Function(int, int?)? _bytesReporter(
      void Function(double frac, String text)? onArchiveProgress) {
    if (onArchiveProgress == null) return null;
    var last = -1024 * 1024;
    var lastTotal = -1;
    var lastReportAt = DateTime.fromMillisecondsSinceEpoch(0);
    final speed = DownloadSpeedMeter();
    return (received, total) {
      final now = DateTime.now();
      final t = total ?? -1;
      if (t != lastTotal) {
        last = -1024 * 1024; // 总大小变化(重定向/续传)→ 立即上报
        lastTotal = t;
      }
      final completed = t > 0 && received >= t;
      if (received - last < 1024 * 1024 &&
          now.difference(lastReportAt) < const Duration(milliseconds: 500) &&
          !completed) {
        return;
      }
      last = received;
      lastReportAt = now;
      final frac = (t > 0) ? received / t : 0.0;
      onArchiveProgress(
        frac.clamp(0, 1),
        '${humanReadableSize(received)} / ${t > 0 ? humanReadableSize(t) : '?'} · ${speed.update(received)}',
      );
    };
  }

  void Function(int)? _speedReporter(void Function(String text)? onSpeed) {
    if (onSpeed == null) return null;
    final speed = DownloadSpeedMeter(fromZero: true);
    final elapsed = Stopwatch()..start();
    var lastReportMs = -500;
    return (received) {
      final now = elapsed.elapsedMilliseconds;
      if (now - lastReportMs < 500 || received <= 0) return;
      lastReportMs = now;
      onSpeed(speed.update(received));
    };
  }

  /// 仅 AAH 密钥池:失败直接重抛(不静默降级,与 JHenTai archive bot-only 语义一致)。
  Future<DownloadResult> _downloadAahOnly(
    ParsedUrl u,
    GalleryMeta meta,
    String cacheRoot, {
    String dltype = 'org',
    void Function(double frac, String text)? onArchiveProgress,
    CancelToken? cancelToken,
    String? resumeId,
  }) async {
    final aahKeys = pool?.keys ?? const <AahKey>[];
    if (aahKeys.any((k) => k.enabled)) {
      return _downloadAah(u, meta, cacheRoot,
          dltype: dltype,
          onArchiveProgress: onArchiveProgress,
          cancelToken: cancelToken,
          resumeId: resumeId);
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
    final zip = await archiver.downloadToFile(
      session: session,
      limiter: limiter,
      gid: u.gid,
      token: meta.token,
      dltype: dltype,
      site: u.site,
      cancelToken: cancelToken,
      onBytes: _bytesReporter(onArchiveProgress),
      part: File(p.join(cacheRoot, '${u.gid}', '.official-$dltype.part')),
      concurrency: archiveConcurrency.clamp(1, 16),
    );
    late final List<String> paths;
    try {
      paths = await Unpacker().unpackSourceFile(
        zip,
        zip.parent,
        galleryId: u.gid,
        expectCount: meta.filecount,
        checkCancelled: cancelToken == null ? null : () {
          if (cancelToken.isCancelled) throw const DownloadInterrupt();
        },
      );
    } finally {
      if (cancelToken?.isCancelled != true) _cleanupFile(zip.path);
    }
    return DownloadResult(imagePaths: paths, provenance: 'official($dltype)');
  }

  /// 完整 AAH 生命周期：暂停时保留链接与分片；恢复时先用旧链接 Range
  /// 续传。旧链接下载失败后只重新解析一次。
  Future<DownloadResult> _downloadAah(
    ParsedUrl u,
    GalleryMeta meta,
    String cacheRoot, {
    String dltype = 'org',
    void Function(double frac, String text)? onArchiveProgress,
    CancelToken? cancelToken,
    String? resumeId,
  }) async {
    final key = await pool!.acquire();
    final onBytes = _bytesReporter(onArchiveProgress);
    final suffix = resumeId == null ? '' : '-${_safeResumeId(resumeId)}';
    final prefix = dltype == 'res' ? '.aah.res' : '.aah';
    final partPath = p.join(cacheRoot, '${u.gid}', '$prefix$suffix.part');
    final statePath = p.join(cacheRoot, '${u.gid}', '$prefix$suffix.json');
    AahParseResult? parsed;
    var resumed = false;
    try {
      var url = await _readResumeUrl(statePath, u, meta);
      if (url == null) {
        parsed = await aahClient.parse(
          key: key.key,
          galleryId: u.gid,
          galleryKey: meta.token,
          cancelToken: cancelToken,
        );
        url = parsed.downloadUrl(dltype);
        await _writeResumeUrl(statePath, u, meta, url);
      } else {
        resumed = true;
      }

      File zip;
      try {
        zip = await aahClient.downloadArchiveToFile(url,
            cancelToken: cancelToken,
            onBytes: onBytes,
            part: File(partPath),
            concurrency: archiveConcurrency.clamp(1, 16));
      } on DownloadInterrupt {
        rethrow;
      } catch (_) {
        if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
        // 内部断流重试已经耗尽或链接过期：重新向 AAH 请求链接一次。
        // 先移除已确认失效的旧链接；若重新解析也失败，下次重试应直接
        // parse，而不是再次请求这个旧地址。分片仍保留供新链接 Range。
        _cleanupFile(statePath);
        parsed = await aahClient.parse(
          key: key.key,
          galleryId: u.gid,
          galleryKey: meta.token,
          force: true,
          cancelToken: cancelToken,
        );
        url = parsed.downloadUrl(dltype);
        await _writeResumeUrl(statePath, u, meta, url);
        zip = await aahClient.downloadArchiveToFile(url,
            cancelToken: cancelToken,
            onBytes: onBytes,
            part: File(partPath),
            concurrency: archiveConcurrency.clamp(1, 16));
      }
      late final List<String> paths;
      try {
        paths = await Unpacker().unpackSourceFile(
          zip,
          zip.parent,
          galleryId: u.gid,
          expectCount: meta.filecount,
          checkCancelled: cancelToken == null ? null : () {
            if (cancelToken.isCancelled) throw const DownloadInterrupt();
          },
        );
      } finally {
        if (cancelToken?.isCancelled != true) {
          _cleanupFile(partPath);
          _cleanupFile(statePath);
        }
      }
      pool!.reportSuccess(key);
      final detail =
          resumed ? '断点续传' : (parsed?.cached == true ? '缓存命中' : '新解析');
      return DownloadResult(
        imagePaths: paths,
        provenance:
            'aah($dltype,$detail${parsed?.gpCost != null ? ',GP=${parsed!.gpCost}' : ''})',
      );
    } on DownloadInterrupt {
      // 暂停/取消不惩罚密钥，但必须释放租约，否则恢复会跳过 AAH。
      pool!.release(key);
      rethrow;
    } on AahAuthException {
      pool!.reportFailure(key, auth: true);
      rethrow;
    } on AahRateLimitedException {
      pool!.reportFailure(key);
      rethrow;
    } catch (_) {
      pool!.release(key);
      rethrow;
    }
  }

  String _safeResumeId(String value) =>
      value.replaceAll(RegExp(r'[^A-Za-z0-9_-]'), '_');

  Future<String?> _readResumeUrl(
      String path, ParsedUrl u, GalleryMeta meta) async {
    try {
      final file = File(path);
      if (!await file.exists()) return null;
      final json =
          CredentialVault.readJson(file, 'archive-resume/${p.basename(path)}')
              as Map<String, dynamic>;
      if (json['gid'] != u.gid || json['token'] != meta.token) return null;
      final url = json['url'] as String?;
      final uri = url == null ? null : Uri.tryParse(url);
      return uri != null && uri.scheme == 'https' && uri.host.isNotEmpty
          ? url
          : null;
    } on VaultException {
      rethrow;
    } catch (_) {
      return null;
    }
  }

  Future<void> _writeResumeUrl(
      String path, ParsedUrl u, GalleryMeta meta, String url) async {
    final file = File(path);
    await file.parent.create(recursive: true);
    CredentialVault.writeJson(
        file,
        {'gid': u.gid, 'token': meta.token, 'url': url},
        'archive-resume/${p.basename(path)}');
  }

  void _cleanupFile(String path) {
    try {
      final file = File(path);
      if (file.existsSync()) file.deleteSync();
    } catch (_) {}
  }
}

class DownloadSpeedMeter {
  DownloadSpeedMeter({bool fromZero = false}) : _initialized = fromZero;
  final _elapsed = Stopwatch()..start();
  int _lastAt = 0;
  var _lastBytes = 0;
  double _bytesPerSecond = 0;
  bool _initialized;

  String update(int bytes) {
    final now = _elapsed.elapsedMicroseconds;
    if (!_initialized || bytes < _lastBytes) {
      _initialized = true;
      _lastAt = now;
      _lastBytes = bytes;
      _bytesPerSecond = 0;
    }
    final elapsed = now - _lastAt;
    if (elapsed >= 300000 || (_bytesPerSecond == 0 && bytes > _lastBytes)) {
      _bytesPerSecond = (bytes - _lastBytes) *
          Duration.microsecondsPerSecond /
          (elapsed > 0 ? elapsed : 1);
      _lastBytes = bytes;
      _lastAt = now;
    }
    return '${humanReadableSize(_bytesPerSecond.round())}/s';
  }
}
