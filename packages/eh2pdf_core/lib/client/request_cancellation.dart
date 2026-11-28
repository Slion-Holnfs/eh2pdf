import 'dart:async';

import 'package:dio/dio.dart';

// Dio attaches request and response callbacks to whenCancel. A job can span
// thousands of images; each operation subscribes only for its own lifetime.
final _listeners = Expando<_Listeners>();
final _discarded =
    Finalizer<(WeakReference<_Listeners>, WeakReference<CancelToken>)>(
      (entry) => entry.$1.target?.unread.remove(entry.$2),
    );

final class _Listeners {
  _Listeners(CancelToken parent) {
    parent.whenCancel.then((error) {
      // A synchronous listener can finish another active request.
      final targets = [
        ...active,
        for (final reference in unread)
          if (reference.target case final token?) token,
      ];
      active.clear();
      unread.clear();
      for (final target in targets) {
        _notify(target, error);
      }
    });
  }

  final active = <CancelToken>{};
  final unread = <WeakReference<CancelToken>>{};
  late final weak = WeakReference(this);
}

final class RequestCancellation {
  RequestCancellation(CancelToken? parent, {bool independent = false})
    : token = independent || parent == null
          ? CancelToken()
          : _RequestToken(parent) {
    if (parent == null) return;
    if (parent.cancelError case final error?) {
      _notify(token, error);
      return;
    }
    final group = _listeners[parent] ??= _Listeners(parent);
    group.active.add(token);
    _group = group;
  }

  final CancelToken token;
  _Listeners? _group;
  WeakReference<CancelToken>? _weak;

  // An unread response, including one attached to an error, may outlive
  // its request. Deliver cancellation while it is still reachable.
  void retainWeakly() {
    final group = _group;
    if (group == null || _weak != null) return;
    final reference = WeakReference(token);
    _weak = reference;
    group.active.remove(token);
    group.unread.add(reference);
    _discarded.attach(token, (group.weak, reference), detach: reference);
  }

  void reading() {
    final group = _group;
    if (group == null) return;
    _removeWeak(group);
    group.active.add(token);
  }

  void _removeWeak(_Listeners group) {
    final reference = _weak;
    if (reference == null) return;
    _discarded.detach(reference);
    group.unread.remove(reference);
    _weak = null;
  }

  void finish() {
    final group = _group;
    if (group != null) {
      group.active.remove(token);
      _removeWeak(group);
      _group = null;
    }
    final request = token;
    if (request is _RequestToken) {
      request._finished = true;
      if (request.cancelError case final error?) _notify(request, error);
    }
  }
}

void _notify(CancelToken request, DioException error) {
  if (request is _RequestToken) {
    if (!request._signal.isCompleted) request._signal.complete(error);
  } else if (!request.isCancelled) {
    // Archive requests also support discarding a single response.
    request.cancel();
  }
}

Future<T> withRequestCancellation<T>(
  CancelToken? parent,
  Future<T> Function(CancelToken? token) send,
) async {
  if (parent == null) return send(null);
  final request = RequestCancellation(parent);
  try {
    final result = await send(request.token);
    request.finish();
    return result;
  } catch (_) {
    request.retainWeakly();
    rethrow;
  }
}

final class _RequestToken implements CancelToken {
  _RequestToken(this._parent);

  final CancelToken _parent;
  final _signal = Completer<DioException>.sync();
  bool _finished = false;

  @override
  Future<DioException> get whenCancel =>
      _finished ? _parent.whenCancel : _signal.future;

  @override
  DioException? get cancelError => _parent.cancelError;

  @override
  bool get isCancelled => _parent.isCancelled;

  @override
  void cancel([Object? reason]) => _parent.cancel(reason);

  @override
  RequestOptions? get requestOptions => _parent.requestOptions;

  @override
  set requestOptions(RequestOptions? options) =>
      _parent.requestOptions = options;
}
