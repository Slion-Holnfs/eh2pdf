/// 有界 isolate 池:把 CPU 密集任务丢到真并行线程(Dart isolate)执行。
/// 池大小默认 = 物理核数 - 1;超出池容量的任务排队。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;

class IsolatePool {
  IsolatePool({int? size})
      : size = size ?? math.max(1, Platform.numberOfProcessors - 1);

  /// 并行度(同时运行的 isolate 数)。
  final int size;

  int _running = 0;
  final _queue =
      Queue<({Future<Object?> Function() task, Completer<Object?> done})>();

  /// 提交一个任务;立即返回 Future,实际执行受池大小约束。
  Future<R> run<R>(Future<R> Function() task) {
    final done = Completer<Object?>();
    _queue.add((task: task, done: done));
    _pump();
    return done.future.then((v) => v as R);
  }

  void _pump() {
    while (_running < size && _queue.isNotEmpty) {
      final item = _queue.removeFirst();
      _running++;
      Isolate.run(item.task).then((v) {
        item.done.complete(v);
      }).catchError((Object e, StackTrace st) {
        item.done.completeError(e, st);
      }).whenComplete(() {
        _running--;
        _pump();
      });
    }
  }
}
