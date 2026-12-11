import 'dart:io';
import 'dart:convert';

import 'package:crypto/crypto.dart';

import 'package:eh2pdf_app/main.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/state.dart';
import 'package:eh2pdf_app/ui/choice_field.dart';
import 'package:eh2pdf_app/ui/gallery_download_controls.dart';
import 'package:eh2pdf_app/ui/source_panel.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final suiteDirectory = Config.dirOverride;
  const reader = VeneraSource(
    'reader',
    'Reader',
    '1',
    'https://reader.test/reader.js',
  );
  late Directory temp;
  setUp(() async {
    temp = Directory.systemTemp.createTempSync('eh2pdf_widget_');
    Config.dirOverride = temp.path;
    AppState.instance.homeSettings = const HomeSettings();
    await VeneraLibrary.instance.setRepositories([]);
    final sdk = Platform.environment['EH2PDF_VENERA_TEST_SDK'];
    if (sdk != null) {
      final scripts = Directory('${Config.dataDirPath}/venera/scripts')
        ..createSync(recursive: true);
      File cached(String url, String version) => File(
        '${scripts.path}/${sha256.convert(utf8.encode(jsonEncode([url, version])))}',
      );
      const sdkUrl =
          'https://raw.githubusercontent.com/venera-app/venera-prime/056a419a504258e6c6352871f9c888b3fd5bc2f4/assets/init.js';
      File(sdk).copySync(cached(sdkUrl, '2.8.1').path);
      cached(veneraStorageUrl(officialGalleryScript), '1').writeAsStringSync(
        "class Source extends ComicSource { key='ehentai'; }",
      );
      cached(
        reader.identityUrl,
        reader.version,
      ).writeAsStringSync("class Source extends ComicSource { key='reader'; }");
    }
  });
  tearDown(() {
    Config.dirOverride = suiteDirectory;
    temp.deleteSync(recursive: true);
  });

  Future<void> tapVisible(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pump();
    await tester.tap(finder);
    // The destination may keep animating while a native worker loads a source.
    for (var frame = 0; frame < 6; frame++) {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 10)),
      );
      await tester.pump(const Duration(milliseconds: 100));
    }
  }

  const official = VeneraSource(
    'ehentai',
    'ehentai',
    '1',
    officialGalleryScript,
  );
  final recentEh = ValueKey('recentSource:ehentai:${official.identityUrl}');

  testWidgets(
    'conversion confirmation stays in shared export settings and applies to new tasks',
    (tester) async {
      await VeneraLibrary.instance.rememberSource(reader);
      await VeneraLibrary.instance.rememberSource(official);
      await tester.pumpWidget(const Eh2pdfApp());
      await tester.pumpAndSettle();
      final chip = find.widgetWithText(FilterChip, '转换前确认');
      void expectConfirmation(bool enabled) {
        expect(chip, findsOneWidget);
        expect(
          find.descendant(
            of: find.widgetWithText(Card, '导出设置'),
            matching: chip,
          ),
          findsOneWidget,
        );
        expect(tester.widget<FilterChip>(chip).selected, enabled);
        expect(HomeSettings.load().toOptions().requireConfirm, enabled);
      }

      expectConfirmation(true);
      await tapVisible(tester, chip);
      expectConfirmation(false);
      for (final source in [reader, official]) {
        await tapVisible(
          tester,
          find.byKey(
            ValueKey('recentSource:${source.key}:${source.identityUrl}'),
          ),
        );
        expect(
          tester
              .widget<SourcePanel>(find.byType(SourcePanel))
              .source
              .identityUrl,
          source.identityUrl,
        );
        expectConfirmation(false);
        await tapVisible(
          tester,
          find.byKey(const ValueKey('clearWorkspaceSourceButton')),
        );
      }
      await tapVisible(tester, chip);
      expectConfirmation(true);
      expect(AppState.instance.homeSettings.toOptions().reviewPages, isTrue);
    },
  );

  testWidgets(
    'the picker lists only enabled catalog entries, including one official gallery source',
    (tester) async {
      await VeneraLibrary.instance.setRepositories([defaultVeneraIndex]);
      final dir = Directory('${Config.dataDirPath}/venera/indexes')
        ..createSync(recursive: true);
      File(
        '${dir.path}/${sha256.convert(utf8.encode(veneraStorageUrl(defaultVeneraIndex)))}',
      ).writeAsStringSync(
        jsonEncode([
          {
            'key': 'ehentai',
            'name': 'ehentai',
            'version': '1',
            'fileName': 'ehentai.js',
          },
        ]),
      );
      await tester.pumpWidget(const Eh2pdfApp());
      await tester.pumpAndSettle();
      await tapVisible(
        tester,
        find.byKey(const ValueKey('pickWorkspaceSourceButton')),
      );
      expect(find.text('ehentai'), findsOneWidget);
      expect(find.byKey(const ValueKey('native')), findsNothing);
      await tapVisible(tester, find.text('ehentai'));
      final done = find.text('确定');
      if (done.evaluate().isNotEmpty) await tapVisible(tester, done);
      expect(find.byType(SourcePanel), findsOneWidget);
      expect(VeneraLibrary.instance.recentSources().single.isEhGallery, isTrue);
    },
  );

  for (final size in [
    const Size(360, 800),
    const Size(800, 480),
    const Size(1400, 900),
    const Size(2400, 1000),
  ]) {
    testWidgets('source-neutral workspace at $size', (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(const Eh2pdfApp());
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('pickWorkspaceSourceButton')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('pickLocalFolderButton')),
        findsOneWidget,
      );
      expect(find.text('本地文件夹'), findsOneWidget);
      expect(find.byKey(const ValueKey('recentSourcesRow')), findsNothing);
      expect(
        find.byKey(const ValueKey('restoreLastSourceButton')),
        findsNothing,
      );
      expect(find.text('最近使用'), findsNothing);
      expect(find.text('E-Hentai / ExHentai'), findsNothing);
      expect(find.byKey(const ValueKey('galleryUrlInput')), findsNothing);
      expect(find.byKey(const ValueKey('ehKeysButton')), findsNothing);
      expect(find.text('导出 CBZ'), findsOneWidget);
      final infoPage = find.widgetWithText(FilterChip, '添加作品信息页');
      expect(tester.widget<FilterChip>(infoPage).tooltip, contains('PDF 正文'));
      if (size.width >= 1200) {
        expect(find.byType(NavigationRail), findsOneWidget);
        expect(find.text('任务队列'), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'compact recent sources stay empty initially, persist across return and restart, and refresh on picker cancel',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(const Eh2pdfApp());
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('recentSourcesRow')), findsNothing);
      expect(find.byKey(recentEh), findsNothing);

      await tapVisible(
        tester,
        find.byKey(const ValueKey('pickWorkspaceSourceButton')),
      );
      await VeneraLibrary.instance.rememberSource(official);
      expect(find.text('取消'), findsNothing);
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('recentSourcesRow')), findsOneWidget);
      expect(
        tester
            .widget<SingleChildScrollView>(
              find.byKey(const ValueKey('recentSourcesRow')),
            )
            .scrollDirection,
        Axis.horizontal,
      );
      expect(find.byKey(recentEh), findsOneWidget);

      await tapVisible(tester, find.byKey(recentEh));
      expect(find.byType(SourcePanel), findsOneWidget);

      await tapVisible(
        tester,
        find.byKey(const ValueKey('clearWorkspaceSourceButton')),
      );
      expect(find.byKey(const ValueKey('galleryUrlInput')), findsNothing);
      expect(find.byKey(const ValueKey('recentSourcesRow')), findsOneWidget);
      expect(find.byKey(recentEh), findsOneWidget);
      expect(
        find.byKey(const ValueKey('restoreLastSourceButton')),
        findsNothing,
      );

      await tester.pumpWidget(const SizedBox.shrink());
      await tester.pumpAndSettle();
      await tester.pumpWidget(const Eh2pdfApp());
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('recentSourcesRow')), findsOneWidget);
      final recentRow = tester.widget<Row>(
        find.byKey(const ValueKey('recentSourcesList')),
      );
      expect(recentRow.children.first.key, recentEh);
      expect(
        VeneraLibrary.instance.recentSources().first.scriptUrl,
        officialGalleryScript,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('recent sources keep distinct scripts with the same key', (
    tester,
  ) async {
    const first = VeneraSource(
      'reader',
      'Reader A',
      '1',
      'https://a.test/reader.js',
    );
    const second = VeneraSource(
      'reader',
      'Reader B',
      '1',
      'https://b.test/reader.js',
    );
    await VeneraLibrary.instance.rememberSource(first);
    await VeneraLibrary.instance.rememberSource(official);
    await VeneraLibrary.instance.rememberSource(second);
    await tester.pumpWidget(const Eh2pdfApp());
    await tester.pumpAndSettle();
    final recent = find.byKey(const ValueKey('recentSourcesList'));
    final names = tester
        .widgetList<Text>(
          find.descendant(of: recent, matching: find.byType(Text)),
        )
        .map((item) => item.data);
    expect(names, ['Reader B', 'ehentai', 'Reader A']);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'official provider retains direct and archive sizes, key pool and thread controls',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        const MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: GalleryDownloadControls(source: official),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final input = find.byKey(const ValueKey('galleryUrlInput'));
      final submit = find.byKey(const ValueKey('submitDownloadButton'));
      await tester.ensureVisible(input);
      await tester.enterText(input, '21/0123456789');
      await tester.pump();
      expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);

      expect(find.text('自动'), findsNothing);
      await tapVisible(tester, find.text('直下'));
      expect(AppState.instance.homeSettings.toOptions().mode, 'direct');
      expect(
        find.byKey(const ValueKey('archiveConcurrencyToggle')),
        findsNothing,
      );
      await tapVisible(tester, find.text('原图'));
      expect(AppState.instance.homeSettings.imageSize, 'original');

      await tapVisible(tester, find.text('归档'));
      expect(AppState.instance.homeSettings.toOptions().mode, 'archive');
      expect(find.text('自动'), findsNothing);
      expect(
        find.byKey(const ValueKey('archiveConcurrencyToggle')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('archiveConcurrencySlider')),
        findsNothing,
      );

      final initialConcurrency = Config.load().settings.archiveConcurrency;
      expect(find.text('$initialConcurrency 线程'), findsOneWidget);
      await tapVisible(
        tester,
        find.byKey(const ValueKey('archiveConcurrencyToggle')),
      );
      expect(
        find.byKey(const ValueKey('archiveConcurrencySlider')),
        findsOneWidget,
      );
      final expectedConcurrency = initialConcurrency < 16
          ? initialConcurrency + 1
          : initialConcurrency - 1;
      final adjustConcurrency = find.byKey(
        ValueKey(
          initialConcurrency < 16
              ? 'archiveConcurrencyIncrement'
              : 'archiveConcurrencyDecrement',
        ),
      );
      await tester.ensureVisible(adjustConcurrency);
      await tester.runAsync(() async {
        await tester.tap(adjustConcurrency);
        final deadline = DateTime.now().add(const Duration(seconds: 5));
        while (Config.load().settings.archiveConcurrency !=
                expectedConcurrency &&
            DateTime.now().isBefore(deadline)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      });
      await tester.pumpAndSettle();
      expect(Config.load().settings.archiveConcurrency, expectedConcurrency);
      expect(find.text('$expectedConcurrency 线程'), findsOneWidget);
      await tapVisible(
        tester,
        find.byKey(const ValueKey('archiveConcurrencyToggle')),
      );
      expect(
        find.byKey(const ValueKey('archiveConcurrencySlider')),
        findsNothing,
      );

      await tapVisible(tester, find.text('AAH 节点'));
      final sizeMenu = find.byWidgetPredicate(
        (w) =>
            w is ChoiceField<String> &&
            w.key is ValueKey<(String, String, String)> &&
            (w.key! as ValueKey<(String, String, String)>).value.$1 ==
                'eh_dltype',
      );
      await tapVisible(tester, sizeMenu);
      await tapVisible(tester, find.text('重采样归档').last);
      expect(AppState.instance.homeSettings.toOptions().source, 'aah');
      expect(AppState.instance.homeSettings.toOptions().dltype, 'res');
      await tapVisible(tester, find.text('官方'));
      expect(AppState.instance.homeSettings.toOptions().source, 'official');
      expect(find.text('转换前确认'), findsNothing);
      expect(find.byKey(const ValueKey('ehKeysButton')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  for (final (size, scale) in [
    (const Size(320, 720), 1.0),
    (const Size(360, 800), 1.0),
    (const Size(360, 800), 1.3),
  ]) {
    testWidgets(
      'active source merges into one unified card without overflow at $size (scale $scale)',
      (tester) async {
        await tester.binding.setSurfaceSize(size);
        addTearDown(() => tester.binding.setSurfaceSize(null));
        await VeneraLibrary.instance.rememberSource(official);
        await tester.pumpWidget(
          MediaQuery(
            data: MediaQueryData(
              size: size,
              textScaler: TextScaler.linear(scale),
            ),
            child: const Eh2pdfApp(),
          ),
        );
        await tester.pumpAndSettle();

        await tapVisible(tester, find.byKey(recentEh));
        final panel = tester.widget<SourcePanel>(find.byType(SourcePanel));
        expect(panel.embedded, isTrue);
        expect(
          find.byKey(const ValueKey('pickWorkspaceSourceButton')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('pickLocalFolderButton')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('clearWorkspaceSourceButton')),
          findsOneWidget,
        );

        // Unified card header keeps switch, local folder, and close actions aligned in one row.
        final switchCenterY = tester
            .getCenter(find.byKey(const ValueKey('pickWorkspaceSourceButton')))
            .dy;
        final folderCenterY = tester
            .getCenter(find.byKey(const ValueKey('pickLocalFolderButton')))
            .dy;
        final closeCenterY = tester
            .getCenter(find.byKey(const ValueKey('clearWorkspaceSourceButton')))
            .dy;
        expect((switchCenterY - folderCenterY).abs(), lessThan(4));
        expect((switchCenterY - closeCenterY).abs(), lessThan(4));

        // Shared output card stays concise with all 4 toggle chips accessible.
        final outputCard = find.widgetWithText(Card, '导出设置');
        expect(outputCard, findsOneWidget);
        expect(
          find.descendant(of: outputCard, matching: find.byType(FilterChip)),
          findsNWidgets(4),
        );
        expect(tester.takeException(), isNull);
      },
    );
  }
}
