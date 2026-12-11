import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:eh2pdf_app/ui/confirm_dialog.dart';

void main() {
  testWidgets(
    'showEhDeleteConfirm returns expected record with and without checkbox',
    (WidgetTester tester) async {
      ({bool deleteCache, bool deleteFiles})? result;

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  result = await showEhDeleteConfirm(
                    context,
                    title: '确认删除',
                    content: '确定要删除该条目吗？',
                    completed: true,
                  );
                },
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      );

      // Confirm without checking the checkbox
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(find.text('同时删除已导出的 PDF 和 CBZ'), findsOneWidget);

      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(result, (deleteCache: true, deleteFiles: false));

      // Confirm with checking the checkbox
      result = null;
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();

      await tester.tap(find.text('同时删除已导出的 PDF 和 CBZ'));
      await tester.pump();
      await tester.tap(find.text('删除'));
      await tester.pumpAndSettle();
      expect(result, (deleteCache: true, deleteFiles: true));
    },
  );
}
