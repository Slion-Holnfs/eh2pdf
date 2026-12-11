import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/ui/source_panel.dart';
import 'package:eh2pdf_app/ui/workspace_page.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final suiteDirectory = Config.dirOverride;
  final sdk = Platform.environment['EH2PDF_VENERA_TEST_SDK'];
  testWidgets('only providers that declare image quality show its choices', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final temp = Directory.systemTemp.createTempSync('source-panel-');
    Config.dirOverride = temp.path;
    addTearDown(() {
      Config.dirOverride = suiteDirectory;
      temp.deleteSync(recursive: true);
    });
    final cache = Directory(p.join(Config.dataDirPath, 'venera', 'scripts'))
      ..createSync(recursive: true);
    File entry(String url, String version) => File(
      p.join(
        cache.path,
        sha256.convert(utf8.encode(jsonEncode([url, version]))).toString(),
      ),
    );
    const sdkUrl =
        'https://raw.githubusercontent.com/venera-app/venera-prime/a5545b17d6a7f4c18f0d612239b56de624cd5738/assets/init.js';
    File(sdk!).copySync(entry(sdkUrl, '2.8.1').path);
    Future<void> waitFor(Finder target) async {
      for (var i = 0; i < 150 && target.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(target, findsWidgets);
    }

    for (final count in [4, 1, 0]) {
      final adjustable = count > 1;
      final key = 'quality$count';
      final s = VeneraSource(key, key, '1', 'https://source.invalid/$key.js');
      entry(s.scriptUrl, s.version).writeAsStringSync("""
class Source extends ComicSource {
  key='$key';
  comic={loadInfo:id=>({title:id})};
  settings={language:{type:'switch',title:'语言设置',default:true},
    testDraft:{type:'callback',title:'检查选项',buttonText:'读取草稿',callback:()=>{
      UI.showDialog('确认读取','使用当前选择？',[{text:'确认读取草稿',callback:()=>{
        UI.showMessage(this.loadSetting('language') ? '草稿已开启' : '草稿已关闭');
      }}]);
    }},
    ${adjustable
          ? "quality:{type:'select',title:'图片质量',default:800,options:[{value:800,text:'低 (800)'},{value:1200,text:'中 (1200)'},{value:1500,text:'高 (1500)'},{value:'',text:'原图'}]}"
          : count == 1
          ? "quality:{type:'select',title:'图片质量',options:['original']}"
          : ''}
  };
}""");
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(child: SourcePanel(source: s)),
          ),
        ),
      );
      await waitFor(find.text('图源设置'));
      expect(find.text('图片质量'), adjustable ? findsOneWidget : findsNothing);
      if (adjustable) {
        await tester.tap(find.text('低 (800)').last);
        await tester.pumpAndSettle();
        for (final label in ['低 (800)', '中 (1200)', '高 (1500)', '原图']) {
          expect(find.text(label), findsWidgets);
        }
        await tester.tap(find.text('中 (1200)').last);
        await tester.pump(const Duration(milliseconds: 350));
        for (var i = 0; i < 150; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
          if (find.byType(CircularProgressIndicator).evaluate().isEmpty &&
              find.text('中 (1200)').evaluate().isNotEmpty) {
            break;
          }
        }
        expect(find.byType(CircularProgressIndicator), findsNothing);
        expect(find.text('中 (1200)'), findsWidgets);
      }
      await tester.tap(find.text('图源设置'));
      await tester.pump();
      await waitFor(find.text('语言设置'));
      await tester.pump(const Duration(milliseconds: 400));
      expect(find.byType(AlertDialog), findsNothing);
      expect(
        find.descendant(
          of: find.byType(WorkspacePage),
          matching: find.text('图片质量'),
        ),
        findsNothing,
      );
      await tester.tap(find.text('语言设置'));
      if (adjustable) {
        await tester.tap(find.text('读取草稿'));
        await waitFor(find.text('确认读取草稿'));
        await tester.tap(find.text('确认读取草稿'));
        await waitFor(find.text('草稿已关闭'));
        for (
          var i = 0;
          i < 100 &&
              find.byType(CircularProgressIndicator).evaluate().isNotEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 40));
        }
        final unsaved = await tester.runAsync(
          () => VeneraLibrary.instance.settings(s),
        );
        expect(unsaved!['language']['value'], isTrue);
      }
      await tester.tap(find.text('保存').first);
      await tester.pump();
      for (
        var i = 0;
        i < 100 && find.byType(WorkspacePage).evaluate().isNotEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.byType(WorkspacePage), findsNothing);
      final stored = await tester.runAsync(
        () => VeneraLibrary.instance.settings(s),
      );
      expect(stored!['language']['value'], isFalse);
      if (adjustable) {
        expect(stored['quality']['value'], 1200);
      }
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
  }, skip: sdk == null);
}
