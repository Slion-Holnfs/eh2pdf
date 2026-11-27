import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_app/services/app_log.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory directory;
  late File file;
  setUp(() async {
    directory = await Directory.systemTemp.createTemp('app-log-');
    file = File('${directory.path}/eh2pdf.log');
  });
  tearDown(() => directory.delete(recursive: true));

  test('framework and unhandled async errors reach encrypted storage and chain existing handlers', () async {
    final log = AppLog.forTesting();
    await log.init(file: file);
    final dispatcher = PlatformDispatcher.instance;
    final oldFlutter = FlutterError.onError, oldAsync = dispatcher.onError;
    final oldSink = Diagnostics.sink, oldFilter = Diagnostics.accepts;
    addTearDown(() {
      FlutterError.onError = oldFlutter;
      dispatcher.onError = oldAsync;
      Diagnostics.sink = oldSink;
      Diagnostics.accepts = oldFilter;
    });
    var forwarded = 0;
    FlutterError.onError = (_) {
      forwarded++;
    };
    dispatcher.onError = (_, _) {
      forwarded++;
      return true;
    };
    installAppErrorHandlers(log, dispatcher);
    final trace = StackTrace.fromString('frame.dart:42');
    FlutterError.reportError(
      FlutterErrorDetails(
        exception: StateError('paint failed'),
        stack: trace,
        library: 'layout',
      ),
    );
    expect(dispatcher.onError!(StateError('async failed'), trace), isTrue);
    final login = StateError('private fixture credential');
    Diagnostics.handled(
      'account',
      'login failed',
      login,
      trace,
      sensitive: true,
    );
    expect(dispatcher.onError!(login, trace), isTrue);
    await log.flush();
    expect(forwarded, 3);
    final reopened = AppLog.forTesting();
    await reopened.init(file: file);
    expect(reopened.entries.map((e) => e.scope), [
      'account',
      'runtime',
      'flutter',
    ]);
    expect(
      reopened.entries.first.text,
      isNot(contains('private fixture credential')),
    );
    expect(
      reopened.entries.every(
        (e) => e.stackTrace == 'frame.dart:42' && e.level == 'error',
      ),
      isTrue,
    );
  });

  test(
    'each recording threshold applies to new events in memory and on disk',
    () async {
      final log = AppLog.forTesting();
      await log.init(file: file, level: 'info');
      final expected = <String>[];
      for (var i = 0; i < diagnosticLevels.length; i++) {
        final threshold = diagnosticLevels[i];
        log.setMinimumLevel(threshold);
        for (var j = 0; j < diagnosticLevels.length; j++) {
          final level = diagnosticLevels[j], message = '$threshold-$level';
          log.add(level, message);
          if (j >= i) expected.add(message);
        }
      }
      await log.flush();
      expect(log.entries.map((e) => e.message), expected.reversed);
      final lines = await file.readAsLines();
      expect(lines, hasLength(expected.length));
      expect(
        lines.every((line) => line.startsWith(CredentialVault.prefix)),
        isTrue,
      );
      final reopened = AppLog.forTesting();
      await reopened.init(file: file, level: 'error');
      await reopened.init(file: file, level: 'info');
      expect(reopened.entries.map((e) => e.message), expected.reversed);
      expect(reopened.minimumLevel, 'error');
    },
  );

  test('early errors survive unlock and a bad legacy line leaves later entries readable', () async {
    final first = jsonEncode({
      'time': '2024-01-02T03:04:05Z',
      'message': 'Cookie: sid=legacy-private',
    });
    final last = CredentialVault.encrypt(
      jsonEncode({
        'time': '2024-01-03T03:04:05Z',
        'level': 'warn',
        'message': 'later',
      }),
      'event-log',
    );
    await file.writeAsString('$first\nbad legacy row\n$last\n');
    final log = AppLog.forTesting()..error('early');
    await log.init(file: file, level: 'info');
    expect(log.entries.where((e) => e.message == 'early'), hasLength(1));
    expect(
      log.entries.singleWhere((e) => e.message == 'later').level,
      'warning',
    );
    expect(log.entries.where((e) => e.scope == 'storage'), hasLength(1));
    expect(log.entries.last.scope, 'app');
    expect(log.entries.last.message, isNot(contains('legacy-private')));
    expect(
      (await file.readAsLines()).every(
        (s) => s.startsWith(CredentialVault.prefix),
      ),
      isTrue,
    );
    final next = AppLog.forTesting();
    await next.init(file: file, level: 'info');
    expect(next.entries.map((e) => e.text), log.entries.map((e) => e.text));
  });

  test(
    'rotation and a concurrent clear keep the newest entries in order',
    () async {
      const limit = 8192;
      final log = AppLog.forTesting(fileLimit: limit);
      await log.init(file: file);
      for (var i = 0; i < 120; i++) {
        log.info('rotation-before-$i');
      }
      await log.flush();
      expect(await file.length(), lessThanOrEqualTo(limit));
      final rotated = AppLog.forTesting(fileLimit: limit);
      await rotated.init(file: file);
      expect(rotated.entries.first.message, 'rotation-before-119');
      expect(rotated.entries.length, lessThan(120));
      log.error('queued write');
      final before = log.flush();
      final clearing = log.clear();
      log.warning('after clear');
      await Future.wait([before, clearing, log.flush()]);
      final reopened = AppLog.forTesting(fileLimit: limit);
      await reopened.init(file: file);
      expect(reopened.entries.map((e) => e.message), ['after clear']);
    },
  );

  test(
    'write failure leaves entries readable and a retry recovers them once',
    () async {
      final blocker = File('${directory.path}/parent')..writeAsStringSync('x');
      file = File('${blocker.path}/events');
      final log = AppLog.forTesting();
      await log.init(file: file);
      log.error('disk unavailable');
      await log.flush();
      expect(log.storageError, isNotNull);
      expect(log.entries.single.message, 'disk unavailable');
      await blocker.delete();
      log.info('storage recovered');
      await log.flush();
      expect(log.storageError, isNull);
      final reopened = AppLog.forTesting();
      await reopened.init(file: file);
      expect(reopened.entries.map((e) => e.message), [
        'storage recovered',
        'disk unavailable',
      ]);
    },
  );

  test(
    'a different encryption key or label never overwrites unreadable history',
    () async {
      final previous = CredentialVault.encrypt(
        'old encrypted data',
        'other-vault',
      );
      await file.writeAsString('$previous\n');
      final log = AppLog.forTesting();
      await log.init(file: file);
      log.error('buffered while locked');
      await log.flush();
      expect(log.storageError, isNotNull);
      expect(log.entries.single.message, 'buffered while locked');
      expect(await file.readAsLines(), [previous]);
      await log.clear();
      expect(log.storageError, isNull);
      expect(await file.length(), 0);
    },
  );

  test('task errors retain the original stage, task and stack without logging each progress tick', () async {
    final log = AppLog.forTesting();
    await log.init(file: file);
    void event(
      String type,
      String stage, [
      Map<String, String> details = const {},
    ]) => log.recordCoordinatorEvent({
      'type': type,
      'task_id': 'job-9',
      'data': {
        'task': {
          'id': 'job-9',
          'title': 'gallery',
          'stage': stage,
          'source_request': {'key': 'sample'},
        },
        ...details,
      },
    });
    event('task', 'downloading');
    event('task', 'downloading');
    event('failed', 'failed', {
      'stage': 'building',
      'reason': 'format mismatch',
      'stack': 'packWorker (worker.dart:45)',
    });
    event('cancelled', 'cancelled');
    await log.flush();
    expect(log.entries, hasLength(3));
    final error = log.entries[1];
    expect(error.taskId, 'job-9');
    expect(error.scope, 'pdf');
    expect(error.level, 'error');
    expect(error.message, contains('building'));
    expect(error.stackTrace, contains('worker.dart:45'));
    expect(log.entries.first.level, 'info');
    expect(log.entries.last.scope, 'venera/sample');
  });
}
