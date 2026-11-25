import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:eh2pdf_app/services/search_tags.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/ui/preview_sheet.dart';
import 'package:eh2pdf_app/ui/source_book_label.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const s = VeneraSource(
    'flowers',
    'Flowers',
    '1',
    'https://example.invalid/flowers.js',
  );
  const book = VeneraBook(
    '42',
    '植物図鑑',
    japaneseTitle: '植物図鑑',
    pageCount: 24,
    subtitle: 'Field notes',
    authors: ['Ada'],
    uploader: 'Garden Library',
    rating: 4.5,
    tags: ['plant:fern', 'plant:rose', 'artist:Ada'],
    tagNames: {'plant:rose': '植物:月季'},
    tagStyles: {
      'plant:fern': GalleryTagStyle(
        color: '#ddeeff',
        background: '#123456',
        vote: 'up',
      ),
    },
  );
  testWidgets(
    'results and queued preview share real metadata and highlighted tags on a narrow screen',
    (tester) async {
      await tester.runAsync(() async {
        await const TagDb(
          namespaces: {'plant': '植物'},
          tags: {'plant:fern': '蕨类'},
          version: 'fixture',
        ).save(Config.dataDirPath);
        await SearchTags.load();
      });
      await tester.binding.setSurfaceSize(const Size(360, 740));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      Widget app(Widget child) => MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(body: child),
      );
      await tester.pumpWidget(
        app(SourceBookLabel(source: s, book: book, profileId: 'default')),
      );
      expect(find.text('植物図鑑'), findsOneWidget);
      expect(find.textContaining('24 页'), findsOneWidget);
      expect(find.textContaining('Ada'), findsWidgets);
      expect(find.text('植物:蕨类'), findsOneWidget);
      expect(find.text('植物:月季'), findsOneWidget);
      final tag = tester.widget<Text>(find.text('植物:蕨类'));
      expect(tag.style?.color, const Color(0xffddeeff));
      expect(tester.takeException(), isNull);
      final ref = SourceRequest(
        key: s.key,
        version: s.version,
        scriptUrl: s.scriptUrl,
        comicId: book.id,
        title: 'Botanical atlas',
        metadata: book,
        sourceName: s.name,
      );
      final t =
          ConvertTask(
              id: 'b',
              url: ref.taskUri.toString(),
              options: const ConvertOptions(),
              sourceRequest: ref,
            )
            ..state = TaskState.awaitingConfirm
            ..stage = 'preview';
      await tester.pumpWidget(app(PreviewSheet(task: t)));
      await tester.pumpAndSettle();
      expect(find.byType(SourceBookLabel), findsOneWidget);
      expect(find.text('Botanical atlas'), findsNothing);
      expect(
        find.descendant(
          of: find.byType(SourceBookLabel),
          matching: find.text('植物図鑑'),
        ),
        findsOneWidget,
      );
      expect(find.text('植物:蕨类'), findsOneWidget);
      expect(find.textContaining('24 页'), findsOneWidget);
      expect(find.textContaining('Garden Library'), findsWidgets);
      expect(find.textContaining('4.5'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets(
    'a restored chapter preview displays just the selected local pages',
    (tester) async {
      final ref = SourceRequest(
        key: s.key,
        version: s.version,
        scriptUrl: s.scriptUrl,
        comicId: book.id,
        chapterId: 'spring',
        title: 'Spring',
        metadata: book,
        sourceName: s.name,
      );
      final t = ConvertTask.fromJson({
        'id': 'chapter',
        'source_request': ref.toJson(),
        'url': ref.taskUri.toString(),
        'stage': 'review_pages',
        'state': 'awaitingConfirm',
        'page_files': ['one.png', 'two.png', 'three.png'],
      });
      expect(t.chapterPageCount, 3);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: PreviewSheet(task: t)),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('24 页'), findsNothing);
      expect(find.textContaining('本章 3 页'), findsOneWidget);
      expect(find.text('植物図鑑'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
  final sdk = Platform.environment['EH2PDF_VENERA_TEST_SDK'];
  testWidgets(
    'switching live chapter previews never displays the album total and a failed lookup can be retried',
    (tester) async {
      final original = Config.dirOverride;
      final root = Directory.systemTemp.createTempSync('preview-count-');
      Config.dirOverride = root.path;
      addTearDown(() {
        Config.dirOverride = original;
        root.deleteSync(recursive: true);
      });
      final cache = Directory('${Config.dataDirPath}/venera/scripts')
        ..createSync(recursive: true);
      File slot(String url, String v) => File(
        '${cache.path}/${sha256.convert(utf8.encode(jsonEncode([veneraStorageUrl(url), v])))}',
      );
      const sdkUrl =
          'https://raw.githubusercontent.com/venera-app/venera-prime/056a419a504258e6c6352871f9c888b3fd5bc2f4/assets/init.js';
      File(sdk!).copySync(slot(sdkUrl, '2.8.1').path);
      slot(s.scriptUrl, s.version).writeAsStringSync('''
      class Flowers extends ComicSource {
        key='flowers';
        comic={
          loadInfo:()=>({title:'Field notes',pageCount:24}),
          loadEp:(_,ep)=>{if(ep==='later'&&!this.loadData('retry')){
            this.saveData('retry',true);throw Error('HTTP 429 fixture-private-field');
          }return {images:Array(ep==='first'?3:7).fill('leaf')};}
        };
      }
    ''');
      final lib = VeneraLibrary.instance;
      await tester.runAsync(() async {
        expect(await lib.resolvePageCount(s, '42', CancelToken()), 24);
      });
      Future<void> open(String chapter) async {
        final ref = SourceRequest(
          key: s.key,
          version: s.version,
          scriptUrl: s.scriptUrl,
          comicId: '42',
          title: 'Field notes',
          sourceName: s.name,
          chapterId: chapter,
          metadata: const BookMetadata(pageCount: 24),
        );
        final task = ConvertTask(
          id: chapter,
          url: ref.taskUri.toString(),
          options: const ConvertOptions(),
          sourceRequest: ref,
        );
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: PreviewSheet(task: task)),
          ),
        );
        await tester.pump();
        expect(find.textContaining('24 页'), findsNothing);
        await tester.ensureVisible(find.byType(SourceBookPageCount).first);
      }

      Future<void> waitText(String message) async {
        final found = find.textContaining(message);
        for (var i = 0; i < 120 && found.evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 18)),
          );
          await tester.pump(const Duration(milliseconds: 75));
        }
        expect(found, findsOneWidget);
      }

      await open('first');
      await waitText('本章 3 页');
      await open('second');
      expect(find.textContaining('本章 3 页'), findsNothing);
      await waitText('本章 7 页');
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SourceBookPageCount(
              source: s,
              comicId: 'missing',
              chapter: SourceRequest(
                scriptUrl: s.scriptUrl,
                key: s.key,
                version: s.version,
                comicId: 'missing',
                chapterId: 'later',
                title: 'Notes',
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.byType(TextButton).first);
      await waitText('限流');
      expect(find.textContaining('fixture-private-field'), findsNothing);
      await tester.tap(find.byType(TextButton).first);
      await waitText('本章 7 页');
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: sdk == null,
  );
}
