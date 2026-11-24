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
      await tester.tap(find.byTooltip('下移').first);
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
    },
  );
}
