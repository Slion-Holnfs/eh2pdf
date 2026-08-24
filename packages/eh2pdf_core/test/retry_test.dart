import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  group('retry(移植自 JHenTai 使用的 package:retry 模式)', () {
    test('第二次尝试成功后返回', () async {
      var calls = 0;
      final result = await retry(() async {
        calls++;
        if (calls < 2) throw StateError('flaky');
        return 'ok';
      }, maxAttempts: 3);
      expect(result, 'ok');
      expect(calls, 2);
    });

    test('retryIf=false 时立即上抛', () async {
      var calls = 0;
      await expectLater(
        retry(() async {
          calls++;
          throw StateError('boom');
        }, maxAttempts: 3, retryIf: (_) => false),
        throwsA(isA<StateError>()),
      );
      expect(calls, 1);
    });

    test('达到最大次数后上抛最后一次错误', () async {
      var calls = 0;
      await expectLater(
        retry(() async {
          calls++;
          throw StateError('attempt $calls');
        }, maxAttempts: 3, delay: (_) => Duration.zero),
        throwsA(isA<StateError>()),
      );
      expect(calls, 3);
    });

    test('onRetry 收到错误与尝试序号', () async {
      final attempts = <int>[];
      try {
        await retry(() async => throw StateError('x'),
            maxAttempts: 3,
            delay: (_) => Duration.zero,
            onRetry: (_, attempt) => attempts.add(attempt));
      } catch (_) {}
      expect(attempts, [1, 2]);
    });
  });
}
