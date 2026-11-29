/// Coordinator isolate 宿主:spawn worker,命令发过去,事件 JSON 转成流。
library;

import 'dart:async';
import 'dart:isolate';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/services.dart' show rootBundle;

import '../services/venera_library.dart';
import '../platform/network_route.dart';

Future<void> _worker(List<Object?> args) {
  installNetworkRouteClient();
  return coordinatorWorkerEntry(
    args,
    sourceDownload: VeneraLibrary.instance.download,
    galleryAccount: VeneraLibrary.instance.resolveGalleryProfile,
  );
}

class CoordinatorHost {
  CoordinatorHost._();

  static final CoordinatorHost instance = CoordinatorHost._();

  Future<void>? _starting;
  Completer<void>? _exited;
  bool _stopping = false;
  SendPort? _cmdPort;
  final _events = StreamController<Map<String, dynamic>>.broadcast();

  /// 事件流:每项为 CoordinatorEvent JSON(Map,含 type/task_id/data)。
  Stream<Map<String, dynamic>> get events => _events.stream;

  /// worker 就绪(收到 ready + 初始任务快照)后完成。
  Future<void> get ready => start();
  Future<void> start() => _starting ??= Future.microtask(_launch);

  Future<void> _launch() async {
    _stopping = false;
    final exited = Completer<void>();
    _exited = exited;
    final ready = Completer<void>();
    ready.future
        .ignore(); // A spawn can fail before its handshake has a waiter.
    final rp = ReceivePort();
    void failure(Object error, StackTrace? stack) {
      _events.add({
        'type': 'error',
        'operation': 'tasks/worker',
        'message': diagnosticError(error),
        'stack': stack?.toString(),
      });
      if (!ready.isCompleted) ready.completeError(error, stack);
    }

    rp.listen((msg) {
      if (msg == null || msg is List) {
        if (!_stopping || !ready.isCompleted) {
          if (msg is List && msg.length >= 2) {
            failure(
              StateError(msg[0].toString()),
              StackTrace.fromString(msg[1].toString()),
            );
          } else {
            failure(StateError('任务服务意外退出'), null);
          }
        }
        _cmdPort = null;
        _starting = null;
        if (!exited.isCompleted) exited.complete();
        rp.close();
        return;
      }
      if (msg is! Map) return;
      final m = msg.cast<String, dynamic>();
      if (m['type'] == 'ready') {
        _cmdPort = m['port'] as SendPort;
        _events.add({'type': 'snapshot', 'tasks': m['tasks'] ?? const []});
        if (!ready.isCompleted) ready.complete();
      } else {
        _events.add(m);
      }
    });
    try {
      try {
        await FontResolver.installBundledFont(Config.dataDirPath, () async {
          final data = await rootBundle.load('assets/fonts/DroidSansFallbackFull.ttf.gz');
          return data.buffer.asUint8List(data.offsetInBytes, data.lengthInBytes);
        }, gzipEncoded: true);
      } catch (error, stack) {
        Diagnostics.log('warning', 'pdf', '安装内置 PDF 字体失败',
            error: error, stackTrace: stack);
      }
      await Isolate.spawn(
        _worker,
        [
          rp.sendPort,
          {
            'dir_override': Config.dirOverride,
            'vault_key': CredentialVault.isolateKey,
            'pdf_concurrency': PdfConcurrency.current,
            'android_external_dir': Config.androidExternalDir,
          },
        ],
        onError: rp.sendPort,
        onExit: rp.sendPort,
      );
    } catch (e, st) {
      rp.close();
      _starting = null;
      if (!exited.isCompleted) exited.complete();
      failure(e, st);
    }
    await ready.future;
  }

  void _send(Map<String, Object?> command) {
    final port = _cmdPort;
    if (port != null) {
      port.send(command);
    } else {
      Diagnostics.log(
        'error',
        'tasks/worker',
        '任务服务未就绪，无法执行 ${command['cmd']}',
        task: command['task_id'] as String?,
      );
    }
  }

  void submit(String url, ConvertOptions options) {
    _send({'cmd': 'submit', 'url': url, 'options': options.toJson()});
  }

  void submitBatch(List<String> urls, ConvertOptions options) =>
      _send({'cmd': 'submit_batch', 'urls': urls, 'options': options.toJson()});

  void submitFolder(String folder, ConvertOptions options) => _send({
    'cmd': 'submit_folder',
    'folder': folder,
    'options': options.toJson(),
  });
  Future<void> submitSource(
    SourceRequest request,
    ConvertOptions options,
  ) async {
    await ready;
    _cmdPort!.send({
      'cmd': 'submit_source',
      'source': request.toJson(),
      'options': options.toJson(),
    });
  }

  Future<void> confirmPageOrder(String id, List<int> order) async {
    await _taskReply({
      'cmd': 'page_order',
      'task_id': id,
      'order': order,
    }, '页序已发生变化，请重新打开预览');
  }

  Future<void> setPdfPassword(String id, String password) => _taskReply({
    'cmd': 'pdf_password',
    'task_id': id,
    'password': password,
  }, '任务状态已改变或密码无效');

  Future<void> _taskReply(Map<String, Object> request, String failure) async {
    await ready;
    final reply = ReceivePort();
    try {
      _cmdPort!.send({...request, 'reply': reply.sendPort});
      if (await reply.first.timeout(const Duration(seconds: 10)) != true) {
        throw StateError(failure);
      }
    } finally {
      reply.close();
    }
  }

  void cancel(String taskId) => _send({'cmd': 'cancel', 'task_id': taskId});

  void confirm(String taskId) => _send({'cmd': 'confirm', 'task_id': taskId});

  void pause(String taskId) => _send({'cmd': 'pause', 'task_id': taskId});

  void resume(String taskId) => _send({'cmd': 'resume', 'task_id': taskId});

  void retryTask(String taskId) => _send({'cmd': 'retry', 'task_id': taskId});

  void retryAllFailed() => _send({'cmd': 'retry_failed'});

  void pauseAll() => _send({'cmd': 'pause_all'});

  void resumeAll() => _send({'cmd': 'resume_all'});

  void remove(
    String taskId, {
    bool deleteFiles = false,
    bool deleteCache = false,
  }) => _send({
    'cmd': 'remove',
    'task_id': taskId,
    'delete_files': deleteFiles,
    'delete_cache': deleteCache,
  });

  void clearFinished(
    Map<String, TaskState> confirmedTasks, {
    bool deleteFiles = false,
    bool deleteCache = false,
  }) => _send({
    'cmd': 'clear_finished',
    'confirmed_tasks': {
      for (final entry in confirmedTasks.entries) entry.key: entry.value.name,
    },
    'delete_files': deleteFiles,
    'delete_cache': deleteCache,
  });

  void clearAll() => _send({'cmd': 'clear_all'});

  void browse({
    required String kind,
    required int requestId,
    String? term,
    int page = 0,
    String? cursor,
    String? site,
    String? accountName,
  }) {
    _send({
      'cmd': 'browse',
      'request_id': requestId,
      'kind': kind,
      'term': ?term,
      'page': page,
      'cursor': ?cursor,
      'site': ?site,
      'account_name': ?accountName,
    });
  }

  void shutdown() {
    _stopping = true;
    _cmdPort?.send({'cmd': 'shutdown'});
  }

  Future<void> shutdownAndWait({
    Duration timeout = const Duration(seconds: 3),
  }) async {
    final exited = _exited;
    shutdown();
    if (exited != null && !exited.isCompleted) {
      await exited.future.timeout(timeout, onTimeout: () {});
    }
  }

  /// UI 修改配置后通知 worker 重载(新任务立即生效)。
  void reloadConfig() => _cmdPort?.send({'cmd': 'reload_config'});
}
