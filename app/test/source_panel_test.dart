import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/ui/source_panel.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final sdk = Platform.environment['EH2PDF_VENERA_TEST_SDK'];
  testWidgets('only providers that declare image quality show its choices', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(360, 800));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final temp = Directory.systemTemp.createTempSync('source-panel-');
    Config.dirOverride = temp.path;
    addTearDown(() {
      Config.dirOverride = null;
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
        'https://raw.githubusercontent.com/venera-app/venera-prime/056a419a504258e6c6352871f9c888b3fd5bc2f4/assets/init.js';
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
      Finder inside(String label) => find.descendant(
        of: find.byType(AlertDialog),
        matching: find.text(label),
      );
      expect(inside('图片质量'), adjustable ? findsOneWidget : findsNothing);
      if (adjustable) {
        await tester.tap(inside('中 (1200)').last);
        await tester.pumpAndSettle();
        for (final label in ['低 (800)', '中 (1200)', '高 (1500)', '原图']) {
          expect(find.text(label), findsWidgets);
        }
        await tester.tap(find.text('高 (1500)').last);
        await tester.pumpAndSettle();
        await tester.tap(find.text('保存'));
        for (
          var i = 0;
          i < 150 && find.byType(AlertDialog).evaluate().isNotEmpty;
          i++
        ) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(find.byType(AlertDialog), findsNothing);
        final stored = await tester.runAsync(
          () => VeneraLibrary.instance.settings(s),
        );
        expect(stored!['quality']['value'], 1500);
      } else {
        await tester.tap(find.text('取消'));
      }
      await tester.pumpAndSettle();
    }
    expect(tester.takeException(), isNull);
  }, skip: sdk == null);
}
