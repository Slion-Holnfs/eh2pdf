/// UI 侧应用状态:订阅 coordinator 事件,维护任务列表/预览/浏览结果。
library;

import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/foundation.dart';

import 'platform/services.dart';
import 'services/app_log.dart';
import 'workers/coordinator_host.dart';

class AppState extends ChangeNotifier {
  AppState._();

  static final AppState instance = AppState._();

  final Map<String, ConvertTask> _tasks = {};
  final Map<String, Map<String, dynamic>> _previews = {};
  List<GalleryEntry> browseEntries = [];
  String? browseError;
  bool browseLoading = false;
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
      final file = File('${Config.dataDirPath}/download_options.json');
      file.parent.createSync(recursive: true);
      final temp = File('${file.path}.tmp');
      temp.writeAsStringSync(jsonEncode(s.toJson()), flush: true);
      if (Platform.isWindows && file.existsSync()) file.deleteSync();
      temp.renameSync(file.path);
    } catch (error) {
      AppLog.instance.warning('下载配置保存失败：$error');
    }
    notifyListeners();
  }

  List<ConvertTask> get tasks {
    final list = _tasks.values.toList();
    list.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    return list;
  }

  ConvertTask? taskById(String id) => _tasks[id];

  Map<String, dynamic>? previewOf(String id) => _previews[id];

  int get activeCount => tasks
      .where(
        (t) =>
            t.state == TaskState.queued ||
            t.state == TaskState.running ||
            t.state == TaskState.awaitingConfirm,
      )
      .length;

  Future<void> init() async {
    try {
      final file = File('${Config.dataDirPath}/download_options.json');
      if (await file.exists()) {
        homeSettings = HomeSettings.fromJson(
          jsonDecode(await file.readAsString()) as Map<String, dynamic>,
        );
      }
    } catch (_) {}
    CoordinatorHost.instance.events.listen(_onEvent);
    PlatformServices.onCancelAll = () async {
      for (final t in tasks) {
        if (t.state == TaskState.queued ||
            t.state == TaskState.running ||
            t.state == TaskState.awaitingConfirm) {
          cancel(t.id);
        }
      }
    };
    await CoordinatorHost.instance.ready;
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
        browseError = m['message'] as String? ?? '浏览失败';
        browseLoading = false;
        browseResultKind = m['kind'] as String? ?? 'favorites';
        browseResultTerm = m['term'] as String? ?? '';
        browseResultPage = (m['page'] as num?)?.toInt() ?? 0;
        notifyListeners();
      case 'removed':
        _tasks.remove(m['task_id'] as String?);
        _syncBackground();
        notifyListeners();
      case 'error':
        lastError = m['message'] as String?;
        notifyListeners();
    }
  }

  void _upsert(ConvertTask t) => _tasks[t.id] = t;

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
    final active = activeCount;
    if (active > 0) {
      final running = tasks.where((t) => t.state == TaskState.running);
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
      kind: 'search',
      term: term,
      page: page,
      cursor: cursor,
      accountName: accountName,
    );
  }

  void clearBrowseResults() {
    browseEntries = [];
    browseError = null;
    browseNextCursor = null;
    notifyListeners();
  }

  /// 追加多个 URL 入队(批量队列)。
  void submitBatch(List<String> urls, ConvertOptions options) {
    for (final u in urls) {
      if (u.trim().isNotEmpty) submit(u.trim(), options);
    }
  }
}

/// 首页下载设置(单一来源):主页控件直接绑定;通过收藏夹/搜索导入的
/// 任务同样以它生成 ConvertOptions(遵循首页规则)。
class HomeSettings {
  Map<String, dynamic> toJson() => {
    'mode': mode,
    'imageSize': imageSize,
    'dltype': dltype,
    'cover': cover,
    'cbz': cbz,
    'confirm': confirm,
  };

  factory HomeSettings.fromJson(Map<String, dynamic> json) => HomeSettings(
    mode: const ['direct', 'archive', 'auto'].contains(json['mode'])
        ? json['mode'] as String
        : 'direct',
    imageSize: json['imageSize'] == 'original' ? 'original' : 'resample',
    dltype: json['dltype'] == 'res' ? 'res' : 'org',
    cover: json['cover'] is bool ? json['cover'] as bool : true,
    cbz: json['cbz'] == true,
    confirm: json['confirm'] is bool ? json['confirm'] as bool : true,
  );
  const HomeSettings({
    this.mode = 'direct',
    this.imageSize = 'resample',
    this.dltype = 'org',
    this.cover = true,
    this.cbz = false,
    this.confirm = true,
  });

  /// auto(直下→AAH→官方回退)| direct | archive。
  final String mode;
  final String imageSize;
  final String dltype;
  final bool cover;
  final bool cbz;
  final bool confirm;

  HomeSettings copyWith({
    String? mode,
    String? imageSize,
    String? dltype,
    bool? cover,
    bool? cbz,
    bool? confirm,
  }) => HomeSettings(
    mode: mode ?? this.mode,
    imageSize: imageSize ?? this.imageSize,
    dltype: dltype ?? this.dltype,
    cover: cover ?? this.cover,
    cbz: cbz ?? this.cbz,
    confirm: confirm ?? this.confirm,
  );

  /// 生成任务选项:下载源与首页提交完全一致
  /// (归档模式以设置页「归档来源」为准)。
  ConvertOptions toOptions() => ConvertOptions(
    mode: mode,
    source: mode == 'archive' ? Config.load().settings.archiveSource : 'auto',
    dltype: dltype,
    // 自动模式固定从更省流量、更稳定的重采样直下开始；直下模式才应用
    // 用户显式选择的图片尺寸，避免隐藏状态造成结果不确定。
    imageSize: mode == 'auto' ? 'resample' : imageSize,
    cover: cover,
    cbz: cbz,
    requireConfirm: confirm,
  );

  /// 简短描述(站点导入界面展示「按首页设置入队」)。
  String get label => switch (mode) {
    'archive' => '归档(来源:设置)',
    'direct' => imageSize == 'original' ? '直下·原图' : '直下·重采样',
    _ => '自动',
  };
}
