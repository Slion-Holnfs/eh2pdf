import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:eh2pdf_app/services/search_tags.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/ui/preview_sheet.dart';
import 'package:eh2pdf_app/ui/source_book_label.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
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
          'https://raw.githubusercontent.com/venera-app/venera-prime/a5545b17d6a7f4c18f0d612239b56de624cd5738/assets/init.js';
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

  testWidgets(
    'E-Hentai preview falls back to persisted task metadata for size and details when live preview map is empty',
    (tester) async {
      final originalTask = ConvertTask(
        id: 'eh-restored-org',
        url: 'https://e-hentai.org/g/4359655/abcdef1234/',
        options: const ConvertOptions(
          mode: 'direct',
          imageSize: 'original',
          requireConfirm: true,
        ),
      )
        ..state = TaskState.awaitingConfirm
        ..stage = 'preview'
        ..meta = const GalleryMeta(
          gid: 4359655,
          token: 'abcdef1234',
          site: EhSite.ehentai,
          title: 'Restored Original',
          category: 'Doujinshi',
          uploader: 'demo',
          posted: 1717245240,
          filecount: 35,
          filesize: 83578967,
          rating: 4.75,
          tags: ['artist:demo'],
        );

      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: PreviewSheet(task: originalTask))),
      );
      await tester.pumpAndSettle();
      expect(find.text('体积：79.7 MB'), findsOneWidget);
      expect(find.text('页数：35'), findsOneWidget);
      expect(find.text('分类：Doujinshi'), findsOneWidget);
      expect(find.text('上传者：demo'), findsOneWidget);
      expect(find.text('评分：4.75'), findsOneWidget);

      final resampleTask = ConvertTask(
        id: 'eh-restored-res',
        url: 'https://e-hentai.org/g/4359655/abcdef1234/',
        options: const ConvertOptions(
          mode: 'direct',
          imageSize: 'resample',
          requireConfirm: true,
        ),
      )
        ..state = TaskState.awaitingConfirm
        ..stage = 'preview'
        ..meta = originalTask.meta;

      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: PreviewSheet(task: resampleTask))),
      );
      await tester.pumpAndSettle();
      expect(find.textContaining('体积：约 '), findsOneWidget);
      expect(find.textContaining('（原图 79.7 MB）'), findsOneWidget);
    },
  );

  testWidgets(
    'non-EH preview displays metadata fileSize immediately without probing',
    (tester) async {
      const sizedBook = VeneraBook(
        '99',
        'Sized Anthology',
        pageCount: 20,
        fileSize: 25 * 1024 * 1024,
      );
      final ref = SourceRequest(
        key: s.key,
        version: s.version,
        scriptUrl: s.scriptUrl,
        comicId: sizedBook.id,
        title: sizedBook.title,
        metadata: sizedBook,
        sourceName: s.name,
      );
      final task = ConvertTask(
        id: 'sized-book',
        url: ref.taskUri.toString(),
        options: const ConvertOptions(),
        sourceRequest: ref,
      )
        ..state = TaskState.awaitingConfirm
        ..stage = 'preview';

      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: PreviewSheet(task: task))),
      );
      await tester.pumpAndSettle();
      expect(find.text('25.0 MB'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'non-EH source preview estimates size via HEAD and Range fallback while forwarding image headers and skipping archive URLs',
    (tester) async {
      final original = Config.dirOverride;
      final root = Directory.systemTemp.createTempSync('preview-size-');
      Config.dirOverride = root.path;
      late HttpServer server;
      var archiveUrlCalls = 0;
      await tester.runAsync(() async {
        server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        server.listen((req) async {
          if (req.uri.path == '/archive-danger') {
            archiveUrlCalls++;
            req.response.statusCode = 500;
            await req.response.close();
            return;
          }
          if (req.headers.value('x-preview-token') != 'ok') {
            req.response.statusCode = 403;
            await req.response.close();
            return;
          }
          final path = req.uri.path;
          if (path.startsWith('/head/')) {
            const size = 2 * 1024 * 1024; // 2 MiB per page
            req.response.headers.set(HttpHeaders.contentTypeHeader, 'image/jpeg');
            req.response.headers.contentLength = size;
            req.response.statusCode = HttpStatus.ok;
            await req.response.close();
            return;
          }
          if (path.startsWith('/range/')) {
            const size = 512 * 1024; // 512 KiB per page
            if (req.method == 'HEAD') {
              req.response.statusCode = HttpStatus.methodNotAllowed;
              await req.response.close();
              return;
            }
            if (req.headers.value('range') == 'bytes=0-0') {
              req.response.statusCode = HttpStatus.partialContent;
              req.response.headers.set(HttpHeaders.contentTypeHeader, 'image/webp');
              req.response.headers.set(
                HttpHeaders.contentRangeHeader,
                'bytes 0-0/$size',
              );
              req.response.add([0x52]);
              await req.response.close();
              return;
            }
            req.response.statusCode = HttpStatus.badRequest;
            await req.response.close();
            return;
          }
          req.response.statusCode = HttpStatus.notFound;
          await req.response.close();
        });
      });
      addTearDown(() async {
        await tester.runAsync(() => server.close(force: true));
        Config.dirOverride = original;
        root.deleteSync(recursive: true);
      });

      final origin = 'http://127.0.0.1:${server.port}';
      const src = VeneraSource(
        'sizedemo',
        'Size Demo',
        '1',
        'https://example.invalid/sizedemo.js',
      );
      final cache = Directory('${Config.dataDirPath}/venera/scripts')
        ..createSync(recursive: true);
      File slot(String url, String v) => File(
        '${cache.path}/${sha256.convert(utf8.encode(jsonEncode([veneraStorageUrl(url), v])))}',
      );
      const sdkUrl =
          'https://raw.githubusercontent.com/venera-app/venera-prime/a5545b17d6a7f4c18f0d612239b56de624cd5738/assets/init.js';
      File(sdk!).copySync(slot(sdkUrl, '2.8.1').path);
      slot(src.scriptUrl, src.version).writeAsStringSync('''
      class SizeDemo extends ComicSource {
        key='sizedemo';
        comic={
          loadInfo:()=>({title:'Demo Manga',chapters:{c1:'Ch1',c2:'Ch2'}}),
          loadEp:(_,ep)=>{
            if (ep==='c1') {
              return {images:['$origin/head/1.jpg','$origin/head/2.jpg','$origin/head/3.jpg']};
            }
            return {images:Array.from({length:10},(_,i)=>'$origin/range/'+i+'.webp')};
          },
          onImageLoad:(url)=>({url,headers:{'x-preview-token':'ok'}}),
          archive:{
            getArchives:()=>[{id:'arc1',title:'Archive'}],
            getDownloadUrl: async ()=>{
              await Network.get('$origin/archive-danger');
              return '$origin/archive-danger';
            },
          },
        };
      }
      ''');

      // 1) Exact sum via HEAD for 3-page chapter (3 * 2 MiB = 6.0 MB)
      final c1Req = SourceRequest(
        key: src.key,
        version: src.version,
        scriptUrl: src.scriptUrl,
        comicId: '100',
        chapterId: 'c1',
        title: 'Ch1',
        sourceName: src.name,
        metadata: const BookMetadata(pageCount: 13),
      );
      final c1Task = ConvertTask(
        id: 'size-c1',
        url: c1Req.taskUri.toString(),
        options: const ConvertOptions(),
        sourceRequest: c1Req,
      )
        ..state = TaskState.awaitingConfirm
        ..stage = 'preview';
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: PreviewSheet(task: c1Task))),
      );
      await tester.pump();
      for (var i = 0; i < 120 && find.text('6.0 MB').evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('6.0 MB'), findsOneWidget);

      // 2) Sampled estimate via Range 206 fallback for 10-page chapter (10 * 512 KiB = 约 5.0 MB)
      final c2Req = SourceRequest(
        key: src.key,
        version: src.version,
        scriptUrl: src.scriptUrl,
        comicId: '100',
        chapterId: 'c2',
        title: 'Ch2',
        sourceName: src.name,
        metadata: const BookMetadata(pageCount: 13),
      );
      final c2Task = ConvertTask(
        id: 'size-c2',
        url: c2Req.taskUri.toString(),
        options: const ConvertOptions(),
        sourceRequest: c2Req,
      )
        ..state = TaskState.awaitingConfirm
        ..stage = 'preview';
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: PreviewSheet(task: c2Task))),
      );
      await tester.pump();
      for (
        var i = 0;
        i < 120 && find.text('约 5.0 MB').evaluate().isEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 25)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(find.text('约 5.0 MB'), findsOneWidget);

      // 3) Archive task must NEVER invoke getDownloadUrl during preview
      final arcReq = SourceRequest(
        key: src.key,
        version: src.version,
        scriptUrl: src.scriptUrl,
        comicId: '100',
        archiveId: 'arc1',
        title: 'Archive',
        sourceName: src.name,
        metadata: const BookMetadata(pageCount: 13),
      );
      await tester.runAsync(() async {
        final est = await VeneraLibrary.instance.estimateSize(
          src,
          '100',
          CancelToken(),
          request: arcReq,
        );
        expect(est, isNull);
      });
      expect(archiveUrlCalls, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    },
    skip: sdk == null,
  );
}
