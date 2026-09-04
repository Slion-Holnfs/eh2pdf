import 'package:eh2pdf_app/main.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('smoke: 主页渲染', (tester) async {
    await tester.pumpWidget(const Eh2pdfApp());
    expect(find.text('EH To PDF'), findsOneWidget);
    expect(find.text('新建转换'), findsOneWidget);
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
    final inputCard = tester.widgetList<Card>(find.byType(Card)).first;
    final rect = tester.getRect(find.byWidget(inputCard));
    expect(rect.left, greaterThan(400));
    expect(rect.width, lessThanOrEqualTo(520));
    expect(find.text('任务队列'), findsOneWidget);
  });
}
