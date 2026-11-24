import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

void main() {
  const library = VeneraLibrary.instance;
  late Directory temp;
  late HttpServer server;
  late String root;
  final image = img.encodePng(img.Image(width: 8, height: 12));
  var served = 0;
  Completer<void>? entered, release;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('venera-library-');
    Config.dirOverride = temp.path;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    root = 'http://127.0.0.1:${server.port}';
    served = 0;
    server.listen((req) async {
      final res = req.response;
      switch (req.uri.path) {
        case '/catalog/index.json':
          res.write(
            jsonEncode([
              {
                'key': 'test',
                'name': 'Fixture',
                'version': '1',
                'fileName': 'nested/source.js',
                'url': '',
              },
              {
                'key': 'other',
                'name': 'Other',
                'version': '1',
                'url': '$root/external.js',
                'fileName': 'wrong.js',
              },
              {'key': 'bad', 'name': 'Malformed', 'fileName': 'file:///tmp/no'},
            ]),
          );
        case '/catalog/nested/source.js':
          res.write('''
class Fixture extends ComicSource {
  key='test';
  settings={enabled:{type:'switch',title:'启用',default:true}};
  search={loadNext:async(q,_,next)=>({comics:[new Comic({id:next??'1',title:q})],next:'2'})};
  comic={
    link:{linkToId:url=>url.split('/').pop()},
    loadInfo:async id=>{
      const doc=new HtmlDocument('<div><p>'+id+'</p></div>');
      const title=doc.querySelector('div').querySelector('p').text;
      doc.dispose();
      return new ComicDetails({title,chapters:new Map([['卷',new Map([['ep','一']])]])});
    },
    loadEp:async()=>({images:['$root/page']}),
    onImageLoad:()=>({headers:{'x-test':'source'},onResponse:bytes=>bytes})
  };
}
''');
        case '/page':
          if (req.headers.value('x-test') != 'source') {
            res.statusCode = 403;
          } else {
            entered?.complete();
            if (release != null) await release!.future;
            served++;
            res.add(image);
          }
        default:
          res.statusCode = 404;
      }
      await res.close();
    });
  });
  tearDown(() async {
    await server.close(force: true);
    Config.dirOverride = null;
    await temp.delete(recursive: true);
  });
  test(
    'normalizes GitHub roots and reads absolute and relative catalog entries',
    () async {
      expect(
        repositoryIndex('https://github.com/org/repo.git').toString(),
        'https://raw.githubusercontent.com/org/repo/HEAD/index.json',
      );
      expect(
        repositoryIndex(
          'https://github.com/org/repo/blob/main/sources/index.json',
        ).path,
        '/org/repo/main/sources/index.json',
      );
      expect(() => repositoryIndex('file:///tmp'), throwsFormatException);
      await library.setRepositories([
        '$root/catalog',
        '$root/catalog/index.json',
      ]);
      expect(await library.repositories(), ['$root/catalog']);
      final items = await library.catalog('$root/catalog');
      expect(items.map((s) => s.scriptUrl), [
        '$root/catalog/nested/source.js',
        '$root/external.js',
      ]);
      await server.close(force: true);
      expect((await library.catalog('$root/catalog')).length, 2);
    },
  );
  // Set this to the pinned Prime assets/init.js to run without Internet.
  // A built desktop plugin must also be on the native library search path.
  final sdk = Platform.environment['EH2PDF_VENERA_TEST_SDK'];
  test(
    'QuickJS runs a real plugin from search through chapter download and resume',
    () async {
      const sdkUrl =
          'https://raw.githubusercontent.com/venera-app/venera-prime/056a419a504258e6c6352871f9c888b3fd5bc2f4/assets/init.js';
      final cache = Directory(p.join(Config.dataDirPath, 'venera', 'scripts'))
        ..createSync(recursive: true);
      final key = sha256.convert(utf8.encode(jsonEncode([sdkUrl, '2.8.1'])));
      await File(sdk!).copy(p.join(cache.path, key.toString()));
      final source = (await library.catalog('$root/catalog')).first;
      expect((await library.search(source, 'search', 1)).single.id, '1');
      expect((await library.search(source, 'search', 2)).single.id, '2');
      final detail = await library.details(source, '$root/book/42');
      expect(detail.title, '42');
      expect(detail.chapters.single.title, '卷 / 一');
      expect((await library.settings(source))['enabled']['value'], true);
      await library.saveSettings(source, {'enabled': false});
      expect((await library.settings(source))['enabled']['value'], false);
      final request = SourceRequest(
        scriptUrl: source.scriptUrl,
        key: source.key,
        version: source.version,
        comicId: '42',
        chapterId: 'ep',
        title: 'fixture',
      );
      final pages = Directory(p.join(temp.path, 'pages'));
      final first = await library.download(request, pages, CancelToken(), (
        done,
        total,
      ) {
        expect(total, 1);
      });
      expect(await File(first.single).readAsBytes(), image);
      expect(
        await library.download(request, pages, CancelToken(), (_, _) {}),
        first,
      );
      expect(served, 1);
      entered = Completer<void>();
      release = Completer<void>();
      final cancel = CancelToken();
      final paused = library.download(
        request,
        Directory(p.join(temp.path, 'paused')),
        cancel,
        (_, _) {},
      );
      final check = expectLater(paused, throwsA(isA<DioException>()));
      await entered!.future.timeout(const Duration(seconds: 5));
      cancel.cancel('paused');
      await check.timeout(const Duration(seconds: 5));
      release!.complete();
    },
    skip: sdk == null
        ? 'Requires the built native QuickJS library and pinned SDK'
        : false,
  );
}
