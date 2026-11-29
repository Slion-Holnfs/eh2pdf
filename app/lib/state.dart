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

bool taskIsBatchPausable(ConvertTask task) =>
    task.state == TaskState.queued ||
    (task.state == TaskState.running &&
        task.stage != 'building' &&
        task.stage != 'packing' &&
        task.stage != 'waiting_build') ||
    task.state == TaskState.awaitingConfirm;

@immutable
class TaskQueueMeta {
  const TaskQueueMeta({
    this.allIds = const <String>[],
    this.activeIds = const <String>[],
    this.confirmIds = const <String>[],
    this.pausedIds = const <String>[],
    this.doneIds = const <String>[],
    this.failedIds = const <String>[],
    this.version = 0,
  });

  final List<String> allIds;
  final List<String> activeIds;
  final List<String> confirmIds;
  final List<String> pausedIds;
  final List<String> doneIds;
  final List<String> failedIds;
  final int version;

  int get total => allIds.length;
  int get active => activeIds.length + confirmIds.length;
  int get awaiting => confirmIds.length;
  int get paused => pausedIds.length;
  int get done => doneIds.length;
  int get failed => failedIds.length;
}

class _ScopedValueNotifier<T> extends ChangeNotifier
    implements ValueListenable<T> {
  _ScopedValueNotifier(this._value, this._onUnused);

  T _value;
  final VoidCallback _onUnused;

  @override
  T get value => _value;

  void update(T next, {bool forceNotify = false}) {
    if (!forceNotify && _value == next) return;
    _value = next;
    notifyListeners();
  }

  @override
  void removeListener(VoidCallback listener) {
    super.removeListener(listener);
    if (!hasListeners) {
      _onUnused();
    }
  }
}

class AppState extends ChangeNotifier {
  AppState._();

  static final AppState instance = AppState._();

  final Map<String, ConvertTask> _tasks = {};
  List<String>? _taskOrder;
  List<ConvertTask>? _taskSnapshot;
  final Map<String, Map<String, dynamic>> _previews = {};
  final ValueNotifier<HomeSettings> _homeSettingsNotifier =
      ValueNotifier<HomeSettings>(const HomeSettings());
  final ValueNotifier<int> _archiveConcurrencyVersion = ValueNotifier<int>(0);
  final ValueNotifier<bool> _readyNotifier = ValueNotifier<bool>(false);
  final ValueNotifier<TaskQueueMeta> _queueMetaNotifier =
      ValueNotifier<TaskQueueMeta>(const TaskQueueMeta());
  final ValueNotifier<int> _taskActionStateVersion = ValueNotifier<int>(0);
  final Map<String, _ScopedValueNotifier<ConvertTask?>> _taskNotifiers =
      <String, _ScopedValueNotifier<ConvertTask?>>{};
  final Map<String, _ScopedValueNotifier<Map<String, dynamic>?>>
  _previewNotifiers = <String, _ScopedValueNotifier<Map<String, dynamic>?>>{};
  int _queueMetaVersion = 0;
  String? _firstRunningTaskId;

  List<GalleryEntry> browseEntries = [];
  String? browseError;
  bool browseLoading = false;
  int _browseRequestId = 0;
  String browseResultKind = 'favorites';
  String browseResultTerm = '';
  int browseResultPage = 0;
  String? browseNextCursor;
  String? lastError;

  bool get ready => _readyNotifier.value;
  set ready(bool value) => _readyNotifier.value = value;

  ValueListenable<bool> get readyListenable => _readyNotifier;
  ValueListenable<HomeSettings> get homeSettingsListenable =>
      _homeSettingsNotifier;
  ValueListenable<int> get archiveConcurrencyVersion =>
      _archiveConcurrencyVersion;
  ValueListenable<TaskQueueMeta> get queueMetaListenable => _queueMetaNotifier;
  ValueListenable<int> get taskActionStateVersion => _taskActionStateVersion;

  /// 首页当前下载设置(模式/尺寸/封面等)。任务 URL、收藏夹/搜索导入
  /// 统一从这里的 [HomeSettings.toOptions] 生成,保证「从站点导入」
  /// 遵循首页设置的规则。
  HomeSettings get homeSettings => _homeSettingsNotifier.value;
  set homeSettings(HomeSettings value) => _homeSettingsNotifier.value = value;

  void updateHomeSettings(HomeSettings s) {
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
    _homeSettingsNotifier.value = s;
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
      _archiveConcurrencyVersion.value++;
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

  ValueListenable<ConvertTask?> taskListenable(String id) {
    final existing = _taskNotifiers[id];
    if (existing != null) return existing;
    late final _ScopedValueNotifier<ConvertTask?> notifier;
    notifier = _ScopedValueNotifier<ConvertTask?>(_tasks[id], () {
      if (identical(_taskNotifiers[id], notifier)) {
        _taskNotifiers.remove(id);
      }
    });
    _taskNotifiers[id] = notifier;
    return notifier;
  }

  ValueListenable<Map<String, dynamic>?> previewListenable(String id) {
    final existing = _previewNotifiers[id];
    if (existing != null) return existing;
    late final _ScopedValueNotifier<Map<String, dynamic>?> notifier;
    notifier = _ScopedValueNotifier<Map<String, dynamic>?>(_previews[id], () {
      if (identical(_previewNotifiers[id], notifier)) {
        _previewNotifiers.remove(id);
      }
    });
    _previewNotifiers[id] = notifier;
    return notifier;
  }

  int get activeCount => _queueMetaNotifier.value.active;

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
    PlatformServices.beforeShutdown = () async {
      await PlatformServices.stopForeground();
      await CoordinatorHost.instance.shutdownAndWait();
    };
    await CoordinatorHost.instance.start();
    ready = true;
    notifyListeners();
  }

  @visibleForTesting
  void handleEventForTesting(Map<String, dynamic> event) => _onEvent(event);

  @visibleForTesting
  void resetForTesting({bool ready = false}) {
    final taskNotifierIds = _taskNotifiers.keys.toList(growable: false);
    final previewNotifierIds = _previewNotifiers.keys.toList(growable: false);
    _tasks.clear();
    _previews.clear();
    _taskOrder = null;
    _taskSnapshot = null;
    _firstRunningTaskId = null;
    browseEntries = [];
    browseError = null;
    browseLoading = false;
    browseResultKind = 'favorites';
    browseResultTerm = '';
    browseResultPage = 0;
    browseNextCursor = null;
    lastError = null;
    _readyNotifier.value = ready;
    for (final id in taskNotifierIds) {
      _taskNotifiers[id]?.update(null);
    }
    for (final id in previewNotifierIds) {
      _previewNotifiers[id]?.update(null);
    }
    _publishQueueMeta();
    _taskActionStateVersion.value++;
    notifyListeners();
  }

  void _onEvent(Map<String, dynamic> m) {
    AppLog.instance.recordCoordinatorEvent(m);
    switch (m['type']) {
      case 'snapshot':
        var structureChanged = false;
        var actionStateChanged = false;
        for (final j in (m['tasks'] as List? ?? const [])) {
          if (j is Map) {
            final delta = _upsert(
              ConvertTask.fromJson(j.cast<String, dynamic>()),
            );
            if (delta.structureChanged) structureChanged = true;
            if (delta.actionStateChanged) actionStateChanged = true;
          }
        }
        if (structureChanged) {
          _publishQueueMeta();
        }
        if (actionStateChanged) {
          _taskActionStateVersion.value++;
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
          final delta = _upsert(t);
          if (delta.structureChanged) {
            _publishQueueMeta();
          }
          if (delta.actionStateChanged) {
            _taskActionStateVersion.value++;
          }
          _handleTerminal(t, m['type'] as String);
          _syncBackground();
        }
        notifyListeners();
      case 'preview':
        final data = (m['data'] as Map?)?.cast<String, dynamic>() ?? const {};
        final taskId = m['task_id'] as String? ?? '';
        final preview =
            (data['preview'] as Map?)?.cast<String, dynamic>() ?? const {};
        _previews[taskId] = preview;
        _previewNotifiers[taskId]?.update(preview, forceNotify: true);
        final taskJson = (data['task'] as Map?)?.cast<String, dynamic>();
        if (taskJson != null) {
          final delta = _upsert(ConvertTask.fromJson(taskJson));
          if (delta.structureChanged) {
            _publishQueueMeta();
          }
          if (delta.actionStateChanged) {
            _taskActionStateVersion.value++;
          }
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
        final taskId = m['task_id'] as String?;
        final removedTask = taskId != null ? _tasks.remove(taskId) : null;
        final removedPreview = taskId != null ? _previews.remove(taskId) : null;
        if (removedTask != null) {
          _taskOrder = null;
          _taskSnapshot = null;
          _taskNotifiers[taskId]?.update(null);
          _publishQueueMeta();
          _taskActionStateVersion.value++;
        }
        if (removedPreview != null) {
          _previewNotifiers[taskId]?.update(null);
        }
        _syncBackground();
        notifyListeners();
      case 'error':
        lastError = m['message'] as String?;
        notifyListeners();
    }
  }

  ({bool structureChanged, bool actionStateChanged}) _upsert(ConvertTask t) {
    final prev = _tasks[t.id];
    final isNew = prev == null;
    final orderChanged = prev != null && prev.createdAt != t.createdAt;
    final stateChanged = prev != null && prev.state != t.state;
    final actionStateChanged =
        prev == null ||
        stateChanged ||
        taskIsBatchPausable(prev) != taskIsBatchPausable(t);
    if (isNew || orderChanged) _taskOrder = null;
    _taskSnapshot = null;
    _tasks[t.id] = t;
    _taskNotifiers[t.id]?.update(t, forceNotify: true);
    return (
      structureChanged: isNew || orderChanged || stateChanged,
      actionStateChanged: actionStateChanged,
    );
  }

  void _publishQueueMeta() {
    final order = _taskOrder ??= (_tasks.keys.toList()
      ..sort((a, b) => _tasks[b]!.createdAt.compareTo(_tasks[a]!.createdAt)));
    final allIds = List<String>.unmodifiable(order);
    final activeIds = <String>[];
    final confirmIds = <String>[];
    final pausedIds = <String>[];
    final doneIds = <String>[];
    final failedIds = <String>[];
    for (final id in order) {
      final task = _tasks[id]!;
      switch (task.state) {
        case TaskState.queued:
        case TaskState.running:
          activeIds.add(id);
        case TaskState.awaitingConfirm:
          confirmIds.add(id);
        case TaskState.paused:
          pausedIds.add(id);
        case TaskState.done:
          doneIds.add(id);
        case TaskState.failed:
        case TaskState.cancelled:
          failedIds.add(id);
      }
    }
    _firstRunningTaskId = null;
    if (activeIds.isNotEmpty) {
      for (final task in _tasks.values) {
        if (task.state == TaskState.running) {
          _firstRunningTaskId = task.id;
          break;
        }
      }
    }
    _queueMetaNotifier.value = TaskQueueMeta(
      allIds: allIds,
      activeIds: List<String>.unmodifiable(activeIds),
      confirmIds: List<String>.unmodifiable(confirmIds),
      pausedIds: List<String>.unmodifiable(pausedIds),
      doneIds: List<String>.unmodifiable(doneIds),
      failedIds: List<String>.unmodifiable(failedIds),
      version: ++_queueMetaVersion,
    );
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
      final runningId = _firstRunningTaskId;
      final running = runningId == null ? null : _tasks[runningId];
      PlatformServices.startForeground(
        'EH To PDF: $active 个任务进行中',
        running == null
            ? '排队中...'
            : '${running.stage}: ${(running.progress * 100).toStringAsFixed(0)}%',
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
    List<String> chapterIds = const [],
  }) async {
    if (chapterIds.isNotEmpty &&
        (chapterId != null ||
            archiveId != null ||
            source.isEhGallery ||
            chapterIds.length < 2 ||
            chapterIds.any((id) => id.trim().isEmpty) ||
            chapterIds.toSet().length != chapterIds.length)) {
      throw ArgumentError.value(chapterIds, 'chapterIds');
    }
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
        chapterIds: List.unmodifiable(chapterIds),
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
      options.forGalleryProfile(
        source.profileId,
        book: parsed.urls.length == 1 ? book : null,
      ),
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

  void batchRemove(
    Iterable<String> ids, {
    bool deleteFiles = false,
    bool deleteCache = false,
  }) {
    for (final id in ids) {
      removeTask(id, deleteFiles: deleteFiles, deleteCache: deleteCache);
    }
  }

  void removeTask(
    String id, {
    bool deleteFiles = false,
    bool deleteCache = false,
  }) => CoordinatorHost.instance.remove(
    id,
    deleteFiles: deleteFiles,
    deleteCache: deleteCache,
  );

  void clearFinished(
    Map<String, TaskState> confirmedTasks, {
    bool deleteFiles = false,
    bool deleteCache = false,
  }) => CoordinatorHost.instance.clearFinished(
    confirmedTasks,
    deleteFiles: deleteFiles,
    deleteCache: deleteCache,
  );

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
@immutable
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

  ConvertOptions toOptions({String? accountName}) {
    final settings = Config.load().settings;
    return ConvertOptions(
      accountName: accountName,
      mode: mode,
      source: archiveSource,
      dltype: dltype,
      imageSize: imageSize,
      cover: cover,
      cbz: cbz,
      quality: settings.compressImages
          ? settings.imageCompressionQuality
          : ConvertOptions.defaultQuality,
      compressImages: settings.compressImages,
      encryptPdf: settings.pdfEncryption,
      requireConfirm: confirm,
      reviewPages: reviewPages,
    );
  }

  /// 简短描述(站点导入界面展示「按首页设置入队」)。
  String get label => switch (mode) {
    'archive' => archiveSource == 'official' ? '归档·官方' : '归档·AAH',
    _ => imageSize == 'original' ? '直下·原图' : '直下·重采样',
  };

  /// 非 EH 通道（通用图源 / 图源内置归档）的导出设置摘要，不暴露 EH 专用下载模式。
  String get exportLabel => [
    cbz ? 'PDF + CBZ' : '仅 PDF',
    if (cover) '含首页信息',
    if (confirm) '转换前确认',
    if (reviewPages) '合成前校序',
  ].join(' · ');

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is HomeSettings &&
          other.mode == mode &&
          other.imageSize == imageSize &&
          other.dltype == dltype &&
          other.archiveSource == archiveSource &&
          other.cover == cover &&
          other.cbz == cbz &&
          other.confirm == confirm &&
          other.reviewPages == reviewPages;

  @override
  int get hashCode => Object.hash(
    mode,
    imageSize,
    dltype,
    archiveSource,
    cover,
    cbz,
    confirm,
    reviewPages,
  );
}
