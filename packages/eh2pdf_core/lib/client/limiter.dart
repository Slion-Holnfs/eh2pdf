/// 每账号请求限速器:两次请求间强制最小间隔 + 随机抖动。
/// 这是对抗 EH 风控的核心防线(单 isolate 内使用;M1 起由 coordinator 统一仲裁)。
library;

import 'dart:math';

class RateLimiter {
  RateLimiter({this.minInterval = const Duration(seconds: 3), this.jitter = 0.2});

  /// 请求最小间隔。
  final Duration minInterval;

  /// 抖动比例 [0,1):实际间隔 = minInterval * (1 + jitter * rand)。
  final double jitter;

  final Random _rand = Random();
  DateTime? _nextAllowed;

  /// 等待直到可以发起下一次请求。
  Future<void> acquire() async {
    final now = DateTime.now();
    final next = _nextAllowed;
    if (next != null && now.isBefore(next)) {
      await Future<void>.delayed(next.difference(now));
    }
    final extra =
        minInterval.inMilliseconds * jitter * _rand.nextDouble();
    _nextAllowed =
        DateTime.now().add(minInterval + Duration(milliseconds: extra.round()));
  }
}
