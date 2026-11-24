part of 'build.dart';

typedef _RunPageJob = Future<R> Function<R>(Future<R> Function() job);
typedef _PageRequest = ({SendPort reply, Future<Object?> Function() job});

// One mailbox per archive. Cancel only its queued/running jobs, and wait for
// their actual exits before the caller removes staged files.
class _ArchivePageJobs {
  _ArchivePageJobs(this.pool) {
    requests.listen((message) {
      final request = message as _PageRequest;
      if (_closed) return;
      final cancel = Completer<void>();
      _active[cancel] = _dispatch(request, cancel);
    });
  }

  final IsolatePool pool;
  final requests = ReceivePort();
  final _active = <Completer<void>, Future<void>>{};
  bool _closed = false;

  Future<void> _dispatch(_PageRequest request, Completer<void> cancel) async {
    try {
      final result = await pool.run(request.job, cancel: cancel.future);
      request.reply.send([true, result]);
    } catch (e, st) {
      request.reply.send([false, e, st]);
    } finally {
      _active.remove(cancel);
    }
  }

  Future<void> close() async {
    _closed = true;
    requests.close();
    for (final cancel in _active.keys) {
      cancel.complete();
    }
    await Future.wait(_active.values);
  }
}

class _RemotePageWorkers {
  const _RemotePageWorkers(this.port);
  final SendPort port;

  Future<R> run<R>(Future<R> Function() job) async {
    final reply = ReceivePort();
    try {
      port.send((reply: reply.sendPort, job: job));
      final result = await reply.first as List;
      if (result[0] == true) return result[1] as R;
      Error.throwWithStackTrace(result[1] as Object, result[2] as StackTrace);
    } finally {
      reply.close();
    }
  }
}
