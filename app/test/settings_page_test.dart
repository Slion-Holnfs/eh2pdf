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
      find.byKey(const ValueKey('requestIntervalMin')),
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

  testWidgets(
    'request interval bounds retain precision and fixed values and reject invalid drafts',
    (tester) async {
      await tester.runAsync(
        () =>
            const Config(settings: AppSettings(delayJitter: [7.5, 1.25, 4]))
                .save(),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => Scaffold(
              body: TextButton(
                child: const Text('Open'),
                onPressed: () => Navigator.of(context).push(
                  MaterialPageRoute<void>(builder: (_) => const SettingsPage()),
                ),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('Open'));
      await tester.pumpAndSettle();
      final lower = find.byKey(const ValueKey('requestIntervalMin'));
      final upper = find.byKey(const ValueKey('requestIntervalMax'));
      Future<void> show(Finder field) async {
        await tester.scrollUntilVisible(
          field,
          320,
          scrollable: find.byType(Scrollable).first,
        );
        await tester.ensureVisible(field);
        await tester.pumpAndSettle();
      }

      Future<void> edit(Finder field, String text) async {
        await show(field);
        await tester.enterText(field, text);
        await tester.pump();
      }

      double value(Finder f) =>
          double.parse(tester.widget<TextField>(f).controller!.text);
      Future<void> saveAndCheck(double min, double max) async {
        await tester.tap(
          find.descendant(of: find.byType(AppBar), matching: find.text('保存')),
        );
        for (var i = 0; i < 60; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 10)),
          );
          await tester.pump(const Duration(milliseconds: 40));
          final bounds = Config.load().settings.delayJitter;
          if (bounds.first == min && bounds.last == max) break;
        }
        expect(Config.load().settings.delayJitter, [min, max]);
        await show(lower);
        expect(value(lower), min);
        expect(value(upper), max);
      }

      await show(lower);
      expect(value(lower), 1.25);
      expect(value(upper), 7.5);
      await edit(lower, '9');
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存并退出'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(Config.load().settings.delayJitter, [1.25, 7.5]);
      if (find.text('取消').evaluate().isNotEmpty) {
        await tester.tap(find.text('取消'));
        await tester.pumpAndSettle();
      }
      await edit(lower, '0.125');
      await edit(upper, '7200.75');
      await saveAndCheck(0.125, 7200.75);
      await edit(lower, '0');
      await edit(upper, '');
      await saveAndCheck(0, 0);
      await edit(lower, '');
      await edit(upper, '');
      await saveAndCheck(1, 4);

      await edit(lower, '2.75');
      await edit(upper, '');
      final save = find.widgetWithText(TextButton, '保存');
      final upperController = tester.widget<TextField>(upper).controller!;
      // Enter the next edit while the previous disk write is pending.
      tester.widget<TextButton>(save).onPressed!();
      upperController.text = '6';
      for (var i = 0; i < 60; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump();
        if (Config.load().settings.delayJitter.first == 2.75) break;
      }
      expect(Config.load().settings.delayJitter, [2.75, 2.75]);
      expect(upperController.text, '6');
      expect(tester.widget<TextButton>(save).onPressed, isNotNull);
      await saveAndCheck(2.75, 6);
      expect(tester.takeException(), isNull);
    },
  );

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
