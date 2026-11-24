/// 账号管理页冒烟:空态渲染(无账号时不发余额请求,页面正常)。
library;

import 'dart:io';

import 'package:eh2pdf_app/ui/accounts_page.dart';
import 'package:eh2pdf_app/ui/app_theme.dart';
import 'package:eh2pdf_app/ui/workspace_page.dart';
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

  testWidgets('添加账号使用独立编辑页，取消后可以再次进入', (tester) async {
    await tester.pumpWidget(
      const MaterialApp(home: AccountsPage(initialAccounts: [])),
    );
    Future<void> open() async {
      await tester.tap(find.widgetWithText(FilledButton, '添加账号'));
      await tester.pumpAndSettle();
      expect(find.byType(AlertDialog), findsNothing);
      final field = find.widgetWithText(TextField, 'ipb_member_id');
      expect(
        find.ancestor(of: field, matching: find.byType(WorkspacePage)),
        findsOneWidget,
      );
      expect(ModalRoute.of(tester.element(field)), isA<PageRoute>());
    }

    await open();
    await tester.enterText(
      find.widgetWithText(TextField, 'ipb_member_id'),
      '1234',
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    await open();
    expect(
      tester
          .widget<TextField>(find.widgetWithText(TextField, 'ipb_member_id'))
          .controller!
          .text,
      isEmpty,
    );
    await tester.pageBack();
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  testWidgets('窄屏放大文字后，账号名、站点状态与余额仍分行留白', (tester) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(360, 800);
    tester.platformDispatcher.textScaleFactorTestValue = 1.3;
    addTearDown(tester.view.resetDevicePixelRatio);
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.platformDispatcher.clearTextScaleFactorTestValue);

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: const AccountsPage(
          initialAccounts: [
            Account(id: 'sample', name: '示例账号', exhentaiOk: true),
          ],
        ),
      ),
    );
    final name = tester.getRect(find.text('示例账号'));
    final site = tester.getRect(find.text('EX ✓'));
    final balance = tester.getRect(find.text('余额未获取'));
    expect(site.top - name.bottom, greaterThanOrEqualTo(4));
    expect(balance.top - site.bottom, greaterThanOrEqualTo(4));
    expect(tester.takeException(), isNull);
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
