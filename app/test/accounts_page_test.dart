/// 账号管理页冒烟:空态渲染(无账号时不发余额请求,页面正常)。
library;

import 'dart:io';

import 'package:eh2pdf_app/ui/accounts_page.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory tmp;

  setUpAll(() {
    tmp = Directory.systemTemp.createTempSync('eh2pdf_acct_test_');
    Config.dirOverride = tmp.path;
  });

  tearDownAll(() {
    Config.dirOverride = null;
    if (tmp.existsSync()) tmp.deleteSync(recursive: true);
  });

  testWidgets('账号页空态渲染', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: AccountsPage()));
    await tester.pump();
    expect(find.textContaining('尚未配置账号'), findsOneWidget);
    expect(find.byType(FloatingActionButton), findsOneWidget);
  });
}
