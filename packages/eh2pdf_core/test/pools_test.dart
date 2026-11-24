import 'dart:async';
import 'dart:isolate';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

/// isolate 内忙等(真实 CPU 占用,不依赖 timer 精度)。
void _burn(int ms) {
  final sw = Stopwatch()..start();
  while (sw.elapsedMilliseconds < ms) {}
}

void main() {
  test('空闲池只为排队任务启动 worker，拒绝无效容量', () async {
    expect(() => IsolatePool(size: 0), throwsArgumentError);
    final events = ReceivePort();
    addTearDown(events.close);
    var spawned = 0;
    events.listen((event) {
      if (event is List && event.first == 'spawn') spawned++;
    });
    final pool = IsolatePool(size: 16, lifecyclePort: events.sendPort);
    addTearDown(pool.dispose);
    expect(await pool.run(() async => 42), 42);
    await pumpEventQueue();
    expect(spawned, 1);
  });

  test('不可发送的结果会返回错误并释放执行槽', () async {
    final pool = IsolatePool(size: 1);
    addTearDown(pool.dispose);
    await expectLater(
        pool.run(() async {
          final port = ReceivePort()..close();
          return port;
        }).timeout(const Duration(seconds: 3)),
        throwsStateError);
    expect(await pool.run(() async => 7), 7);
  });

  test('取消 CPU 忙碌的单个 worker，不影响其他任务，并补充池容量', () async {
    final pool = IsolatePool(size: 2);
    addTearDown(pool.dispose);
    final started = ReceivePort();
    addTearDown(started.close);
    final cancel = Completer<void>();
    final slow = _submitCancellableBurn(pool, started.sendPort, cancel.future);
    final cancelled = expectLater(slow, throwsA(isA<IsolateTaskCancelled>()));
    final peer = pool.run(() async {
      _burn(100);
      return 7;
    });
    await started.first.timeout(const Duration(seconds: 3));
    cancel.complete();
    await cancelled.timeout(const Duration(seconds: 3));
    expect(await peer, 7);
    expect(await pool.run(() async => 9), 9);
  });
  test('真并行:4 个 200ms 任务在 4 线程池应 ≈200ms 完成(串行则 ≥800ms)', () async {
    final pool = IsolatePool(size: 4);
    try {
      final sw = Stopwatch()..start();
      final results = await Future.wait([
        pool.run(() async {
          _burn(200);
          return 1;
        }),
        pool.run(() async {
          _burn(200);
          return 2;
        }),
        pool.run(() async {
          _burn(200);
          return 3;
        }),
        pool.run(() async {
          _burn(200);
          return 4;
        }),
      ]);
      sw.stop();
      expect(results, [1, 2, 3, 4]);
      expect(sw.elapsedMilliseconds, lessThan(650), reason: '任务应并行执行而非排队串行');
    } finally {
      pool.dispose();
    }
  });

  test('worker 常驻复用:连续提交多于池大小的任务全部正确返回', () async {
    final pool = IsolatePool(size: 2);
    try {
      // 注意闭包形态:经 List.generate 回调嵌套创建会把捕获 pool 的
      // 上层上下文一起拖进跨 isolate 消息(见 pools.dart 文档注释),
      // 这里用循环体作用域内的干净闭包。
      final futures = <Future<int>>[];
      for (var i = 0; i < 50; i++) {
        futures.add(pool.run(() async => i * 2));
      }
      final results = await Future.wait(futures);
      expect(results, List.generate(50, (i) => i * 2));
    } finally {
      pool.dispose();
    }
  });

  test('任务异常传播给调用方,且池继续可用', () async {
    final pool = IsolatePool(size: 2);
    try {
      await expectLater(
          pool.run(() => throw StateError('boom')), throwsStateError);
      expect(await pool.run(() async => 'ok'), 'ok');
    } finally {
      pool.dispose();
    }
  });

  test('unexpected worker exit fails its job and a replacement takes the next',
      () async {
    final pool = IsolatePool(size: 1);
    addTearDown(pool.dispose);
    await expectLater(
        pool
            .run<void>(() async => Isolate.exit())
            .timeout(const Duration(seconds: 3)),
        throwsStateError);
    expect(await pool.run(() async => 7), 7);
  });

  test('workers also terminate when the pool owner exits without disposal',
      () async {
    final events = ReceivePort();
    addTearDown(events.close);
    final life = StreamIterator<dynamic>(events);
    addTearDown(life.cancel);
    await Isolate.spawn(_exitOwner, events.sendPort);
    expect(await life.moveNext().timeout(const Duration(seconds: 3)), isTrue);
    expect(life.current[0], 'spawn');
    final worker = life.current[2] as Isolate;
    addTearDown(() => worker.kill(priority: Isolate.immediate));
    expect(await life.moveNext().timeout(const Duration(seconds: 3)), isTrue);
    expect(life.current[0], 'exit');
  });

  test('dispose 后提交抛 StateError', () async {
    final pool = IsolatePool(size: 1);
    expect(await pool.run(() async => 1), 1);
    pool.dispose();
    expect(() => pool.run(() async => 1), throwsStateError);
    pool.dispose(); // 幂等
  });
}

Future<int> _submitCancellableBurn(
        IsolatePool pool, SendPort port, Future<void> cancel) =>
    pool.run(() async {
      port.send(true);
      _burn(10000);
      return 1;
    }, cancel: cancel);

Future<void> _exitOwner(SendPort events) async {
  final pool = IsolatePool(size: 1, lifecyclePort: events);
  await pool.run(() async => 1);
  Isolate.exit();
}
