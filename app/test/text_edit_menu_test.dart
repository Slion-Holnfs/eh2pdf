import 'package:eh2pdf_app/main.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/ui/vault_gate.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const android = TargetPlatformVariant({TargetPlatform.android});
  const pasted = '测试文本';
  late String clipboardText;

  Future<void> longPressField(
    WidgetTester tester,
    Finder field, {
    String? initialText,
    int offset = 2,
  }) async {
    await tester.ensureVisible(field);
    if (initialText != null) {
      await tester.enterText(field, initialText);
      await tester.pumpAndSettle();
    }
    final editable = tester.state<EditableTextState>(
      find.descendant(of: field, matching: find.byType(EditableText)),
    );
    final render = editable.renderEditable;
    final caret = render.getLocalRectForCaret(TextPosition(offset: offset));
    await tester.longPressAt(render.localToGlobal(caret.center));
    await tester.pumpAndSettle();
  }

  setUp(() {
    clipboardText = pasted;
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.platformDispatcher.localesTestValue = const [Locale('en', 'US')];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        switch (call.method) {
          case 'Clipboard.hasStrings':
            return {'value': clipboardText.isNotEmpty};
          case 'Clipboard.getData':
            return {'text': clipboardText};
          case 'Clipboard.setData':
            clipboardText = (call.arguments as Map)['text'] as String;
            return null;
          default:
            return null;
        }
      },
    );
    addTearDown(() {
      binding.platformDispatcher.clearLocalesTestValue();
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        null,
      );
    });
  });

  testWidgets(
    'Android opens a Chinese edit menu in application fields on an English device',
    (tester) async {
      await VeneraLibrary.instance.setRepositories([]);
      await tester.pumpWidget(const Eh2pdfApp());
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('设置'));
      await tester.pumpAndSettle();
      await tester.tap(find.byKey(const ValueKey('settingsStorageTile')));
      await tester.pumpAndSettle();
      final field = find.widgetWithText(TextField, '输出目录');
      await longPressField(tester, field, initialText: 'alpha beta gamma');
      for (final label in ['剪切', '复制', '粘贴', '全选']) {
        expect(find.text(label), findsOneWidget);
      }
      final controller = tester.widget<TextField>(field).controller!;
      expect(controller.selection.textInside(controller.text), 'alpha');
      await tester.tap(find.text('粘贴'));
      await tester.pumpAndSettle();
      expect(controller.text, '$pasted beta gamma');

      await longPressField(
        tester,
        field,
        offset: controller.text.indexOf('beta') + 1,
      );
      expect(controller.selection.textInside(controller.text), 'beta');
      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();
      expect(clipboardText, 'beta');

      await longPressField(
        tester,
        field,
        offset: controller.text.indexOf('gamma') + 1,
      );
      await tester.tap(find.text('粘贴'));
      await tester.pumpAndSettle();
      expect(controller.text, '$pasted beta beta');
    },
    variant: android,
  );

  testWidgets(
    'the locked vault offers Chinese paste without exposing cut or copy',
    (tester) async {
      await tester.pumpWidget(
        VaultGate(
          unlock: (_) async => throw const VaultPasswordRequired(false),
          start: () async {},
          child: const Eh2pdfApp(),
        ),
      );
      await tester.pumpAndSettle();
      final field = find.descendant(
        of: find.byKey(const ValueKey('vault_gate_passphrase_field')),
        matching: find.byType(TextField),
      );
      expect(tester.widget<TextField>(field).obscureText, isTrue);
      await longPressField(tester, field, initialText: 'alpha beta gamma');
      expect(find.text('粘贴'), findsOneWidget);
      expect(find.text('剪切'), findsNothing);
      expect(find.text('复制'), findsNothing);
      await tester.tap(find.text('粘贴'));
      await tester.pumpAndSettle();
      expect(
        tester.widget<TextField>(field).controller!.text,
        contains(pasted),
      );
    },
    variant: android,
  );
}
