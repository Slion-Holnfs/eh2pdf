/// UI 侧应用状态:订阅 coordinator 事件,维护任务列表/预览/浏览结果。
library;

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/foundation.dart';

import 'platform/services.dart';
import 'workers/coordinator_host.dart';

class AppState extends ChangeNotifier {
  AppState._();

  static final AppState instance = AppState._();

  final Map<String, ConvertTask> _tasks = {};
  final Map<String, Map<String, dynamic>> _previews = {};
  List<GalleryEntry> browseEntries = [];
  String? browseError;
  bool browseLoading = false;
  bool ready = false;
  String? lastError;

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
        notifyListeners();
      case 'browse_error':
        browseError = m['message'] as String? ?? '浏览失败';
        browseLoading = false;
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

  void browseFavorites({int page = 0, String? accountName}) {
    browseLoading = true;
    browseError = null;
    notifyListeners();
    CoordinatorHost.instance.browse(
      kind: 'favorites',
      page: page,
      accountName: accountName,
    );
  }

  void browseSearch(String term, {int page = 0, String? accountName}) {
    browseLoading = true;
    browseError = null;
    notifyListeners();
    CoordinatorHost.instance.browse(
      kind: 'search',
      term: term,
      page: page,
      accountName: accountName,
    );
  }

  /// 追加多个 URL 入队(批量队列)。
  void submitBatch(List<String> urls, ConvertOptions options) {
    for (final u in urls) {
      if (u.trim().isNotEmpty) submit(u.trim(), options);
    }
  }
}
