import 'dart:io';

import 'package:eh2pdf_app/ui/settings_page.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('eh2pdf_settings_test_');
    Config.dirOverride = tmp.path;
  });

  tearDown(() {
    Config.dirOverride = null;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  testWidgets('设置项分组并保留移动端间距', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    final output = find.widgetWithText(TextField, '输出目录');
    final cache = find.widgetWithText(TextField, '缓存目录');
    expect(
      find.ancestor(of: output, matching: find.byType(Card)),
      findsOneWidget,
    );
    expect(
      tester.getTopLeft(cache).dy - tester.getBottomLeft(output).dy,
      greaterThanOrEqualTo(12),
    );
  });

  testWidgets('归档线程与图片尺寸规范化使用安全默认值', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();

    await tester.scrollUntilVisible(
      find.text('归档下载线程：4'),
      300,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('归档下载线程：4'), findsOneWidget);
    expect(
      tester
          .widgetList<Slider>(find.byType(Slider))
          .any(
            (slider) =>
                slider.max == 16 && slider.divisions == 15 && slider.value == 4,
          ),
      isTrue,
    );
    await tester.scrollUntilVisible(
      find.text('统一图片尺寸'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    final normalize = tester.widget<SwitchListTile>(
      find.widgetWithText(SwitchListTile, '统一图片尺寸'),
    );
    expect(normalize.value, isTrue);
  });

  testWidgets('修改设置后退出会询问保存，取消与不保存均可用', (tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: Builder(
          builder: (context) => Scaffold(
            body: FilledButton(
              onPressed: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const SettingsPage()),
              ),
              child: const Text('打开设置'),
            ),
          ),
        ),
      ),
    );
    await tester.tap(find.text('打开设置'));
    await tester.pumpAndSettle();

    final outputDir = find.widgetWithText(TextField, '输出目录');
    await tester.enterText(outputDir, '/tmp/changed-output');
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    expect(find.text('保存设置？'), findsOneWidget);
    expect(find.text('保存并退出'), findsOneWidget);
    expect(find.text('不保存'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.text('设置'), findsWidgets);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('不保存'));
    await tester.pumpAndSettle();
    expect(find.text('打开设置'), findsOneWidget);
  });
}
