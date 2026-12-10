/// 通用重试工具(移植自 JHenTai 使用的 package:retry 模式:
/// retry(() => ..., retryIf: ..., onRetry: ..., maxAttempts: n))。
library;

import 'dart:async';

import 'package:dio/dio.dart';

import '../diagnostics.dart';
import '../download/interrupt.dart';
import 'request_cancellation.dart';

Future<T> retry<T>(
  Future<T> Function() fn, {
  int maxAttempts = 3,
  bool Function(Object error)? retryIf,
  void Function(Object error, int attempt)? onRetry,
  Duration Function(int attempt)? delay,
  CancelToken? cancelToken,
}) async {
  for (var attempt = 1; attempt <= maxAttempts; attempt++) {
    if (cancelToken?.isCancelled ?? false) {
      throw cancelToken!.cancelError ??
          DioException.requestCancelled(
            requestOptions: RequestOptions(),
            reason: 'cancelled',
          );
    }
    try {
      return await fn();
    } catch (e, st) {
      if (e is DownloadInterrupt ||
          (e is DioException && e.type == DioExceptionType.cancel)) {
        rethrow;
      }
      if (cancelToken?.isCancelled ?? false) {
        throw cancelToken!.cancelError ??
            DioException.requestCancelled(
              requestOptions: RequestOptions(),
              reason: 'cancelled',
            );
      }
      final canRetry = attempt < maxAttempts && (retryIf?.call(e) ?? true);
      if (!canRetry) rethrow;
      Diagnostics.log(
          'warning', 'network', '请求失败，重试 ${attempt + 1}/$maxAttempts',
          error: e, stackTrace: st);
      onRetry?.call(e, attempt);
      final backoff = delay?.call(attempt) ??
          Duration(milliseconds: 500 * (1 << (attempt - 1)));
      await _retryWait(backoff, cancelToken);
    }
  }
  // 不可达:最后一次尝试失败时已在循环内 rethrow
  throw StateError('retry: unreachable');
}

Future<void> _retryWait(Duration delay, CancelToken? cancelToken) {
  if (cancelToken == null) {
    return delay <= Duration.zero
        ? Future<void>.value()
        : Future<void>.delayed(delay);
  }
  if (cancelToken.isCancelled) {
    return Future<void>.error(
      cancelToken.cancelError ??
          DioException.requestCancelled(
            requestOptions: RequestOptions(),
            reason: 'cancelled',
          ),
    );
  }
  if (delay <= Duration.zero) return Future<void>.value();
  return withRequestCancellation(cancelToken, (request) async {
    final done = Completer<void>();
    final timer = Timer(delay, () {
      if (!done.isCompleted) done.complete();
    });
    try {
      await Future.any<void>([
        done.future,
        if (request != null)
          request.whenCancel.then<void>((error) => throw error),
      ]);
    } finally {
      timer.cancel();
    }
  });
}
