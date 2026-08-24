/// Coordinator isolate 宿主:spawn worker,命令发过去,事件 JSON 转成流。
library;

import 'dart:async';
import 'dart:isolate';

import 'package:eh2pdf_core/eh2pdf_core.dart';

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
    _isolate = await Isolate.spawn(coordinatorWorkerEntry, rp.sendPort);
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
    _cmdPort?.send({
      'cmd': 'submit',
      'url': url,
      'options': options.toJson(),
    });
  }

  void cancel(String taskId) =>
      _cmdPort?.send({'cmd': 'cancel', 'task_id': taskId});

  void confirm(String taskId) =>
      _cmdPort?.send({'cmd': 'confirm', 'task_id': taskId});

  void browse({
    required String kind,
    String? term,
    int page = 0,
    String? site,
    String? accountName,
  }) {
    _cmdPort?.send({
      'cmd': 'browse',
      'kind': kind,
      'term': ?term,
      'page': page,
      'site': ?site,
      'account_name': ?accountName,
    });
  }

  void shutdown() => _cmdPort?.send({'cmd': 'shutdown'});

  /// UI 修改配置后通知 worker 重载(新任务立即生效)。
  void reloadConfig() => _cmdPort?.send({'cmd': 'reload_config'});
}
