/// 每账号请求限速器:两次请求间强制最小间隔 + 随机抖动。
/// 这是对抗 EH 风控的核心防线(单 isolate 内使用;M1 起由 coordinator 统一仲裁)。
library;

import 'dart:async';
import 'dart:math';

import 'package:dio/dio.dart';

import 'request_cancellation.dart';

class RateLimiter {
  RateLimiter({
    this.minInterval = const Duration(seconds: 3),
    this.maxInterval,
    this.jitter = 0.2,
  });

  /// 请求最小间隔。
  final Duration minInterval;

  /// 可选的最长间隔。设置后使用最短与最长间隔之间的随机值。
  final Duration? maxInterval;

  /// 未指定最长间隔时，实际间隔 = minInterval * (1 + jitter * rand)。
  final double jitter;

  final Random _rand = Random();
  final _clock = Stopwatch()..start();
  Duration _nextAllowed = Duration.zero;
  Future<void>? _tail;

  /// 等待直到可以发起下一次请求。
  Future<void> acquire({CancelToken? cancelToken}) {
    if (cancelToken == null) return _enqueue();
    return withRequestCancellation(cancelToken, (request) {
      final cancelled = request!.whenCancel.then<void>((error) => throw error);
      return Future.any<void>([
        _enqueue(request, cancelled),
        cancelled,
      ]);
    });
  }

  Future<void> _enqueue([CancelToken? request, Future<void>? cancelled]) {
    // 多路图片下载会并发调用 acquire。把每次等待串成队列，避免所有
    // 调用同时读到同一个 _nextAllowed 后一起放行。
    final previous = _tail ?? Future<void>.value();
    final current = previous.then<void>((_) async {
      if (request?.cancelError case final error?) throw error;
      final remaining = _nextAllowed - _clock.elapsed;
      if (remaining > Duration.zero) {
        final waited = Completer<void>();
        final timer = Timer(
          Duration(milliseconds: (remaining.inMicroseconds + 999) ~/ 1000),
          waited.complete,
        );
        try {
          await Future.any<void>([
            waited.future,
            if (cancelled != null) cancelled,
          ]);
        } finally {
          timer.cancel();
        }
      }
      if (request?.cancelError case final error?) throw error;
      final interval = minInterval.isNegative ? Duration.zero : minInterval;
      final upper = maxInterval;
      final spread = upper == null
          ? interval.inMicroseconds * (jitter.isFinite ? jitter.clamp(0, 1) : 0)
          : max(0, (upper - interval).inMicroseconds);
      final extra = Duration(microseconds: (spread * _rand.nextDouble()).round());
      _nextAllowed = _clock.elapsed + interval + extra;
    });
    // 队列中的一次异常不应阻塞后续请求；current 本身仍把异常交给调用者。
    _tail = current.catchError((_) {});
    return current;
  }
}
