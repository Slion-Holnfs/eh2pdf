import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  test('限速器强制最小间隔', () async {
    final l = RateLimiter(
        minInterval: const Duration(milliseconds: 40), jitter: 0);
    final t0 = DateTime.now();
    await l.acquire();
    await l.acquire();
    final elapsed = DateTime.now().difference(t0);
    expect(elapsed.inMilliseconds, greaterThanOrEqualTo(35));
  });
}
