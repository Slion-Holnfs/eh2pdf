import 'dart:io';

import 'package:eh2pdf_app/platform/services.dart';
import 'package:flutter_test/flutter_test.dart';

final class _FakeDesktopWindow implements DesktopWindowController {
  final calls = <String>[];
  bool minimized = false;

  @override
  bool get isMinimized {
    calls.add('isMinimized');
    return minimized;
  }

  @override
  void restore() {
    calls.add('restore');
    minimized = false;
  }

  @override
  void show() => calls.add('show');

  @override
  void focus() => calls.add('focus');

  @override
  void hide() => calls.add('hide');

  @override
  bool close() {
    calls.add('close');
    return true;
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  late _FakeDesktopWindow window;

  setUp(() {
    window = _FakeDesktopWindow();
    PlatformServices.confirmExit = null;
    PlatformServices.beforeShutdown = null;
    PlatformServices.debugConfigureDesktop(window: window);
  });

  tearDown(() {
    PlatformServices.confirmExit = null;
    PlatformServices.beforeShutdown = null;
    PlatformServices.debugResetDesktop();
  });

  test('requestExit proceeds to shutdown when confirmExit is unset', () async {
    var shutdownCalled = false;
    PlatformServices.beforeShutdown = () async {
      shutdownCalled = true;
    };

    await PlatformServices.requestExit();

    expect(shutdownCalled, isTrue);
    if (Platform.isLinux || Platform.isWindows) {
      expect(window.calls, contains('close'));
    }
  });

  test(
    'requestExit restores minimized desktop window before showing confirm dialog',
    () async {
      window.minimized = true;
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
        expect(
          window.calls,
          containsAllInOrder(['isMinimized', 'restore', 'show', 'focus']),
        );
        expect(window.minimized, isFalse);
      }
    },
  );

  test('handleDesktopCloseRequest hides to tray when tray is available', () {
    PlatformServices.debugConfigureDesktop(window: window, trayAvailable: true);

    PlatformServices.handleDesktopCloseRequest();

    expect(window.calls, ['hide']);
  });
}
