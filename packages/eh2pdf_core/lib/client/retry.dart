/// 通用重试工具(移植自 JHenTai 使用的 package:retry 模式:
/// retry(() => ..., retryIf: ..., onRetry: ..., maxAttempts: n))。
library;

import '../diagnostics.dart';

Future<T> retry<T>(
  Future<T> Function() fn, {
  int maxAttempts = 3,
  bool Function(Object error)? retryIf,
  void Function(Object error, int attempt)? onRetry,
  Duration Function(int attempt)? delay,
}) async {
  for (var attempt = 1; attempt <= maxAttempts; attempt++) {
    try {
      return await fn();
    } catch (e, st) {
      final canRetry = attempt < maxAttempts && (retryIf?.call(e) ?? true);
      if (!canRetry) rethrow;
      Diagnostics.log(
          'warning', 'network', '请求失败，重试 ${attempt + 1}/$maxAttempts',
          error: e, stackTrace: st);
      onRetry?.call(e, attempt);
      final backoff = delay?.call(attempt) ??
          Duration(milliseconds: 500 * (1 << (attempt - 1)));
      await Future<void>.delayed(backoff);
    }
  }
  // 不可达:最后一次尝试失败时已在循环内 rethrow
  throw StateError('retry: unreachable');
}
