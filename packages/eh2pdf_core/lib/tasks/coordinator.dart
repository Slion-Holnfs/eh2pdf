/// 任务编排中枢:队列 / 状态机 / 账号租约 / 进度事件广播 / 持久化恢复。
///
/// 应用通过 [coordinatorWorkerEntry] 在独立 isolate 中运行 [Coordinator]。
///
/// 并发模型:下载是 IO 密集,由本 isolate 内 async 并发完成
/// (N 个任务槽 × 每任务 M 路图片下载);CPU 密集的转码由
/// [PdfBuilder] 内部的 [IsolatePool] 承担。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import '../storage/credential_vault.dart';
import 'dart:io';
import 'dart:isolate';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../client/eh.dart';
import '../client/limiter.dart';
import '../client/mytags.dart';
import '../client/session.dart';
import '../comic_info.dart';
import '../exceptions.dart';
import '../diagnostics.dart';
import '../config.dart';
import '../download/direct.dart';
import '../download/interrupt.dart';
import '../download/keypool.dart';
import '../download/manager.dart';
import '../download/manifest.dart';
import '../models.dart';
import '../venera_repository.dart';
import '../parser.dart';
import '../pdf/build.dart';
import '../pdf/passwords.dart';
import '../pdf/cover.dart';
import '../tags/db.dart';
import '../tags/translate.dart';
import 'page_input.dart';
import 'book_metadata.dart';
import 'pools.dart';

/// 将搜索页的轻量条目标题替换为 gdata 返回的日语原题。收藏夹不调用
/// 此函数，因此仍保持站点列表原样。
List<GalleryEntry> applyJapaneseSearchTitles(
  Iterable<GalleryEntry> entries,
  Map<int, GalleryMeta> metadata,
) =>
    [
      for (final entry in entries)
        GalleryEntry(
          gid: entry.gid,
          token: entry.token,
          site: entry.site,
          title: metadata[entry.gid]?.titleJpn?.trim().isNotEmpty == true
              ? metadata[entry.gid]!.titleJpn!.trim()
              : entry.title,
          category: entry.category,
          pages: entry.pages,
          thumbUrl: entry.thumbUrl,
          tags: entry.tags,
          tagStyles: entry.tagStyles,
        ),
    ];

/// 任务状态。
enum TaskState {
  queued,
  running,
  awaitingConfirm,
  paused,
  done,
  failed,
  cancelled
}

/// 单次转换任务的选项。
class ConvertOptions {
  static const defaultQuality = 95;

  const ConvertOptions({
    String mode = 'direct',
    String source = 'aah',
    this.dltype = 'org',
    int? quality,
    this.compressImages = false,
    this.cover = true,
    this.cbz = false,
    this.encryptPdf = false,
    this.requireConfirm = true,
    this.reviewPages = false,
    this.outputDir,
    this.accountName,
    this.galleryProfileId,
    this.galleryBook,
    String imageSize = 'resample',
  })  : mode = mode == 'archive' ? 'archive' : 'direct',
        source = source == 'official' ? 'official' : 'aah',
        imageSize =
            mode != 'auto' && imageSize == 'original' ? 'original' : 'resample',
        quality = quality ??
            (compressImages
                ? AppSettings.defaultImageCompressionQuality
                : defaultQuality);

  /// archive | direct
  final String mode;

  /// official | aah
  final String source;

  /// org | res(官方归档类型)
  final String dltype;

  /// Quality for pages that the task encodes, including opt-in recompression.
  final int quality;
  final bool compressImages;

  /// 是否生成封面页。
  final bool cover;

  /// 是否同时导出 CBZ。
  final bool cbz;
  final bool encryptPdf;

  /// true 时元数据解析完成后进入 awaitingConfirm,等待 UI 确认(转前预览)。
  final bool requireConfirm;
  final bool reviewPages;

  final String? outputDir;
  final String? accountName;
  // Present only for gallery jobs explicitly submitted through the official JS source.
  // Credentials are resolved from this profile at execution and never enter jobs.json.
  final String? galleryProfileId;
  final BookMetadata? galleryBook;
  ConvertOptions forGalleryProfile(String id, {BookMetadata? book}) =>
      ConvertOptions.fromJson({...toJson(), 'gallery_profile': id, 'gallery_book': book?.toJson()});

  /// 直下图片尺寸:resample(默认,1280x 重采样,与 JHenTai 默认行为一致)
  /// | original(原图,GP/高峰画廊自动降级重采样)。
  final String imageSize;

  /// 预览体积计算使用的有效图片尺寸:归档看 dltype,直下看 imageSize。
  String get effectivePreviewImageSize => mode == 'archive'
      ? (dltype == 'res' ? 'resample' : 'original')
      : imageSize;

  Map<String, Object?> toJson() => {
        'mode': mode,
        'source': source,
        'dltype': dltype,
        'quality': quality,
        if (compressImages) 'compress_images': true,
        'cover': cover,
        'cbz': cbz,
        if (encryptPdf) 'encrypt_pdf': true,
        'require_confirm': requireConfirm,
        'review_pages': reviewPages,
        'output_dir': outputDir,
        'account_name': accountName,
        if (galleryProfileId != null) 'gallery_profile': galleryProfileId,
        if (galleryBook != null) 'gallery_book': galleryBook!.toJson(),
        'image_size': imageSize,
      };

  factory ConvertOptions.fromJson(Map<String, dynamic> json) => ConvertOptions(
        mode: json['mode'] as String? ?? 'direct',
        source: json['source'] as String? ?? 'aah',
        dltype: json['dltype'] as String? ?? 'org',
        quality: AppSettings.readImageQuality(json['quality']),
        compressImages: json['compress_images'] == true,
        cover: json['cover'] as bool? ?? true,
        cbz: json['cbz'] as bool? ?? false,
        encryptPdf: json['encrypt_pdf'] == true,
        reviewPages: json['review_pages'] == true,
        requireConfirm: json['require_confirm'] as bool? ?? true,
        outputDir: json['output_dir'] as String?,
        accountName: json['account_name'] as String?,
        galleryProfileId: json['gallery_profile'] as String?,
        galleryBook: json['gallery_book'] is Map ? BookMetadata.fromJson(json['gallery_book']) : null,
        imageSize: json['image_size'] as String? ?? 'resample',
      );
}

/// 任务快照(可 JSON 序列化,跨 isolate 传输)。
class ConvertTask {
  ConvertTask(
      {required this.id,
      required this.url,
      required this.options,
      this.localFolder,
      this.sourceRequest});
  final String? localFolder;
  final SourceRequest? sourceRequest;
  List<String> _pages = const [];
  bool _orderApproved = false;
  String? _pdfPassword;
  List<String> get reviewPages => UnmodifiableListView(_pages);
  int? get chapterPageCount {
    if (sourceRequest?.hasChapterSelection != true) return null;
    if (_pages.isNotEmpty) return _pages.length;
    // For a source task the coordinator sets filecount from this download.
    final count = meta?.filecount ?? (pageTotal > 0 ? pageTotal : null);
    return count != null && count > 0 ? count : null;
  }

  String get displayTitle =>
      meta?.title ??
      sourceRequest?.title ??
      (localFolder != null ? p.basename(localFolder!) : url);
  String? get _inputKey {
    final key = _sourceInputKey;
    return key != null && options.encryptPdf ? 'protected:$key' : key;
  }

  String? get _sourceInputKey {
    if (sourceRequest != null) return sourceRequest!.taskUri.toString();
    if (localFolder != null) return url;
    final gallery = parsed;
    if (gallery == null) return null;
    final profile = options.galleryProfileId;
    if (profile == null) return 'eh:${gallery.gid}';
    return jsonEncode([
      'gallery',
      profile,
      gallery.site.name,
      gallery.gid,
      options.mode,
      if (options.mode == 'archive') ...[options.source, options.dltype] else
        options.imageSize
    ]);
  }

  final String id;
  final String url;
  final ConvertOptions options;

  /// 解析结果(restore 时由 url 重建)。
  ParsedUrl? parsed;

  /// 元数据(解析阶段完成后填充,不持久化到 meta 明细)。
  GalleryMeta? meta;

  /// 是否已通过转前确认(requireConfirm 时首轮确认后置 true)。
  /// 暂停/恢复、应用重启后不再要求二次确认(对应 BUG 修复)。
  bool confirmed = false;
  bool _needsMetadataRefresh = false;

  TaskState state = TaskState.queued;

  /// 当前阶段:queued/parsing/downloading/building/packing/done/failed/cancelled。
  String stage = 'queued';

  int pageDone = 0;
  int pageTotal = 0;

  /// 字节级进度(归档下载,0..1);为 null 时用页级 pageDone/pageTotal。
  double? frac;
  String? progressText;
  String? message;
  String? error;
  String? provenance;
  String? outputPath;
  String? cbzPath;
  int retryCount = 0;
  DateTime createdAt = DateTime.now();
  DateTime updatedAt = DateTime.now();

  double get progress => frac ?? (pageTotal <= 0 ? 0.0 : pageDone / pageTotal);

  Map<String, Object?> toJson({bool persist = false}) => {
        if (localFolder != null) 'local_folder': localFolder,
        if (sourceRequest != null) 'source_request': sourceRequest!.toJson(),
        if (_pages.isNotEmpty && (persist || stage == 'review_pages'))
          'page_files': _pages,
        if (_orderApproved) 'order_approved': true,
        'id': id,
        'url': url,
        'options': options.toJson(),
        'state': state.name,
        'stage': stage,
        'confirmed': confirmed,
        'page_done': pageDone,
        'page_total': pageTotal,
        'frac': frac,
        'progress_text': progressText,
        'message': message,
        'error': error,
        'provenance': provenance,
        'output_path': outputPath,
        'cbz_path': cbzPath,
        'retry_count': retryCount,
        'progress': progress,
        'created_at': createdAt.toIso8601String(),
        'updated_at': updatedAt.toIso8601String(),
        if (meta != null) ...{
          if (meta!.sourceUrl != null) 'source_url': meta!.sourceUrl,
          if (meta!.sourceName != null) 'source_name': meta!.sourceName,
          if (meta!.authors.isNotEmpty) 'authors': meta!.authors,
          if (meta!.comicInfo != null) 'comic_info': meta!.comicInfo!.fields,
          'title': meta!.title,
          'title_jpn': meta!.titleJpn,
          'gid': meta!.gid,
          if (!_needsMetadataRefresh) 'gallery_token': meta!.token,
          'posted': meta!.posted,
          'tags': meta!.tags,
          'category': meta!.category,
          'uploader': meta!.uploader,
          if (meta!.thumbUrl != null) 'thumb': meta!.thumbUrl,
          'filecount': meta!.filecount,
          'filesize': meta!.filesize,
          'rating': meta!.rating,
        },
      };

  factory ConvertTask.fromJson(Map<String, dynamic> json,
      {bool resetActive = false}) {
    final t = ConvertTask(
      localFolder: json['local_folder'] as String?,
      sourceRequest: json['source_request'] is Map
          ? SourceRequest.fromJson(json['source_request'] as Map)
          : null,
      id: json['id'] as String,
      url: json['url'] as String,
      options: ConvertOptions.fromJson(
          (json['options'] as Map?)?.cast<String, dynamic>() ?? const {}),
    );
    t.state = resetActive
        ? TaskState.queued
        : TaskState.values.firstWhere((s) => s.name == json['state'],
            orElse: () => TaskState.queued);
    t.stage = json['stage'] as String? ?? 'queued';
    t._pages = (json['page_files'] as List? ?? const []).cast<String>();
    t._orderApproved = json['order_approved'] == true;
    t.confirmed = json['confirmed'] as bool? ?? false;
    t.pageDone = (json['page_done'] as num?)?.toInt() ?? 0;
    t.pageTotal = (json['page_total'] as num?)?.toInt() ?? 0;
    t.frac = (json['frac'] as num?)?.toDouble();
    t.progressText = json['progress_text'] as String?;
    t.message = json['message'] as String?;
    t.error = json['error'] as String?;
    t.provenance = json['provenance'] as String?;
    t.outputPath = json['output_path'] as String?;
    t.cbzPath = json['cbz_path'] as String?;
    t.retryCount = (json['retry_count'] as num?)?.toInt() ?? 0;
    final ca = json['created_at'];
    if (ca is String) t.createdAt = DateTime.tryParse(ca) ?? DateTime.now();
    final ua = json['updated_at'];
    if (ua is String) t.updatedAt = DateTime.tryParse(ua) ?? DateTime.now();
    final parsed = parseUrl(t.url);
    if (parsed != null) t.parsed = parsed;
    // 恢复轻量元数据(标题/页数等,供 UI 展示;下载阶段会重新拉全量)
    if (json['title'] != null) {
      t.meta = GalleryMeta(
        comicInfo: json['comic_info'] is Map
            ? ComicInfo.fromJson(json['comic_info'] as Map) : null,
        sourceUrl: json['source_url'] as String?,
        sourceName: json['source_name'] as String? ??
            t.sourceRequest?.sourceName ??
            t.sourceRequest?.key,
        authors: (json['authors'] as List?)?.whereType<String>().toList() ??
            t.sourceRequest?.metadata?.authors ??
            const [],
        gid: json['gid'] as int? ?? parsed?.gid ?? 0,
        token: json['gallery_token'] as String? ?? parsed?.token ?? '',
        posted: (json['posted'] as num?)?.toInt(),
        tags: {
          ...?(json['tags'] as List?)?.whereType<String>(),
          ...?t.sourceRequest?.metadata?.tags,
        }.toList(),
        tagNames: t.sourceRequest?.metadata?.tagNames ?? const {},
        site: parsed?.site ?? EhSite.ehentai,
        title: json['title'] as String,
        titleJpn: json['title_jpn'] as String?,
        thumbUrl: json['thumb'] as String?,
        category: json['category'] as String?,
        uploader: json['uploader'] as String?,
        filecount: switch ((json['filecount'] as num?)?.toInt()) {
          final n? when n > 0 => n,
          _ => null,
        },
        filesize: switch ((json['filesize'] as num?)?.toInt()) {
          final n? when n > 0 => n,
          _ => null,
        },
        rating: (json['rating'] as num?)?.toDouble(),
      );
    }
    return t;
  }
}

/// 协调器广播事件(跨 isolate 走 JSON)。
class CoordinatorEvent {
  const CoordinatorEvent(this.type, {this.taskId, this.data});

  /// task | preview | log | done | failed | cancelled | error | browse_result | browse_error
  final String type;
  final String? taskId;
  final Map<String, dynamic>? data;

  Map<String, dynamic> toJson() => {
        'type': type,
        if (taskId != null) 'task_id': taskId,
        if (data != null) 'data': data,
      };

  factory CoordinatorEvent.fromJson(Map<String, dynamic> json) =>
      CoordinatorEvent(
        json['type'] as String,
        taskId: json['task_id'] as String?,
        data: (json['data'] as Map?)?.cast<String, dynamic>(),
      );
}

/// 下载循环内部中断信号(取消/暂停),经 onProgress 回调抛出以在页面粒度生效。
class _TaskInterrupted extends DownloadInterrupt {
  const _TaskInterrupted(this.pause);

  /// true=暂停,false=取消。
  final bool pause;
}

enum _ConfirmDecision { confirm, pause, cancel }

typedef EhClientFactory = EhClient Function(
  Account account,
  EhSession session,
  RateLimiter limiter,
  CancelToken cancelToken,
);

class Coordinator {
  Coordinator({
    Config? config,
    int? maxConcurrency,
    bool persistJobs = true,
    String? jobsDir,
    this.sourceDownload,
    this.galleryAccount,
    this.ehClientFactory,
    PdfConcurrency? pdfConcurrency,
  })  : _pdfConcurrency = pdfConcurrency ?? PdfConcurrency.current,
        config = config ?? Config.load(),
        _concurrencyOverride = maxConcurrency,
        _persistJobs = persistJobs {
    _jobsFile = File(p.join(jobsDir ?? Config.dataDirPath, 'jobs.json'));
    _restore();
    _pump();
  }

  Config config;
  final SourceDownload? sourceDownload;
  final Account Function(String, EhSite)? galleryAccount;
  final EhClientFactory? ehClientFactory;
  final int? _concurrencyOverride;
  int get _maxConcurrency => (_concurrencyOverride ?? 0) > 0
      ? _concurrencyOverride!
      : config.settings.maxConcurrency.clamp(1, 16);
  final bool _persistJobs;
  late final File _jobsFile;

  // The insertion order is also the FIFO scheduling order.
  final _tasksById = <String, ConvertTask>{};
  Iterable<ConvertTask> get _tasks => _tasksById.values;
  final _reservedOutputs = <String>{};
  final _events = StreamController<CoordinatorEvent>.broadcast();
  final _pending = <String, Completer<_ConfirmDecision>>{};
  final _busyAccounts = <String>{};
  final _cancelRequested = <String>{};

  /// AAH 密钥的余额、冷却和轮询状态必须跨任务共享。
  /// 每个任务单独建池会让并发任务重复选中同一把密钥。
  AahKeyPool? _aahKeyPool;

  /// taskId → 是否同时删除已下载文件(缓存图片与 PDF/CBZ 产物)。
  final _removeRequested = <String, ({bool cache, bool output})>{};
  final _pauseRequested = <String>{};
  final _runningDownloads = <String>{};
  int _active = 0;

  /// taskId → 运行中下载任务的取消令牌:取消/暂停立即中止在途请求
  /// (参考 JHenTai gallery 级 cancelToken),.part 断点保留。
  final _tokens = <String, CancelToken>{};
  final _packTokens = <String, CancelToken>{};

  /// PDF 封装段(组装 PDF + CBZ)并发上限。与下载槽位相互独立:
  /// 一个画廊下载完成即释放下载槽,下一个排队画廊立刻开始下载,
  /// 封装在同段并行进行(参考 JHenTai 下载/归档分层,避免下载被
  /// 本地封装阻塞)。可从设置调整(pack_concurrency)。
  final PdfConcurrency _pdfConcurrency;
  int get _buildConcurrency =>
      _pdfConcurrency.effectivePacks(config.settings.packConcurrency);
  final _builds = <Future<void>>{};
  final _buildQueue = Queue<({ConvertTask task, List<String> imagePaths})>();
  int _accountCursor = 0;
  int _seq = 0;
  bool _inBatch = false;
  bool _batchNeedsPersist = false;
  bool _batchNeedsPump = false;
  DateTime _lastPersist = DateTime.fromMillisecondsSinceEpoch(0);

  Future<TagDb?>? _tagDbFuture;

  /// PDF/CBZ 封装池:整个封装(读文件/转码/序列化/CBZ)在池 worker 中执行,
  /// 避免阻塞协调器事件循环,多画廊真并行(大小 = pack_concurrency)。
  IsolatePool? _packPoolInst;
  IsolatePool get _packPool =>
      _packPoolInst ??= IsolatePool(size: _pdfConcurrency.maxPacks);
  IsolatePool? _pagePoolInst;
  IsolatePool get _pagePool =>
      _pagePoolInst ??= IsolatePool(size: _pdfConcurrency.pageWorkers);

  /// 账号 id → 「我的标签」配置缓存(一次拉取,会话内复用)。
  final _myTagsCache = <String, ({MyTags? tags, DateTime until})>{};

  Stream<CoordinatorEvent> get events => _events.stream;

  List<ConvertTask> get tasks => List.unmodifiable(_tasks);

  ConvertTask? taskById(String id) => _tasksById[id];

  /// 重新载入配置文件(UI 修改账号/密钥/设置后调用;新任务立即生效)。
  void reloadConfig() {
    config = Config.load();
    // 新配置的密钥列表在后续任务中生效；进行中的任务仍安全地持有旧池。
    _aahKeyPool = null;
    _tagDbFuture = null;
    _myTagsCache.clear();
    _pump();
  }

  /// 提交 URL 入队;URL 非法时任务直接进入 failed 并广播,不抛异常
  /// (批量队列里一行坏 URL 不应打断其余行)。
  ConvertTask submit(String url, ConvertOptions options) =>
      submitBatch([url], options).single;

  List<ConvertTask> submitBatch(List<String> urls, ConvertOptions options) {
    final active = <String, ConvertTask>{
      for (final task in _tasks)
        if (_isActive(task) && task.parsed != null) task._inputKey!: task,
    };
    final results = <ConvertTask>[];
    final initialCount = _tasks.length;
    for (final url in urls) {
      final parsed = parseUrl(url);
      final task = ConvertTask(id: _newId(), url: url, options: options)
        ..parsed = parsed;
      final existing = active[task._inputKey];
      if (existing != null) {
        results.add(existing);
        continue;
      }
      _tasksById[task.id] = task;
      results.add(task);
      if (parsed == null) {
        task.state = TaskState.failed;
        task.stage = 'failed';
        task.error = '无法识别的 URL: $url';
        task.message = task.error;
        _emit(task,
            type: 'failed',
            details: {'stage': 'parsing', 'reason': '无法识别输入地址'});
      } else {
        active[task._inputKey!] = task;
        _emit(task);
      }
    }
    if (_tasks.length != initialCount) {
      _persist(force: true);
      _pump();
    }
    return results;
  }

  ConvertTask submitFolder(String folder, ConvertOptions options) {
    final path = p.normalize(p.absolute(folder));
    return _submitInput(ConvertTask(
        id: _newId(),
        url: Uri.directory(path).toString(),
        localFolder: path,
        options: options));
  }

  ConvertTask submitSource(SourceRequest request, ConvertOptions options) =>
      _submitInput(ConvertTask(
          id: _newId(),
          url: request.taskUri.toString(),
          sourceRequest: request,
          options: options));

  ConvertTask _submitInput(ConvertTask task) {
    for (final other in _tasks) {
      if (_isActive(other) && other._inputKey == task._inputKey) return other;
    }
    _tasksById[task.id] = task;
    _emit(task);
    _persist(force: true);
    _pump();
    return task;
  }

  bool confirmPageOrder(String id, List<int> order) {
    final t = taskById(id);
    if (t == null ||
        t.state != TaskState.awaitingConfirm ||
        t.stage != 'review_pages' ||
        order.isEmpty ||
        order.length != t._pages.length ||
        order.toSet().length != order.length ||
        order.any((i) => i < 0 || i >= order.length)) return false;
    t._pages = [for (final i in order) t._pages[i]];
    t._orderApproved = true;
    _queueBuild(t, t._pages);
    _persist(force: true);
    _pump();
    return true;
  }

  bool setPdfPassword(String id, String password) {
    final t = taskById(id);
    if (t == null ||
        t.stage != 'pdf_password' ||
        t.state != TaskState.awaitingConfirm ||
        !t.options.encryptPdf ||
        t._pages.isEmpty ||
        !isValidPdfPassword(password)) return false;
    t._pdfPassword = password;
    _queueBuild(t, t._pages);
    _persist(force: true);
    _pump();
    return true;
  }

  void _queueBuild(ConvertTask t, List<String> pages) {
    if (t.options.encryptPdf && t._pdfPassword == null) {
      t._pages = pages;
      t.state = TaskState.awaitingConfirm;
      t.stage = 'pdf_password';
      t.message = '等待设置 PDF 密码';
      _emit(t);
      _persist(force: true);
      return;
    }
    t.state = TaskState.running;
    t.stage = 'waiting_build';
    t.message = '等待封装';
    _buildQueue.add((task: t, imagePaths: pages));
    _emit(t);
  }

  /// 确认转前预览,继续执行。返回 false 表示任务不在待确认状态。
  bool confirm(String taskId) {
    final t = taskById(taskId);
    if (t == null ||
        t.state != TaskState.awaitingConfirm ||
        (t.stage == 'review_pages' || t.stage == 'pdf_password') ||
        _pauseRequested.contains(taskId) ||
        _cancelRequested.contains(taskId)) {
      return false;
    }
    if (t.progressText == '已暂停') t.progressText = null;
    if (t.sourceRequest?.sourceName != null) {
      t.confirmed = true;
      t.state = TaskState.queued;
      t.stage = 'queued';
      _emit(t);
      _persist(force: true);
      _pump();
      return true;
    }
    final pending = _pending.remove(taskId);
    if (pending == null) return false;
    t.state = TaskState.running;
    t.confirmed = true; // 已确认:后续暂停/恢复不再要求二次确认
    t.updatedAt = DateTime.now();
    _emit(t);
    _persist(force: true);
    if (!pending.isCompleted) pending.complete(_ConfirmDecision.confirm);
    return true;
  }

  /// 取消任务:排队/待确认/已暂停立即取消;运行中立即中止在途请求
  /// (CancelToken,下载中的 .part 保留,恢复任务时续传)。
  bool cancel(String taskId) {
    final t = taskById(taskId);
    if (t == null) return false;
    switch (t.state) {
      case TaskState.queued:
      case TaskState.awaitingConfirm:
      case TaskState.paused:
        _pauseRequested.remove(taskId);
        final pending = _pending.remove(taskId);
        if (pending != null && !pending.isCompleted) {
          pending.complete(_ConfirmDecision.cancel);
        }
        t.state = TaskState.cancelled;
        t.stage = 'cancelled';
        t.message = '已取消';
        _emit(t, type: 'cancelled');
        _persist(force: true);
        _pump();
        return true;
      case TaskState.running:
        _cancelRequested.add(taskId);
        if (_buildQueue.any((item) => item.task.id == taskId)) {
          _buildQueue.removeWhere((item) => item.task.id == taskId);
          _finishCancelled(t);
          unawaited(_removeTaskAfterFinish(t));
          _pump();
          return true;
        }
        t.message = '取消中...';
        _emit(t);
        _tokens[taskId]?.cancel('cancelled'); // 中止在途请求 → 立即生效
        _packTokens[taskId]?.cancel('cancelled');
        return true;
      case TaskState.done:
      case TaskState.failed:
      case TaskState.cancelled:
        return false;
    }
  }

  /// 暂停任务:排队立即暂停;运行中立即中止在途请求(CancelToken,
  /// 已下载 .part 保留,继续时断点续传)。
  bool pause(String taskId) {
    final t = taskById(taskId);
    if (t == null) return false;
    switch (t.state) {
      case TaskState.queued:
        _pauseRequested.remove(taskId);
        t.state = TaskState.paused;
        t.stage = 'paused';
        t.message = '已暂停';
        _emit(t);
        _persist(force: true);
        _pump();
        return true;
      case TaskState.awaitingConfirm:
        if (_cancelRequested.contains(taskId)) return false;
        if (_pauseRequested.contains(taskId)) return true;
        final pending = _pending.remove(taskId);
        if (t.stage == 'review_pages' ||
            t.stage == 'pdf_password' ||
            pending == null) {
          _setPaused(t);
          return true;
        }
        _pauseRequested.add(taskId);
        if (!pending.isCompleted) pending.complete(_ConfirmDecision.pause);
        t.message = '暂停中...';
        _emit(t);
        return true;
      case TaskState.running:
        if (t.stage == 'building' ||
            t.stage == 'packing' ||
            t.stage == 'waiting_build' ||
            _buildQueue.any((item) => item.task.id == taskId)) {
          return false; // 封装支持取消/删除，不支持中间 PDF 状态续作。
        }
        _pauseRequested.add(taskId);
        t.message = '暂停中...';
        _emit(t);
        _tokens[taskId]?.cancel('paused'); // 中止在途请求 → 立即生效
        return true;
      case TaskState.paused:
      case TaskState.done:
      case TaskState.failed:
      case TaskState.cancelled:
        return false;
    }
  }

  /// 继续已暂停任务(重新入队)。
  bool resume(String taskId) {
    final t = taskById(taskId);
    if (t == null || t.state != TaskState.paused) return false;
    _pauseRequested.remove(taskId);
    t.state = TaskState.queued;
    t.stage = 'queued';
    if (t.progressText == '已暂停') t.progressText = null;
    t.message = '已恢复排队';
    _emit(t);
    _persist(force: true);
    _pump();
    return true;
  }

  /// 重新尝试失败或已取消的任务。已下载图片与 .part 文件保留，下载器会
  /// 自动复用缓存或从断点继续；已确认的预览也不会重复弹出。
  bool retryTask(String taskId) {
    final t = taskById(taskId);
    if (t == null ||
        (t.state != TaskState.failed && t.state != TaskState.cancelled)) {
      return false;
    }
    if (_tasks.any((other) =>
        _isActive(other) &&
        other._inputKey != null &&
        other._inputKey == t._inputKey)) {
      return false;
    }
    _cancelRequested.remove(taskId);
    _pauseRequested.remove(taskId);
    _removeRequested.remove(taskId);
    t.state = TaskState.queued;
    t.stage = 'queued';
    t.error = null;
    t.message = '重新尝试，等待调度';
    t.frac = null;
    t.progressText = null;
    t.retryCount++;
    _emit(t);
    _persist(force: true);
    _pump();
    return true;
  }

  // A bulk command is synchronous. Persist its final queue once and schedule
  // only after every task has seen the command, including on partial failure.
  int _batchTaskChanges(int Function() change) {
    _inBatch = true;
    try {
      return change();
    } finally {
      _inBatch = false;
      final save = _batchNeedsPersist, pump = _batchNeedsPump;
      _batchNeedsPersist = _batchNeedsPump = false;
      if (save) _persist(force: true);
      if (pump) _pump();
    }
  }

  /// 重新尝试队列中全部失败任务。
  int retryAllFailed() => _batchTaskChanges(() {
    final ids = _tasks
        .where((t) => t.state == TaskState.failed)
        .map((t) => t.id)
        .toList(growable: false);
    var count = 0;
    for (final id in ids) {
      if (retryTask(id)) count++;
    }
    return count;
  });

  /// 暂停全部活动任务(排队/运行/待确认),返回生效数量。
  int pauseAll() => _batchTaskChanges(() {
    var n = 0;
    for (final t in _tasks.toList()) {
      if (pause(t.id)) n++;
    }
    return n;
  });

  /// 继续全部已暂停任务,返回生效数量。
  int resumeAll() => _batchTaskChanges(() {
    var n = 0;
    for (final t in _tasks.toList()) {
      if (resume(t.id)) n++;
    }
    return n;
  });

  /// 删除任务:排队/待确认/暂停/终态立即移除;运行中的先请求取消,
  /// 到阶段边界结束后移除。
  ///
  /// [deleteFiles] 为 true 时同时删除该任务的已下载文件
  /// (缓存图片目录 cache/{gid} 与 PDF/CBZ 产物),镜像 JHenTai 的
  /// deleteTaskAndImages 菜单项。
  bool removeTask(String taskId,
      {bool deleteFiles = false, bool deleteCache = false}) {
    final t = taskById(taskId);
    if (t == null) return false;
    final cleanup = (cache: deleteCache || deleteFiles, output: deleteFiles);
    if (t.state == TaskState.running) {
      _removeRequested[taskId] = cleanup;
      cancel(taskId);
      return true;
    }
    if (cleanup.cache) {
      unawaited(_deleteTaskFiles(t, deleteOutput: cleanup.output));
    }
    _pauseRequested.remove(taskId);
    final pending = _pending.remove(taskId);
    if (pending != null && !pending.isCompleted) {
      pending.complete(_ConfirmDecision.cancel);
    }
    _tasksById.remove(t.id);
    unawaited(_releaseImport(t));
    _emitRemoved(taskId);
    _persist(force: true);
    _pump();
    return true;
  }

  /// 移除已确认且仍处于原终态的任务，返回移除数量。无确认范围时只清理记录。
  int clearFinished({
    Map<String, TaskState>? confirmedTasks,
    bool deleteFiles = false,
    bool deleteCache = false,
  }) {
    if ((deleteFiles || deleteCache) && confirmedTasks == null) {
      throw ArgumentError.notNull('confirmedTasks');
    }
    final removed = <ConvertTask>[];
    _tasksById.removeWhere((id, t) {
      if (confirmedTasks != null && confirmedTasks[id] != t.state) return false;
      final terminal = t.state == TaskState.done ||
          t.state == TaskState.failed ||
          t.state == TaskState.cancelled;
      if (terminal) {
        removed.add(t);
      }
      return terminal;
    });
    for (final task in removed) {
      if (deleteFiles || (deleteCache && task.state == TaskState.done)) {
        unawaited(_deleteTaskFiles(
          task,
          deleteOutput: deleteFiles,
          protectRetainedExports: true,
        ));
      }
      unawaited(_releaseImport(task));
      _emitRemoved(task.id);
    }
    if (removed.isNotEmpty) _persist(force: true);
    return removed.length;
  }

  /// 清空全部任务:非运行态立即移除,运行态取消后在阶段边界移除。
  /// 返回仍在排空中的运行态任务数。
  int clearAll() => _batchTaskChanges(() {
    var draining = 0;
    for (final t in _tasks.toList()) {
      if (t.state == TaskState.queued ||
          t.state == TaskState.awaitingConfirm ||
          t.state == TaskState.running) {
        cancel(t.id);
      }
      if (t.state == TaskState.running) {
        _removeRequested[t.id] = (cache: false, output: false);
        draining++;
      } else {
        _tasksById.remove(t.id);
        unawaited(_releaseImport(t));
        _emitRemoved(t.id);
      }
    }
    _persist(force: true);
    return draining;
  });

  // ---------------------------------------------------------------- 浏览

  /// 收藏夹解析:用账号 cookie 拉取收藏夹页并解析图廊条目列表。
  Future<GalleryBrowsePage> browseFavorites({
    EhSite? site,
    String? cursor,
    String? accountName,
  }) async {
    final account = config.findAccount(accountName);
    final s = site ??
        (account?.exhentaiOk == true ? EhSite.exhentai : EhSite.ehentai);
    final client = _clientFor(account);
    try {
      final html = await client.favoritesPageHtml(site: s, cursor: cursor);
      return GalleryBrowsePage(
        entries: client.parseGalleryEntries(html, s),
        nextCursor: client.parseNextGalleryCursor(html),
      );
    } finally {
      client.dio.close(force: true);
    }
  }

  /// 搜索结果解析:图廊列表页解析,供勾选入队。
  Future<GalleryBrowsePage> browseSearch(
    String term, {
    EhSite? site,
    String? cursor,
    String? accountName,
  }) async {
    final account = config.findAccount(accountName);
    final s = site ??
        (account?.exhentaiOk == true ? EhSite.exhentai : EhSite.ehentai);
    final client = _clientFor(account);
    try {
      final html = await client.searchPageHtml(term, site: s, cursor: cursor);
      final entries = client.parseGalleryEntries(html, s);
      final nextCursor = client.parseNextGalleryCursor(html);
      if (entries.isEmpty) {
        return GalleryBrowsePage(entries: entries, nextCursor: nextCursor);
      }
      try {
        final metadata = await client.metadataBatch(entries, s);
        return GalleryBrowsePage(
          entries: applyJapaneseSearchTitles(entries, metadata),
          nextCursor: nextCursor,
        );
      } catch (_) {
        // gdata 暂时失败时仍返回 HTML 搜索结果，避免整个导入页不可用。
        return GalleryBrowsePage(entries: entries, nextCursor: nextCursor);
      }
    } finally {
      client.dio.close(force: true);
    }
  }

  EhClient _clientFor(Account? account) {
    final route =
        config.settings.sourceNetwork(officialGalleryScript, account?.proxy);
    final session = EhSession(
      account: account,
      proxy: route.proxy,
      userAgent: config.settings.userAgent ?? EhSession.defaultUserAgent,
    );
    final limiter = RateLimiter(
      minInterval: Duration(
          milliseconds: ((account?.throttleSeconds ?? 3.0) * 1000).round()),
    );
    final timeout = Duration(seconds: config.settings.timeoutSeconds);
    return EhClient(
      session: session,
      limiter: limiter,
      connectTimeout: timeout,
      receiveTimeout: timeout,
      retryAttempts: config.settings.retryAttempts,
      directDns: route.directDns,
      ehViewerDirect: route.ehViewerDirect,
      domainFronting: config.settings.domainFronting,
    );
  }

  // ---------------------------------------------------------------- 流水线

  void _pump() {
    if (_disposed) return;
    if (_inBatch) {
      _batchNeedsPump = true;
      return;
    }
    // 下载段:配额内的排队任务立即开始下载
    while (_active < _maxConcurrency) {
      ConvertTask? next;
      // FIFO:列表保持 [旧→新](submit/restore 尾插),从头部取最久排队的任务。
      // 并做账号级调度:目标账号全忙时跳过(任务保持排队等账号释放,
      // 不再占用下载槽空等 5 分钟超时)。
      for (final t in _tasks) {
        if (t.state != TaskState.queued || _runningDownloads.contains(t.id)) {
          continue;
        }
        final parsed = t.parsed;
        if (parsed == null) {
          next = t;
          break;
        }
        final profile = t.options.galleryProfileId;
        if (profile != null) {
          if (_busyAccounts.contains('venera:ehentai:$profile')) continue;
          next = t;
          break;
        }
        final cands = _accountCandidates(parsed.site, t.options.accountName);
        if (cands.isEmpty) {
          next = t; // 无可用账号 → 启动并快速失败给出明确错误
          break;
        }
        if (cands.every((a) => _busyAccounts.contains(a.id))) continue;
        next = t;
        break;
      }
      if (next == null) break;
      final task = next;
      _active++;
      _runningDownloads.add(task.id);
      Diagnostics.forTask(task.id, () => _runDownload(task))
          .then((imagePaths) async {
        _active--;
        _runningDownloads.remove(task.id);
        if (_disposed) return;
        if (imagePaths != null && identical(_tasksById[task.id], task)) {
          task.progressText = null;
          task.frac = null;
          // 下载完成 → 进入封装队列(独立槽位),下载槽立刻腾给下一画廊
          if (_cancelRequested.contains(task.id)) {
            _finishCancelled(task);
            await _removeTaskAfterFinish(task);
          } else if (_pauseRequested.remove(task.id)) {
            _setPaused(task);
          } else if ((task.options.reviewPages || task.localFolder != null) &&
              !task._orderApproved) {
            task._pages = imagePaths;
            task.state = TaskState.awaitingConfirm;
            task.stage = 'review_pages';
            task.pageTotal = imagePaths.length;
            task.message = '图片已就绪，等待确认页序';
            _emit(task);
            _persist(force: true);
          } else {
            _queueBuild(task, imagePaths);
          }
        } else if (_removeRequested.containsKey(task.id)) {
          // 未进入封装的终态任务:移除清理在此收尾
          await _removeTaskAfterFinish(task);
        }
        _pump();
      });
    }
    // 封装段:下载完成的画廊逐个组装 PDF/(CBZ),与下载并行
    while (_builds.length < _buildConcurrency && _buildQueue.isNotEmpty) {
      final item = _buildQueue.removeFirst();
      final build = Diagnostics.forTask(
              item.task.id, () => _postProcess(item.task, item.imagePaths))
          .whenComplete(() => _removeTaskAfterFinish(item.task));
      _builds.add(build);
      build.whenComplete(() {
        _builds.remove(build);
        _pump();
      });
    }
    // Release idle decoder heaps after the last mobile archive finishes.
    if (_pdfConcurrency.mobile && _builds.isEmpty) _releasePools();
  }

  void _releasePools() {
    _packPoolInst?.dispose();
    _pagePoolInst?.dispose();
    _packPoolInst = null;
    _pagePoolInst = null;
  }

  /// 运行中任务被删除(removeTask 删除文件选项)后的收尾:
  /// 清理已下载文件并把任务移出队列、广播 removed。
  Future<void> _removeTaskAfterFinish(ConvertTask task) async {
    final cleanup = _removeRequested.remove(task.id);
    if (cleanup == null) return;
    if (cleanup.cache) {
      await _deleteTaskFiles(task, deleteOutput: cleanup.output);
    }
    if (_tasksById.remove(task.id) != null) {
      await _releaseImport(task);
      _emitRemoved(task.id);
      _persist(force: true);
    }
  }

  Future<List<String>> _downloadFromSource(
      ConvertTask task, CancelToken token) {
    final download = sourceDownload ?? (throw StateError('此客户端未加载图源引擎'));
    final request = task.sourceRequest!;
    final dir = _sourceCache(task);
    final meter = DownloadSpeedMeter(fromZero: true);
    var position = '', speed = '';
    void publish() {
      if (token.isCancelled || _disposed) return;
      task.progressText = [
        if (position.isNotEmpty) position,
        if (speed.isNotEmpty) speed
      ].join(' · ');
      _emit(task);
    }

    void progress(int done, int total) {
      if (token.isCancelled || _disposed) return;
      if (request.archiveId == null) {
        task.pageDone = done;
        task.pageTotal = total;
        position = total > 0 ? '$done / $total 页' : '$done 页';
      } else {
        task.frac = total > 0 ? (done / total).clamp(0, 1) : null;
        position = total > 0
            ? '${humanReadableSize(done)} / ${humanReadableSize(total)}'
            : humanReadableSize(done);
      }
      publish();
    }

    if (download is! MeteredSourceDownload) {
      return download(request, dir, token, progress);
    }
    Timer? idle;
    return download(request, dir, token, progress, onBytes: (received) {
      if (received <= 0 || token.isCancelled || _disposed) return;
      speed = meter.update(received);
      publish();
      idle?.cancel();
      idle = Timer(const Duration(seconds: 2), () {
        speed = meter.update(received);
        publish();
      });
    }).whenComplete(() => idle?.cancel());
  }

  /// 下载段:解析元数据 → 转前预览/确认 → 下载图片。
  /// 下载成功返回图片路径(由 [_pump] 调度进入封装段);其余情况返回
  /// null(paused/cancelled/failed 均已就地收尾状态)。
  Future<List<String>?> _runDownload(ConvertTask t) async {
    Account? leased;
    EhClient? ownedClient;
    // 本轮运行的取消令牌:取消/暂停 → 立即中止在途请求(.part 保留续传)
    final token = CancelToken();
    _tokens[t.id] = token;
    void releaseResources() {
      ownedClient?.dio.close(force: true);
      ownedClient = null;
      if (identical(_tokens[t.id], token)) _tokens.remove(t.id);
      final currentLease = leased;
      if (currentLease != null) {
        _busyAccounts.remove(currentLease.id);
        leased = null;
      }
    }

    void checkInterrupted() {
      if (token.isCancelled ||
          _disposed ||
          _cancelRequested.contains(t.id) ||
          _pauseRequested.contains(t.id)) {
        throw const DownloadInterrupt();
      }
    }

    try {
      if (_cancelRequested.contains(t.id)) {
        releaseResources();
        _finishCancelled(t);
        return null;
      }
      if (_pauseRequested.remove(t.id)) {
        releaseResources();
        _setPaused(t);
        return null;
      }
      final willParseMeta = t.parsed != null &&
          t._pages.isEmpty &&
          !(t.meta != null && t.confirmed && !t._needsMetadataRefresh);
      t.state = TaskState.running;
      if (willParseMeta) {
        t.stage = 'parsing';
        if (t.progressText == '已暂停') t.progressText = null;
      }
      // 保留暂停时的进度，直到下载器从实际落盘缓存重新上报。
      _emit(t);

      if (t._pages.isNotEmpty) return t._pages;
      if (t.sourceRequest?.sourceName != null &&
          t.options.requireConfirm &&
          !t.confirmed) {
        t.state = TaskState.awaitingConfirm;
        t.stage = 'preview';
        t.message = '等待确认下载';
        _emit(t);
        _persist(force: true);
        return null;
      }
      if (t.localFolder != null || t.sourceRequest != null) {
        t.stage = t.localFolder != null ? 'scanning' : 'downloading';
        t.progressText = null;
        t.frac = null;
        if (t.sourceRequest?.archiveId != null) {
          t.pageDone = 0;
          t.pageTotal = 0;
        }
        _emit(t);
        final local = t.localFolder == null ? null : await readLocalGallery(t.localFolder!);
        final pages = local?.pages ?? await _downloadFromSource(t, token);
        checkInterrupted();
        if (pages.isEmpty && t.sourceRequest?.archiveId != null) {
          t.state = TaskState.done;
          t.stage = 'done';
          t.message = '归档请求已由图源处理';
          _emit(t, type: 'done');
          _persist(force: true);
          return null;
        }
        if (pages.isEmpty) throw StateError('没有可合成的图片');
        t.meta = local?.meta ?? GalleryMeta(
            gid: 0,
            token: '',
            site: EhSite.ehentai,
            sourceUrl: '',
            sourceName: t.sourceRequest?.sourceName ?? t.sourceRequest?.key,
            authors: t.sourceRequest?.metadata?.authors ?? const [],
            title: t.displayTitle,
            uploader: t.sourceRequest?.metadata?.uploader,
            rating: t.sourceRequest?.metadata?.rating,
            thumbUrl: t.sourceRequest?.metadata?.cover,
            tags: t.sourceRequest?.metadata?.tags ?? const [],
            tagNames: t.sourceRequest?.metadata?.tagNames ?? const {},
            filecount: pages.length);
        return pages;
      }
      final site = t.parsed!.site;
      final galleryProfile = t.options.galleryProfileId;
      final Account account;
      if (galleryProfile != null) {
        final resolve = galleryAccount ?? (throw StateError('此客户端未加载图源账号'));
        account = resolve(galleryProfile, site);
        if ((site == EhSite.exhentai ||
                (t.options.mode == 'archive' &&
                    t.options.source == 'official')) &&
            (account.cookieHeader?.isNotEmpty != true ||
                (site == EhSite.exhentai &&
                    account.igneous?.isNotEmpty != true))) {
          throw StateError('当前图源账号缺少访问该站点或归档的登录凭据');
        }
        _busyAccounts.add(account.id);
        leased = account;
      } else {
        account = await _leaseAccount(
          site,
          t.options.accountName,
          cancelToken: token,
          isActive: () =>
              !_cancelRequested.contains(t.id) &&
              !_pauseRequested.contains(t.id),
        );
        leased = account;
      }
      checkInterrupted();
      final route =
          config.settings.sourceNetwork(officialGalleryScript, account.proxy);
      final session = EhSession(
        account: account,
        proxy: route.proxy,
        userAgent: config.settings.userAgent ?? EhSession.defaultUserAgent,
      );
      final limiter = RateLimiter(
        minInterval:
            Duration(milliseconds: (account.throttleSeconds * 1000).round()),
      );
      final timeout = Duration(seconds: config.settings.timeoutSeconds);
      final client = ehClientFactory?.call(account, session, limiter, token) ??
          EhClient(
            session: session,
            limiter: limiter,
            connectTimeout: timeout,
            receiveTimeout: timeout,
            retryAttempts: config.settings.retryAttempts,
            cancelToken: token,
            directDns: route.directDns,
            ehViewerDirect: route.ehViewerDirect,
            domainFronting: config.settings.domainFronting,
          );
      ownedClient = client;
      final delay = config.settings.pageDelayMilliseconds;
      final direct = DirectDownloader(
        client: client,
        concurrency: config.settings.directConcurrency.clamp(1, 16),
        retries: config.settings.retryAttempts,
        pageDelayMinMs: delay.min,
        pageDelayMaxMs: delay.max,
        cancelToken: token,
      );
      final manager = DownloadManager(
        client: client,
        direct: direct,
        session: session,
        limiter: limiter,
        pool: _aahPool(),
        networkTimeout: timeout,
        archiveConcurrency: config.settings.archiveConcurrency,
      );

      // 1. 元数据。暂停/恢复的任务已持有 meta(含页数/标题),直接跳过
      // 重复解析与预览,从下载阶段继续(修复「暂停后继续重复请求元数据」)。
      GalleryMeta meta;
      // confirmed=true 表示该任务已进入过下载阶段(或无需确认):
      // 暂停/恢复、应用重启后跳过重复解析与预览。
      // 未确认的任务(如重启前停留在待确认)→ 仍需预览与确认。
      final skipMeta =
          t.meta != null && t.confirmed && !t._needsMetadataRefresh;
      if (skipMeta) {
        meta = t.meta!;
      } else {
        t.stage = 'parsing';
        t.progressText = null;
        t.frac = null;
        if (!t.confirmed) {
          t.pageDone = 0;
          t.pageTotal = 0;
        }
        t.message = '解析图廊元数据...';
        _emit(t);
        final rawMeta = await client.metadata(t.parsed!);
        checkInterrupted();
        // 标题语言偏好(移植自 JHenTai preferJapaneseTitle,默认日语原版)
        final enriched =
            t.options.galleryBook?.mergeIntoGallery(rawMeta) ?? rawMeta;
        meta = enriched.withDisplayTitle(config.settings.preferJapaneseTitle);
        t.meta = meta;
        t._needsMetadataRefresh = false;
        t.pageTotal = meta.filecount ?? 0;
        t.message = '元数据就绪';
        _emit(t);
      }

      if (t.options.requireConfirm && !t.confirmed) {
        checkInterrupted();
        // 1.5 画廊页:封面(确认窗口展示)+ My Tags 样式(高亮)+ 缺省体积/发布时间回填;
        // 失败静默,均非必需。
        String? coverUrl;
        final tagStyles = {...?t.options.galleryBook?.tagStyles};
        try {
          final coverHtml =
              await client.galleryPageHtml(t.parsed!, meta.token, page: 0);
          final parsedPage = EhClient.parseGalleryPreviewPage(
            coverHtml,
            t.parsed!,
            meta.token,
          );
          coverUrl = parsedPage.coverUrl;
          tagStyles.addAll(parsedPage.tagStyles);
          final pageMeta = parsedPage.meta;
          final missingSize = meta.filesize == null || meta.filesize! <= 0;
          final missingCount = meta.filecount == null || meta.filecount! <= 0;
          if ((missingSize && pageMeta.filesize != null) ||
              (meta.posted == null && pageMeta.posted != null) ||
              (missingCount && pageMeta.filecount != null) ||
              (meta.category == null && pageMeta.category != null) ||
              (meta.uploader == null && pageMeta.uploader != null)) {
            meta = GalleryMeta(
              gid: meta.gid,
              token: meta.token,
              site: meta.site,
              sourceUrl: meta.sourceUrl,
              sourceName: meta.sourceName,
              authors: meta.authors,
              title: meta.title,
              titleJpn: meta.titleJpn ?? pageMeta.titleJpn,
              thumbUrl: meta.thumbUrl ?? pageMeta.thumbUrl,
              category: meta.category ?? pageMeta.category,
              uploader: meta.uploader ?? pageMeta.uploader,
              posted: meta.posted ?? pageMeta.posted,
              filecount: missingCount ? pageMeta.filecount : meta.filecount,
              filesize: missingSize ? pageMeta.filesize : meta.filesize,
              rating: meta.rating ?? pageMeta.rating,
              tags: meta.tags.isNotEmpty ? meta.tags : pageMeta.tags,
              tagNames: meta.tagNames,
              comicInfo: meta.comicInfo,
            );
            t.meta = meta;
            if (t.pageTotal <= 0 && (meta.filecount ?? 0) > 0) {
              t.pageTotal = meta.filecount!;
            }
          }
        } on DownloadInterrupt {
          rethrow;
        } on DioException catch (e) {
          if (e.type == DioExceptionType.cancel || token.isCancelled) {
            throw const DownloadInterrupt();
          }
        } catch (_) {
          checkInterrupted();
        }
        checkInterrupted();

        // 1.6 「我的标签」配置(移植 JHenTai my_tags_setting,按账号缓存):
        // 画廊页 taglist 不携带颜色时,用关注标签配置补高亮
        // (对应 JHenTai details_page_logic._addColor2WatchedTags)。
        final mtKey =
            '${account.id}/${sha256.convert(utf8.encode(account.cookieHeader ?? ''))}';
        final now = DateTime.now();
        final cachedTags = _myTagsCache[mtKey];
        MyTags? myTags;
        if (cachedTags != null && now.isBefore(cachedTags.until)) {
          myTags = cachedTags.tags;
        } else if (account.cookieHeader?.isNotEmpty == true) {
          try {
            myTags = await client.fetchMyTags();
          } on DownloadInterrupt {
            rethrow;
          } on DioException catch (e) {
            if (e.type == DioExceptionType.cancel || token.isCancelled) {
              throw const DownloadInterrupt();
            }
          } catch (_) {
            checkInterrupted();
          }
          checkInterrupted();
          _myTagsCache.removeWhere((_, value) => !now.isBefore(value.until));
          _myTagsCache[mtKey] = (
            tags: myTags,
            until: now.add(Duration(minutes: myTags == null ? 1 : 10))
          );
        }

        // 2. 转前预览(广播 preview 事件;UI 可展示标题/标签/体积/封面)。
        // 是否显示预览仅由任务的「确认后开始」决定(设置页开关已移除)。
        checkInterrupted();
        final tagDb = await Future.any<TagDb?>([
          _tagDb(),
          token.whenCancel.then<TagDb?>((_) => null),
        ]);
        checkInterrupted();
        t.state = TaskState.awaitingConfirm;
        t.stage = 'preview';
        t.message = '等待确认';
        final pending = Completer<_ConfirmDecision>();
        _pending[t.id] = pending;
        _events.add(CoordinatorEvent(
          'preview',
          taskId: t.id,
          data: {
            'task': t.toJson(),
            'preview': _previewData(meta, tagDb,
                coverUrl: coverUrl,
                tagStyles: tagStyles,
                myTags: myTags,
                imageSize: t.options.effectivePreviewImageSize),
          },
        ));
        if (t.state == TaskState.awaitingConfirm && !pending.isCompleted) {
          _emit(t);
          _persist(force: true);
        }
        final decision = await pending.future;
        if (identical(_pending[t.id], pending)) _pending.remove(t.id);
        if (decision != _ConfirmDecision.confirm) {
          releaseResources();
          if (identical(_tasksById[t.id], t)) {
            if (decision == _ConfirmDecision.pause) {
              if (_cancelRequested.contains(t.id)) {
                _finishCancelled(t);
              } else if (t.state != TaskState.cancelled &&
                  t.state != TaskState.paused) {
                _setPaused(t);
              } else {
                _pauseRequested.remove(t.id);
              }
            } else if (_cancelRequested.contains(t.id) ||
                t.state == TaskState.awaitingConfirm) {
              _finishCancelled(t);
            }
          }
          return null;
        }
        t.state = TaskState.running;
        _emit(t);
      }
      if (_cancelRequested.contains(t.id)) {
        releaseResources();
        _finishCancelled(t);
        return null;
      }
      if (_pauseRequested.remove(t.id)) {
        releaseResources();
        _setPaused(t);
        return null;
      }
      // 已确认过(或无需确认):暂停/恢复、应用重启后不再二次确认
      t.confirmed = true;

      // 3. 下载
      t.stage = 'downloading';
      if (t.progressText == '已暂停') t.progressText = null;
      t.message = '下载中...';
      _emit(t);
      var latestPageText = '';
      var latestSpeed = '';
      final result = await manager.download(
        u: t.parsed!,
        meta: meta,
        cacheRoot: _galleryCacheRoot(t),
        mode: t.options.mode == 'archive'
            ? DownloadMode.archive
            : DownloadMode.direct,
        source: t.options.source,
        dltype: t.options.dltype,
        imageSize: t.options.imageSize,
        cancelToken: token,
        resumeId: t.id,
        onProgress: (done, total) {
          t.pageDone = done;
          t.pageTotal = total;
          t.frac = null; // 页级进度优先
          latestPageText = '$done/$total 页';
          t.progressText = latestSpeed.isEmpty
              ? latestPageText
              : '$latestPageText · $latestSpeed';
          _emit(t);
          // 取消/暂停在页面粒度生效(参考 JHenTai 的逐图检查):抛内部信号
          // 中断下载循环,由 catch 分支统一收尾。
          if (_cancelRequested.contains(t.id)) {
            throw const _TaskInterrupted(false);
          }
          if (_pauseRequested.contains(t.id)) {
            throw const _TaskInterrupted(true);
          }
        },
        onArchiveProgress: (frac, text) {
          // 归档(AAH/官方)字节级进度 → 真实确定进度条
          t.frac = frac.clamp(0, 1);
          t.progressText = text;
          _emit(t);
        },
        onSpeed: (text) {
          latestSpeed = text;
          if (t.stage == 'downloading' && t.frac == null) {
            t.progressText = latestPageText.isEmpty
                ? latestSpeed
                : '$latestPageText · $latestSpeed';
            _emit(t);
          }
        },
      );
      t.provenance = result.provenance;
      t.message = '下载完成(${result.imagePaths.length} 张)';
      t.progressText = '下载完成';
      _emit(t);
      if (_cancelRequested.contains(t.id)) {
        releaseResources();
        _finishCancelled(t);
        return null;
      }
      // 下载段结束:返回图片路径,_pump 调度进入封装段(独立槽位),
      // 下一个排队任务可立即开始下载(不再被本地 PDF 组装阻塞)。
      return result.imagePaths;
    } on _TaskInterrupted catch (e) {
      releaseResources();
      // 下载循环内发出的取消/暂停信号(页面粒度兜底)
      if (e.pause) {
        _setPaused(t);
      } else {
        _finishCancelled(t);
      }
    } on ArchiveResumeException catch (e, st) {
      releaseResources();
      if (_cancelRequested.contains(t.id)) {
        _finishCancelled(t);
      } else if (_pauseRequested.contains(t.id)) {
        _setPaused(t);
      } else {
        Diagnostics.log('warning', 'download', '归档下载暂停，等待续传',
            error: e, stackTrace: st);
        _setPaused(t);
        t.message = '$e';
        t.progressText = '$e';
        _emit(t);
        _persist(force: true);
      }
    } on DownloadInterrupt {
      releaseResources();
      // CancelToken 中止在途请求 → 按当前请求标志立即收尾(.part 保留)
      if (_cancelRequested.contains(t.id)) {
        _finishCancelled(t);
      } else if (_pauseRequested.contains(t.id)) {
        _setPaused(t);
      } else {
        _finishCancelled(t);
      }
    } on EHSiteException catch (e, st) {
      releaseResources();
      if (_cancelRequested.contains(t.id)) {
        _finishCancelled(t);
      } else if (_pauseRequested.contains(t.id)) {
        _setPaused(t);
      } else {
        // 站点级错误(移植自 JHenTai _pauseOnSiteError 语义)
        if (e.shouldPauseAllDownloadTasks) _pauseOthers(t.id);
        _fail(t, e.message, st);
      }
    } on EHParseException catch (e, st) {
      releaseResources();
      if (_cancelRequested.contains(t.id)) {
        _finishCancelled(t);
      } else if (_pauseRequested.contains(t.id)) {
        _setPaused(t);
      } else {
        if (e.shouldPauseAllDownloadTasks) _pauseOthers(t.id);
        _fail(t, e.message, st);
      }
    } on EHImageException catch (e, st) {
      releaseResources();
      if (_cancelRequested.contains(t.id)) {
        _finishCancelled(t);
      } else if (_pauseRequested.contains(t.id)) {
        _setPaused(t);
      } else {
        // 图片错误页(peakHours/exceedLimit 等),按 operation 建议处理
        if (e.operation == EHImageExceptionAfterOperation.pauseAll) {
          _pauseOthers(t.id);
        }
        _fail(t, e.message, st);
      }
    } catch (e, st) {
      releaseResources();
      if (_cancelRequested.remove(t.id)) {
        _finishCancelled(t);
      } else if (_pauseRequested.remove(t.id)) {
        _setPaused(t);
      } else {
        _fail(t, '$e', st, cause: e);
      }
    } finally {
      releaseResources();
    }
    // catch 分支已就地收尾状态,正常返回 null
    return null;
  }

  /// 封装段:组装 PDF(封面可选)+ 可选 CBZ + 收尾状态。
  /// 与下载段相互独立运行;失败/取消/完成均就地收尾状态。
  Future<void> _postProcess(ConvertTask t, List<String> imagePaths) async {
    final pdfPassword = t._pdfPassword;
    t._pdfPassword = null;
    var meta = t.meta;
    if (meta == null) {
      t.stage = 'building';
      _fail(t, '缺少元数据,无法组装 PDF', StackTrace.current);
      return;
    }
    String? reservation;
    final packToken = CancelToken();
    _packTokens[t.id] = packToken;
    if (_cancelRequested.contains(t.id)) packToken.cancel();
    Future<T> cancellable<T>(Future<T> future) => Future.any([
          future,
          packToken.whenCancel
              .then<T>((_) => throw const IsolateTaskCancelled()),
        ]);
    try {
      if (packToken.isCancelled) throw const IsolateTaskCancelled();
      // A local job already waiting for page approval when the app was
      // upgraded has its image order, but no ComicInfo snapshot yet.
      if (t.localFolder != null && meta.comicInfo == null) {
        final local = await cancellable(readLocalGallery(t.localFolder!,
            approvedPageCount: imagePaths.length));
        t.meta = meta = local.meta;
      }
      // 4. PDF 组装(整体在封装池 worker 中执行:转码/save/CBZ 不阻塞协调器,
      //    多画廊经 pack_concurrency 真并行)
      t.stage = 'building';
      t.pageDone = 0;
      t.pageTotal = imagePaths.length;
      t.frac = 0;
      t.progressText = '正在转换 PDF：0%（0 / ${imagePaths.length}）';
      t.message = t.progressText;
      _emit(t);
      // 封面只由首页/任务配置控制；设置页不再保留重复开关。
      final wantCover = t.options.cover;
      final needTags = meta.tags.isNotEmpty &&
          (wantCover || t.options.cbz); // CBZ 的 ComicInfo 也汉化
      final tagDb = needTags ? await cancellable(t.localFolder == null
          ? _tagDb() : TagDb.loadOrNull(Config.dataDirPath)) : null;
      final outDir = t.options.outputDir ?? config.downloadDir;
      await Directory(outDir).create(recursive: true);
      final title = galleryOutputBaseName(meta);
      var outBase = title;
      if (t.parsed == null) {
        var suffix = 1;
        while (_reservedOutputs
                .contains(p.normalize(p.absolute(outDir, outBase))) ||
            FileSystemEntity.typeSync(p.join(outDir, '$outBase.pdf'),
                    followLinks: false) !=
                FileSystemEntityType.notFound ||
            (t.options.cbz &&
                FileSystemEntity.typeSync(p.join(outDir, '$outBase.cbz'),
                        followLinks: false) !=
                    FileSystemEntityType.notFound)) {
          outBase = '$title (${++suffix})';
        }
      }
      final outFile = p.join(outDir, '$outBase.pdf');
      final cbzFile = t.options.cbz ? p.join(outDir, '$outBase.cbz') : null;
      // 检测输出文件冲突(同名标题/同 gid 不同站点 → 同一目标文件):
      // 并发封装同一目标会互相覆盖,拒绝后一个
      final conflicting = _tasks.where((other) =>
          !identical(other, t) &&
          t.parsed != null &&
          other.parsed != null &&
          _isActive(other) &&
          other.meta != null &&
          p.normalize(p.join(other.options.outputDir ?? config.downloadDir,
                  '${galleryOutputBaseName(other.meta!)}.pdf')) ==
              p.normalize(outFile));
      final key = p.normalize(p.absolute(outDir, outBase));
      if (conflicting.isNotEmpty || !_reservedOutputs.add(key)) {
        throw StateError('相同输出文件名的任务已在队列中,已拒绝并发封装: $outFile');
      }
      reservation = key;
      await PdfBuilder.buildInWorker(
        packPool: _packPool,
        pagePool: _pagePool,
        concurrency: _pdfConcurrency,
        cancelToken: packToken,
        options: PdfBuildOptions(
          password: t.options.encryptPdf
              ? (pdfPassword ?? (throw StateError('需要 PDF 密码')))
              : null,
          imagePaths: imagePaths,
          outPath: outFile,
          cbzPath: cbzFile,
          numberPages: t.localFolder != null ||
              t.sourceRequest != null ||
              t._orderApproved,
          meta: meta,
          quality: t.options.quality,
          compressImages: t.options.compressImages,
          coverEnabled: wantCover,
          normalizeImageSize: config.settings.normalizeImageSize,
          cjkFont: config.settings.cjkFont,
          fontDataDir: Config.dataDirPath,
          proxy: config.settings.effectiveGlobalProxy,
          userAgent: config.settings.userAgent,
          tagNamespaces: tagDb?.namespaces ?? const {},
          tagTags: tagDb?.tags ?? const {},
        ),
        onProgress: (done, total) {
          final percent = total <= 0 ? 100 : ((done / total) * 100).round();
          t.pageDone = done;
          t.pageTotal = total;
          t.frac = total <= 0 ? 1 : (done / total).clamp(0, 1);
          t.progressText = '正在转换 PDF：$percent%（$done / $total）';
          t.message = t.progressText;
          _emit(t);
        },
      );
      t.outputPath = outFile;
      if (cbzFile != null) t.cbzPath = cbzFile;

      if (_cancelRequested.contains(t.id)) {
        _finishCancelled(t, note: '已取消(产物已生成)');
        return;
      }
      // 封装阶段不接受暂停(产物生成中):清除悬空请求,任务按完成收尾
      _pauseRequested.remove(t.id);
      t._pages = const [];
      t._orderApproved = false;
      t.state = TaskState.done;
      t.stage = 'done';
      t.pageDone = t.pageTotal;
      t.message = '完成';
      await _releaseImport(t);
      if (config.settings.clearCacheOnExit && t.sourceRequest != null) {
        try {
          await clearSourcePages(_sourceCache(t));
        } on FileSystemException {/* Export is complete. */}
      }
      if (config.settings.clearCacheOnExit && t.parsed != null) {
        final cache =
            Directory(p.join(_galleryCacheRoot(t), '${t.parsed!.gid}'));
        final cacheInUse = t.options.galleryProfileId == null &&
            _tasks.any((other) =>
                !identical(other, t) &&
                _isActive(other) &&
                (other.parsed ?? parseUrl(other.url))?.gid == t.parsed!.gid);
        // 保留其他未完成任务共享的缓存，以及自定义输出所在目录。
        if (!cacheInUse &&
            !p.isWithin(cache.path, outFile) &&
            (cbzFile == null || !p.isWithin(cache.path, cbzFile))) {
          try {
            await clearGalleryCache(cache);
            await _pruneEmptySourceCache(t);
          } catch (error, st) {
            Diagnostics.log('warning', 'cache', '完成任务后清理缓存失败',
                error: error, stackTrace: st);
            t.message = '完成（缓存清理失败：$error）';
          }
        }
      }
      _emit(t, type: 'done');
      _persist(force: true);
    } catch (e, st) {
      if (packToken.isCancelled || e is IsolateTaskCancelled) {
        _finishCancelled(t);
        return;
      }
      _fail(t, '$e', st, cause: e);
    } finally {
      _reservedOutputs.remove(reservation);
      _packTokens.remove(t.id);
    }
  }

  /// 暂停其他活动任务(配额类站点错误时避免继续空耗请求,
  /// 移植自 JHenTai _pauseOnSiteError(pauseAll: true))。
  void _pauseOthers(String exceptId) {
    for (final other in _tasks.toList()) {
      if (other.id == exceptId) continue;
      if (other.state == TaskState.queued ||
          other.state == TaskState.running ||
          other.state == TaskState.awaitingConfirm) {
        pause(other.id);
      }
    }
  }

  void _setPaused(ConvertTask t) {
    _pauseRequested.remove(t.id);
    t.state = TaskState.paused;
    t.stage = 'paused';
    t.progressText = '已暂停';
    t.message = '已暂停(继续后断点续传)';
    _emit(t);
    _persist(force: true);
  }

  void _finishCancelled(ConvertTask t, {String? note}) {
    t._pdfPassword = null;
    _cancelRequested.remove(t.id);
    _pauseRequested.remove(t.id);
    t.state = TaskState.cancelled;
    t.stage = 'cancelled';
    t.message = note ?? '已取消';
    _emit(t, type: 'cancelled');
    _persist(force: true);
  }

  // ---------------------------------------------------------------- 账号租约

  /// 租借账号:按站点过滤(exhentai 需 igneous/已探明权限),轮询空闲账号;
  /// 全部被占时等待释放(500ms 轮询,最长 5 分钟)。
  /// [isActive] 为 false(任务被取消/暂停)时立即中断等待。
  Future<Account> _leaseAccount(
    EhSite site,
    String? name, {
    CancelToken? cancelToken,
    bool Function()? isActive,
  }) async {
    final deadline = DateTime.now().add(const Duration(minutes: 5));
    while (true) {
      if ((cancelToken?.isCancelled ?? false) ||
          (isActive != null && !isActive())) {
        throw const DownloadInterrupt(); // 取消/暂停立即生效
      }
      final candidates = _accountCandidates(site, name);
      if (candidates.isEmpty) {
        throw StateError(name != null
            ? '账号 $name 不存在或不可用于 ${site.host}(请在「账号管理」中检查账号名称与启用状态)'
            : '没有可用于 ${site.host} 的启用账号:请在「账号管理」中通过剪切板或浏览器导入 Cookie 并启用该账号');
      }
      for (var i = 0; i < candidates.length; i++) {
        _accountCursor %= candidates.length;
        final a = candidates[_accountCursor++];
        if (!_busyAccounts.contains(a.id)) {
          _busyAccounts.add(a.id);
          return a;
        }
      }
      if (DateTime.now().isAfter(deadline)) {
        throw StateError('所有账号均被其他任务占用,等待超时');
      }
      if (cancelToken == null) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      } else {
        final done = Completer<void>();
        final timer = Timer(const Duration(milliseconds: 500), () {
          if (!done.isCompleted) done.complete();
        });
        try {
          await Future.any<void>([
            done.future,
            cancelToken.whenCancel.then<void>((_) {}),
          ]);
        } finally {
          timer.cancel();
        }
      }
    }
  }

  List<Account> _accountCandidates(EhSite site, String? name) {
    final base = config.accounts
        .where((a) => a.enabled && (name == null || a.name == name))
        .toList();
    if (site == EhSite.exhentai) {
      return base
          .where((a) =>
              a.exhentaiOk == true ||
              (a.exhentaiOk == null && (a.igneous?.isNotEmpty ?? false)))
          .toList();
    }
    return base;
  }

  bool _isActive(ConvertTask task) =>
      task.state == TaskState.queued ||
      task.state == TaskState.running ||
      task.state == TaskState.awaitingConfirm ||
      task.state == TaskState.paused;

  /// 批量清理还要保护确认范围外的已生成产物。
  bool _outputUsedByPeer(
    ConvertTask task,
    String outputPath, {
    required bool protectRetainedExports,
  }) {
    final target = p.absolute(outputPath);
    return _tasks.any((other) {
      if (identical(other, task)) return false;
      if (protectRetainedExports) {
        for (final path in [other.outputPath, other.cbzPath]) {
          if (path != null && p.equals(p.absolute(path), target)) return true;
        }
      }
      final otherMeta = other.meta;
      if (otherMeta == null || !_isActive(other)) return false;
      final outDir = other.options.outputDir ?? config.downloadDir;
      final base = galleryOutputBaseName(otherMeta);
      return p.equals(target, p.absolute(outDir, '$base.pdf')) ||
          p.equals(target, p.absolute(outDir, '$base.cbz'));
    });
  }

  AahKeyPool? _aahPool() {
    if (config.aahKeys.isEmpty) return null;
    return _aahKeyPool ??= AahKeyPool(
      keys: config.aahKeys,
      proxy: config.settings.effectiveGlobalProxy,
      userAgent: config.settings.userAgent,
    );
  }

  // ---------------------------------------------------------------- 工具

  Map<String, dynamic> _previewData(GalleryMeta meta, TagDb? db,
      {String? coverUrl,
      Map<String, GalleryTagStyle> tagStyles = const {},
      MyTags? myTags,
      String imageSize = 'resample'}) {
    final info = db == null ? null : translateTags(meta.tags, db);
    final watched = myTags?.watchedColors;
    // 预览体积跟随下载图片尺寸:原图=元数据大小;重采样按页数和单页均值估算
    final origSize =
        (meta.filesize != null && meta.filesize! > 0) ? meta.filesize : null;
    final estSize = estimateDownloadedSize(
      origSize,
      imageSize,
      filecount: meta.filecount,
    );
    return {
      'gid': meta.gid,
      'url': meta.galleryUrl,
      'title': meta.title,
      // 与显示标题相同时不再重复展示日语原题
      'title_jpn': meta.titleJpn != null && meta.titleJpn != meta.title
          ? meta.titleJpn
          : null,
      'cover_url': coverUrl ?? meta.thumbUrl,
      'category': meta.category,
      'uploader': meta.uploader,
      'authors': BookMetadata.authorsFromTags(meta.tags).toSet().toList(),
      'posted': meta.posted,
      'filecount': meta.filecount,
      'filesize': estSize,
      'original_filesize': origSize,
      'size_estimated': estSize != null && estSize != origSize,
      'rating': meta.rating,
      'size_human': estSize != null ? humanReadableSize(estSize) : null,
      'original_size_human':
          origSize != null ? humanReadableSize(origSize) : null,
      'tags': [
        if (info != null)
          for (final i in info)
            {
              'ns': i.ns,
              'ns_zh': i.nsZh,
              'tag': i.tag,
              'tag_zh': i.tagZh,
              'display': i.display,
              ...galleryTagAppearance(tagStyles[i.raw], watched?[i.raw]),
            }
        else
          for (final raw in meta.tags)
            {
              'ns': '',
              'ns_zh': '',
              'tag': raw,
              'tag_zh': raw,
              'display': raw,
              ...galleryTagAppearance(tagStyles[raw], watched?[raw]),
            },
      ],
    };
  }

  /// 删除任务已下载文件:缓存图片目录 cache/{gid} 与 PDF/CBZ 产物
  /// (镜像 JHenTai deleteTaskAndImages)。失败静默,不阻塞队列。
  String _galleryCacheRoot(ConvertTask task) =>
      task.options.galleryProfileId == null
          ? config.cacheRootDir
          : _sourceCache(task).path;

  Directory _sourceCache(ConvertTask t) => Directory(p.join(config.cacheRootDir,
      'venera', Uri.encodeComponent(t.id).replaceAll('.', '_')));

  Future<void> _pruneEmptySourceCache(ConvertTask t) async {
    if (t.options.galleryProfileId == null) return;
    final dir = _sourceCache(t);
    try {
      if (await dir.exists() && await dir.list(followLinks: false).isEmpty) {
        await dir.delete();
      }
    } on FileSystemException {
      // 目录非空或已被重建时保留。
    }
  }

  // Only Android SAF imports are app-owned copies. Desktop folders are originals.
  Future<void> _releaseImport(ConvertTask t) async {
    final support = Config.dirOverride, folder = t.localFolder;
    if (!Platform.isAndroid || support == null || folder == null) return;
    final staging = Directory(folder).parent;
    if (!p.equals(staging.parent.path, p.join(support, 'eh2pdf-imports')) ||
        !RegExp(r'^[a-f0-9-]{36}$').hasMatch(p.basename(staging.path))) return;
    if ([t.outputPath, t.cbzPath]
        .whereType<String>()
        .any((f) => p.isWithin(staging.path, f))) return;
    try {
      if (await staging.exists()) await staging.delete(recursive: true);
    } on FileSystemException {
      return;
    }
  }

  Future<void> _deleteTaskFiles(
    ConvertTask t, {
    required bool deleteOutput,
    bool protectRetainedExports = false,
  }) async {
    final gid = t.parsed?.gid;
    try {
      final hasActivePeer = t.options.galleryProfileId == null &&
          _tasks.any((other) =>
              !identical(other, t) &&
              _isActive(other) &&
              (other.meta?.gid ?? other.parsed?.gid) == gid);
      if (gid != null && !hasActivePeer) {
        final dir = Directory(p.join(_galleryCacheRoot(t), '$gid'));
        await clearGalleryCache(dir);
        await _pruneEmptySourceCache(t);
      }
      if (t.sourceRequest != null && await _sourceCache(t).exists())
        await clearSourcePages(_sourceCache(t));
    } catch (e, st) {
      Diagnostics.log('warning', 'storage', '清理任务缓存失败',
          error: e, stackTrace: st, task: t.id);
    }
    if (!deleteOutput) return;
    for (final f in [t.outputPath, t.cbzPath]) {
      if (f == null) continue;
      try {
        final file = File(f);
        if (await file.exists() &&
            !_outputUsedByPeer(t, f, protectRetainedExports: protectRetainedExports)) {
          await file.delete();
        }
      } catch (e, st) {
        Diagnostics.log('warning', 'storage', '删除转换文件失败',
            error: e, stackTrace: st, task: t.id);
      }
    }
  }

  Future<TagDb?> _tagDb() {
    return _tagDbFuture ??= () async {
      try {
        // 标签库联网下载/更新遵循全局代理/UA
        return await TagDb.loadOrFetch(Config.dataDirPath,
            proxy: config.settings.effectiveGlobalProxy,
            userAgent: config.settings.userAgent);
      } catch (e, st) {
        Diagnostics.log('warning', 'tags', '获取封装用标签库失败',
            error: e, stackTrace: st);
        return null;
      }
    }();
  }

  void _fail(ConvertTask t, String message, StackTrace stack, {Object? cause}) {
    final stage = t.stage;
    _cancelRequested.remove(t.id);
    _pauseRequested.remove(t.id);
    t.state = TaskState.failed;
    t.stage = 'failed';
    t.error = message;
    t.message = '失败: $message';
    _emit(t, type: 'failed', details: {
      'stage': stage,
      'stack': diagnosticText(stack.toString(), limit: 8192),
      'reason':
          diagnosticText(cause == null ? message : diagnosticError(cause)),
    });
    _persist(force: true);
  }

  void _emit(ConvertTask t,
      {String type = 'task', Map<String, dynamic>? details}) {
    if (_disposed) return;
    t.updatedAt = DateTime.now();
    _events.add(CoordinatorEvent(type,
        taskId: t.id, data: {'task': t.toJson(), ...?details}));
  }

  void _emitRemoved(String taskId) {
    if (_disposed) return;
    _events.add(
        CoordinatorEvent('removed', taskId: taskId, data: {'task_id': taskId}));
  }

  void _persist({bool force = false}) {
    if (!_persistJobs || _disposed) return;
    if (_inBatch) {
      _batchNeedsPersist = true;
      return;
    }
    final now = DateTime.now();
    if (!force && now.difference(_lastPersist) < const Duration(seconds: 2)) {
      return;
    }
    _lastPersist = now;
    try {
      _jobsFile.parent.createSync(recursive: true);
      CredentialVault.writeJson(
          _jobsFile,
          {
            'tasks': [for (final t in _tasks) t.toJson(persist: true)]
          },
          'jobs');
    } on VaultException {
      rethrow;
    } catch (e, st) {
      Diagnostics.log('error', 'storage', '任务队列保存失败', error: e, stackTrace: st);
    }
  }

  void _restore() {
    if (!_jobsFile.existsSync()) return;
    try {
      final json =
          CredentialVault.readJson(_jobsFile, 'jobs') as Map<String, dynamic>;
      final list = (json['tasks'] as List? ?? const [])
          .whereType<Map>()
          .cast<Map<String, dynamic>>();
      final activeInputs = <String>{};
      for (final m in list) {
        if (_tasksById.containsKey(m['id'])) continue;
        final stateName = m['state'] ?? 'queued';
        final active = stateName == 'queued' ||
            stateName == 'running' ||
            (stateName == 'awaitingConfirm' &&
                (!const {'review_pages', 'pdf_password'}.contains(m['stage']) ||
                    (m['page_files'] as List?)?.isNotEmpty != true));
        final ConvertTask t;
        try {
          t = ConvertTask.fromJson(m, resetActive: active);
        } on TypeError catch (e, st) {
          Diagnostics.log('warning', 'storage', '跳过无效的任务记录',
              error: e, stackTrace: st);
          continue;
        }
        if (t.parsed == null &&
            t.localFolder == null &&
            t.sourceRequest == null &&
            active) {
          t.state = TaskState.failed;
          t.stage = 'failed';
          t.error = '无法识别的 URL: ${t.url}';
          Diagnostics.log('error', 'storage', '恢复任务时无法识别原输入地址', task: t.id);
        }
        if (t.state == TaskState.queued) {
          t.message = '已恢复排队';
          t.stage = 'queued';
        }
        // 旧版本可能已写入重复的活动任务；恢复时同样保持图廊排他。
        final key = t._inputKey;
        if (_isActive(t) && key != null && !activeInputs.add(key)) {
          continue;
        }
        if (_isActive(t) && m['gallery_token'] == null) {
          // 旧快照仅有展示字段；/s/ 的 token 也不是画廊 token。
          t._needsMetadataRefresh = true;
        }
        _tasksById[t.id] = t; // 保持 [旧→新] 顺序,与 submit 一致(FIFO 调度)
      }
    } on VaultException {
      rethrow;
    } catch (e, st) {
      Diagnostics.log('error', 'storage', '任务队列恢复失败', error: e, stackTrace: st);
    }
  }

  String _newId() {
    final time = DateTime.now().millisecondsSinceEpoch;
    var id = '$time-${_seq++}';
    while (_tasksById.containsKey(id)) {
      id = '$time-${_seq++}';
    }
    return id;
  }

  bool _disposed = false;

  Future<void> dispose() async {
    _disposed = true;
    for (final pending in _pending.values) {
      if (!pending.isCompleted) pending.complete(_ConfirmDecision.cancel);
    }
    for (final token in [..._tokens.values, ..._packTokens.values]) {
      token.cancel('shutdown');
    }
    await Future.wait(_builds);
    _releasePools();
    await _events.close();
  }
}

/// App 侧:在后台 isolate 运行 coordinator 的入口。
///
/// 主 isolate `Isolate.spawn(coordinatorWorkerEntry, [replyTo, init])` 后:
///  1. `init['dir_override']`(可选)注入 Config.dirOverride —— 静态字段
///     不跨 isolate,Android 等场景必须显式传递,否则 worker 会读错配置目录
///     (表现为"已配置账号但任务报无可用账号");
///  2. 收到 {'type':'ready','tasks':[...],'config_dir':...,'port':SendPort}
///     —— port 用于发命令;
///  3. 事件持续经 replyTo 推回(CoordinatorEvent JSON);
///  4. 命令:{'cmd':'submit','url','options'{}} | {'cmd':'cancel','task_id'}
///    | {'cmd':'confirm','task_id'} | {'cmd':'remove','task_id'}
///    | {'cmd':'clear_finished'} | {'cmd':'clear_all'}
///    | {'cmd':'browse','kind':'favorites'|'search','term','page','site',
///    'account_name'} | {'cmd':'shutdown'}。
Future<void> coordinatorWorkerEntry(List<Object?> args,
    {SourceDownload? sourceDownload,
    Account Function(String, EhSite)? galleryAccount}) async {
  final replyTo = args[0] as SendPort;
  final init = (args.length > 1 && args[1] is Map)
      ? (args[1] as Map).cast<String, dynamic>()
      : const <String, dynamic>{};
  final dirOverride = init['dir_override'] as String?;
  if (dirOverride != null) Config.dirOverride = dirOverride;
  // Android 外部应用目录同属 isolate 本地静态量,必须显式传递
  final externalDir = init['android_external_dir'] as String?;
  if (externalDir != null) Config.androidExternalDir = externalDir;
  if (init['vault_key'] != null) CredentialVault.attach(init['vault_key']);
  Diagnostics.sink =
      (entry) => replyTo.send({'type': 'log', 'data': entry.toJson()});
  final coord = Coordinator(
      sourceDownload: sourceDownload,
      galleryAccount: galleryAccount,
      pdfConcurrency: init['pdf_concurrency'] as PdfConcurrency?);
  Diagnostics.accepts = (level) =>
      diagnosticLevels.indexOf(level) >=
      diagnosticLevels.indexOf(coord.config.settings.logLevel);
  final cmdPort = ReceivePort();
  replyTo.send({
    'type': 'ready',
    'tasks': [for (final t in coord.tasks) t.toJson()],
    'config_dir': Config.configDirPath,
    'port': cmdPort.sendPort,
  });
  coord.events.listen((e) => replyTo.send(e.toJson()));
  cmdPort.listen((msg) async {
    if (msg is! Map) return;
    try {
      switch (msg['cmd'] as String?) {
        case 'submit':
        case 'submit_batch':
          final options =
              (msg['options'] as Map?)?.cast<String, dynamic>() ?? const {};
          final urls = msg['cmd'] == 'submit_batch'
              ? (msg['urls'] as List).cast<String>()
              : [msg['url'] as String];
          coord.submitBatch(urls, ConvertOptions.fromJson(options));
        case 'submit_folder':
          coord.submitFolder(msg['folder'] as String,
              ConvertOptions.fromJson((msg['options'] as Map).cast()));
        case 'submit_source':
          coord.submitSource(SourceRequest.fromJson(msg['source'] as Map),
              ConvertOptions.fromJson((msg['options'] as Map).cast()));
        case 'pdf_password':
          (msg['reply'] as SendPort).send(coord.setPdfPassword(
              msg['task_id'] as String, msg['password'] as String));
        case 'page_order':
          final approved = coord.confirmPageOrder(
              msg['task_id'] as String, (msg['order'] as List).cast<int>());
          final reply = msg['reply'] as SendPort?;
          if (reply != null) {
            reply.send(approved);
          } else if (!approved) {
            replyTo.send({'type': 'error', 'message': '页序已发生变化，请重新打开预览'});
          }
        case 'cancel':
          coord.cancel(msg['task_id'] as String);
        case 'confirm':
          coord.confirm(msg['task_id'] as String);
        case 'pause':
          coord.pause(msg['task_id'] as String);
        case 'resume':
          coord.resume(msg['task_id'] as String);
        case 'retry':
          coord.retryTask(msg['task_id'] as String);
        case 'retry_failed':
          coord.retryAllFailed();
        case 'pause_all':
          coord.pauseAll();
        case 'resume_all':
          coord.resumeAll();
        case 'remove':
          coord.removeTask(msg['task_id'] as String,
              deleteFiles: msg['delete_files'] as bool? ?? false,
              deleteCache: msg['delete_cache'] as bool? ?? false);
        case 'clear_finished':
          coord.clearFinished(
              confirmedTasks: (msg['confirmed_tasks'] as Map?)?.map((id, state) =>
                  MapEntry(id as String, TaskState.values.byName(state as String))),
              deleteFiles: msg['delete_files'] as bool? ?? false,
              deleteCache: msg['delete_cache'] as bool? ?? false);
        case 'clear_all':
          coord.clearAll();
        case 'reload_config':
          coord.reloadConfig();
        case 'browse':
          try {
            final kind = msg['kind'] as String? ?? 'favorites';
            final page = (msg['page'] as num?)?.toInt() ?? 0;
            final cursor = msg['cursor'] as String?;
            final accountName = msg['account_name'] as String?;
            final siteName = msg['site'] as String?;
            final site = siteName == null
                ? null
                : EhSite.values.firstWhere((s) => s.name == siteName);
            final entries = kind == 'search'
                ? await coord.browseSearch(msg['term'] as String? ?? '',
                    site: site, cursor: cursor, accountName: accountName)
                : await coord.browseFavorites(
                    site: site, cursor: cursor, accountName: accountName);
            replyTo.send({
              'type': 'browse_result',
              'request_id': msg['request_id'],
              'kind': kind,
              'term': msg['term'] as String? ?? '',
              'page': page,
              'entries': [for (final e in entries.entries) e.toJson()],
              'next_cursor': entries.nextCursor,
            });
          } catch (e, st) {
            replyTo.send({
              'type': 'browse_error',
              'operation': 'browse/${msg['kind']}',
              'stack': st.toString(),
              'request_id': msg['request_id'],
              'kind': msg['kind'] as String? ?? 'favorites',
              'term': msg['term'] as String? ?? '',
              'page': (msg['page'] as num?)?.toInt() ?? 0,
              'message': '$e',
            });
          }
        case 'shutdown':
          await coord.dispose();
          Isolate.exit(replyTo);
      }
    } catch (e, st) {
      final reply = msg['reply'];
      if (reply is SendPort) reply.send(false);
      replyTo.send({
        'type': 'error',
        'operation': 'tasks/${msg['cmd']}',
        'task_id': msg['task_id'],
        'message': diagnosticError(e),
        'stack': st.toString()
      });
    }
  });
}
