import 'dart:io';

import 'package:eh2pdf_app/ui/app_theme.dart';
import 'package:eh2pdf_app/ui/theme_page.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final suiteDirectory = Config.dirOverride;
  late Directory tempDir;

  setUp(() {
    tempDir = Directory.systemTemp.createTempSync('eh2pdf_theme_test_');
    Config.dirOverride = tempDir.path;
  });

  tearDown(() {
    Config.dirOverride = suiteDirectory;
    if (tempDir.existsSync()) tempDir.deleteSync(recursive: true);
  });

  test('主题 HEX 颜色可解析并规范化', () {
    expect(parseThemeHexColor('#123456'), 0xFF123456);
    expect(parseThemeHexColor('0xAAABCDEF'), 0xFFABCDEF);
    expect(parseThemeHexColor('xyz'), isNull);
    expect(formatThemeHexColor(0xFF12ABEF), '#12ABEF');
  });

  testWidgets('未保存主题色只更新预览，不改变页面主题或配置', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(seedColor: Colors.blue),
        home: const ThemePage(),
      ),
    );
    await tester.pumpAndSettle();

    Color pagePrimary() =>
        Theme.of(tester.element(find.text('主题颜色'))).colorScheme.primary;
    Color previewPrimary() =>
        Theme.of(tester.element(find.text('主题预览'))).colorScheme.primary;

    final pageBefore = pagePrimary();
    final previewBefore = previewPrimary();
    final target = themeSeedPresets[1];
    await tester.tap(
      find.bySemanticsLabel(formatThemeHexColor(target.toARGB32())),
    );
    await tester.pumpAndSettle();

    expect(pagePrimary(), pageBefore);
    expect(previewPrimary(), isNot(previewBefore));
    expect(Config.load().settings.themeSeedColor, 0xFF566843);
    await tester.drag(find.byType(ListView).first, const Offset(0, -1200));
    await tester.pumpAndSettle();
    expect(find.text('保存'), findsOneWidget);
    expect(find.text('保存主题'), findsNothing);
  });

  testWidgets('HCT 预设的主色层铺满圆形，不再丢失上半部', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: ThemePage()));
    await tester.pumpAndSettle();
    final color = themeSeedPresets.first;
    final base = find.byKey(ValueKey('theme-swatch-base-${color.toARGB32()}'));
    expect(base, findsOneWidget);
    expect(tester.getSize(base), const Size(48, 48));
  });
}
