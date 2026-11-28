import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  test('cancelling a queued request releases it without taking a slot', () async {
    final limiter =
        RateLimiter(minInterval: const Duration(milliseconds: 200), jitter: 0);
    await limiter.acquire();
    final token = CancelToken();
    final cancelled = expectLater(
        limiter.acquire(cancelToken: token),
        throwsA(isA<DioException>()
            .having((error) => error.type, 'type', DioExceptionType.cancel)));
    token.cancel();
    await cancelled.timeout(const Duration(seconds: 1));
    await limiter.acquire();
  });

  test('限速器强制最小间隔', () async {
    final l =
        RateLimiter(minInterval: const Duration(milliseconds: 40), jitter: 0);
    final t0 = DateTime.now();
    await l.acquire();
    await l.acquire();
    final elapsed = DateTime.now().difference(t0);
    expect(elapsed.inMilliseconds, greaterThanOrEqualTo(35));
  });

  test('并发 acquire 也按顺序占用限速槽', () async {
    final l =
        RateLimiter(minInterval: const Duration(milliseconds: 25), jitter: 0);
    final started = <DateTime>[];
    await Future.wait(List.generate(3, (_) async {
      await l.acquire();
      started.add(DateTime.now());
    }));
    expect(started[1].difference(started[0]).inMilliseconds,
        greaterThanOrEqualTo(20));
    expect(started[2].difference(started[1]).inMilliseconds,
        greaterThanOrEqualTo(20));
  });
}
