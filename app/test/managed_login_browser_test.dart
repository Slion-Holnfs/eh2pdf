import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_app/platform/login_browser.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'rechecks an unchanged login document after an HttpOnly cookie rotates',
    () async {
      final oldDir = Config.dirOverride;
      final temp = await Directory.systemTemp.createTemp('login-observer-');
      Config.dirOverride = temp.path;
      const native = MethodChannel('desktop_webview_window');
      const storage = MethodChannel('org.slion.eh2pdf/login_browser');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      final url = Uri.parse('https://www.wnacg.com/users-login.html');
      var cookie = 'initial', member = false, checks = 0;
      Future<void> event(String name, Map args) async {
        await messenger.handlePlatformMessage(
          native.name,
          native.codec.encodeMethodCall(MethodCall(name, {'id': 1, ...args})),
          null,
        );
      }

      messenger.setMockMethodCallHandler(storage, (_) async => null);
      messenger.setMockMethodCallHandler(native, (call) async {
        switch (call.method) {
          case 'create':
            return {'id': 1};
          case 'getAllCookies':
            return [
              {
                'name': 'sid',
                'value': cookie,
                'domain': url.host,
                'path': '/',
                'httpOnly': true,
                'secure': true,
                'sessionOnly': true,
              },
            ];
          case 'evaluateJavaScript':
            final js = call.arguments['javaScriptString'] as String;
            if (js.contains('document.readyState')) {
              return jsonEncode(
                jsonEncode({
                  'url': url.toString(),
                  'storage': {},
                  'hasLoginForm': true,
                  'loginPosts': 0,
                }),
              );
            }
            if (js.contains('new AbortController')) {
              checks++;
              return jsonEncode('pending');
            }
            return jsonEncode(member ? 'member' : 'guest');
          case 'close':
            await event('onWindowClose', {});
        }
        return null;
      });
      final browser = LoginBrowser();
      addTearDown(() async {
        try {
          await browser.close();
        } finally {
          messenger.setMockMethodCallHandler(native, null);
          messenger.setMockMethodCallHandler(storage, null);
          Config.dirOverride = oldDir;
          await temp.delete(recursive: true);
        }
      });
      Completer<void>? changed;
      await browser.open(
        url,
        title: 'test',
        origins: {url.origin},
        wnacg: true,
        onPageChanged: () {
          if (changed != null && !changed!.isCompleted) changed!.complete();
        },
        onWindowClosed: () {},
      );
      await event('onNavigationStateChanged', {
        'url': url.toString(),
        'isLoading': false,
        'canGoBack': false,
        'canGoForward': false,
      });
      expect((await browser.snapshot())?.wnacgMembership, false);
      cookie = 'rotated';
      member = true;
      changed = Completer<void>();
      await changed.future.timeout(
        const Duration(seconds: 5),
      ); // No second navigation event.
      final captured = await browser.snapshot();
      expect(captured?.wnacgMembership, true);
      expect(captured?.cookies.single['value'], 'rotated');
      expect(await browser.snapshot(), isNull);
      member = false;
      expect(
        (await browser.snapshot(forceCheck: true))?.wnacgMembership,
        false,
      );
      expect(checks, 3);
    },
    skip: !Platform.isLinux,
  );
}
