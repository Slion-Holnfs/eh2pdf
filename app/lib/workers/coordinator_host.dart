/// Coordinator isolate 宿主:spawn worker,命令发过去,事件 JSON 转成流。
library;

import 'dart:async';
import 'dart:isolate';

import 'package:eh2pdf_core/eh2pdf_core.dart';

import '../services/venera_library.dart';

Future<void> _worker(List<Object?> args) => coordinatorWorkerEntry(
  args,
  sourceDownload: VeneraLibrary.instance.download,
  galleryAccount: VeneraLibrary.instance.resolveGalleryProfile,
);

class CoordinatorHost {
  CoordinatorHost._();

  static final CoordinatorHost instance = CoordinatorHost._();

  Isolate? _isolate;
  SendPort? _cmdPort;
  final _events = StreamController<Map<String, dynamic>>.broadcast();
  final Completer<void> _ready = Completer<void>();

  /// 事件流:每项为 CoordinatorEvent JSON(Map,含 type/task_id/data)。
  Stream<Map<String, dynamic>> get events => _events.stream;

  /// worker 就绪(收到 ready + 初始任务快照)后完成。
  Future<void> get ready => _ready.future;

  Future<void> start() async {
    if (_isolate != null) return;
    final rp = ReceivePort();
    // Config.dirOverride 是 isolate 本地静态量,必须显式传给 worker,
    // 否则 Android 上 worker 会去 XDG 路径读配置(账号丢失 bug 的根源)。
    _isolate = await Isolate.spawn(_worker, [
      rp.sendPort,
      {
        'dir_override': Config.dirOverride,
        'vault_key': CredentialVault.isolateKey,
        'pdf_concurrency': PdfConcurrency.current,
        // 静态量不跨 isolate:Android 外部默认目录须显式传给 worker
        'android_external_dir': Config.androidExternalDir,
      },
    ]);
    rp.listen((msg) {
      if (msg is! Map) return;
      final m = msg.cast<String, dynamic>();
      if (m['type'] == 'ready') {
        _cmdPort = m['port'] as SendPort;
        final tasks = m['tasks'] as List? ?? const [];
        _events.add({
          'type': 'snapshot',
          'tasks': tasks.whereType<Map>().cast<Map<String, dynamic>>().toList(),
        });
        if (!_ready.isCompleted) _ready.complete();
      } else {
        _events.add(m);
      }
    });
  }

  void submit(String url, ConvertOptions options) {
    _cmdPort?.send({'cmd': 'submit', 'url': url, 'options': options.toJson()});
  }

  void submitBatch(List<String> urls, ConvertOptions options) => _cmdPort?.send(
    {'cmd': 'submit_batch', 'urls': urls, 'options': options.toJson()},
  );

  void submitFolder(String folder, ConvertOptions options) => _cmdPort?.send({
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

  void cancel(String taskId) =>
      _cmdPort?.send({'cmd': 'cancel', 'task_id': taskId});

  void confirm(String taskId) =>
      _cmdPort?.send({'cmd': 'confirm', 'task_id': taskId});

  void pause(String taskId) =>
      _cmdPort?.send({'cmd': 'pause', 'task_id': taskId});

  void resume(String taskId) =>
      _cmdPort?.send({'cmd': 'resume', 'task_id': taskId});

  void retryTask(String taskId) =>
      _cmdPort?.send({'cmd': 'retry', 'task_id': taskId});

  void retryAllFailed() => _cmdPort?.send({'cmd': 'retry_failed'});

  void pauseAll() => _cmdPort?.send({'cmd': 'pause_all'});

  void resumeAll() => _cmdPort?.send({'cmd': 'resume_all'});

  void remove(String taskId, {bool deleteFiles = false}) => _cmdPort?.send({
    'cmd': 'remove',
    'task_id': taskId,
    'delete_files': deleteFiles,
  });

  void clearFinished() => _cmdPort?.send({'cmd': 'clear_finished'});

  void clearAll() => _cmdPort?.send({'cmd': 'clear_all'});

  void browse({
    required String kind,
    required int requestId,
    String? term,
    int page = 0,
    String? cursor,
    String? site,
    String? accountName,
  }) {
    _cmdPort?.send({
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

  void shutdown() => _cmdPort?.send({'cmd': 'shutdown'});

  /// UI 修改配置后通知 worker 重载(新任务立即生效)。
  void reloadConfig() => _cmdPort?.send({'cmd': 'reload_config'});
}
