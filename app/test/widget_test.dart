import 'dart:io';

import 'package:eh2pdf_app/main.dart';
import 'package:eh2pdf_app/state.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  late Directory temp;
  setUp(() async {
    temp = Directory.systemTemp.createTempSync('eh2pdf_widget_');
    Config.dirOverride = temp.path;
    AppState.instance.homeSettings = const HomeSettings();
    await VeneraLibrary.instance.setRepositories([]);
  });
  tearDown(() {
    Config.dirOverride = null;
    temp.deleteSync(recursive: true);
  });

  Future<void> tapVisible(WidgetTester tester, Finder finder) async {
    await tester.ensureVisible(finder);
    await tester.pumpAndSettle();
    await tester.tap(finder);
    await tester.pumpAndSettle();
  }

  Future<void> chooseNative(WidgetTester tester) async {
    await tapVisible(
      tester,
      find.byKey(const ValueKey('pickWorkspaceSourceButton')),
    );
    await tapVisible(tester, find.byKey(const ValueKey('native')));
    await tapVisible(tester, find.text('确定'));
  }

  for (final size in [
    const Size(360, 800),
    const Size(800, 480),
    const Size(1400, 900),
    const Size(2400, 1000),
  ]) {
    testWidgets('source-neutral workspace at $size', (tester) async {
      await tester.binding.setSurfaceSize(size);
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(const Eh2pdfApp());
      await tester.pumpAndSettle();
      expect(
        find.byKey(const ValueKey('pickWorkspaceSourceButton')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('pickLocalFolderButton')),
        findsOneWidget,
      );
      expect(find.byKey(const ValueKey('galleryUrlInput')), findsNothing);
      expect(find.byKey(const ValueKey('ehKeysButton')), findsNothing);
      expect(find.text('导出 CBZ'), findsOneWidget);
      if (size.width >= 1200) {
        expect(find.byType(NavigationRail), findsOneWidget);
        expect(find.text('任务队列'), findsOneWidget);
      }
      expect(tester.takeException(), isNull);
    });
  }

  testWidgets(
    'native source scopes account controls and preserves archive and output options',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 800));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(const Eh2pdfApp());
      await tester.pumpAndSettle();
      await chooseNative(tester);
      final input = find.byKey(const ValueKey('galleryUrlInput'));
      final submit = find.byKey(const ValueKey('submitDownloadButton'));
      await tester.ensureVisible(input);
      await tester.enterText(input, '21/0123456789');
      await tester.pump();
      expect(tester.widget<FilledButton>(submit).onPressed, isNotNull);
      await tapVisible(tester, find.text('自动'));
      expect(AppState.instance.homeSettings.toOptions().mode, 'auto');
      await tapVisible(tester, find.text('归档'));
      await tapVisible(tester, find.text('AAH'));
      final sizeMenu = find.byWidgetPredicate(
        (w) =>
            w is DropdownButtonFormField<String> &&
            w.key is ValueKey<(String, String, String)>,
      );
      await tapVisible(tester, sizeMenu);
      await tapVisible(tester, find.text('重采样归档').last);
      expect(AppState.instance.homeSettings.toOptions().source, 'aah');
      expect(AppState.instance.homeSettings.toOptions().dltype, 'res');
      await tapVisible(tester, find.text('官方'));
      expect(AppState.instance.homeSettings.toOptions().source, 'official');
      await tapVisible(tester, find.text('导出 CBZ'));
      await tapVisible(tester, find.text('保留封面'));
      await tapVisible(tester, find.text('下载前确认'));
      expect(AppState.instance.homeSettings.cbz, isTrue);
      expect(AppState.instance.homeSettings.cover, isFalse);
      expect(AppState.instance.homeSettings.confirm, isFalse);
      await tapVisible(
        tester,
        find.byKey(const ValueKey('clearWorkspaceSourceButton')),
      );
      expect(input, findsNothing);
      expect(find.byKey(const ValueKey('ehKeysButton')), findsNothing);
      expect(tester.takeException(), isNull);
    },
  );
}
