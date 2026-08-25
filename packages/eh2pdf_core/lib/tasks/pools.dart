/// 有界 isolate 池(长驻 worker):把 CPU 密集任务丢到真并行线程执行。
/// 池大小默认 = 物理核数 - 1;超出池容量的任务排队。
///
/// 实现说明:worker 懒启动、常驻复用(而非每任务 `Isolate.run` 新起
/// isolate),免去每任务的 spawn 开销——数百页画廊转码场景下每页可省
/// 数十毫秒。跨 isolate 传递的闭包须只捕获可发送状态(Uint8List/int 等),
/// 与原 `Isolate.run` 的约束一致。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

/// 主 → worker 任务信封(id 用于在共享应答端口上关联归属 worker)。
typedef _TaskEnvelope = ({int id, Future<Object?> Function() task});

/// worker → 主应答:正常时 [result] 即任务结果;失败时为 [_WorkerError]。
typedef _ReplyEnvelope = ({int id, int worker, Object? result, bool failed});

/// 包装跨 isolate 的异常(error 与 stack 均可经 SendPort 传输)。
class _WorkerError {
  _WorkerError(this.error, this.stack);
  final Object error;
  final StackTrace stack;
}

/// worker 入口:常驻循环,逐个领取任务、回传结果。
void _workerMain(List<Object?> args) {
  final ready = args[0] as SendPort;
  final reply = args[1] as SendPort;
  final wid = args[2] as int;
  final port = ReceivePort();
  // 就绪握手:交回自己的命令端口(带 worker 身份)
  ready.send([wid, port.sendPort]);
  port.listen((message) async {
    final job = message as _TaskEnvelope;
    Object? result;
    var failed = false;
    try {
      result = await job.task();
    } catch (e, st) {
      result = _WorkerError(e, st);
      failed = true;
    }
    reply.send(
        (id: job.id, worker: wid, result: result, failed: failed) as Object);
  });
}

class IsolatePool {
  IsolatePool({int? size})
      : size = size ?? math.max(1, Platform.numberOfProcessors - 1);

  /// 并行度(worker 数上限,按需懒启动)。
  final int size;

  int _nextJobId = 0;
  int _nextWorkerId = 0;
  int _workers = 0; // 已启动(含启动中)的 worker 数
  int _spawnFailures = 0;
  bool _disposed = false;

  final _queue =
      Queue<({Future<Object?> Function() task, Completer<Object?> done})>();
  final _ports = <int, SendPort>{}; // workerId → 命令端口(就绪握手后绑定)
  final _idle = Queue<int>(); // 空闲 workerId
  final _busy = <int>{};
  final _pending = <int, Completer<Object?>>{}; // jobId → completer
  final _owner = <int, int>{}; // jobId → 承接 workerId
  final _isolates = <Isolate>[];

  late final ReceivePort _readyPort = () {
    final p = ReceivePort();
    p.listen((message) {
      if (_disposed || message is! List || message.length != 2) return;
      final wid = message[0] as int;
      final cmd = message[1] as SendPort;
      if (_ports.containsKey(wid)) return;
      _ports[wid] = cmd;
      _idle.add(wid);
      _pump(); // 新 worker 就绪,继续喂队列
    });
    return p;
  }();

  late final ReceivePort _replyPort = () {
    final p = ReceivePort();
    p.listen(_onReply);
    return p;
  }();

  late final ReceivePort _exitPort = () {
    final p = ReceivePort();
    p.listen((message) {
      if (_disposed || message is! int) return;
      _onWorkerExit(message);
    });
    return p;
  }();

  /// 提交一个任务;立即返回 Future,实际执行受池大小约束。
  Future<R> run<R>(Future<R> Function() task) {
    if (_disposed) throw StateError('IsolatePool 已释放');
    final done = Completer<Object?>();
    _queue.add((task: task, done: done));
    _pump();
    return done.future.then((v) => v as R);
  }

  /// 释放全部 worker;未完成任务以错误收尾。释放后再提交会抛错。
  void dispose() {
    if (_disposed) return;
    _disposed = true;
    for (final done in _pending.values) {
      if (!done.isCompleted) {
        done.completeError(StateError('IsolatePool 已释放'));
      }
    }
    _queue.clear();
    _pending.clear();
    _owner.clear();
    _idle.clear();
    _busy.clear();
    _ports.clear();
    for (final iso in _isolates) {
      iso.kill(priority: Isolate.immediate);
    }
    _isolates.clear();
    _readyPort.close();
    _replyPort.close();
    _exitPort.close();
  }

  void _pump() {
    if (_disposed) return;
    // 先喂空闲 worker(worker 是健康的;任务不可发送只影响该任务本身)
    while (_queue.isNotEmpty && _idle.isNotEmpty) {
      final wid = _idle.removeFirst();
      final port = _ports[wid];
      if (port == null) {
        // 理论不可达(就绪握手先绑端口再入队);防御性跳过该 worker
        continue;
      }
      final item = _queue.removeFirst();
      final id = _nextJobId++;
      _pending[id] = item.done;
      _owner[id] = wid;
      try {
        port.send((id: id, task: item.task) as Object);
        _busy.add(wid);
      } catch (e, st) {
        // 闭包含不可发送状态等(如捕获了持有 ReceivePort 的对象):
        // 仅该任务失败,worker 归还空闲队列继续服务后续任务
        _pending.remove(id);
        _owner.remove(id);
        _idle.add(wid);
        item.done.completeError(e, st);
      }
    }
    // 排队仍有积压且未达并行度上限 → 继续懒启动 worker
    while (_queue.isNotEmpty && _workers < size && _spawnFailures < 3) {
      _spawnWorker();
    }
    // 启动全部失败(环境异常):避免无限重试,直接放错给排队任务
    if (_queue.isNotEmpty && _workers == 0 && _spawnFailures >= 3) {
      while (_queue.isNotEmpty) {
        final item = _queue.removeFirst();
        item.done.completeError(StateError('isolate 启动连续失败'));
      }
    }
  }

  void _spawnWorker() {
    _workers++;
    _spawnFailures++;
    final wid = _nextWorkerId++;
    Isolate.spawn<List<Object?>>(
            _workerMain, [_readyPort.sendPort, _replyPort.sendPort, wid],
            errorsAreFatal: false)
        .then((iso) {
      if (_disposed) {
        iso.kill(priority: Isolate.immediate);
        return;
      }
      _spawnFailures = 0;
      _isolates.add(iso);
      // worker 异常退出时按身份清理(仅挂掉那个 worker 的在跑任务会失败)
      iso.addOnExitListener(_exitPort.sendPort, response: wid);
    }).catchError((Object e) {
      _workers--;
      _pump(); // 触发「连续失败」兜底或重试
    });
  }

  void _onReply(Object? message) {
    final r = message as _ReplyEnvelope;
    final done = _pending.remove(r.id);
    _owner.remove(r.id);
    _busy.remove(r.worker);
    if (!_disposed) _idle.add(r.worker);
    if (done != null && !done.isCompleted) {
      if (r.failed) {
        final err = r.result! as _WorkerError;
        done.completeError(err.error, err.stack);
      } else {
        done.complete(r.result);
      }
    }
    _pump();
  }

  void _onWorkerExit(int wid) {
    _ports.remove(wid);
    _busy.remove(wid);
    _idle.remove(wid);
    _workers--;
    // 只失败挂在退出 worker 上的任务
    final dead =
        _owner.entries.where((e) => e.value == wid).map((e) => e.key).toList();
    for (final id in dead) {
      final done = _pending.remove(id);
      _owner.remove(id);
      if (done != null && !done.isCompleted) {
        done.completeError(StateError('isolate worker 异常退出'));
      }
    }
    _pump();
  }
}
