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
    expect(find.textContaining('暂无账号'), findsOneWidget);
    expect(find.widgetWithText(FilledButton, '添加账号'), findsOneWidget);
  });

  testWidgets('账号输入框保持舒适间距', (tester) async {
    await tester.pumpWidget(const MaterialApp(home: AccountsPage()));
    await tester.tap(find.widgetWithText(FilledButton, '添加账号'));
    await tester.pumpAndSettle();
    final fields = find.byType(TextField);
    expect(fields, findsNWidgets(5));
    expect(find.textContaining('限速'), findsNothing);
    final gap =
        tester.getTopLeft(fields.at(1)).dy -
        tester.getBottomLeft(fields.at(0)).dy;
    expect(gap, greaterThanOrEqualTo(10));
  });

  testWidgets('账号校验异常弹窗可以关闭', (tester) async {
    const account = Account(
      id: 'test',
      name: '测试账号',
      enabled: false,
      ipbMemberId: '1',
      ipbPassHash: 'invalid',
    );
    await tester.pumpWidget(
      MaterialApp(
        home: AccountsPage(
          initialAccounts: const [account],
          checkAccount: (_) async => throw StateError('模拟校验失败'),
        ),
      ),
    );
    await tester.pump();
    await tester.tap(find.byTooltip('更多操作'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('校验'));
    await tester.pump();
    await tester.pumpAndSettle();
    expect(find.text('账号校验失败'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('账号校验失败'), findsNothing);
  });
}
