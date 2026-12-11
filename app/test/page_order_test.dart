import 'dart:io';

import 'package:eh2pdf_app/ui/page_order_page.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;

void main() {
  testWidgets(
    'manual order, full-size preview and reset share the same page sequence',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('page-previews-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final bytes = img.encodePng(img.Image(width: 20, height: 30));
      final paths = [
        for (final name in ['first', 'second'])
          (File('${tmp.path}/$name.png')..writeAsBytesSync(bytes)).path,
      ];
      final task = ConvertTask.fromJson({
        'id': 'review',
        'url': tmp.uri.toString(),
        'local_folder': tmp.path,
        'stage': 'review_pages',
        'state': 'awaitingConfirm',
        'page_files': paths,
      });
      await tester.binding.setSurfaceSize(const Size(380, 820));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(MaterialApp(home: PageOrderPage(task: task)));
      final first = find.text('first.png'), second = find.text('second.png');
      final from = tester.getCenter(first).dy, to = tester.getCenter(second).dy;
      await tester.tap(find.byTooltip('下移').first);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 65));
      final inFlight = tester.getCenter(first).dy;
      expect(inFlight, greaterThan(from));
      expect(inFlight, lessThan(to));
      expect(tester.getCenter(second).dy, inExclusiveRange(from, to));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('second.png')).dy,
        lessThan(tester.getTopLeft(find.text('first.png')).dy),
      );
      await tester.tap(find.byTooltip('查看大图').first);
      await tester.pumpAndSettle();
      expect(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.text('second.png'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('下一页'));
      await tester.pump();
      expect(
        find.descendant(
          of: find.byType(Dialog),
          matching: find.text('first.png'),
        ),
        findsOneWidget,
      );
      await tester.tap(find.byTooltip('关闭'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('恢复初始顺序'));
      await tester.pumpAndSettle();
      expect(
        tester.getTopLeft(find.text('first.png')).dy,
        lessThan(tester.getTopLeft(find.text('second.png')).dy),
      );
      expect(task.reviewPages, paths);
      final handle = tester.getCenter(find.byTooltip('拖动重排').first);
      final drag = await tester.startGesture(handle);
      await drag.moveBy(const Offset(0, 28));
      await tester.pumpAndSettle();
      // An elevated opaque outer Material also paints the card's 8px bottom margin.
      final raised = find.byWidgetPredicate(
        (w) => w is Material && w.elevation > 0 && w.type == MaterialType.card,
      );
      expect(raised, findsWidgets);
      final floating = tester
          .widgetList<Material>(raised)
          .where((w) => w.elevation > 3);
      expect(floating, hasLength(1));
      expect(
        find.ancestor(
          of: find.byWidget(floating.single),
          matching: find.byWidgetPredicate(
            (w) =>
                w is Material && w.elevation > 0 && w.type != MaterialType.card,
          ),
        ),
        findsNothing,
      );
      for (var step = 0; step < 6; step++) {
        await drag.moveBy(Offset(0, (to - from) / 3));
        await tester.pump(const Duration(milliseconds: 50));
      }
      await drag.up();
      await tester.pumpAndSettle();
      expect(tester.getCenter(second).dy, lessThan(tester.getCenter(first).dy));
      expect(tester.takeException(), isNull);

      await tester.pumpWidget(
        MaterialApp(
          builder: (ctx, child) => MediaQuery(
            data: MediaQuery.of(ctx).copyWith(disableAnimations: true),
            child: child!,
          ),
          home: PageOrderPage(task: task),
        ),
      );
      await tester.pumpAndSettle();
      final currentTop =
          tester.getCenter(first).dy < tester.getCenter(second).dy
          ? first
          : second;
      final other = currentTop == first ? second : first;
      await tester.tap(find.byTooltip('下移').first);
      await tester.pump();
      expect(
        tester.getCenter(currentTop).dy,
        greaterThan(tester.getCenter(other).dy),
      );
    },
  );

  testWidgets(
    'adjacent inverse moves, multi-item reorder inversion and task reset keep reset button accurate',
    (tester) async {
      final tmp = Directory.systemTemp.createTempSync('page-order-state-');
      addTearDown(() => tmp.deleteSync(recursive: true));
      final bytes = img.encodePng(img.Image(width: 20, height: 30));
      final paths = [
        for (final name in ['p1', 'p2', 'p3', 'p4'])
          (File('${tmp.path}/$name.png')..writeAsBytesSync(bytes)).path,
      ];
      ConvertTask makeTask(String id, List<String> pageFiles) =>
          ConvertTask.fromJson({
            'id': id,
            'url': tmp.uri.toString(),
            'local_folder': tmp.path,
            'stage': 'review_pages',
            'state': 'awaitingConfirm',
            'page_files': pageFiles,
          });

      final taskNotifier = ValueNotifier<ConvertTask>(
        makeTask('review-a', paths),
      );
      addTearDown(taskNotifier.dispose);

      await tester.binding.setSurfaceSize(const Size(640, 960));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          home: ValueListenableBuilder<ConvertTask>(
            valueListenable: taskNotifier,
            builder: (ctx, task, _) => PageOrderPage(task: task),
          ),
        ),
      );

      OutlinedButton resetButton() => tester.widget<OutlinedButton>(
        find.ancestor(
          of: find.text('恢复初始顺序'),
          matching: find.byWidgetPredicate((w) => w is OutlinedButton),
        ),
      );

      Finder cardAction(String filename, String tooltip) => find.descendant(
        of: find.ancestor(of: find.text(filename), matching: find.byType(Card)),
        matching: find.byTooltip(tooltip),
      );

      void expectOrder(List<String> names) {
        for (var i = 0; i < names.length - 1; i++) {
          expect(
            tester.getCenter(find.text(names[i])).dy,
            lessThan(tester.getCenter(find.text(names[i + 1])).dy),
          );
        }
      }

      void reorderItem(int oldIdx, int newIdx) {
        final listView = tester.widget<ReorderableListView>(
          find.byType(ReorderableListView),
        );
        listView.onReorderItem!(oldIdx, newIdx);
      }

      expectOrder(['p1.png', 'p2.png', 'p3.png', 'p4.png']);
      expect(resetButton().onPressed, isNull);
      expect(find.textContaining('已调整'), findsNothing);

      await tester.tap(cardAction('p2.png', '上移'));
      await tester.pumpAndSettle();
      expectOrder(['p2.png', 'p1.png', 'p3.png', 'p4.png']);
      expect(resetButton().onPressed, isNotNull);
      expect(find.textContaining('已调整'), findsOneWidget);

      await tester.tap(cardAction('p2.png', '下移'));
      await tester.pumpAndSettle();
      expectOrder(['p1.png', 'p2.png', 'p3.png', 'p4.png']);
      expect(resetButton().onPressed, isNull);
      expect(find.textContaining('已调整'), findsNothing);

      await tester.tap(cardAction('p3.png', '上移'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 120));
      await tester.tap(cardAction('p3.png', '下移'));
      await tester.pumpAndSettle();
      expectOrder(['p1.png', 'p2.png', 'p3.png', 'p4.png']);
      expect(resetButton().onPressed, isNull);
      expect(find.textContaining('已调整'), findsNothing);

      reorderItem(0, 3);
      await tester.pump();
      expectOrder(['p2.png', 'p3.png', 'p4.png', 'p1.png']);
      expect(resetButton().onPressed, isNotNull);
      expect(find.textContaining('已调整'), findsOneWidget);

      reorderItem(3, 0);
      await tester.pump();
      expectOrder(['p1.png', 'p2.png', 'p3.png', 'p4.png']);
      expect(resetButton().onPressed, isNull);
      expect(find.textContaining('已调整'), findsNothing);

      reorderItem(3, 0);
      await tester.pump();
      expect(resetButton().onPressed, isNotNull);
      reorderItem(3, 1);
      await tester.pump();
      expect(resetButton().onPressed, isNotNull);
      reorderItem(3, 2);
      await tester.pump();
      expectOrder(['p4.png', 'p3.png', 'p2.png', 'p1.png']);
      expect(resetButton().onPressed, isNotNull);

      reorderItem(3, 0);
      await tester.pump();
      expectOrder(['p1.png', 'p4.png', 'p3.png', 'p2.png']);
      expect(resetButton().onPressed, isNotNull);
      reorderItem(3, 1);
      await tester.pump();
      expectOrder(['p1.png', 'p2.png', 'p4.png', 'p3.png']);
      expect(resetButton().onPressed, isNotNull);
      reorderItem(3, 2);
      await tester.pump();
      expectOrder(['p1.png', 'p2.png', 'p3.png', 'p4.png']);
      expect(resetButton().onPressed, isNull);
      expect(find.textContaining('已调整'), findsNothing);

      reorderItem(1, 1);
      await tester.pump();
      expect(resetButton().onPressed, isNull);

      reorderItem(0, 2);
      await tester.pump();
      expectOrder(['p2.png', 'p3.png', 'p1.png', 'p4.png']);
      expect(resetButton().onPressed, isNotNull);

      taskNotifier.value = makeTask('review-b', paths);
      await tester.pump();
      expectOrder(['p1.png', 'p2.png', 'p3.png', 'p4.png']);
      expect(resetButton().onPressed, isNull);

      reorderItem(0, 2);
      await tester.pump();
      expect(resetButton().onPressed, isNotNull);

      taskNotifier.value = makeTask('review-b', paths.sublist(0, 3));
      await tester.pump();
      expectOrder(['p1.png', 'p2.png', 'p3.png']);
      expect(resetButton().onPressed, isNull);
      expect(find.textContaining('共 3 页'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
