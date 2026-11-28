import 'dart:io';

import 'package:eh2pdf_app/platform/services.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const windowChannel = MethodChannel('window_manager');
  final calls = <String>[];
  var minimized = false;

  setUp(() {
    calls.clear();
    minimized = false;
    PlatformServices.confirmExit = null;
    PlatformServices.beforeShutdown = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowChannel, (call) async {
          calls.add(call.method);
          if (call.method == 'isMinimized') return minimized;
          if (call.method == 'restore') minimized = false;
          return null;
        });
  });

  tearDown(() {
    PlatformServices.confirmExit = null;
    PlatformServices.beforeShutdown = null;
    TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
        .setMockMethodCallHandler(windowChannel, null);
  });

  test('requestExit proceeds to shutdown when confirmExit is unset', () async {
    var shutdownCalled = false;
    PlatformServices.beforeShutdown = () async {
      shutdownCalled = true;
    };

    await PlatformServices.requestExit();

    expect(shutdownCalled, isTrue);
    if (Platform.isLinux || Platform.isWindows) {
      expect(calls, contains('destroy'));
    }
  });

  test(
    'requestExit restores minimized desktop window before showing confirm dialog',
    () async {
      minimized = true;
      var confirmCalled = false;
      var shutdownCalled = false;
      PlatformServices.confirmExit = () async {
        confirmCalled = true;
        return false;
      };
      PlatformServices.beforeShutdown = () async {
        shutdownCalled = true;
      };

      await PlatformServices.requestExit();

      expect(confirmCalled, isTrue);
      expect(shutdownCalled, isFalse);
      if (Platform.isLinux || Platform.isWindows) {
        expect(calls, containsAllInOrder(['isMinimized', 'restore', 'show', 'focus']));
        expect(minimized, isFalse);
      }
    },
  );
}
