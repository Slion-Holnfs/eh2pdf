/// UI 侧应用状态:订阅 coordinator 事件,维护任务列表/预览/浏览结果。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/foundation.dart';

import 'platform/services.dart';
import 'services/venera_library.dart';
import 'services/app_log.dart';
import 'workers/coordinator_host.dart';

class AppState extends ChangeNotifier {
  AppState._();

  static final AppState instance = AppState._();

  final Map<String, ConvertTask> _tasks = {};
  List<String>? _taskOrder;
  List<ConvertTask>? _taskSnapshot;
  final Map<String, Map<String, dynamic>> _previews = {};
  List<GalleryEntry> browseEntries = [];
  String? browseError;
  bool browseLoading = false;
  int _browseRequestId = 0;
  String browseResultKind = 'favorites';
  String browseResultTerm = '';
  int browseResultPage = 0;
  String? browseNextCursor;
  bool ready = false;
  String? lastError;

  /// 首页当前下载设置(模式/尺寸/封面等)。任务 URL、收藏夹/搜索导入
  /// 统一从这里的 [HomeSettings.toOptions] 生成,保证「从站点导入」
  /// 遵循首页设置的规则。
  HomeSettings homeSettings = const HomeSettings();

  void updateHomeSettings(HomeSettings s) {
    homeSettings = s;
    try {
      s.save();
    } catch (error, st) {
      Diagnostics.log(
        'error',
        'config',
        '下载配置保存失败',
        error: error,
        stackTrace: st,
      );
    }
    notifyListeners();
  }

  Future<void> _archiveSave = Future.value();
  Future<void> setArchiveConcurrency(int value) {
    RangeError.checkValueInInterval(value, 1, 16, 'archiveConcurrency');
    final change = _archiveSave.then((_) async {
      final cfg = Config.load();
      final json = cfg.settings.toJson();
      (json['archive'] as Map)['concurrency'] = value;
      await Config(
        accounts: cfg.accounts,
        aahKeys: cfg.aahKeys,
        settings: AppSettings.fromJson(json),
      ).save();
      CoordinatorHost.instance.reloadConfig();
      notifyListeners();
    });
    _archiveSave = change.then<void>((_) {}, onError: (Object _) {});
    return change;
  }

  List<ConvertTask> get tasks {
    final order = _taskOrder ??= (_tasks.keys.toList()
      ..sort((a, b) => _tasks[b]!.createdAt.compareTo(_tasks[a]!.createdAt)));
    return _taskSnapshot ??= List.unmodifiable(order.map((id) => _tasks[id]!));
  }

  ConvertTask? taskById(String id) => _tasks[id];

  Map<String, dynamic>? previewOf(String id) => _previews[id];

  int get activeCount => _tasks.values
      .where(
        (t) =>
            t.state == TaskState.queued ||
            t.state == TaskState.running ||
            t.state == TaskState.awaitingConfirm,
      )
      .length;

  StreamSubscription<Map<String, dynamic>>? _workerEvents;

  Future<void> init() async {
    try {
      homeSettings = HomeSettings.load();
    } catch (e, st) {
      Diagnostics.log(
        'warning',
        'config',
        '读取下载选项失败',
        error: e,
        stackTrace: st,
      );
    }
    _workerEvents ??= CoordinatorHost.instance.events.listen(_onEvent);
    PlatformServices.onCancelAll = () async {
      for (final t in tasks) {
        if (t.state == TaskState.queued ||
            t.state == TaskState.running ||
            t.state == TaskState.awaitingConfirm) {
          cancel(t.id);
        }
      }
    };
    await CoordinatorHost.instance.start();
    ready = true;
    notifyListeners();
  }

  void _onEvent(Map<String, dynamic> m) {
    AppLog.instance.recordCoordinatorEvent(m);
    switch (m['type']) {
      case 'snapshot':
        for (final j in (m['tasks'] as List? ?? const [])) {
          if (j is Map) {
            _upsert(ConvertTask.fromJson(j.cast<String, dynamic>()));
          }
        }
        _syncBackground();
        notifyListeners();
      case 'task':
      case 'done':
      case 'failed':
      case 'cancelled':
        final data = (m['data'] as Map?)?.cast<String, dynamic>() ?? const {};
        final taskJson = (data['task'] as Map?)?.cast<String, dynamic>();
        if (taskJson != null) {
          final t = ConvertTask.fromJson(taskJson);
          _upsert(t);
          _handleTerminal(t, m['type'] as String);
          _syncBackground();
        }
        notifyListeners();
      case 'preview':
        final data = (m['data'] as Map?)?.cast<String, dynamic>() ?? const {};
        _previews[m['task_id'] as String? ?? ''] =
            (data['preview'] as Map?)?.cast<String, dynamic>() ?? const {};
        final taskJson = (data['task'] as Map?)?.cast<String, dynamic>();
        if (taskJson != null) {
          _upsert(ConvertTask.fromJson(taskJson));
        }
        notifyListeners();
      case 'browse_result':
        if (m['request_id'] != _browseRequestId) return;
        browseEntries = [
          for (final e in (m['entries'] as List? ?? const []))
            if (e is Map) GalleryEntry.fromJson(e.cast<String, dynamic>()),
        ];
        browseError = null;
        browseLoading = false;
        browseResultKind = m['kind'] as String? ?? 'favorites';
        browseResultTerm = m['term'] as String? ?? '';
        browseResultPage = (m['page'] as num?)?.toInt() ?? 0;
        browseNextCursor = m['next_cursor'] as String?;
        notifyListeners();
      case 'browse_error':
        if (m['request_id'] != _browseRequestId) return;
        browseError = m['message'] as String? ?? '浏览失败';
        browseLoading = false;
        browseResultKind = m['kind'] as String? ?? 'favorites';
        browseResultTerm = m['term'] as String? ?? '';
        browseResultPage = (m['page'] as num?)?.toInt() ?? 0;
        notifyListeners();
      case 'removed':
        _tasks.remove(m['task_id'] as String?);
        _taskOrder = null;
        _taskSnapshot = null;
        _previews.remove(m['task_id'] as String?);
        _syncBackground();
        notifyListeners();
      case 'error':
        lastError = m['message'] as String?;
        notifyListeners();
    }
  }

  void _upsert(ConvertTask t) {
    if (_tasks[t.id]?.createdAt != t.createdAt) _taskOrder = null;
    _taskSnapshot = null;
    _tasks[t.id] = t;
  }

  void _handleTerminal(ConvertTask t, String type) {
    if (type == 'done') {
      PlatformServices.notify(
        '转换完成',
        t.message == null || t.message!.isEmpty ? t.url : t.message!,
      );
    } else if (type == 'failed') {
      PlatformServices.notify('转换失败', t.error ?? t.url);
    }
  }

  /// Android 前台服务:有活动任务时保活并显示进度。
  void _syncBackground() {
    if (!Platform.isAndroid) return;
    final active = activeCount;
    if (active > 0) {
      final running = _tasks.values.where((t) => t.state == TaskState.running);
      final progress = running.isEmpty ? 0.0 : running.first.progress;
      PlatformServices.startForeground(
        'EH To PDF: $active 个任务进行中',
        running.isEmpty
            ? '排队中...'
            : '${running.first.stage}: ${(progress * 100).toStringAsFixed(0)}%',
      );
    } else {
      PlatformServices.stopForeground();
    }
  }

  // ------------------------------------------------------------ 命令

  void submit(String url, ConvertOptions options) {
    CoordinatorHost.instance.submit(url, options);
  }

  void cancel(String id) => CoordinatorHost.instance.cancel(id);

  void submitFolder(String folder, ConvertOptions options) =>
      CoordinatorHost.instance.submitFolder(folder, options);
  Future<void> submitSource(
    VeneraSource source,
    String comicId,
    String? chapterId,
    String title,
    ConvertOptions options, {
    VeneraQuality? quality,
    String? archiveId,
    BookMetadata? metadata,
  }) async {
    if (source.isEhGallery && archiveId == null && chapterId == null) {
      final inputs = VeneraLibrary.instance.parseGalleryInputs(source, comicId);
      if (inputs.urls.isEmpty || inputs.errors.isNotEmpty) {
        throw const FormatException('无效的画廊标识');
      }
      return submitGalleryBatch(source, inputs.urls, options, book: metadata);
    }
    await CoordinatorHost.instance.submitSource(
      SourceRequest(
        archiveId: archiveId,
        metadata: VeneraLibrary.instance.metadataForQueue(
          source,
          comicId,
          metadata,
        ),
        sourceName: source.name,
        scriptUrl: source.scriptUrl,
        profileId: source.profileId,
        qualityKey: quality?.key,
        qualityValue: quality?.value,
        key: source.key,
        version: source.version,
        comicId: comicId,
        chapterId: chapterId,
        title: title,
      ),
      options,
    );
  }

  Future<void> submitGalleryBatch(
    VeneraSource source,
    List<String> urls,
    ConvertOptions options, {
    BookMetadata? book,
  }) async {
    if (!source.isEhGallery) throw UnsupportedError('该图源不支持画廊任务');
    if (urls.isEmpty) return;
    final parsed = parseEhGalleryInputs(urls.join('\n'));
    if (parsed.errors.isNotEmpty) {
      throw FormatException(parsed.errors.first.reason);
    }
    await CoordinatorHost.instance.ready;
    CoordinatorHost.instance.submitBatch(
      parsed.urls,
      options.forGalleryProfile(source.profileId, book: parsed.urls.length == 1 ? book : null),
    );
  }

  Future<void> confirmPageOrder(String id, List<int> indices) =>
      CoordinatorHost.instance.confirmPageOrder(id, indices);

  Future<void> setPdfPassword(String id, String password) async {
    await CoordinatorHost.instance.setPdfPassword(id, password);
    const PdfPasswordStore().record(password);
  }

  void confirm(String id) => CoordinatorHost.instance.confirm(id);

  void pause(String id) => CoordinatorHost.instance.pause(id);

  void resume(String id) => CoordinatorHost.instance.resume(id);

  void retryTask(String id) => CoordinatorHost.instance.retryTask(id);

  void retryAllFailed() => CoordinatorHost.instance.retryAllFailed();

  void pauseAll() => CoordinatorHost.instance.pauseAll();

  void resumeAll() => CoordinatorHost.instance.resumeAll();

  /// 批量操作(选中的任务集合)。
  void batchPause(Iterable<String> ids) {
    for (final id in ids) {
      CoordinatorHost.instance.pause(id);
    }
  }

  void batchResume(Iterable<String> ids) {
    for (final id in ids) {
      CoordinatorHost.instance.resume(id);
    }
  }

  void batchCancel(Iterable<String> ids) {
    for (final id in ids) {
      CoordinatorHost.instance.cancel(id);
    }
  }

  void batchRemove(Iterable<String> ids, {bool deleteFiles = false}) {
    for (final id in ids) {
      CoordinatorHost.instance.remove(id, deleteFiles: deleteFiles);
    }
  }

  void removeTask(String id, {bool deleteFiles = false}) =>
      CoordinatorHost.instance.remove(id, deleteFiles: deleteFiles);

  void clearFinished() => CoordinatorHost.instance.clearFinished();

  void clearAll() => CoordinatorHost.instance.clearAll();

  void browseFavorites({int page = 0, String? cursor, String? accountName}) {
    if (page == 0) browseEntries = [];
    browseLoading = true;
    browseError = null;
    notifyListeners();
    CoordinatorHost.instance.browse(
      requestId: ++_browseRequestId,
      kind: 'favorites',
      page: page,
      cursor: cursor,
      accountName: accountName,
    );
  }

  void browseSearch(
    String term, {
    int page = 0,
    String? cursor,
    String? accountName,
  }) {
    if (page == 0) browseEntries = [];
    browseLoading = true;
    browseError = null;
    notifyListeners();
    CoordinatorHost.instance.browse(
      requestId: ++_browseRequestId,
      kind: 'search',
      term: term,
      page: page,
      cursor: cursor,
      accountName: accountName,
    );
  }

  void clearBrowseResults() {
    _browseRequestId++;
    browseLoading = false;
    browseEntries = [];
    browseError = null;
    browseNextCursor = null;
    notifyListeners();
  }

  /// 追加多个 URL 入队(批量队列)。
  void submitBatch(List<String> urls, ConvertOptions options) {
    final batch = urls
        .map((url) => url.trim())
        .where((url) => url.isNotEmpty)
        .toList();
    if (batch.isNotEmpty) CoordinatorHost.instance.submitBatch(batch, options);
  }
}

/// 首页下载设置(单一来源):主页控件直接绑定;通过收藏夹/搜索导入的
/// 任务同样以它生成 ConvertOptions(遵循首页规则)。
class HomeSettings {
  Map<String, dynamic> toJson() => {
    'mode': mode,
    'imageSize': imageSize,
    'dltype': dltype,
    'archiveSource': archiveSource,
    'cover': cover,
    'cbz': cbz,
    'confirm': confirm,
    'reviewPages': reviewPages,
  };

  static File get _file => File('${Config.dataDirPath}/download_options.json');

  static HomeSettings load() {
    final file = _file;
    final json = file.existsSync()
        ? jsonDecode(file.readAsStringSync()) as Map<String, dynamic>
        : const <String, dynamic>{};
    final options = HomeSettings.fromJson(json, legacy: Config.load().settings);
    if (json['mode'] != options.mode ||
        json['archiveSource'] != options.archiveSource ||
        json['dltype'] != options.dltype) {
      options.save();
    }
    return options;
  }

  void save() {
    final file = _file;
    file.parent.createSync(recursive: true);
    final temp = File(
      '${file.path}.$pid.${DateTime.now().microsecondsSinceEpoch}.tmp',
    );
    try {
      temp.writeAsStringSync(jsonEncode(toJson()), flush: true);
      temp.renameSync(file.path);
    } finally {
      if (temp.existsSync()) temp.deleteSync();
    }
  }

  factory HomeSettings.fromJson(
    Map<String, dynamic> json, {
    AppSettings legacy = const AppSettings(),
  }) => HomeSettings(
    mode: json['mode'] == 'archive' ? 'archive' : 'direct',
    imageSize: json['mode'] != 'auto' && json['imageSize'] == 'original'
        ? 'original'
        : 'resample',
    archiveSource: (json['archiveSource'] ?? legacy.archiveSource) == 'official'
        ? 'official'
        : 'aah',
    dltype: (json['dltype'] ?? legacy.archiveDltype) == 'res' ? 'res' : 'org',
    cover: json['cover'] is bool ? json['cover'] as bool : true,
    cbz: json['cbz'] == true,
    reviewPages: json['reviewPages'] != false,
    confirm: json['confirm'] is bool ? json['confirm'] as bool : true,
  );

  const HomeSettings({
    String mode = 'direct',
    String imageSize = 'resample',
    String archiveSource = 'aah',
    this.dltype = 'org',
    this.cover = true,
    this.cbz = false,
    this.confirm = true,
    this.reviewPages = true,
  }) : mode = mode == 'archive' ? 'archive' : 'direct',
       imageSize = mode != 'auto' && imageSize == 'original'
           ? 'original'
           : 'resample',
       archiveSource = archiveSource == 'official' ? 'official' : 'aah';

  final String mode;
  final String imageSize;
  final String dltype;
  final String archiveSource;
  final bool cover;
  final bool cbz;
  final bool confirm;
  final bool reviewPages;

  HomeSettings copyWith({
    String? mode,
    String? imageSize,
    String? dltype,
    String? archiveSource,
    bool? cover,
    bool? cbz,
    bool? confirm,
    bool? reviewPages,
  }) => HomeSettings(
    mode: mode ?? this.mode,
    imageSize: imageSize ?? this.imageSize,
    dltype: dltype ?? this.dltype,
    archiveSource: archiveSource ?? this.archiveSource,
    cover: cover ?? this.cover,
    cbz: cbz ?? this.cbz,
    confirm: confirm ?? this.confirm,
    reviewPages: reviewPages ?? this.reviewPages,
  );

  ConvertOptions toOptions({String? accountName}) => ConvertOptions(
    accountName: accountName,
    mode: mode,
    source: archiveSource,
    dltype: dltype,
    imageSize: imageSize,
    cover: cover,
    cbz: cbz,
    encryptPdf: Config.load().settings.pdfEncryption,
    requireConfirm: confirm,
    reviewPages: reviewPages,
  );

  /// 简短描述(站点导入界面展示「按首页设置入队」)。
  String get label => switch (mode) {
    'archive' => archiveSource == 'official' ? '归档·官方' : '归档·AAH',
    _ => imageSize == 'original' ? '直下·原图' : '直下·重采样',
  };
}
