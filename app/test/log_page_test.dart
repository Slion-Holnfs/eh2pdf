import 'package:eh2pdf_app/services/app_log.dart';
import 'package:eh2pdf_app/ui/choice_field.dart';
import 'package:eh2pdf_app/ui/log_page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets(
    'mobile log viewer filters independent of recording, shows stacks and copies sanitized results',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 780);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      final log = AppLog.instance;
      await log.clear();
      log.setMinimumLevel('debug');
      log.info('archive ready');
      log.add(
        'error',
        'download failed\nCookie: sid=test-private',
        scope: 'venera/sample',
        taskId: 'job-seven',
        stackTrace: StackTrace.fromString('frame.dart:123'),
      );
      String? copied;
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = call.arguments['text'] as String;
        }
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(const MaterialApp(home: LogPage()));
      await tester.pumpAndSettle();
      expect(find.textContaining('archive ready'), findsOneWidget);
      final selector = find.byType(ChoiceField<String?>);
      final options = tester.widget<ChoiceField<String?>>(selector).items!;
      final errors = options.singleWhere((option) => option.value == 'error');
      await tester.tap(selector);
      await tester.pumpAndSettle();
      await tester.tap(find.byWidget(errors.child));
      await tester.pumpAndSettle();
      expect(log.minimumLevel, 'debug');
      expect(log.entries, hasLength(2));
      expect(find.textContaining('archive ready'), findsNothing);
      await tester.enterText(find.byType(TextField).first, 'frame.dart');
      await tester.pumpAndSettle();
      final row = find.textContaining('download failed');
      expect(row, findsOneWidget);
      Finder appAction(String label) => find.descendant(
        of: find.byType(AppBar),
        matching: find.byWidgetPredicate(
          (widget) =>
              widget is IconButton && widget.tooltip?.contains(label) == true,
        ),
      );
      await tester.tap(appAction('复制'));
      await tester.pumpAndSettle();
      expect(
        copied,
        allOf(
          contains('frame.dart:123'),
          contains('job-seven'),
          contains('download failed'),
        ),
      );
      expect(copied, isNot(contains('test-private')));
      expect(copied, isNot(contains('archive ready')));
      await tester.tap(row);
      await tester.pumpAndSettle();
      expect(
        find.textContaining('frame.dart:123', findRichText: true),
        findsWidgets,
      );
      await tester.tap(find.widgetWithText(TextButton, '复制'));
      await tester.pumpAndSettle();
      expect(copied, log.entries.first.text);
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(appAction('清空'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(TextButton, '取消'));
      await tester.pumpAndSettle();
      expect(log.entries, hasLength(2));
      await tester.tap(appAction('清空'));
      await tester.pumpAndSettle();
      await tester.tap(find.widgetWithText(FilledButton, '清空'));
      await tester.pumpAndSettle();
      expect(log.entries, isEmpty);
      expect(tester.takeException(), isNull);
      log.setMinimumLevel('info');
    },
  );
}
