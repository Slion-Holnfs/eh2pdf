import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  test(
      'secrets are removed before storage, display and clipboard serialization',
      () {
    const input =
        'HTTP 403 https://user:private1@example.test/signed/private2?k=private3#private4\n'
        'Cookie: sid=private5; prefs=x\nAuthorization: Bearer private6\n'
        '{"password":"private7 with spaces","access_token":"private8","apiKey":"private9"}';
    final error = DiagnosticEntry(DateTime.utc(2025), 'error', input,
        scope: 'venera/source',
        taskId: '42',
        stackTrace:
            'at load (https://cdn.example/source.js:34:9)\nSet-Cookie: sid=private10');
    final entry =
        DiagnosticEntry.fromJson(jsonDecode(jsonEncode(error.toJson())) as Map);
    expect(entry.text, isNot(contains('private')));
    expect(diagnosticText('PDF 密码：my-private password'),
        isNot(contains('private')));
    expect(entry.text, contains('HTTP 403 https://example.test'));
    expect(entry.stackTrace, contains('source.js:34:9'));
    expect(entry.scope, 'venera/source');
    expect(entry.taskId, '42');
    final request =
        RequestOptions(path: 'https://example.test/private11', data: input);
    final dio = DioException.badResponse(
        statusCode: 403,
        requestOptions: request,
        response:
            Response(requestOptions: request, statusCode: 403, data: input));
    expect(diagnosticError(dio), contains('HTTP 403'));
    expect(diagnosticError(dio), isNot(contains('private')));
    expect(diagnosticError(const FormatException('invalid marker', input)),
        isNot(contains('private')));
    expect(
        diagnosticText('Response body: private12'), isNot(contains('private')));
  });

  test(
    'reports underlying socket failures without copying private request or native messages',
    () {
      for (final (socket, reason) in [
        (
          const SocketException(
            'HTTP connection timed out after 8 seconds: fixture-private',
          ),
          'timeout',
        ),
        (
          const SocketException(
            'fixture-private',
            osError: OSError('Connection refused fixture-private', 111),
          ),
          'connection refused (OS 111)',
        ),
      ]) {
        final error = DioException.connectionError(
          requestOptions: RequestOptions(
            method: 'GET',
            path: 'https://exhentai.org/fixture-private',
          ),
          reason: 'fixture-private',
          error: socket,
        );
        expect(
          diagnosticError(error),
          'connectionError GET exhentai.org · $reason',
        );
      }
    },
  );

  test('async task IDs stay isolated and handled exceptions are recorded once',
      () async {
    final entries = <DiagnosticEntry>[];
    final previous = Diagnostics.sink, filter = Diagnostics.accepts;
    Diagnostics.sink = entries.add;
    Diagnostics.accepts = (level) => level != 'debug';
    addTearDown(() {
      Diagnostics.sink = previous;
      Diagnostics.accepts = filter;
    });
    final gate = Completer<void>();
    final a = Diagnostics.forTask('A', () async {
      await gate.future;
      Diagnostics.log('info', 'tasks', 'complete A');
    });
    await Diagnostics.forTask('B', () async {
      Diagnostics.log('debug', 'tasks', 'ignored');
      try {
        throw StateError('private credential');
      } catch (e, st) {
        Diagnostics.handled('login', 'login failed', e, st, sensitive: true);
        Diagnostics.handled('ui', 'again', e, st);
        Diagnostics.handled('net', 'cancelled', const DownloadInterrupt(), st);
      }
      gate.complete();
    });
    await a;
    expect(entries.map((e) => e.taskId), ['B', 'A']);
    expect(entries.first.message, isNot(contains('private credential')));
    expect(entries.first.stackTrace, contains('diagnostics_test.dart'));
  });
}
