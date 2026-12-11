import 'dart:io';

import 'package:eh2pdf_app/ui/pdf_password_sheet.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'copy uses the current PDF password after typing, generation, recall and favorite selection',
    (tester) async {
      final old = Config.dirOverride;
      final tmp = Directory.systemTemp.createTempSync('password-sheet-');
      Config.dirOverride = tmp.path;
      await tester.binding.setSurfaceSize(const Size(380, 760));
      addTearDown(() async {
        await tester.binding.setSurfaceSize(null);
        Config.dirOverride = old;
        tmp.deleteSync(recursive: true);
      });
      const store = PdfPasswordStore();
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      const device = MethodChannel('org.slion.eh2pdf/device');
      final copies = <String>[];
      var refuseCopy = false;
      void recordCopy(String value) {
        if (refuseCopy) {
          throw PlatformException(
            code: 'unavailable',
            message: 'private-diagnostics',
          );
        }
        copies.add(value);
      }

      messenger.setMockMethodCallHandler(device, (call) async {
        if (call.method == 'copyPassword') {
          expect(defaultTargetPlatform, TargetPlatform.android);
          recordCopy(call.arguments as String);
        }
        return null;
      });
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          expect(defaultTargetPlatform, isNot(TargetPlatform.android));
          recordCopy((call.arguments as Map)['text'] as String);
        }
        return null;
      });
      addTearDown(() {
        messenger.setMockMethodCallHandler(device, null);
        messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      });
      String? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                onPressed: () async {
                  result = await showPdfPasswordSheet(context);
                },
                child: const Text('Open'),
              ),
            ),
          ),
        ),
      );
      Future<void> tap(Finder f) async {
        await tester.pumpAndSettle();
        await Scrollable.ensureVisible(tester.element(f), alignment: 0.5);
        await tester.pumpAndSettle();
        await tester.tap(f);
        await tester.pumpAndSettle();
      }

      Finder fld(String label) => find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == label,
      );
      await tap(find.text('Open'));
      final pwd = fld('PDF 口令');
      final copy = find.byKey(const ValueKey('copyPdfPassword'));
      expect(tester.widget<TextField>(pwd).obscureText, isTrue);
      await tap(copy);
      expect(copies, isEmpty);
      const typed = '  草木 Atlas  ';
      await tester.enterText(pwd, typed);
      await tester.pump();
      expect(copies, isEmpty);
      await tap(copy);
      expect(copies, [typed]);
      expect(find.text('已复制到剪贴板'), findsOneWidget);
      expect(tester.widget<TextField>(pwd).obscureText, isTrue);
      expect(store.last, isNull);
      refuseCopy = true;
      await tap(copy);
      expect(copies, [typed]);
      expect(find.text('复制失败，请重试'), findsOneWidget);
      expect(find.textContaining('private-diagnostics'), findsNothing);
      expect(tester.takeException(), isNull);
      refuseCopy = false;
      final length = fld('长度 (1–127)');
      await tester.enterText(length, '27');
      await tap(find.text('生成'));
      final generated = tester.widget<TextField>(pwd).controller!.text;
      expect(generated.length, 27);
      expect(copies, [typed]);
      await tap(copy);
      expect(copies, [typed, generated]);
      final name = fld('收藏名称');
      await tester.ensureVisible(name);
      await tester.enterText(name, 'Garden');
      await tap(find.text('保存'));
      expect(store.favorites, {'Garden': generated});
      await tap(find.text('记住上次密码'));
      expect(store.rememberLast, isTrue);
      await tap(find.text('确认使用'));
      expect(result, generated);
      // Successful task acknowledgement records the choice in AppState.
      store.record(generated);
      await tap(find.text('Open'));
      await tap(find.text('选用').first);
      await tap(copy);
      expect(copies, [typed, generated, generated]);
      await tester.enterText(pwd, 'replaced');
      await tester.pump();
      await tap(find.text('选用').last);
      expect(tester.widget<TextField>(pwd).controller!.text, generated);
      expect(copies.length, 3);
      await tap(copy);
      expect(copies, [typed, generated, generated, generated]);
      await tap(find.byTooltip('删除收藏'));
      if (find.text('删除').evaluate().isNotEmpty) {
        await tap(find.text('删除').last);
      }
      expect(store.favorites, isEmpty);
      await tap(find.text('取消'));
      expect(result, isNull);
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant({
      TargetPlatform.android,
      TargetPlatform.linux,
      TargetPlatform.windows,
    }),
  );
}
