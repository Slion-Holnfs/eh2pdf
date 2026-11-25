import 'dart:io';

import 'package:eh2pdf_app/ui/settings_page.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final suiteDirectory = Config.dirOverride;
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('eh2pdf_settings_test_');
    Config.dirOverride = tmp.path;
  });

  tearDown(() {
    Config.dirOverride = suiteDirectory;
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
    await tester.drag(find.byType(ListView), const Offset(0, -4800));
    await tester.pumpAndSettle();
    expect(find.text('保存'), findsOneWidget);
    expect(
      find.descendant(of: find.byType(AppBar), matching: find.text('保存')),
      findsOneWidget,
    );
  });

  testWidgets('Android 封装滑块按设备内存限制且显示与换设备不写盘', (tester) async {
    final original = PdfConcurrency.current;
    addTearDown(() => PdfConcurrency.current = original);

    const cases = [
      (ram: 2048, cap: 1, editable: false),
      (ram: 4096, cap: 2, editable: true),
    ];

    for (final (:ram, :cap, :editable) in cases) {
      PdfConcurrency.current = PdfConcurrency.forDevice(
        android: true,
        processors: 8,
        memoryMiB: ram,
      );

      await tester.pumpWidget(
        MaterialApp(key: ValueKey(ram), home: const SettingsPage()),
      );
      await tester.pumpAndSettle();

      final titleFinder = find.text('同时封装任务：$cap（当前设备上限 $cap）');
      await tester.scrollUntilVisible(
        titleFinder,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      expect(titleFinder, findsOneWidget);

      final group = find.byWidgetPredicate(
        (widget) =>
            widget is Column &&
            widget.children.whereType<Text>().any(
              (title) => title.data?.startsWith('同时封装任务：') == true,
            ),
      );
      final sliderFinder = find.descendant(
        of: group,
        matching: find.byType(Slider),
      );
      expect(sliderFinder, findsOneWidget);

      final slider = tester.widget<Slider>(sliderFinder);
      expect(slider.max, cap.toDouble());
      expect(slider.value, cap.toDouble());
      expect(tmp.listSync(), isEmpty);

      if (!editable) {
        expect(slider.onChanged, isNull);
      } else {
        expect(slider.onChanged, isNotNull);
        await tester.ensureVisible(sliderFinder);
        await tester.pumpAndSettle();

        final rect = tester.getRect(sliderFinder);
        await tester.drag(sliderFinder, Offset(-rect.width, 0));
        await tester.pumpAndSettle();

        final updatedTitle = find.text('同时封装任务：1（当前设备上限 $cap）');
        expect(updatedTitle, findsOneWidget);
        final updatedSlider = tester.widget<Slider>(sliderFinder);
        expect(updatedSlider.value, 1.0);
      }
    }
  });

  testWidgets('设置页已移除归档区并保留图片尺寸规范化默认值', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();

    expect(find.text('归档'), findsNothing);
    expect(find.text('仅 AAH'), findsNothing);
    expect(find.textContaining('归档下载线程'), findsNothing);

    await tester.scrollUntilVisible(
      find.widgetWithText(TextField, '请求间隔范围（秒）'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('归档'), findsNothing);
    expect(find.text('仅 AAH'), findsNothing);
    expect(find.textContaining('归档下载线程'), findsNothing);

    await tester.scrollUntilVisible(
      find.text('统一图片尺寸'),
      -250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('归档'), findsNothing);
    expect(find.text('仅 AAH'), findsNothing);
    expect(find.textContaining('归档下载线程'), findsNothing);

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
