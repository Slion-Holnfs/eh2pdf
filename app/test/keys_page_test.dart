/// 归档密钥页冒烟:空态渲染(无密钥时页面正常)。
library;

import 'dart:io';

import 'package:eh2pdf_app/ui/keys_page.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tmp;

  setUpAll(() {
    tmp = Directory.systemTemp.createTempSync('eh2pdf_key_test_');
    Config.dirOverride = tmp.path;
  });

  tearDownAll(() {
    Config.dirOverride = null;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  testWidgets('密钥页空态渲染', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: KeysPage()));
    await tester.pump();
    expect(find.textContaining('尚未配置密钥'), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsOneWidget);
  });
}
