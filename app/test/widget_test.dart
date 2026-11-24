import 'dart:io';

import 'package:eh2pdf_app/main.dart';
import 'package:eh2pdf_app/state.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory temp;
  setUp(() {
    temp = Directory.systemTemp.createTempSync('eh2pdf_widget_');
    Config.dirOverride = temp.path;
    AppState.instance.homeSettings = const HomeSettings();
  });
  tearDown(() {
    Config.dirOverride = null;
    temp.deleteSync(recursive: true);
  });

  testWidgets('smoke: 主页渲染与单一动作入口', (tester) async {
    await tester.pumpWidget(const Eh2pdfApp());
    expect(find.text('EH To PDF'), findsOneWidget);
    expect(find.text('画廊链接'), findsOneWidget);
    expect(find.text('开始转换'), findsOneWidget);
    expect(find.text('粘贴'), findsOneWidget);
    expect(find.text('站点导入'), findsOneWidget);
    expect(find.text('PDF 必出'), findsOneWidget);
  });

  testWidgets('宽屏使用桌面导航与双栏工作台', (tester) async {
    await tester.binding.setSurfaceSize(const Size(1400, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const Eh2pdfApp());
    expect(find.byType(NavigationRail), findsOneWidget);
    expect(find.text('工作台'), findsOneWidget);
    expect(find.text('站点导入'), findsOneWidget);
    expect(find.text('任务队列'), findsOneWidget);
  });

  testWidgets('横屏短窗口自动分栏且无布局溢出', (tester) async {
    await tester.binding.setSurfaceSize(const Size(820, 360));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const Eh2pdfApp());
    expect(find.text('画廊链接'), findsOneWidget);
    expect(find.text('任务队列'), findsOneWidget);
    expect(tester.takeException(), isNull);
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

  testWidgets('手机首页直接切换下载方式、归档回退尺寸与独立开关', (tester) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(const Eh2pdfApp());
    final submit = find.byKey(const ValueKey('submitDownloadButton'));
    expect(tester.widget<FilledButton>(submit).onPressed, isNull);
    await tester.enterText(
      find.byType(TextField),
      'https://e-hentai.org/g/1/example/',
    );
    await tester.pump();
    expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
    expect(find.text('图片尺寸'), findsOneWidget);

    // 自动模式与归档模式不同：不暴露直下图片尺寸或归档来源
    await tester.tap(find.text('自动'));
    await tester.pumpAndSettle();
    expect(find.text('归档来源'), findsNothing);
    expect(find.text('图片尺寸'), findsNothing);
    expect(AppState.instance.homeSettings.toOptions().mode, 'auto');

    // 归档模式：来源可选自动 / AAH / 官方；三种来源均支持归档尺寸
    await tester.tap(find.text('归档'));
    await tester.pumpAndSettle();
    expect(find.text('归档来源'), findsOneWidget);
    expect(find.text('图片尺寸'), findsOneWidget);
    await tester.tap(find.text('AAH'));
    await tester.pumpAndSettle();
    expect(find.text('图片尺寸'), findsOneWidget);
    final sizeMenu = find.byType(DropdownButtonFormField<String>);
    await tester.ensureVisible(sizeMenu);
    await tester.tap(sizeMenu);
    await tester.pumpAndSettle();
    await tester.tap(find.text('重采样归档').last);
    await tester.pumpAndSettle();
    expect(AppState.instance.homeSettings.toOptions().dltype, 'res');
    expect(AppState.instance.homeSettings.toOptions().source, 'aah');
    expect(
      HomeSettings.fromJson(AppState.instance.homeSettings.toJson())
          .archiveSource,
      'aah',
    );
    await tester.ensureVisible(find.text('官方'));
    await tester.tap(find.text('官方'));
    await tester.pumpAndSettle();
    expect(find.text('图片尺寸'), findsOneWidget);

    // CBZ、封面与下载前确认开关相互独立
    await tester.ensureVisible(find.text('导出 CBZ'));
    await tester.tap(find.text('导出 CBZ'));
    await tester.pump();
    expect(AppState.instance.homeSettings.cbz, isTrue);
    expect(AppState.instance.homeSettings.cover, isTrue);
    expect(AppState.instance.homeSettings.confirm, isTrue);

    await tester.ensureVisible(find.text('保留封面'));
    await tester.tap(find.text('保留封面'));
    await tester.pump();
    expect(AppState.instance.homeSettings.cover, isFalse);
    expect(AppState.instance.homeSettings.cbz, isTrue);
    expect(AppState.instance.homeSettings.confirm, isTrue);

    await tester.ensureVisible(find.text('下载前确认'));
    await tester.tap(find.text('下载前确认'));
    await tester.pump();
    expect(AppState.instance.homeSettings.confirm, isFalse);
    expect(tester.takeException(), isNull);
  });
}
