/// Structured diagnostics shared by the application and its background isolates.
library;

import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';

import 'download/interrupt.dart';

const diagnosticLevels = ['debug', 'info', 'warning', 'error'];

String diagnosticLevel(String value) => switch (value.toLowerCase()) {
      'trace' || 'debug' => 'debug',
      'warn' || 'warning' => 'warning',
      'error' || 'fatal' || 'severe' => 'error',
      _ => 'info',
    };

final _headers = RegExp(
    r'''\b(authorization|proxy-authorization|set-cookie|cookies?)["']?\s*[:=：]\s*[^\r\n]*''',
    caseSensitive: false);
final _secret = RegExp(
    r'''["']?(?:\b(?:ipb_member_id|ipb_pass_hash|igneous|s_pass_hash|cf_clearance|passkey|jwt|'''
    r'''api[ _-]?(?:key|secret)|x-api-key|(?:access|refresh|session|auth|id|csrf)[_-]?token|token|'''
    r'''password|passwd|passphrase|pdf[_-]?password|secret|client[_-]?secret|session(?:id)?|signature)'''
    r'''|(?:登录|主|PDF)?密码|密钥|令牌)["']?\s*[:=：]\s*'''
    r'''(?:"(?:\\.|[^"\\])*(?:"|$)|'(?:\\.|[^'\\])*(?:'|$)|[^&,;\r\n}\]]*)''',
    caseSensitive: false);
final _jsLocation = RegExp(r'/([\w.-]+\.js)(:\d+(?::\d+)?)?\)?$');
final _url = RegExp(r'''https?://[^\s<>"']+''', caseSensitive: false);
final _authorization =
    RegExp(r'\b(?:Bearer|Basic)\s+[\w.+/~=-]+', caseSensitive: false);
final _opaqueKey =
    RegExp(r'\b(?:sk-[A-Za-z0-9_-]{8,}|eyJ[\w-]+\.eyJ[\w-]+\.[\w-]+)\b');
final _payload = RegExp(
    r'''(?:<!doctype\s+html|<html\b|\b(?:response\s*body|request\s*body|payload)\s*[:=])''',
    caseSensitive: false);

String diagnosticText(String input, {int limit = 4096}) {
  // Work on a bounded prefix. Strip credentials before exposing or truncating it.
  var value = input.length > limit * 2 ? input.substring(0, limit * 2) : input;
  final payload = _payload.firstMatch(value);
  if (payload != null)
    value = '${value.substring(0, payload.start)}[payload omitted]';
  value = value
      .replaceAllMapped(_url, (m) {
        try {
          final uri = Uri.tryParse(m[0]!);
          if (uri == null || uri.host.isEmpty) return '[URL]';
          // Preserve useful JS source locations without copying signed paths or queries.
          final location = _jsLocation.firstMatch(uri.path);
          final source =
              location == null ? '' : '/${location[1]}${location[2] ?? ''}';
          return '${uri.origin}$source${m[0]!.endsWith(')') ? ')' : ''}';
        } on FormatException {
          return '[URL]';
        }
      })
      .replaceAllMapped(_headers, (m) => '${m[1]}: [redacted]')
      .replaceAll(_secret, '[redacted]')
      .replaceAll(_authorization, '[redacted]')
      .replaceAll(_opaqueKey, '[redacted]');
  value = value.replaceAll(RegExp(r'[\x00-\x08\x0b-\x1f\x7f]'), ' ').trim();
  return value.length <= limit ? value : '${value.substring(0, limit - 1)}…';
}

/// A stable socket failure category without native messages that may contain
/// resolver tokens, request paths, proxy addresses or user-provided data.
String diagnosticSocketError(SocketException error) {
  final detail = '${error.message} ${error.osError?.message ?? ''}'
      .toLowerCase();
  final reason = switch (detail) {
    _ when detail.contains('timed out') || detail.contains('timeout') =>
      'timeout',
    _ when detail.contains('refused') => 'connection refused',
    _ when detail.contains('reset') => 'connection reset',
    _ when detail.contains('unreachable') || detail.contains('no route') =>
      'network unreachable',
    _ when detail.contains('host lookup') => 'host lookup failed',
    _ => 'socket error',
  };
  final code = error.osError?.errorCode;
  return code == null ? reason : '$reason (OS $code)';
}

String diagnosticError(Object error) {
  if (error is DioException) {
    final request = error.requestOptions;
    final status = error.response?.statusCode;
    String host;
    try {
      host = request.uri.host;
    } on FormatException {
      host = '[URL]';
    }
    final cause = switch (error.error) {
      SocketException e => diagnosticSocketError(e),
      TlsException() => 'TLS handshake or certificate failure',
      TimeoutException() => 'timeout',
      _ => null,
    };
    return '${error.type.name} ${request.method} $host'
        '${status == null ? '' : ' HTTP $status'}'
        '${cause == null ? '' : ' · $cause'}';
  }
  // FormatException.toString() includes the input document or form.
  if (error is FormatException) return 'FormatException: ${error.message}';
  return error.toString();
}

class DiagnosticEntry {
  DiagnosticEntry(this.time, String level, String message,
      {String scope = 'app', String? taskId, String? stackTrace})
      : level = diagnosticLevel(level),
        scope = diagnosticText(scope, limit: 150),
        taskId = taskId == null ? null : diagnosticText(taskId, limit: 128),
        message = diagnosticText(message),
        stackTrace = stackTrace == null || stackTrace.isEmpty
            ? null
            : diagnosticText(stackTrace, limit: 8192);

  final DateTime time;
  final String level, scope, message;
  final String? taskId, stackTrace;

  factory DiagnosticEntry.fromJson(Map json) => DiagnosticEntry(
      DateTime.parse(json['time'] as String),
      json['level'] as String? ?? 'info',
      json['message'] as String,
      scope: json['scope'] as String? ?? 'app',
      taskId: json['task_id'] as String?,
      stackTrace: json['stack'] as String?);

  Map<String, Object?> toJson() => {
        'time': time.toUtc().toIso8601String(),
        'level': level,
        'scope': scope,
        'message': message,
        if (taskId != null) 'task_id': taskId,
        if (stackTrace != null) 'stack': stackTrace,
      };

  String get text {
    final stamp = time.toLocal().toIso8601String().replaceFirst('T', ' ');
    return '[$stamp] ${level.toUpperCase()} [$scope]'
        '${taskId == null ? '' : ' [$taskId]'} $message'
        '${stackTrace == null ? '' : '\n$stackTrace'}';
  }
}

class Diagnostics {
  Diagnostics._();

  /// Each isolate installs its own destination. Only the main isolate writes the log file.
  static void Function(DiagnosticEntry)? sink;
  static bool Function(String level)? accepts;
  static String? get taskId => Zone.current[#eh2pdfDiagnosticTask] as String?;
  static T forTask<T>(String id, T Function() work) =>
      runZoned(work, zoneValues: {#eh2pdfDiagnosticTask: id});

  static final _handled =
      Expando<({StackTrace stack, String level})>('reported diagnostic');
  static void handled(
      String scope, String operation, Object error, StackTrace stackTrace,
      {bool sensitive = false, String level = 'error', String? safeReason}) {
    level = diagnosticLevel(level);
    if (sink == null ||
        accepts?.call(level) == false ||
        error is DownloadInterrupt && error is! ArchiveResumeException ||
        error is DioException && CancelToken.isCancel(error)) return;
    if (error is Error || error is Exception) {
      final previous = _handled[error];
      if (identical(previous?.stack, stackTrace) &&
          diagnosticLevels.indexOf(previous!.level) >=
              diagnosticLevels.indexOf(level)) return;
      _handled[error] = (stack: stackTrace, level: level);
    }
    log(level, scope, operation,
        error: safeReason ?? (sensitive ? error.runtimeType : error),
        stackTrace: stackTrace);
  }

  static void log(
    String level,
    String scope,
    String message, {
    Object? error,
    StackTrace? stackTrace,
    String? task,
  }) {
    final emit = sink;
    level = diagnosticLevel(level);
    if (emit == null || accepts?.call(level) == false) return;
    emit(DiagnosticEntry(DateTime.now(), level,
        error == null ? message : '$message · ${diagnosticError(error)}',
        scope: scope,
        taskId: task ?? taskId,
        stackTrace: stackTrace?.toString()));
  }
}
