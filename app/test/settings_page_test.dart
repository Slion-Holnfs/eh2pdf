import 'dart:async';
import 'dart:io';

import 'package:eh2pdf_app/ui/cover_image.dart';
import 'package:eh2pdf_app/ui/direct_source_picker.dart';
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

  Future<void> openSection(WidgetTester tester, Key tileKey) async {
    final tile = find.byKey(tileKey);
    await tester.scrollUntilVisible(
      tile,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(tile);
    await tester.pumpAndSettle();
    await tester.tap(tile);
    await tester.pumpAndSettle();
  }

  testWidgets('EhViewer 直连开关独立保存、重建持久且不改动已存直连图源', (tester) async {
    final savedUrls = [
      veneraStorageUrl(officialGalleryScript),
      'https://repo.example/jm.js',
    ];
    await tester.runAsync(
      () async => Config(
        settings: AppSettings(
          sourceDirectEnabled: false,
          ehViewerDirect: false,
          directSourceUrls: savedUrls,
          directDns: DirectDnsProvider.google,
        ),
      ).save(),
    );

    Future<Finder> mountAndFindSwitch(String key) async {
      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey(key),
          home: SettingsPage(
            directSourceCatalogStream: () =>
                const Stream<List<DirectSourceOption>>.empty(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openSection(tester, const ValueKey('settingsNetworkTile'));

      final switchFinder = find.byKey(const ValueKey('ehViewerDirectSwitch'));
      await tester.scrollUntilVisible(
        switchFinder,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(switchFinder);
      await tester.pumpAndSettle();
      return find.descendant(
        of: switchFinder,
        matching: find.byType(Switch),
        matchRoot: true,
      );
    }

    Future<void> saveAndSettle() async {
      await tester.tap(
        find.descendant(of: find.byType(AppBar), matching: find.text('保存')),
      );
      await tester.pump();
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 50)),
      );
      await tester.pumpAndSettle();
    }

    var ehSwitch = await mountAndFindSwitch('initial');
    expect(tester.widget<Switch>(ehSwitch).value, isFalse);

    await tester.tap(ehSwitch);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(ehSwitch).value, isTrue);

    await saveAndSettle();
    final enabled = Config.load().settings;
    expect(enabled.ehViewerDirect, isTrue);
    expect(enabled.sourceDirectEnabled, isFalse);
    expect(enabled.directSourceUrls, savedUrls);

    ehSwitch = await mountAndFindSwitch('rebuilt');
    expect(tester.widget<Switch>(ehSwitch).value, isTrue);

    await tester.tap(ehSwitch);
    await tester.pumpAndSettle();
    expect(tester.widget<Switch>(ehSwitch).value, isFalse);

    await saveAndSettle();
    final disabled = Config.load().settings;
    expect(disabled.ehViewerDirect, isFalse);
    expect(disabled.sourceDirectEnabled, isFalse);
    expect(disabled.directSourceUrls, savedUrls);

    ehSwitch = await mountAndFindSwitch('rebuilt_off');
    expect(tester.widget<Switch>(ehSwitch).value, isFalse);
  });

  testWidgets('导出图片压缩默认关闭、开启保存重进与关闭保留质量', (tester) async {
    final switchFinder = find.byKey(const ValueKey('compressImagesSwitch'));
    final sliderFinder = find.byKey(
      const ValueKey('imageCompressionQualitySlider'),
    );

    Future<void> openOutput(String key) async {
      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey(key),
          home: SettingsPage(
            directSourceCatalogStream: () =>
                const Stream<List<DirectSourceOption>>.empty(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await openSection(tester, const ValueKey('settingsOutputTile'));
      await tester.scrollUntilVisible(
        sliderFinder,
        200,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(sliderFinder);
      await tester.pumpAndSettle();
    }

    Future<void> toggleCompress() async {
      await tester.ensureVisible(switchFinder);
      await tester.pumpAndSettle();
      await tester.tap(
        find.descendant(of: switchFinder, matching: find.byType(Switch)),
      );
      await tester.pumpAndSettle();
    }

    Future<void> save(bool Function(AppSettings s) isSaved) async {
      await tester.tap(
        find.descendant(of: find.byType(AppBar), matching: find.text('保存')),
      );
      await tester.pump();
      for (var i = 0; i < 50; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 40));
        if (isSaved(Config.load().settings)) break;
      }
      await tester.pumpAndSettle();
    }

    void expectState(bool enabled, int quality) {
      expect(tester.widget<SwitchListTile>(switchFinder).value, enabled);
      final slider = tester.widget<Slider>(sliderFinder);
      expect(slider.value, quality);
      expect(slider.onChanged, enabled ? isNotNull : isNull);
      expect(find.text('导出压缩质量 $quality%'), findsOneWidget);
    }

    await openOutput('initial');
    expectState(false, 80);

    await toggleCompress();
    expectState(true, 80);
    tester.widget<Slider>(sliderFinder).onChanged!(65);
    await tester.pumpAndSettle();
    expectState(true, 65);
    await save((s) => s.compressImages && s.imageCompressionQuality == 65);
    expect(Config.load().settings.compressImages, isTrue);
    expect(Config.load().settings.imageCompressionQuality, 65);

    await openOutput('reopened_enabled');
    expectState(true, 65);

    await toggleCompress();
    expectState(false, 65);
    await save((s) => !s.compressImages && s.imageCompressionQuality == 65);
    expect(Config.load().settings.compressImages, isFalse);
    expect(Config.load().settings.imageCompressionQuality, 65);

    await openOutput('reopened_disabled');
    expectState(false, 65);
  });

  testWidgets('导出图片压缩在窄屏下布局无溢出', (tester) async {
    tester.view.physicalSize = const Size(320, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);

    await tester.pumpWidget(
      MaterialApp(
        home: SettingsPage(
          directSourceCatalogStream: () =>
              const Stream<List<DirectSourceOption>>.empty(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await openSection(tester, const ValueKey('settingsOutputTile'));

    final switchFinder = find.byKey(const ValueKey('compressImagesSwitch'));
    final sliderFinder = find.byKey(
      const ValueKey('imageCompressionQualitySlider'),
    );
    await tester.scrollUntilVisible(
      sliderFinder,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(sliderFinder);
    await tester.pumpAndSettle();

    expect(find.text('导出压缩质量 80%'), findsOneWidget);
    expect(tester.widget<Slider>(sliderFinder).onChanged, isNull);

    await tester.ensureVisible(switchFinder);
    await tester.pumpAndSettle();
    await tester.tap(switchFinder);
    await tester.pumpAndSettle();

    expect(tester.widget<Slider>(sliderFinder).onChanged, isNotNull);
    expect(tester.takeException(), isNull);
  });

  testWidgets('设置首屏精简分组、移除技术项且子页保留移动端间距', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: SettingsPage()));
    await tester.pumpAndSettle();

    expect(find.byKey(const ValueKey('settingsStorageTile')), findsOneWidget);
    expect(find.byKey(const ValueKey('settingsOutputTile')), findsOneWidget);
    expect(find.byKey(const ValueKey('settingsThemeTile')), findsOneWidget);
    expect(
      find.byKey(const ValueKey('preferJapaneseTitleSwitch')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('settingsTagDbTile')), findsOneWidget);
    expect(find.byKey(const ValueKey('settingsNetworkTile')), findsOneWidget);
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('settingsAboutTile')),
      200,
      scrollable: find.byType(Scrollable).first,
    );
    expect(
      find.byKey(const ValueKey('settingsDiagnosticsTile')),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('settingsAboutTile')), findsOneWidget);
    expect(find.byType(TextField), findsNothing);
    expect(find.byType(Slider), findsNothing);
    expect(find.text('User-Agent'), findsNothing);
    expect(find.text('中文字体（可选）'), findsNothing);
    expect(find.textContaining('JPEG 质量'), findsNothing);
    expect(find.text('重试次数'), findsNothing);
    expect(find.text('超时（秒）'), findsNothing);

    await openSection(tester, const ValueKey('settingsStorageTile'));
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
    expect(
      find.descendant(of: find.byType(AppBar), matching: find.text('保存')),
      findsOneWidget,
    );
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();

    await openSection(tester, const ValueKey('settingsOutputTile'));
    expect(find.text('PDF 加密'), findsOneWidget);
    expect(find.text('统一图片尺寸'), findsOneWidget);
    expect(find.textContaining('同时下载任务：'), findsOneWidget);
    expect(find.text('中文字体（可选）'), findsNothing);
    expect(find.textContaining('JPEG 质量'), findsNothing);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();

    await openSection(tester, const ValueKey('settingsTagDbTile'));
    expect(find.text('自动更新间隔'), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();

    await openSection(tester, const ValueKey('settingsNetworkTile'));
    expect(find.text('自动切换连接'), findsOneWidget);
    expect(find.text('代理（可选）'), findsOneWidget);
    expect(find.text('User-Agent'), findsNothing);
    expect(find.text('重试次数'), findsNothing);
    expect(find.text('超时（秒）'), findsNothing);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();

    await openSection(tester, const ValueKey('settingsDiagnosticsTile'));
    expect(find.text('日志等级'), findsOneWidget);
    expect(find.text('运行日志'), findsOneWidget);
    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
  });

  testWidgets('保存设置时原样保留已移除项的自定义与空字符串配置', (tester) async {
    await tester.runAsync(
      () => const Config(
        settings: AppSettings(
          cjkFont: '/custom/NotoSansCJK.otf',
          userAgent: 'CustomUA/2.0',
          jpegQuality: 73,
          retry: 8,
          timeoutSeconds: 180,
          preferJapaneseTitle: false,
        ),
      ).save(),
    );

    await tester.pumpWidget(
      const MaterialApp(key: ValueKey('custom_removed'), home: SettingsPage()),
    );
    await tester.pumpAndSettle();

    await tester.tap(find.byKey(const ValueKey('preferJapaneseTitleSwitch')));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(AppBar), matching: find.text('保存')),
    );
    for (var i = 0; i < 60 && !Config.load().settings.preferJapaneseTitle; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 40));
    }
    await tester.pumpAndSettle();

    final savedCustom = Config.load().settings;
    expect(savedCustom.preferJapaneseTitle, isTrue);
    expect(savedCustom.cjkFont, '/custom/NotoSansCJK.otf');
    expect(savedCustom.userAgent, 'CustomUA/2.0');
    expect(savedCustom.jpegQuality, 73);
    expect(savedCustom.retry, 8);
    expect(savedCustom.timeoutSeconds, 180);

    await tester.runAsync(
      () => const Config(
        settings: AppSettings(
          cjkFont: '',
          userAgent: '',
          pdfEncryption: false,
        ),
      ).save(),
    );
    final beforeEmpty = Config.load().settings;

    await tester.pumpWidget(
      const MaterialApp(key: ValueKey('empty_removed'), home: SettingsPage()),
    );
    await tester.pumpAndSettle();
    await openSection(tester, const ValueKey('settingsOutputTile'));

    await tester.tap(find.text('PDF 加密'));
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: find.byType(AppBar), matching: find.text('保存')),
    );
    for (var i = 0; i < 60 && !Config.load().settings.pdfEncryption; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 40));
    }
    await tester.pumpAndSettle();

    final savedEmpty = Config.load().settings;
    expect(savedEmpty.pdfEncryption, isTrue);
    expect(savedEmpty.cjkFont, beforeEmpty.cjkFont);
    expect(savedEmpty.userAgent, beforeEmpty.userAgent);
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
      await openSection(tester, const ValueKey('settingsOutputTile'));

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

    await openSection(tester, const ValueKey('settingsOutputTile'));
    await tester.scrollUntilVisible(
      find.text('统一图片尺寸'),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('归档'), findsNothing);
    expect(find.text('仅 AAH'), findsNothing);
    expect(find.textContaining('归档下载线程'), findsNothing);

    final normalize = tester.widget<SwitchListTile>(
      find.widgetWithText(SwitchListTile, '统一图片尺寸'),
    );
    expect(normalize.value, isTrue);

    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();

    await openSection(tester, const ValueKey('settingsNetworkTile'));
    await tester.scrollUntilVisible(
      find.byKey(const ValueKey('requestIntervalMin')),
      250,
      scrollable: find.byType(Scrollable).first,
    );
    expect(find.text('归档'), findsNothing);
    expect(find.text('仅 AAH'), findsNothing);
    expect(find.textContaining('归档下载线程'), findsNothing);
  });

  testWidgets('自动切换连接开关默认关闭、独立可见并持久化', (tester) async {
    final autoSwitch = find.byKey(const ValueKey('autoRouteSwitch'));
    final saveButton = find.ancestor(
      of: find.descendant(of: find.byType(AppBar), matching: find.text('保存')),
      matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
    );
    Future<void> openPage(Key key) async {
      await tester.pumpWidget(MaterialApp(key: key, home: const SettingsPage()));
      await tester.pumpAndSettle();
      await openSection(tester, const ValueKey('settingsNetworkTile'));
      await tester.scrollUntilVisible(
        autoSwitch,
        300,
        scrollable: find.byType(Scrollable).first,
      );
      await tester.ensureVisible(autoSwitch);
      await tester.pumpAndSettle();
    }

    await openPage(const ValueKey('initial'));
    expect(find.text('自动切换连接'), findsOneWidget);
    expect(tester.widget<SwitchListTile>(autoSwitch).value, isFalse);
    expect(tester.widget<ButtonStyleButton>(saveButton).onPressed, isNull);
    expect(Config.load().settings.sourceDirectEnabled, isFalse);

    await tester.tap(autoSwitch);
    await tester.pump();
    expect(tester.widget<SwitchListTile>(autoSwitch).value, isTrue);
    expect(tester.widget<ButtonStyleButton>(saveButton).onPressed, isNotNull);

    await tester.tap(saveButton);
    for (var i = 0; i < 60 && !Config.load().settings.autoRoute; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 40));
    }
    await tester.pumpAndSettle();
    expect(Config.load().settings.autoRoute, isTrue);
    expect(tester.widget<ButtonStyleButton>(saveButton).onPressed, isNull);

    await openPage(const ValueKey('reloaded'));
    expect(tester.widget<SwitchListTile>(autoSwitch).value, isTrue);
    expect(tester.widget<ButtonStyleButton>(saveButton).onPressed, isNull);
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
      await openSection(tester, const ValueKey('settingsNetworkTile'));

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
      expect(find.text('不能大于最长间隔'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(find.text('请求间隔范围有误，请修正'), findsOneWidget);

      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      await tester.tap(find.text('保存并退出'));
      await tester.pumpAndSettle();
      expect(find.byType(SettingsPage), findsOneWidget);
      expect(Config.load().settings.delayJitter, [1.25, 7.5]);
      ScaffoldMessenger.of(
        tester.element(find.byType(Scaffold)),
      ).clearSnackBars();
      await tester.pumpAndSettle();

      await openSection(tester, const ValueKey('settingsNetworkTile'));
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

  testWidgets('子页修改后返回首屏再退出会询问保存，页面返回与系统返回均一致', (tester) async {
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

    await openSection(tester, const ValueKey('settingsStorageTile'));
    final outputDir = find.widgetWithText(TextField, '输出目录');
    await tester.enterText(outputDir, '/tmp/changed-output');
    await tester.pump();

    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);
    expect(find.textContaining('自定义输出目录'), findsOneWidget);

    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    expect(find.text('保存设置？'), findsOneWidget);
    expect(find.text('保存并退出'), findsOneWidget);
    expect(find.text('不保存'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(find.byType(SettingsPage), findsOneWidget);

    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();
    await tester.tap(find.text('不保存'));
    await tester.pumpAndSettle();
    expect(find.text('打开设置'), findsOneWidget);
    expect(Config.load().settings.downloadDir, isNull);

    await tester.tap(find.text('打开设置'));
    await tester.pumpAndSettle();
    await openSection(tester, const ValueKey('settingsStorageTile'));
    await tester.enterText(
      find.widgetWithText(TextField, '输出目录'),
      '/tmp/saved-output',
    );
    await tester.pump();
    await tester.binding.handlePopRoute();
    await tester.pumpAndSettle();

    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    await tester.tap(find.text('保存并退出'));
    for (var i = 0; i < 60 && Config.load().settings.downloadDir == null; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 40));
    }
    await tester.pumpAndSettle();
    expect(find.text('打开设置'), findsOneWidget);
    expect(Config.load().settings.downloadDir, '/tmp/saved-output');
  });

  testWidgets('图源直连默认关闭、未选保存给提示、选源与 DNS 仅全局保存且不重建订阅', (tester) async {
    final controller = StreamController<List<DirectSourceOption>>();
    addTearDown(controller.close);
    var subscribeCount = 0;

    await tester.pumpWidget(
      MaterialApp(
        home: SettingsPage(
          directSourceCatalogStream: () {
            subscribeCount++;
            return controller.stream;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await openSection(tester, const ValueKey('settingsNetworkTile'));

    final pageScrollable = find.byType(Scrollable).first;
    final switchTileFinder = find.byKey(const ValueKey('sourceDirectSwitch'));
    await tester.scrollUntilVisible(
      switchTileFinder,
      300,
      scrollable: pageScrollable,
    );
    await tester.ensureVisible(switchTileFinder);
    await tester.pumpAndSettle();

    expect(subscribeCount, 0);
    expect(tester.widget<SwitchListTile>(switchTileFinder).value, isFalse);
    expect(find.byKey(const ValueKey('directSourcesTile')), findsNothing);
    expect(find.byKey(const ValueKey('directDnsChoice')), findsNothing);

    await tester.tap(
      find.descendant(of: switchTileFinder, matching: find.byType(Switch)),
    );
    await tester.pump();
    expect(subscribeCount, 1);

    controller.add(const [
      DirectSourceOption(
        identityUrl: 'https://repo.example/ehentai.js',
        name: 'E-Hentai',
        key: 'ehentai',
      ),
      DirectSourceOption(
        identityUrl: 'https://repo.example/jm.js',
        name: 'JMComic',
        key: 'jm',
      ),
    ]);
    await tester.pumpAndSettle();

    final sourcesTileFinder = find.byKey(const ValueKey('directSourcesTile'));
    final dnsChoiceFinder = find.byKey(const ValueKey('directDnsChoice'));
    await tester.scrollUntilVisible(
      dnsChoiceFinder,
      200,
      scrollable: pageScrollable,
    );
    await tester.pumpAndSettle();

    expect(find.text('未选择图源（请至少选择 1 个）'), findsOneWidget);
    expect(find.text('阿里公共 DNS（默认）'), findsOneWidget);

    final saveButton = find.descendant(
      of: find.byType(AppBar),
      matching: find.text('保存'),
    );
    await tester.tap(saveButton);
    await tester.pumpAndSettle();
    expect(find.text('已开启图源直连，请至少选择一个直连图源'), findsOneWidget);
    expect(Config.load().settings.sourceDirectEnabled, isFalse);

    ScaffoldMessenger.of(
      tester.element(find.byType(Scaffold)),
    ).clearSnackBars();
    await tester.pumpAndSettle();

    await tester.ensureVisible(sourcesTileFinder);
    await tester.pumpAndSettle();
    await tester.tap(sourcesTileFinder);
    await tester.pumpAndSettle();
    expect(subscribeCount, 1);
    expect(find.text('选择直连图源'), findsOneWidget);

    await tester.tap(
      find.byKey(
        const ValueKey('directSourceItem:https://repo.example/ehentai.js'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    expect(find.text('已选 1 个：E-Hentai'), findsOneWidget);
    expect(Config.load().settings.directSourceUrls, isEmpty);

    await tester.tap(find.byType(BackButton));
    await tester.pumpAndSettle();
    await openSection(tester, const ValueKey('settingsNetworkTile'));
    await tester.scrollUntilVisible(
      sourcesTileFinder,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(sourcesTileFinder);
    await tester.pumpAndSettle();
    expect(find.text('已选 1 个：E-Hentai'), findsOneWidget);
    expect(subscribeCount, 1);

    await tester.tap(sourcesTileFinder);
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('directSourceItem:https://repo.example/jm.js')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();

    expect(find.text('已选 1 个：E-Hentai'), findsOneWidget);
    expect(subscribeCount, 1);

    await tester.scrollUntilVisible(
      dnsChoiceFinder,
      200,
      scrollable: find.byType(Scrollable).first,
    );
    await tester.ensureVisible(dnsChoiceFinder);
    await tester.pumpAndSettle();
    await tester.tap(find.text('阿里公共 DNS（默认）'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Cloudflare').last);
    await tester.pumpAndSettle();
    expect(subscribeCount, 1);

    await tester.tap(saveButton);
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 40));
      if (Config.load().settings.sourceDirectEnabled) break;
    }
    final saved = Config.load().settings;
    expect(saved.sourceDirectEnabled, isTrue);
    expect(saved.directSourceUrls, ['https://repo.example/ehentai.js']);
    expect(saved.directDns, DirectDnsProvider.cloudflare);
    expect(subscribeCount, 1);
    expect(tester.takeException(), isNull);
  });

  testWidgets('移动端底部面板可滚动且保留离线失联项，开关暂关后可保留并读回列表', (tester) async {
    tester.view.physicalSize = const Size(360, 640);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    await tester.runAsync(
      () => const Config(
        settings: AppSettings(
          sourceDirectEnabled: false,
          directSourceUrls: [
            'https://offline.example/lost_source.js',
            'https://repo.example/source_19.js',
          ],
          directDns: DirectDnsProvider.google,
        ),
      ).save(),
    );

    final controller = StreamController<List<DirectSourceOption>>();
    addTearDown(controller.close);

    await tester.pumpWidget(
      MaterialApp(
        home: SettingsPage(
          directSourceCatalogStream: () => controller.stream,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await openSection(tester, const ValueKey('settingsNetworkTile'));

    final pageScrollable = find.byType(Scrollable).first;
    final switchTileFinder = find.byKey(const ValueKey('sourceDirectSwitch'));
    await tester.scrollUntilVisible(
      switchTileFinder,
      300,
      scrollable: pageScrollable,
    );
    await tester.ensureVisible(switchTileFinder);
    await tester.pumpAndSettle();

    expect(tester.widget<SwitchListTile>(switchTileFinder).value, isFalse);
    expect(find.textContaining('已保留 2 个已选图源'), findsOneWidget);

    await tester.tap(
      find.descendant(of: switchTileFinder, matching: find.byType(Switch)),
    );
    await tester.pump();

    controller.add([
      for (var i = 0; i < 20; i++)
        DirectSourceOption(
          identityUrl: 'https://repo.example/source_$i.js',
          name: '图源 $i',
          key: 'source_$i',
        ),
    ]);
    await tester.pumpAndSettle();

    final sourcesTileFinder = find.byKey(const ValueKey('directSourcesTile'));
    final dnsChoiceFinder = find.byKey(const ValueKey('directDnsChoice'));
    await tester.scrollUntilVisible(
      dnsChoiceFinder,
      200,
      scrollable: pageScrollable,
    );
    await tester.pumpAndSettle();

    expect(find.textContaining('已选 2 个（含 1 个未在当前目录）'), findsOneWidget);
    expect(find.text('Google'), findsOneWidget);

    await tester.ensureVisible(sourcesTileFinder);
    await tester.pumpAndSettle();
    await tester.tap(sourcesTileFinder);
    await tester.pumpAndSettle();

    expect(find.text('选择直连图源'), findsOneWidget);
    final lostItem = find.byKey(
      const ValueKey('directSourceItem:https://offline.example/lost_source.js'),
    );
    expect(lostItem, findsOneWidget);
    expect(tester.widget<CheckboxListTile>(lostItem).value, isTrue);

    final pickerScrollable = find.descendant(
      of: find.byKey(const ValueKey('directSourceList')),
      matching: find.byType(Scrollable),
    );
    final source18 = find.byKey(
      const ValueKey('directSourceItem:https://repo.example/source_18.js'),
    );
    await tester.scrollUntilVisible(
      source18,
      220,
      scrollable: pickerScrollable,
    );
    await tester.ensureVisible(source18);
    await tester.pumpAndSettle();
    await tester.tap(source18);
    await tester.pumpAndSettle();

    final source19 = find.byKey(
      const ValueKey('directSourceItem:https://repo.example/source_19.js'),
    );
    await tester.scrollUntilVisible(
      source19,
      220,
      scrollable: pickerScrollable,
    );
    expect(tester.widget<CheckboxListTile>(source19).value, isTrue);

    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.textContaining('已选 3 个（含 1 个未在当前目录）'), findsOneWidget);

    await tester.scrollUntilVisible(
      switchTileFinder,
      -200,
      scrollable: pageScrollable,
    );
    await tester.ensureVisible(switchTileFinder);
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(of: switchTileFinder, matching: find.byType(Switch)),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('已保留 3 个已选图源'), findsOneWidget);

    await tester.tap(
      find.descendant(of: switchTileFinder, matching: find.byType(Switch)),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('已选 3 个（含 1 个未在当前目录）'), findsOneWidget);

    await tester.tap(
      find.descendant(of: switchTileFinder, matching: find.byType(Switch)),
    );
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(of: find.byType(AppBar), matching: find.text('保存')),
    );
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 40));
      if (Config.load().settings.directSourceUrls.length == 3) break;
    }
    final saved = Config.load().settings;
    expect(saved.sourceDirectEnabled, isFalse);
    expect(saved.directSourceUrls, [
      'https://offline.example/lost_source.js',
      'https://repo.example/source_19.js',
      'https://repo.example/source_18.js',
    ]);
    expect(saved.directDns, DirectDnsProvider.google);
    expect(tester.takeException(), isNull);
  });

  testWidgets('ehCoverParams 接入 sourceNetwork 并透传 directDns', (tester) async {
    await tester.runAsync(
      () => Config(
        settings: AppSettings(
          globalProxy: 'http://127.0.0.1:7890',
          sourceDirectEnabled: true,
          directSourceUrls: [officialGalleryScript],
          directDns: DirectDnsProvider.cloudflare,
        ),
      ).save(),
    );

    final direct = ehCoverParams(null);
    expect(direct.proxy, 'direct');
    expect(direct.directDns, DirectDnsProvider.cloudflare);

    await tester.runAsync(
      () => Config(
        settings: AppSettings(
          globalProxy: 'http://127.0.0.1:7890',
          sourceDirectEnabled: false,
          directSourceUrls: [officialGalleryScript],
          directDns: DirectDnsProvider.google,
        ),
      ).save(),
    );

    final proxied = ehCoverParams(null);
    expect(proxied.proxy, 'http://127.0.0.1:7890');
    expect(proxied.directDns, isNull);

    const image = EhCoverImage(
      url: 'https://example.com/cover.jpg',
      directDns: DirectDnsProvider.google,
    );
    expect(image.directDns, DirectDnsProvider.google);
  });

  testWidgets('直连图源面板隐藏 URL 凭据与查询片段、无效回退不泄露且同名源按完整 URL 区分', (tester) async {
    const invalidOfflineUrl =
        'https://alice:s3cr3t@bad:port/lost.js?token=offtok#offfrag';
    const sourceAUrl =
        'https://alice:s3cr3t@private.example/source.js?site=a#fragA';
    const sourceBUrl =
        'https://bob:p4ss@private.example/source.js?site=b#fragB';

    await tester.runAsync(
      () => const Config(
        settings: AppSettings(
          sourceDirectEnabled: false,
          directSourceUrls: [invalidOfflineUrl],
        ),
      ).save(),
    );

    final controller = StreamController<List<DirectSourceOption>>();
    addTearDown(controller.close);

    await tester.pumpWidget(
      MaterialApp(
        home: SettingsPage(
          directSourceCatalogStream: () => controller.stream,
        ),
      ),
    );
    await tester.pumpAndSettle();
    await openSection(tester, const ValueKey('settingsNetworkTile'));

    final pageScrollable = find.byType(Scrollable).first;
    final switchTileFinder = find.byKey(const ValueKey('sourceDirectSwitch'));
    await tester.scrollUntilVisible(
      switchTileFinder,
      300,
      scrollable: pageScrollable,
    );
    await tester.ensureVisible(switchTileFinder);
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(of: switchTileFinder, matching: find.byType(Switch)),
    );
    await tester.pump();

    controller.add(const [
      DirectSourceOption(
        identityUrl: sourceAUrl,
        name: '私有同名源',
        key: 'private_source',
      ),
      DirectSourceOption(
        identityUrl: sourceBUrl,
        name: '私有同名源',
        key: 'private_source',
      ),
    ]);
    await tester.pumpAndSettle();

    final sourcesTileFinder = find.byKey(const ValueKey('directSourcesTile'));
    await tester.scrollUntilVisible(
      sourcesTileFinder,
      200,
      scrollable: pageScrollable,
    );
    await tester.ensureVisible(sourcesTileFinder);
    await tester.pumpAndSettle();
    await tester.tap(sourcesTileFinder);
    await tester.pumpAndSettle();

    expect(find.textContaining('alice'), findsNothing);
    expect(find.textContaining('s3cr3t'), findsNothing);
    expect(find.textContaining('bob'), findsNothing);
    expect(find.textContaining('p4ss'), findsNothing);
    expect(find.textContaining('offtok'), findsNothing);
    expect(find.textContaining('offfrag'), findsNothing);
    expect(find.textContaining('site=a'), findsNothing);
    expect(find.textContaining('fragA'), findsNothing);
    expect(
      find.text('private_source · https://private.example/source.js'),
      findsNWidgets(2),
    );

    final searchField = find.byKey(const ValueKey('directSourceSearch'));
    await tester.enterText(searchField, 's3cr3t');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的图源'), findsOneWidget);

    await tester.enterText(searchField, 'site=a');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的图源'), findsOneWidget);

    await tester.enterText(searchField, 'private.example');
    await tester.pumpAndSettle();
    expect(
      find.byKey(const ValueKey('directSourceItem:$sourceAUrl')),
      findsOneWidget,
    );
    expect(
      find.byKey(const ValueKey('directSourceItem:$sourceBUrl')),
      findsOneWidget,
    );

    await tester.tap(
      find.byKey(const ValueKey('directSourceItem:$sourceBUrl')),
    );
    await tester.pumpAndSettle();
    expect(
      tester
          .widget<CheckboxListTile>(
            find.byKey(const ValueKey('directSourceItem:$sourceAUrl')),
          )
          .value,
      isFalse,
    );
    expect(
      tester
          .widget<CheckboxListTile>(
            find.byKey(const ValueKey('directSourceItem:$sourceBUrl')),
          )
          .value,
      isTrue,
    );

    await tester.enterText(searchField, '');
    await tester.pumpAndSettle();
    await tester.tap(
      find.byKey(const ValueKey('directSourceItem:$invalidOfflineUrl')),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(of: find.byType(AppBar), matching: find.text('保存')),
    );
    for (var i = 0; i < 60; i++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 40));
      if (Config.load().settings.sourceDirectEnabled) break;
    }
    expect(Config.load().settings.directSourceUrls, [sourceBUrl]);
    expect(tester.takeException(), isNull);
  });

  testWidgets('初始空列表维持加载至 onDone 转空状态并支持重试，空流中仍可取消失联项', (tester) async {
    const lostUrl = 'https://offline.example/lost.js?token=1#frag';
    await tester.runAsync(
      () => const Config(
        settings: AppSettings(
          sourceDirectEnabled: false,
          directSourceUrls: [lostUrl],
        ),
      ).save(),
    );

    final controllers = <StreamController<List<DirectSourceOption>>>[];
    addTearDown(() {
      for (final controller in controllers) {
        if (!controller.isClosed) {
          controller.close();
        }
      }
    });

    await tester.pumpWidget(
      MaterialApp(
        home: SettingsPage(
          directSourceCatalogStream: () {
            final controller = StreamController<List<DirectSourceOption>>();
            controllers.add(controller);
            return controller.stream;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await openSection(tester, const ValueKey('settingsNetworkTile'));

    final pageScrollable = find.byType(Scrollable).first;
    final switchTileFinder = find.byKey(const ValueKey('sourceDirectSwitch'));
    await tester.scrollUntilVisible(
      switchTileFinder,
      300,
      scrollable: pageScrollable,
    );
    await tester.ensureVisible(switchTileFinder);
    await tester.pumpAndSettle();

    await tester.tap(
      find.descendant(of: switchTileFinder, matching: find.byType(Switch)),
    );
    await tester.pump();
    expect(controllers.length, 1);

    controllers.first.add(const []);
    await tester.pump();

    final sourcesTileFinder = find.byKey(const ValueKey('directSourcesTile'));
    await tester.scrollUntilVisible(
      sourcesTileFinder,
      200,
      scrollable: pageScrollable,
    );
    await tester.ensureVisible(sourcesTileFinder);
    await tester.pump();
    await tester.tap(sourcesTileFinder);
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 300));

    final dialogProgress = find.descendant(
      of: find.byType(Dialog),
      matching: find.byType(LinearProgressIndicator),
    );
    expect(dialogProgress, findsOneWidget);
    expect(find.text('当前图源目录为空，已保留已选图源'), findsNothing);
    final lostItem = find.byKey(const ValueKey('directSourceItem:$lostUrl'));
    expect(lostItem, findsOneWidget);
    expect(tester.widget<CheckboxListTile>(lostItem).value, isTrue);
    await tester.tap(lostItem);
    await tester.pump();
    expect(tester.widget<CheckboxListTile>(lostItem).value, isFalse);

    controllers.first.close();
    await tester.pumpAndSettle();
    expect(dialogProgress, findsNothing);
    expect(find.text('当前图源目录为空，已保留已选图源'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    await tester.tap(find.text('确定'));
    await tester.pumpAndSettle();
    expect(find.text('未选择图源（请至少选择 1 个）'), findsOneWidget);
    expect(controllers.length, 1);

    await tester.tap(sourcesTileFinder);
    await tester.pumpAndSettle();
    expect(find.text('当前图源目录为空，请先同步图源仓库'), findsOneWidget);
    expect(find.text('重试'), findsOneWidget);

    final searchField = find.byKey(const ValueKey('directSourceSearch'));
    await tester.enterText(searchField, 'nomatch');
    await tester.pumpAndSettle();
    expect(find.text('没有匹配的图源'), findsOneWidget);
    expect(find.text('重试'), findsNothing);

    await tester.enterText(searchField, '');
    await tester.pumpAndSettle();
    expect(find.text('重试'), findsOneWidget);

    await tester.tap(find.text('重试'));
    await tester.pump();
    expect(controllers.length, 2);
    expect(dialogProgress, findsOneWidget);

    controllers.last.add(const []);
    await tester.pump();
    expect(dialogProgress, findsOneWidget);

    controllers.last.add(const [
      DirectSourceOption(
        identityUrl: 'https://repo.example/recovered.js',
        name: '已恢复图源',
        key: 'recovered',
      ),
    ]);
    await tester.pumpAndSettle();

    expect(dialogProgress, findsNothing);
    expect(find.text('已恢复图源'), findsOneWidget);
    await tester.tap(find.text('取消'));
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('自定义加密 DNS 校验、测试与切回保留', (tester) async {
    tester.view.physicalSize = const Size(1100, 4200);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final seed = AppSettings(
      sourceDirectEnabled: false,
      directSourceUrls: const ['https://repo.example/ehentai.js'],
    );
    await tester.runAsync(() => Config(settings: seed).save());
    final pending = <Completer<Duration>>[];
    final tested = <DirectDnsProvider>[];
    await tester.pumpWidget(
      MaterialApp(
        home: SettingsPage(
          directSourceCatalogStream: () => const Stream.empty(),
          directDnsTester: (p) {
            tested.add(p);
            final c = Completer<Duration>();
            pending.add(c);
            return c.future;
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    await openSection(tester, const ValueKey('settingsNetworkTile'));

    final directSwitch = find.byKey(const ValueKey('sourceDirectSwitch'));
    final dnsChoice = find.byKey(const ValueKey('directDnsChoice'));
    final testBtn = find.byKey(const ValueKey('testDirectDnsButton'));
    final urlField = find.byKey(const ValueKey('directDnsCustomUrl'));
    final ipField = find.byKey(const ValueKey('directDnsBootstrapIps'));
    void clearBar() =>
        ScaffoldMessenger.of(tester.element(find.byType(Scaffold)))
            .clearSnackBars();
    Future<void> reveal(Finder f) async {
      if (f.evaluate().isEmpty) {
        await tester.scrollUntilVisible(
          f,
          300,
          scrollable: find.byType(Scrollable).first,
        );
      }
      await tester.ensureVisible(f);
      await tester.pump();
    }

    Future<void> act(Finder f, [String? text]) async {
      await reveal(f);
      await (text == null ? tester.tap(f) : tester.enterText(f, text));
      await tester.pump();
    }

    Future<void> pickDns(String from, String to) async {
      await reveal(dnsChoice);
      await tester.tap(find.text(from).first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      final option = find.text(to).last;
      await tester.ensureVisible(option);
      await tester.pump();
      await tester.tap(option);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));
      if (pending.isEmpty) {
        await tester.pumpAndSettle();
      } else {
        await tester.pump();
      }
    }

    Future<void> saveUntil(bool Function(AppSettings s) ok) async {
      await tester.tap(find.text('保存'));
      for (var i = 0; i < 60 && !ok(Config.load().settings); i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
      clearBar();
      await tester.pumpAndSettle();
    }

    await reveal(directSwitch);
    await tester.pumpAndSettle();
    expect(testBtn, findsNothing);
    await act(directSwitch);
    await tester.pumpAndSettle();
    expect(testBtn, findsOneWidget);
    expect(tested, isEmpty);
    await pickDns('阿里公共 DNS（默认）', '自定义 DoH');
    await act(urlField, 'https://u:sec@bad.example/dns-query');
    await act(ipField, 'bad-ip');
    expect(find.text('DoH 地址不能包含用户名或密码'), findsOneWidget);
    await act(testBtn);
    expect(tested, isEmpty);
    await tester.tap(find.text('保存'));
    await tester.pumpAndSettle();
    expect(Config.load().settings.sourceDirectEnabled, isFalse);
    clearBar();
    await act(urlField, 'https://doh.example/resolve?ct=1');
    await act(ipField, '223.5.5.5, 2400:3200::1');
    await act(testBtn);
    expect(tested.single.bootstrapIps, ['223.5.5.5', '2400:3200::1']);
    expect(Config.load().settings.sourceDirectEnabled, isFalse);
    pending.removeLast().complete(const Duration(milliseconds: 42));
    await tester.pumpAndSettle();
    expect(find.textContaining('42 ms'), findsOneWidget);
    await saveUntil((s) => s.sourceDirectEnabled && s.directDns.isCustom);
    await act(urlField, 'http://broken');
    await pickDns('自定义 DoH', '腾讯 DNSPod');
    await act(testBtn);
    await pickDns('腾讯 DNSPod', '360 安全 DNS');
    pending.removeLast().completeError(Exception('https://u:p@s.example?k=1'));
    await tester.pump();
    expect(find.byKey(const ValueKey('directDnsTestStatus')), findsNothing);
    await act(testBtn);
    pending.removeLast().completeError(
      Exception('https://u:p@doh.example/dns-query?token=xyz timeout'),
    );
    await tester.pumpAndSettle();
    expect(find.textContaining('timeout'), findsOneWidget);
    expect(find.textContaining('u:p'), findsNothing);
    expect(find.textContaining('xyz'), findsNothing);
    await saveUntil((s) => s.directDns == DirectDnsProvider.dns360);
    expect(
      Config.load().settings.savedCustomDns?.url,
      'https://doh.example/resolve?ct=1',
    );
    await pickDns('360 安全 DNS', '自定义 DoH');
    await act(directSwitch);
    await tester.pumpAndSettle();
    await saveUntil((s) => !s.sourceDirectEnabled);
    expect(
      Config.load().settings.savedCustomDns?.url,
      'https://doh.example/resolve?ct=1',
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏大字号与宽屏下首屏及各子页无溢出且核心控件可见', (tester) async {
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    const cases = [
      (name: 'narrow_large_type', size: Size(360, 640), scale: 1.6),
      (name: 'wide', size: Size(1100, 800), scale: 1.0),
    ];

    for (final (:name, :size, :scale) in cases) {
      tester.view.physicalSize = size;
      tester.view.devicePixelRatio = 1.0;

      await tester.pumpWidget(
        MaterialApp(
          key: ValueKey(name),
          builder: (context, child) => MediaQuery(
            data: MediaQuery.of(
              context,
            ).copyWith(textScaler: TextScaler.linear(scale)),
            child: child!,
          ),
          home: SettingsPage(
            directSourceCatalogStream: () => const Stream.empty(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);

      for (final tileKey in const [
        ValueKey('settingsStorageTile'),
        ValueKey('settingsOutputTile'),
        ValueKey('settingsTagDbTile'),
        ValueKey('settingsNetworkTile'),
        ValueKey('settingsDiagnosticsTile'),
      ]) {
        await openSection(tester, tileKey);
        expect(tester.takeException(), isNull);
        await tester.tap(find.byType(BackButton));
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      }
    }
  });
}
