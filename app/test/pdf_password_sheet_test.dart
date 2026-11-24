import 'dart:io';

import 'package:eh2pdf_app/ui/pdf_password_sheet.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'PDF password dialog generates a chosen length, selects and deletes favorites, and can be cancelled',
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
        await tester.ensureVisible(f);
        await tester.tap(f);
        await tester.pumpAndSettle();
      }

      Finder fld(String label) => find.byWidgetPredicate(
        (w) => w is TextField && w.decoration?.labelText == label,
      );
      await tap(find.text('Open'));
      final pwd = fld('PDF 口令');
      expect(tester.widget<TextField>(pwd).obscureText, isTrue);
      final length = fld('长度 (1–127)');
      await tester.enterText(length, '27');
      await tap(find.text('生成'));
      final generated = tester.widget<TextField>(pwd).controller!.text;
      expect(generated.length, 27);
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
      await tap(find.text('选用').last);
      expect(tester.widget<TextField>(pwd).controller!.text, generated);
      await tap(find.byTooltip('删除收藏'));
      if (find.text('删除').evaluate().isNotEmpty) {
        await tap(find.text('删除').last);
      }
      expect(store.favorites, isEmpty);
      await tap(find.text('取消'));
      expect(result, isNull);
      expect(tester.takeException(), isNull);
    },
  );
}
