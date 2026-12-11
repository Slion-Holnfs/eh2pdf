import 'dart:io';
import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:eh2pdf_app/workers/coordinator_host.dart';

import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/state.dart';
import 'package:eh2pdf_app/ui/gallery_download_controls.dart';
import 'package:eh2pdf_app/ui/home_page.dart';
import 'package:eh2pdf_app/ui/page_order_page.dart';
import 'package:eh2pdf_app/ui/preview_sheet.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

Map<String, dynamic> _taskJson({
  required String id,
  required String title,
  required String state,
  required String stage,
  required DateTime createdAt,
  int pageDone = 0,
  int pageTotal = 20,
  double? frac,
  String? progressText,
  String? message,
  String? outputPath,
}) => <String, dynamic>{
  'id': id,
  'url': 'https://e-hentai.org/g/${id.hashCode.abs() + 1}/0123456789/',
  'options': const ConvertOptions().toJson(),
  'state': state,
  'stage': stage,
  'title': title,
  'page_done': pageDone,
  'page_total': pageTotal,
  'frac': frac,
  'progress_text': progressText,
  'message': message,
  'output_path': outputPath,
  'created_at': createdAt.toIso8601String(),
  'updated_at': createdAt.toIso8601String(),
};

class _RebuildCounter {
  _RebuildCounter(this.trackedTaskIds);

  final Set<String> trackedTaskIds;
  int totalDirtyWidgets = 0;
  int homePage = 0;
  int customScrollView = 0;
  int queueBodySliver = 0;
  int galleryControls = 0;
  int previewSheet = 0;
  int listView = 0;
  final Map<String, int> cards = <String, int>{};

  RebuildDirtyWidgetCallback? _previous;

  void attach() {
    _previous = debugOnRebuildDirtyWidget;
    debugOnRebuildDirtyWidget = (Element element, bool builtOnce) {
      totalDirtyWidgets++;
      final widget = element.widget;
      if (widget is HomePage) {
        homePage++;
      } else if (widget is CustomScrollView) {
        customScrollView++;
      } else if (widget.runtimeType.toString() == '_TaskQueueBodySliver') {
        queueBodySliver++;
      } else if (widget is GalleryDownloadControls) {
        galleryControls++;
      } else if (widget is PreviewSheet) {
        previewSheet++;
      } else if (widget is ListView) {
        listView++;
      }
      final key = widget.key;
      if (key is ValueKey<String> && trackedTaskIds.contains(key.value)) {
        cards[key.value] = (cards[key.value] ?? 0) + 1;
      }
      _previous?.call(element, builtOnce);
    };
  }

  void detach() {
    debugOnRebuildDirtyWidget = _previous;
    _previous = null;
  }

  int cardCount(String id) => cards[id] ?? 0;
}

void main() {
  final suiteDirectory = Config.dirOverride;
  late Directory temp;

  setUp(() async {
    temp = Directory.systemTemp.createTempSync('eh2pdf_rebuild_test_');
    Config.dirOverride = temp.path;
    AppState.instance.homeSettings = const HomeSettings();
    AppState.instance.resetForTesting(ready: true);
    await VeneraLibrary.instance.setRepositories([]);
  });

  tearDown(() {
    AppState.instance.resetForTesting();
    Config.dirOverride = suiteDirectory;
    if (temp.existsSync()) temp.deleteSync(recursive: true);
  });

  testWidgets(
    'in-place task progress notifications only rebuild the active task card',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1400, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final base = DateTime.utc(2026, 1, 1, 12);
      const activeId = 'task-active';
      const unrelatedIds = <String>[
        'task-done',
        'task-paused',
        'task-failed',
        'task-queued',
      ];
      AppState.instance.handleEventForTesting({
        'type': 'snapshot',
        'tasks': [
          _taskJson(
            id: activeId,
            title: 'Active Task',
            state: 'running',
            stage: 'downloading',
            createdAt: base.add(const Duration(seconds: 5)),
            pageDone: 0,
            pageTotal: 20,
            progressText: '下载中 0 / 20',
          ),
          _taskJson(
            id: 'task-done',
            title: 'Done Task',
            state: 'done',
            stage: 'done',
            createdAt: base.add(const Duration(seconds: 4)),
            outputPath: '${temp.path}/done.pdf',
          ),
          _taskJson(
            id: 'task-paused',
            title: 'Paused Task',
            state: 'paused',
            stage: 'paused',
            createdAt: base.add(const Duration(seconds: 3)),
            pageDone: 4,
            pageTotal: 20,
          ),
          _taskJson(
            id: 'task-failed',
            title: 'Failed Task',
            state: 'failed',
            stage: 'failed',
            createdAt: base.add(const Duration(seconds: 2)),
          ),
          _taskJson(
            id: 'task-queued',
            title: 'Queued Task',
            state: 'queued',
            stage: 'queued',
            createdAt: base.add(const Duration(seconds: 1)),
          ),
        ],
      });

      await tester.pumpWidget(const MaterialApp(home: HomePage()));
      await tester.pumpAndSettle();

      for (final id in [activeId, ...unrelatedIds]) {
        expect(find.byKey(ValueKey(id)), findsOneWidget);
      }

      final counter = _RebuildCounter({activeId, ...unrelatedIds})..attach();
      addTearDown(counter.detach);

      for (var i = 1; i <= 10; i++) {
        AppState.instance.handleEventForTesting({
          'type': 'task',
          'task_id': activeId,
          'data': {
            'task': _taskJson(
              id: activeId,
              title: 'Active Task',
              state: 'running',
              stage: 'downloading',
              createdAt: base.add(const Duration(seconds: 5)),
              pageDone: i,
              pageTotal: 20,
              frac: i / 20,
              progressText: '下载中 $i / 20',
            ),
          },
        });
        await tester.pump();
      }

      expect(find.text('下载中 10 / 20'), findsOneWidget);
      expect(find.text('50%'), findsOneWidget);
      expect(counter.homePage, 0);
      expect(counter.customScrollView, 0);
      expect(counter.queueBodySliver, 0);
      expect(counter.cardCount(activeId), 10);
      for (final id in unrelatedIds) {
        expect(counter.cardCount(id), 0, reason: '$id should not rebuild');
      }
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'in-place stage change updates selection bar and card action buttons without unrelated rebuilds',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1400, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final base = DateTime.utc(2026, 1, 1, 12);
      const activeId = 'task-stage';
      const otherId = 'task-other';
      AppState.instance.handleEventForTesting({
        'type': 'snapshot',
        'tasks': [
          _taskJson(
            id: activeId,
            title: 'Stage Task',
            state: 'running',
            stage: 'downloading',
            createdAt: base.add(const Duration(seconds: 2)),
            pageDone: 2,
            pageTotal: 10,
          ),
          _taskJson(
            id: otherId,
            title: 'Other Task',
            state: 'done',
            stage: 'done',
            createdAt: base.add(const Duration(seconds: 1)),
            outputPath: '${temp.path}/other.pdf',
          ),
        ],
      });

      await tester.pumpWidget(const MaterialApp(home: HomePage()));
      await tester.pumpAndSettle();

      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey(activeId)),
          matching: find.byType(Checkbox),
        ),
      );
      await tester.pump();

      final batchPauseFinder = find.ancestor(
        of: find.byTooltip('批量暂停'),
        matching: find.byType(IconButton),
      );
      expect(tester.widget<IconButton>(batchPauseFinder).onPressed, isNotNull);

      final counter = _RebuildCounter({activeId, otherId})..attach();
      addTearDown(counter.detach);

      AppState.instance.handleEventForTesting({
        'type': 'task',
        'task_id': activeId,
        'data': {
          'task': _taskJson(
            id: activeId,
            title: 'Stage Task',
            state: 'running',
            stage: 'building',
            createdAt: base.add(const Duration(seconds: 2)),
            pageDone: 3,
            pageTotal: 10,
            frac: 0.3,
            progressText: '正在转换 PDF：30%（3 / 10）',
          ),
        },
      });
      await tester.pump();

      expect(tester.widget<IconButton>(batchPauseFinder).onPressed, isNull);
      expect(find.text('合成中'), findsOneWidget);
      expect(find.text('正在转换 PDF：30%（3 / 10）'), findsOneWidget);
      expect(counter.homePage, 0);
      expect(counter.customScrollView, 0);
      expect(counter.queueBodySliver, 0);
      expect(counter.cardCount(activeId), 1);
      expect(counter.cardCount(otherId), 0);

      await tester.tap(find.text('清除选择'));
      await tester.pump();
      expect(find.byTooltip('暂停'), findsNothing);

      AppState.instance.handleEventForTesting({
        'type': 'task',
        'task_id': activeId,
        'data': {
          'task': _taskJson(
            id: activeId,
            title: 'Stage Task',
            state: 'awaitingConfirm',
            stage: 'review_pages',
            createdAt: base.add(const Duration(seconds: 2)),
            pageTotal: 10,
          ),
        },
      });
      await tester.pump();
      expect(find.text('校对顺序'), findsOneWidget);

      AppState.instance.handleEventForTesting({
        'type': 'task',
        'task_id': activeId,
        'data': {
          'task': _taskJson(
            id: activeId,
            title: 'Stage Task',
            state: 'awaitingConfirm',
            stage: 'pdf_password',
            createdAt: base.add(const Duration(seconds: 2)),
            pageTotal: 10,
          ),
        },
      });
      await tester.pump();
      expect(find.text('设置 PDF 密码'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'structural changes update queue counts, order, filter results, and selection pruning',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 1100));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final base = DateTime.utc(2026, 1, 1, 12);
      AppState.instance.handleEventForTesting({
        'type': 'snapshot',
        'tasks': [
          _taskJson(
            id: 't-old',
            title: 'Old Done',
            state: 'done',
            stage: 'done',
            createdAt: base.add(const Duration(seconds: 1)),
            outputPath: '${temp.path}/old.pdf',
          ),
          _taskJson(
            id: 't-mid',
            title: 'Mid Running',
            state: 'running',
            stage: 'downloading',
            createdAt: base.add(const Duration(seconds: 2)),
          ),
        ],
      });

      await tester.pumpWidget(const MaterialApp(home: HomePage()));
      await tester.pumpAndSettle();

      expect(find.text('队列 2'), findsOneWidget);
      expect(find.text('进行 1 · 完成 1'), findsOneWidget);

      Widget findTaskCard(String id) => tester.widget(
        find.descendant(
          of: find.byKey(ValueKey(id)),
          matching: find.byWidgetPredicate(
            (widget) => widget.runtimeType.toString() == '_TaskCard',
          ),
        ),
      );
      final oldCardBefore = findTaskCard('t-old');
      final midCardBefore = findTaskCard('t-mid');

      final counter = _RebuildCounter({'t-old', 't-mid', 't-new'})..attach();
      addTearDown(counter.detach);

      AppState.instance.handleEventForTesting({
        'type': 'task',
        'task_id': 't-new',
        'data': {
          'task': _taskJson(
            id: 't-new',
            title: 'New Paused',
            state: 'paused',
            stage: 'paused',
            createdAt: base.add(const Duration(seconds: 3)),
          ),
        },
      });
      await tester.pump();

      expect(find.text('队列 3'), findsOneWidget);
      expect(find.text('进行 1 · 完成 1 · 暂停 1'), findsOneWidget);
      expect(
        tester.getTopLeft(find.byKey(const ValueKey('t-new'))).dy,
        lessThan(tester.getTopLeft(find.byKey(const ValueKey('t-mid'))).dy),
      );
      expect(counter.homePage, 0);
      expect(findTaskCard('t-old'), same(oldCardBefore));
      expect(findTaskCard('t-mid'), same(midCardBefore));

      await tester.ensureVisible(find.text('已完成 (1)'));
      await tester.tap(find.text('已完成 (1)'));
      await tester.pump();
      expect(find.byKey(const ValueKey('t-old')), findsOneWidget);
      expect(find.byKey(const ValueKey('t-mid')), findsNothing);

      AppState.instance.handleEventForTesting({
        'type': 'done',
        'task_id': 't-mid',
        'data': {
          'task': _taskJson(
            id: 't-mid',
            title: 'Mid Running',
            state: 'done',
            stage: 'done',
            createdAt: base.add(const Duration(seconds: 2)),
            outputPath: '${temp.path}/mid.pdf',
          ),
        },
      });
      await tester.pump();
      expect(find.text('已完成 (2)'), findsOneWidget);
      expect(find.byKey(const ValueKey('t-mid')), findsOneWidget);

      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('t-old')),
          matching: find.byType(Checkbox),
        ),
      );
      await tester.pump();
      expect(find.text('已选 1 项'), findsOneWidget);

      AppState.instance.handleEventForTesting({
        'type': 'removed',
        'task_id': 't-old',
        'data': {'task_id': 't-old'},
      });
      await tester.pump();
      expect(find.text('队列 2'), findsOneWidget);
      expect(find.byKey(const ValueKey('t-old')), findsNothing);
      expect(find.text('已选 1 项'), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'covered home page pauses task rebuilds until resumed and download controls ignore task ticks',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(1400, 900));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final base = DateTime.utc(2026, 1, 1, 12);
      const activeId = 'task-bg';
      const official = VeneraSource(
        'ehentai',
        'ehentai',
        '1',
        officialGalleryScript,
      );

      AppState.instance.handleEventForTesting({
        'type': 'snapshot',
        'tasks': [
          _taskJson(
            id: activeId,
            title: 'Background Task',
            state: 'running',
            stage: 'downloading',
            createdAt: base,
            pageDone: 1,
            pageTotal: 10,
            progressText: '下载 1 / 10',
          ),
        ],
      });

      await tester.pumpWidget(const MaterialApp(home: HomePage()));
      await tester.pumpAndSettle();

      final navigator = Navigator.of(tester.element(find.byType(HomePage)));
      navigator.push<void>(
        MaterialPageRoute<void>(
          builder: (_) => const Scaffold(
            body: SingleChildScrollView(
              child: GalleryDownloadControls(source: official),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final counter = _RebuildCounter({activeId})..attach();
      addTearDown(counter.detach);

      for (var i = 2; i <= 6; i++) {
        AppState.instance.handleEventForTesting({
          'type': 'task',
          'task_id': activeId,
          'data': {
            'task': _taskJson(
              id: activeId,
              title: 'Background Task',
              state: 'running',
              stage: 'downloading',
              createdAt: base,
              pageDone: i,
              pageTotal: 10,
              frac: i / 10,
              progressText: '下载 $i / 10',
            ),
          },
        });
        await tester.pump();
      }

      expect(counter.homePage, 0);
      expect(counter.customScrollView, 0);
      expect(counter.queueBodySliver, 0);
      expect(counter.cardCount(activeId), 0);
      expect(counter.galleryControls, 0);

      AppState.instance.updateHomeSettings(
        AppState.instance.homeSettings.copyWith(mode: 'archive'),
      );
      await tester.pump();
      expect(counter.galleryControls, 1);
      expect(
        find.byKey(const ValueKey('archiveConcurrencyToggle')),
        findsOneWidget,
      );

      navigator.pop();
      await tester.pumpAndSettle();

      expect(find.text('下载 6 / 10'), findsOneWidget);
      expect(find.text('60%'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'PreviewSheet does not rebuild list while dragging sheet and updates on its own preview event',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));

      final task =
          ConvertTask(
              id: 'eh-preview',
              url: 'https://e-hentai.org/g/12345/abcdef1234/',
              options: const ConvertOptions(),
            )
            ..state = TaskState.awaitingConfirm
            ..stage = 'preview';

      AppState.instance.handleEventForTesting({
        'type': 'preview',
        'task_id': task.id,
        'data': {
          'preview': {
            'title': 'Initial Preview Title',
            'category': 'Doujinshi',
            'filecount': 24,
            'posted': 1700000000,
            'tags': [
              {'raw': 'artist:demo', 'display': 'demo'},
              {'raw': 'language:chinese', 'display': 'chinese'},
            ],
          },
        },
      });

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Align(
              alignment: Alignment.bottomCenter,
              child: PreviewSheet(task: task),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(find.text('Initial Preview Title'), findsOneWidget);
      final listFinder = find.byType(ListView);
      final heightBefore = tester.getSize(listFinder).height;

      final counter = _RebuildCounter(const <String>{})..attach();
      addTearDown(counter.detach);

      final gesture = await tester.startGesture(tester.getCenter(listFinder));
      for (var step = 0; step < 10; step++) {
        await gesture.moveBy(const Offset(0, -24));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await gesture.up();
      await tester.pumpAndSettle();

      final heightAfter = tester.getSize(listFinder).height;
      expect(heightAfter, greaterThan(heightBefore));
      expect(counter.listView, 0);
      expect(counter.previewSheet, 0);

      AppState.instance.handleEventForTesting({
        'type': 'task',
        'task_id': 'unrelated-task',
        'data': {
          'task': _taskJson(
            id: 'unrelated-task',
            title: 'Unrelated',
            state: 'running',
            stage: 'downloading',
            createdAt: DateTime.utc(2026, 1, 1),
            pageDone: 5,
            pageTotal: 10,
          ),
        },
      });
      await tester.pump();
      expect(counter.listView, 0);
      expect(counter.previewSheet, 0);

      AppState.instance.handleEventForTesting({
        'type': 'preview',
        'task_id': task.id,
        'data': {
          'preview': {
            'title': 'Updated Preview Title',
            'category': 'Doujinshi',
            'filecount': 24,
            'posted': 1700000000,
            'tags': [
              {'raw': 'artist:demo', 'display': 'demo'},
            ],
          },
        },
      });
      await tester.pump();
      expect(find.text('Updated Preview Title'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'opening PreviewSheet or PageOrderPage from task card does not restore prior input focus or jump scroll on Android',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(420, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      const official = VeneraSource(
        'ehentai',
        'ehentai',
        '1',
        officialGalleryScript,
      );
      final sdk = Platform.environment['EH2PDF_VENERA_TEST_SDK']!;
      final scripts = Directory('${Config.dataDirPath}/venera/scripts')
        ..createSync(recursive: true);
      File cached(String url, String version) => File(
        '${scripts.path}/${sha256.convert(utf8.encode(jsonEncode([url, version])))}',
      );
      const sdkUrl =
          'https://raw.githubusercontent.com/venera-app/venera-prime/a5545b17d6a7f4c18f0d612239b56de624cd5738/assets/init.js';
      File(sdk).copySync(cached(sdkUrl, '2.8.1').path);
      cached(veneraStorageUrl(officialGalleryScript), '1').writeAsStringSync(
        "class Source extends ComicSource { key='ehentai'; }",
      );
      await VeneraLibrary.instance.rememberSource(official);

      final base = DateTime.utc(2026, 1, 1, 12);
      const previewId = 'task-preview-focus';
      final host = CoordinatorHost.instance;
      addTearDown(host.shutdown);
      final orderRow = (await tester.runAsync(() async {
        final album = Directory('${temp.path}/fixture-album')..createSync();
        File('${album.path}/1.png').writeAsBytesSync(
          base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAACgAAABGCAIAAAAxYkEQAAAAP0lEQVR4nO3NQQEAQAQAsHMhZFJE/wpieNgKLLLrbfgrq1gsFovFYrFYLBaLxWKxWCwWi8VisVgsFovF4jPxAGEiAU+3m7giAAAAAElFTkSuQmCC',
          ),
        );
        await host.start();
        final waiting = host.events
            .firstWhere(
              (event) =>
                  event['type'] == 'task' &&
                  event['data']?['task']?['stage'] == 'review_pages',
            )
            .timeout(const Duration(seconds: 15));
        host.submitFolder(
          album.path,
          ConvertOptions(cover: false, outputDir: '${temp.path}/output'),
        );
        final event = await waiting;
        return Map<String, dynamic>.from(event['data']['task'] as Map);
      }))!;
      final orderId = orderRow['id'] as String;
      final finished = host.events.firstWhere(
        (event) => event['type'] == 'done' && event['task_id'] == orderId,
      );
      Map<String, dynamic> task(
        String id,
        String state,
        String stage,
        int sec, {
        int pages = 20,
        String? out,
      }) => _taskJson(
        id: id,
        title: id,
        state: state,
        stage: stage,
        createdAt: base.add(Duration(seconds: sec)),
        pageTotal: pages,
        outputPath: out,
      );
      AppState.instance.handleEventForTesting({
        'type': 'snapshot',
        'tasks': [
          for (var i = 4; i >= 1; i--)
            task(
              'task-top-$i',
              'done',
              'done',
              10 + i,
              out: '${temp.path}/top_$i.pdf',
            ),
          task(previewId, 'awaitingConfirm', 'preview', 4, pages: 18),
          {
            ...orderRow,
            'created_at': base
                .add(const Duration(seconds: 3))
                .toIso8601String(),
          },
          for (var i = 2; i >= 1; i--)
            task(
              'task-bottom-$i',
              'done',
              'done',
              i,
              out: '${temp.path}/bottom_$i.pdf',
            ),
        ],
      });
      AppState.instance.handleEventForTesting({
        'type': 'preview',
        'task_id': previewId,
        'data': {
          'preview': {
            'title': 'Focus Regression Preview',
            'category': 'Doujinshi',
            'filecount': 18,
            'posted': 1700000000,
            'tags': [
              {'raw': 'artist:demo', 'display': 'demo'},
            ],
          },
        },
      });

      await tester.pumpWidget(const MaterialApp(home: HomePage()));
      await tester.pumpAndSettle();
      final recentSource = find.byKey(
        ValueKey('recentSource:${official.key}:${official.identityUrl}'),
      );
      await tester.ensureVisible(recentSource);
      await tester.pump();
      await tester.tap(recentSource);
      final inputFinder = find.byKey(const ValueKey('galleryUrlInput'));
      for (var i = 0; i < 180 && inputFinder.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();
      final editableFinder = find.descendant(
        of: inputFinder,
        matching: find.byType(EditableText),
      );
      final inputFocus = tester.widget<EditableText>(editableFinder).focusNode;
      final scrollController = tester
          .widget<CustomScrollView>(find.byType(CustomScrollView))
          .controller!;
      final listScrollable = find.byWidgetPredicate(
        (w) => w is Scrollable && w.controller == scrollController,
      );

      Future<void> focusInput({String? text, bool hideIme = false}) async {
        scrollController.jumpTo(0);
        await tester.pumpAndSettle();
        await tester.ensureVisible(inputFinder);
        await tester.pump();
        await tester.tap(inputFinder);
        await tester.pump();
        if (text != null) {
          await tester.enterText(inputFinder, text);
          await tester.pump();
        }
        expect(inputFocus.hasPrimaryFocus, isTrue);
        expect(tester.testTextInput.isVisible, isTrue);
        if (hideIme) {
          await SystemChannels.textInput.invokeMethod<void>('TextInput.hide');
          await tester.pump();
          expect(inputFocus.hasPrimaryFocus, isTrue);
          expect(tester.testTextInput.isVisible, isFalse);
        }
      }

      final cases = <(String, String, Type, String?, bool, String?)>[
        (
          previewId,
          '预览',
          PreviewSheet,
          null,
          false,
          'https://e-hentai.org/g/12345/abcdef1234/',
        ),
        (previewId, '预览', PreviewSheet, '开始转换', true, null),
        (orderId, '校对顺序', PageOrderPage, null, false, null),
        (orderId, '校对顺序', PageOrderPage, '确认并合成', true, null),
      ];
      for (final (taskId, btnText, routeType, confirmText, hideIme, text)
          in cases) {
        await focusInput(text: text, hideIme: hideIme);
        final inputScope = FocusScope.of(tester.element(inputFinder));
        if (routeType == PageOrderPage && confirmText == null) {
          // A dismissed input can still be the route's remembered child.
          inputScope.unfocus();
          await tester.pump();
        }
        final detached = inputScope.descendants
            .where((node) => node.skipTraversal && node.context == null)
            .toSet();
        final button = find.descendant(
          of: find.byKey(ValueKey(taskId)),
          matching: find.text(btnText),
        );
        await tester.scrollUntilVisible(
          button,
          240.0,
          scrollable: listScrollable,
        );
        if (scrollController.offset <= 150) {
          await tester.drag(listScrollable, const Offset(0, -240));
          await tester.pumpAndSettle();
        }
        await tester.ensureVisible(button);
        await tester.pumpAndSettle();
        final offsetBefore = scrollController.offset;
        expect(offsetBefore, greaterThan(150));
        await tester.tap(button);
        await tester.pumpAndSettle();
        final routeFinder = find.byType(routeType);
        expect(routeFinder, findsOneWidget);
        if (confirmText != null) {
          await tester.tap(
            find.descendant(of: routeFinder, matching: find.text(confirmText)),
          );
          if (routeType == PageOrderPage) {
            await tester.pump();
            for (var i = 0; i < 180 && routeFinder.evaluate().isNotEmpty; i++) {
              await tester.runAsync(
                () => Future<void>.delayed(const Duration(milliseconds: 10)),
              );
              await tester.pump(const Duration(milliseconds: 40));
            }
            await tester.runAsync(
              () => finished.timeout(const Duration(seconds: 15)),
            );
            expect(
              Directory('${temp.path}/output')
                  .listSync()
                  .whereType<File>()
                  .where((f) => f.path.endsWith('.pdf')),
              hasLength(1),
            );
          }
        } else {
          await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
            SystemChannels.navigation.name,
            const JSONMethodCodec().encodeMethodCall(
              const MethodCall('popRoute'),
            ),
            (_) {},
          );
        }
        await tester.pumpAndSettle();
        expect(routeFinder, findsNothing);
        expect(inputFocus.hasFocus, isFalse);
        expect(tester.testTextInput.isVisible, isFalse);
        expect(scrollController.offset, closeTo(offsetBefore, 1.0));
        expect(
          inputScope.descendants.where(
            (node) => node.skipTraversal && node.context == null && !detached.contains(node),
          ),
          isEmpty,
        );
      }

      const updatedUrl = 'https://e-hentai.org/g/67890/fedcba9876/';
      await focusInput(text: updatedUrl);
      expect(
        tester.widget<EditableText>(editableFinder).controller.text,
        updatedUrl,
      );
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.android),
    skip: Platform.environment['EH2PDF_VENERA_TEST_SDK'] == null,
  );
}
