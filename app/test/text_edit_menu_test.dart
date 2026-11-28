import 'package:eh2pdf_app/main.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/ui/vault_gate.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const android = TargetPlatformVariant({TargetPlatform.android});
  const pasted = '测试文本';

  Future<void> longPressField(WidgetTester tester, Finder field) async {
    await tester.ensureVisible(field);
    await tester.enterText(field, 'alpha beta gamma');
    await tester.pumpAndSettle();
    final editable = tester.state<EditableTextState>(
      find.descendant(of: field, matching: find.byType(EditableText)),
    );
    final render = editable.renderEditable;
    final caret = render.getLocalRectForCaret(const TextPosition(offset: 2));
    await tester.longPressAt(render.localToGlobal(caret.center));
    await tester.pumpAndSettle();
  }

  setUp(() {
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.platformDispatcher.localesTestValue = const [Locale('en', 'US')];
    binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async => switch (call.method) {
        'Clipboard.hasStrings' => {'value': true},
        'Clipboard.getData' => {'text': pasted},
        _ => null,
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
      await longPressField(tester, field);
      for (final label in ['剪切', '复制', '粘贴', '全选']) {
        expect(find.text(label), findsOneWidget);
      }
      final controller = tester.widget<TextField>(field).controller!;
      expect(controller.selection.textInside(controller.text), 'alpha');
      await tester.tap(find.text('粘贴'));
      await tester.pumpAndSettle();
      expect(controller.text, '$pasted beta gamma');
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
      await longPressField(tester, field);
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
