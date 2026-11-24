import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/foundation.dart';
import 'package:path/path.dart' as p;

String _privateLogMessage(String message) {
  // Keep failure context while removing session headers, credentials and signed queries.
  final noHeaders = message.replaceAllMapped(
    RegExp(
      r'(authorization|proxy-authorization|set-cookie|cookie)\s*:\s*[^\r\n]+',
      caseSensitive: false,
    ),
    (m) => '${m[1]}: [redacted]',
  );
  return noHeaders
      .replaceAllMapped(
        RegExp(
          r'(ipb_member_id|ipb_pass_hash|igneous|api[_-]?key|access[_-]?token|refresh[_-]?token|password|secret)\s*[=:]\s*[^&;,\s]+',
          caseSensitive: false,
        ),
        (m) => '${m[1]}=[redacted]',
      )
      .replaceAllMapped(RegExp(r'https?://[^\s<>]+'), (m) {
        final uri = Uri.tryParse(m[0]!);
        if (uri == null || (uri.userInfo.isEmpty && !uri.hasQuery)) {
          return m[0]!;
        }
        return uri
            .replace(userInfo: '', query: uri.hasQuery ? 'redacted' : null)
            .toString();
      });
}

class AppLogEntry {
  const AppLogEntry(this.time, this.level, this.message);

  final DateTime time;
  final String level;
  final String message;

  Map<String, Object?> toJson() => {
    'time': time.toIso8601String(),
    'level': level,
    'message': message,
  };

  factory AppLogEntry.fromJson(Map<String, dynamic> json) => AppLogEntry(
    DateTime.tryParse(json['time'] as String? ?? '') ?? DateTime.now(),
    json['level'] as String? ?? 'info',
    _privateLogMessage(json['message'] as String? ?? ''),
  );

  String get text {
    final local = time.toLocal();
    final stamp =
        '${local.year}-${local.month.toString().padLeft(2, '0')}-'
        '${local.day.toString().padLeft(2, '0')} '
        '${local.hour.toString().padLeft(2, '0')}:'
        '${local.minute.toString().padLeft(2, '0')}:'
        '${local.second.toString().padLeft(2, '0')}';
    return '[$stamp] ${level.toUpperCase()}  $message';
  }
}

/// 轻量本地日志。仅记录阶段变化和终态，不记录逐块下载进度。
class AppLog extends ChangeNotifier {
  AppLog._();

  static final AppLog instance = AppLog._();
  static const int _memoryLimit = 1000;
  static const int _fileLimitBytes = 2 * 1024 * 1024;

  final List<AppLogEntry> _entries = [];
  final Map<String, String> _taskSignatures = {};
  Future<void> _writeTail = Future<void>.value();
  File? _file;
  String _minimumLevel = 'info';

  List<AppLogEntry> get entries => List.unmodifiable(_entries.reversed);
  String get filePath =>
      _file?.path ?? p.join(Config.dataDirPath, 'eh2pdf.log');

  Future<void> init() async {
    _minimumLevel = Config.load().settings.logLevel;
    final file = File(filePath);
    _file = file;
    await file.parent.create(recursive: true);
    if (await file.exists()) {
      try {
        final lines = await file.readAsLines();
        for (final line in lines.skip(
          lines.length > _memoryLimit ? lines.length - _memoryLimit : 0,
        )) {
          final value = jsonDecode(CredentialVault.decrypt(line, 'event-log'));
          if (value is Map) {
            _entries.add(AppLogEntry.fromJson(value.cast<String, dynamic>()));
          }
        }
      } catch (_) {
        // 损坏的旧日志不影响应用启动。
      }
    }
    notifyListeners();
  }

  void info(String message) => add('info', message);
  void debug(String message) => add('debug', message);
  void warning(String message) => add('warning', message);
  void error(String message) => add('error', message);

  String get minimumLevel => _minimumLevel;

  void setMinimumLevel(String level) {
    if (const {'debug', 'info', 'warning', 'error'}.contains(level)) {
      _minimumLevel = level;
    }
  }

  void add(String level, String message) {
    const ranks = {'debug': 0, 'info': 1, 'warning': 2, 'error': 3};
    if ((ranks[level] ?? 1) < (ranks[_minimumLevel] ?? 1)) return;
    final entry = AppLogEntry(
      DateTime.now(),
      level,
      _privateLogMessage(message),
    );
    _entries.add(entry);
    if (_entries.length > _memoryLimit) _entries.removeAt(0);
    notifyListeners();
    _writeTail = _writeTail.then((_) => _append(entry)).catchError((_) {});
  }

  void recordCoordinatorEvent(Map<String, dynamic> event) {
    final type = event['type'] as String? ?? '';
    if (type == 'snapshot') {
      info('任务服务已启动，恢复 ${(event['tasks'] as List?)?.length ?? 0} 个任务');
      return;
    }
    if (type == 'error' || type == 'browse_error') {
      error(event['message'] as String? ?? '未知错误');
      return;
    }
    final data = (event['data'] as Map?)?.cast<String, dynamic>();
    final task = (data?['task'] as Map?)?.cast<String, dynamic>();
    if (task == null) return;
    final id = task['id'] as String? ?? event['task_id'] as String? ?? '';
    final state = task['state'] as String? ?? '';
    final stage = task['stage'] as String? ?? '';
    final signature = '$state|$stage';
    if (_taskSignatures[id] == signature && type == 'task') return;
    _taskSignatures[id] = signature;
    final title = task['title'] as String? ?? task['url'] as String? ?? id;
    final message =
        task['error'] as String? ?? task['message'] as String? ?? '';
    final line = '$title · $stage${message.isEmpty ? '' : ' · $message'}';
    if (type == 'failed') {
      error(line);
    } else if (type == 'cancelled') {
      warning(line);
    } else if (type == 'done') {
      info('$title · 转换完成 · ${task['output_path'] ?? ''}');
    } else {
      info(line);
    }
  }

  Future<void> clear() async {
    await _writeTail;
    _entries.clear();
    _taskSignatures.clear();
    notifyListeners();
    final file = _file;
    if (file != null && await file.exists()) await file.writeAsString('');
  }

  Future<void> _append(AppLogEntry entry) async {
    final file = _file;
    if (file == null) return;
    if (await file.exists() && await file.length() > _fileLimitBytes) {
      final keep = _entries.skip(
        _entries.length > 500 ? _entries.length - 500 : 0,
      );
      await file.writeAsString(
        '${keep.map((e) => CredentialVault.encrypt(jsonEncode(e.toJson()), 'event-log')).join('\n')}\n',
        flush: true,
      );
      return;
    }
    await file.writeAsString(
      "${CredentialVault.encrypt(jsonEncode(entry.toJson()), 'event-log')}\n",
      mode: FileMode.append,
      flush: false,
    );
  }
}
