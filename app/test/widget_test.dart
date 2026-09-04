import 'package:eh2pdf_app/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('smoke: 主页渲染', (tester) async {
    await tester.pumpWidget(const Eh2pdfApp());
    expect(find.text('EH To PDF'), findsOneWidget);
    expect(find.text('创建 PDF'), findsOneWidget);
    expect(find.text('开始转换'), findsOneWidget);
  });

  testWidgets('宽屏使用桌面导航与双栏工作台', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const Eh2pdfApp());
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.text('工作台'), findsOneWidget);
    expect(find.text('任务队列'), findsOneWidget);
  });

  testWidgets('超宽屏限制工作台宽度并保持输入区比例', (tester) async {
    await tester.binding.setSurfaceSize(const Size(2400, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const Eh2pdfApp());
    final input = find.byKey(const ValueKey('galleryUrlInput'));
    final rect = tester.getRect(input);
    expect(rect.left, greaterThan(400));
    expect(rect.width, lessThanOrEqualTo(560));
    expect(find.text('任务队列'), findsOneWidget);
  });

  testWidgets('下载方式使用类 Seal 底部配置面板', (tester) async {
    await tester.binding.setSurfaceSize(const Size(430, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const Eh2pdfApp());

    await tester.tap(find.byKey(const ValueKey('downloadOptionsButton')));
    await tester.pumpAndSettle();
    expect(find.text('下载配置'), findsOneWidget);
    expect(find.text('自动（推荐）'), findsOneWidget);
    expect(find.text('直下'), findsWidgets);
    expect(find.text('归档'), findsWidgets);

    await tester.tap(find.byKey(const ValueKey('mode-direct')));
    await tester.pumpAndSettle();
    expect(find.text('图片尺寸'), findsOneWidget);
    expect(find.text('重采样 1280px'), findsOneWidget);
    expect(find.text('原图'), findsOneWidget);
  });
}
