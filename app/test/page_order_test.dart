import 'dart:io';

import 'package:eh2pdf_app/ui/page_order_page.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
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
}
