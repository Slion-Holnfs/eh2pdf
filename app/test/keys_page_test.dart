/// 归档密钥页冒烟:空态渲染(无密钥时页面正常)。
library;

import 'dart:io';

import 'package:eh2pdf_app/ui/keys_page.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  final suiteDirectory = Config.dirOverride;
  late Directory tmp;

  setUpAll(() {
    tmp = Directory.systemTemp.createTempSync('eh2pdf_key_test_');
    Config.dirOverride = tmp.path;
  });

  tearDownAll(() {
    Config.dirOverride = suiteDirectory;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  testWidgets('密钥页空态渲染', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: KeysPage()));
    await tester.pump();
    expect(find.textContaining('暂无归档密钥'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '添加密钥'), findsOneWidget);
  });

  testWidgets('密钥输入框保持舒适间距', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: KeysPage()));
    await tester.tap(find.widgetWithText(FilledButton, '添加密钥'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(2));
    final gap =
        tester.getTopLeft(fields.at(1)).dy -
        tester.getBottomLeft(fields.at(0)).dy;
    expect(gap, greaterThanOrEqualTo(10));
  });
}
