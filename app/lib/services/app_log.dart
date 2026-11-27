import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

typedef AppLogEntry = DiagnosticEntry;
const _label = 'event-log';

({List<DiagnosticEntry> entries, int damaged, bool rewrite}) _readHistory(
  String path,
  Uint8List key,
  int limit,
  int count,
) {
  CredentialVault.attach(key);
  final file = File(path);
  final entries = Queue<DiagnosticEntry>();
  var damaged = 0, unreadableEncrypted = 0, rewrite = false;
  if (file.existsSync()) {
    final input = file.openSync();
    try {
      final length = input.lengthSync();
      final start = length > limit ? length - limit : 0;
      input.setPositionSync(start == 0 ? 0 : start - 1);
      final partialLine = start > 0 && input.readByteSync() != 10;
      final lines = utf8
          .decode(input.readSync(length - start), allowMalformed: true)
          .split('\n');
      if (start != 0) rewrite = true;
      for (final line in lines.skip(partialLine ? 1 : 0)) {
        if (line.trim().isEmpty) continue;
        try {
          final entry = DiagnosticEntry.fromJson(
            jsonDecode(CredentialVault.decrypt(line, _label)) as Map,
          );
          entries.add(entry);
          if (entries.length > count) entries.removeFirst();
          if (!line.startsWith(CredentialVault.prefix)) rewrite = true;
        } catch (_) {
          damaged++;
          if (line.startsWith('eh2pdf:enc:')) unreadableEncrypted++;
          rewrite = true;
        }
      }
      if (unreadableEncrypted > 0 && entries.isEmpty) {
        throw const VaultException('无法读取现有加密日志，已保留原文件');
      }
      if (lines.last.isNotEmpty) rewrite = true;
    } finally {
      input.closeSync();
    }
  }
  return (entries: entries.toList(), damaged: damaged, rewrite: rewrite);
}

String _seal(DiagnosticEntry e) =>
    CredentialVault.encrypt(jsonEncode(e.toJson()), _label);

Future<void> _replaceHistory(
  File file,
  List<DiagnosticEntry> snapshot,
  int limit,
) {
  final key = CredentialVault.isolateKey;
  final path = file.path;
  return Isolate.run(() {
    CredentialVault.attach(key);
    var size = 0;
    final records = <String>[];
    for (final entry in snapshot.reversed) {
      final sealed = _seal(entry);
      if (size + sealed.length + 1 > limit) break;
      records.add(sealed);
      size += sealed.length + 1;
    }
    CredentialVault.atomicText(
      File(path),
      records.isEmpty ? '' : '${records.reversed.join('\n')}\n',
    );
  });
}

Future<({List<DiagnosticEntry> entries, int damaged, bool rewrite})> _load(
  String path,
  Uint8List key,
  int limit,
  int count,
) => Isolate.run(() => _readHistory(path, key, limit, count));

String _lines(List<DiagnosticEntry> batch) =>
    '${batch.map(_seal).join('\n')}\n';
Future<String> _sealBatch(List<DiagnosticEntry> batch, Uint8List key) =>
    Isolate.run(() {
      CredentialVault.attach(key);
      return _lines(batch);
    });

void installAppErrorHandlers(AppLog log, PlatformDispatcher dispatcher) {
  Diagnostics.sink = log.record;
  Diagnostics.accepts = log.accepts;
  final previousFlutter = FlutterError.onError;
  FlutterError.onError = (details) {
    Diagnostics.log(
      'error',
      'flutter',
      details.library ?? 'Flutter framework',
      error: details.exception,
      stackTrace: details.stack,
    );
    previousFlutter?.call(details);
  };
  final previousAsync = dispatcher.onError;
  dispatcher.onError = (error, stack) {
    Diagnostics.log(
      'error',
      'runtime',
      '未处理的异步异常',
      error: error,
      stackTrace: stack,
    );
    unawaited(log.flush());
    return previousAsync?.call(error, stack) ?? false;
  };
}

class AppLog extends ChangeNotifier {
  AppLog._({this.fileLimit = 2 << 20});
  @visibleForTesting
  AppLog.forTesting({int fileLimit = 2 << 20}) : this._(fileLimit: fileLimit);

  static final instance = AppLog._();
  static const _capacity = 1000;
  final int fileLimit;
  final _entries = Queue<DiagnosticEntry>();
  final _taskStages = <String, String>{};
  List<DiagnosticEntry>? _snapshot;
  List<DiagnosticEntry> _pending = [];
  Future<void> _tail = Future.value();
  Future<void>? _opening;
  Timer? _timer;
  File? _file;
  var _replace = false, _retrySnapshot = false, _autoWriting = false;
  var _unreadable = false;
  var _notifying = false, _clearRevision = 0;
  String _minimumLevel = 'info';
  String? _storageError;

  List<AppLogEntry> get entries =>
      _snapshot ??= List.unmodifiable(_entries.toList().reversed);
  String get filePath =>
      _file?.path ?? p.join(Config.dataDirPath, 'eh2pdf.log');
  String get minimumLevel => _minimumLevel;
  String? get storageError => _storageError;

  void _changed() {
    if (_notifying || !hasListeners) return;
    _notifying = true;
    scheduleMicrotask(() {
      _notifying = false;
      notifyListeners();
    });
  }

  void setMinimumLevel(String level) {
    if (diagnosticLevels.contains(level) && _minimumLevel != level) {
      _minimumLevel = level;
      _changed();
    }
  }

  Future<void> init({File? file, String? level}) =>
      _opening ??= _open(file ?? File(filePath), level);

  Future<void> _open(File file, String? level) async {
    final revision = _clearRevision;
    try {
      setMinimumLevel(level ?? Config.load().settings.logLevel);
    } catch (e, st) {
      add('warning', '读取日志等级失败', scope: 'config', error: e, stackTrace: st);
    }
    var damaged = 0;
    try {
      final history = await _load(
        file.path,
        CredentialVault.isolateKey,
        fileLimit,
        _capacity,
      );
      if (revision == _clearRevision) {
        final early = _entries.where((e) => accepts(e.level)).toList();
        _entries.clear();
        for (final entry in [...history.entries, ...early]) {
          _remember(entry);
        }
        _pending = early;
        _replace = history.rewrite;
        damaged = history.damaged;
      }
    } catch (e) {
      if (revision == _clearRevision) {
        _storageError = diagnosticText(diagnosticError(e));
        _unreadable = true;
      }
    }
    _file = file;
    if (damaged > 0) {
      add('warning', '读取历史日志时跳过 $damaged 条损坏的记录', scope: 'storage');
    }
    if (_replace || _pending.isNotEmpty) await flush();
    _changed();
  }

  bool accepts(String level) =>
      diagnosticLevels.indexOf(level) >=
      diagnosticLevels.indexOf(_minimumLevel);

  void _remember(DiagnosticEntry entry) {
    if (_entries.length >= _capacity) _entries.removeFirst();
    _entries.add(entry);
    _snapshot = null;
  }

  void record(DiagnosticEntry entry) {
    if (!accepts(entry.level)) return;
    _remember(entry);
    if (_pending.length >= _capacity) {
      _pending.clear();
      _replace = true;
    }
    _pending.add(entry);
    _schedule(urgent: entry.level == 'error');
    _changed();
  }

  void debug(String message) => add('debug', message);
  void info(String message) => add('info', message);
  void warning(String message) => add('warning', message);
  void error(String message) => add('error', message);
  void add(
    String level,
    String message, {
    String scope = 'app',
    String? taskId,
    Object? error,
    StackTrace? stackTrace,
  }) {
    if (!accepts(diagnosticLevel(level))) return;
    record(
      DiagnosticEntry(
        DateTime.now(),
        level,
        error == null ? message : '$message · ${diagnosticError(error)}',
        scope: scope,
        taskId: taskId,
        stackTrace: stackTrace?.toString(),
      ),
    );
  }

  void recordCoordinatorEvent(Map<String, dynamic> event) {
    final type = event['type'];
    final data = event['data'] as Map?;
    if (type == 'log' && data != null) {
      if (accepts(diagnosticLevel(data['level'] as String? ?? 'info'))) {
        record(DiagnosticEntry.fromJson(data));
      }
      return;
    }
    if (type == 'snapshot') {
      _taskStages.clear();
      add(
        'info',
        '任务服务就绪，已载入 ${(event['tasks'] as List?)?.length ?? 0} 个任务',
        scope: 'tasks',
      );
      return;
    }
    final id = event['task_id'] as String?;
    if (type == 'error' || type == 'browse_error') {
      record(
        DiagnosticEntry(
          DateTime.now(),
          'error',
          event['message'] as String? ?? '后台操作失败',
          scope:
              event['operation'] as String? ??
              (type == 'browse_error' ? 'browse' : 'tasks'),
          taskId: id,
          stackTrace: event['stack'] as String?,
        ),
      );
      return;
    }
    if (type == 'removed') {
      _taskStages.remove(id);
      return;
    }
    final task = data?['task'];
    if (task is! Map) return;
    final taskId = id ?? task['id'] as String?;
    final stage = task['stage'] as String? ?? '';
    final terminal = type == 'failed' || type == 'done' || type == 'cancelled';
    if (!terminal && _taskStages[taskId] == stage) return;
    if (taskId != null) {
      if (terminal) {
        _taskStages.remove(taskId);
      } else {
        _taskStages[taskId] = stage;
      }
    }
    final origin = data?['stage'] as String? ?? stage;
    final source = (task['source_request'] as Map?)?['key'];
    final scope = origin == 'building'
        ? 'pdf'
        : (source is String ? 'venera/$source' : 'tasks');
    final title = task['title'] as String?;
    final context = [
      if (title != null && title.isNotEmpty) title,
      origin,
    ].join(' · ');
    final message = data?['reason'] ?? task['error'] ?? task['message'];
    record(
      DiagnosticEntry(
        DateTime.now(),
        type == 'failed' ? 'error' : 'info',
        message == null ? context : '$context · $message',
        scope: scope,
        taskId: taskId,
        stackTrace: data?['stack'] as String?,
      ),
    );
  }

  void _schedule({bool urgent = false}) {
    if (_file == null || _autoWriting || _unreadable) return;
    if (urgent) {
      _timer?.cancel();
      _timer = null;
    }
    _timer ??= Timer(
      urgent ? Duration.zero : const Duration(milliseconds: 100),
      () async {
        _autoWriting = true;
        try {
          await flush();
        } finally {
          _autoWriting = false;
          if (_pending.isNotEmpty || _replace) _schedule();
        }
      },
    );
  }

  Future<void> flush() {
    _timer?.cancel();
    _timer = null;
    final file = _file;
    if (file == null || _unreadable) return Future.value();
    // Capture the cut in the journal now. Later events (including a clear)
    // can never enter a rotation or retry queued by an earlier write.
    final batch = _pending, snapshot = _entries.toList(), replace = _replace;
    _pending = [];
    _replace = false;
    return _tail = _tail.then((_) async {
      if (!replace && !_retrySnapshot && batch.isEmpty) return;
      try {
        if (replace || _retrySnapshot) {
          await _replaceHistory(file, snapshot, fileLimit);
        } else {
          final lines = batch.length < 16
              ? _lines(batch)
              : await _sealBatch(batch, CredentialVault.isolateKey);
          await file.parent.create(recursive: true);
          final size = await file.exists() ? await file.length() : 0;
          if (size + lines.length <= fileLimit) {
            await file.writeAsString(lines, mode: FileMode.append, flush: true);
          } else {
            await _replaceHistory(file, snapshot, fileLimit * 3 ~/ 4);
          }
        }
        _retrySnapshot = false;
        if (_storageError != null) {
          _storageError = null;
          _changed();
        }
      } catch (e) {
        _retrySnapshot = true;
        _storageError = diagnosticText(diagnosticError(e));
        _changed();
      }
    });
  }

  Future<void> clear() async {
    _clearRevision++;
    _unreadable = false;
    _entries.clear();
    _snapshot = null;
    _pending.clear();
    _replace = true;
    _changed();
    if (_file == null) await _opening;
    await flush();
    if (_storageError != null) throw FileSystemException(_storageError!);
  }
}
