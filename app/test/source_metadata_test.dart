import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart' as pc;

import 'support/tls_server.dart';

String _jmCiphertext(String secret, Object payload) {
  final key = utf8.encode(md5.convert(utf8.encode(secret)).toString());
  final cipher = pc.PaddedBlockCipher('AES/ECB/PKCS7')
    ..init(true, pc.PaddedBlockCipherParameters(pc.KeyParameter(key), null));
  return base64Encode(cipher.process(utf8.encode(jsonEncode(payload))));
}

Future<String> _loginUrlInCoordinator(
  String? base,
  Uint8List key,
  SendPort broker,
  VeneraSource source,
) => Isolate.run(() {
  Config.dirOverride = base;
  CredentialVault.attach(key);
  SystemRoutes.broker = broker;
  return VeneraLibrary.instance.webLoginUrl(source);
});

void main() {
  final sdk = Platform.environment['EH2PDF_VENERA_TEST_SDK'];
  final official = Platform.environment['EH2PDF_VENERA_TEST_EH'];
  final previous = Config.dirOverride;
  const library = VeneraLibrary.instance;
  late Directory dir;
  late HttpServer server;
  HttpServer? galleryServer;
  late Future<void> Function(HttpRequest) serve;
  late String root;
  final received = <String, List<String>>{};
  final dailyAccounts = <String?>[];
  var signResult = 0;
  Completer<void>? dailyStarted, finishDaily;
  Future<void> Function(HttpRequest)? jmEndpoint;

  final tlsDir = Platform.environment['EH2PDF_VENERA_TEST_TLS_DIR'];
  late final galleryContext = testServerTls(
    tlsDir!,
    subjectAltNames: const ['DNS:e-hentai.org', 'DNS:exhentai.org'],
  );

  Future<String> galleryFixture() async {
    if (tlsDir != null) {
      galleryServer = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        await galleryContext,
      );
      galleryServer!.listen(serve);
      return '';
    }

    // Without a test CA, send the script's preference cookie to loopback.
    // The local proxy serves the anonymous redirect under the real gallery
    // hostname, which the SDK uses to associate parsed HTML with EH or EX.
    return '''
      const fixtureGet = Network.get.bind(Network);
      Network.get = (url, headers) => {
        for (const host of ['e-hentai.org', 'exhentai.org']) {
          const origin = 'https://' + host;
          if (url.startsWith(origin + '/g/')) {
            return fixtureGet('$root/gallery-fixture/' + host + url.slice(origin.length), headers);
          }
        }
        return fixtureGet(url, headers);
      };
    ''';
  }

  void cache(String url, String version, String js) {
    final scripts = Directory(p.join(Config.dataDirPath, 'venera', 'scripts'))
      ..createSync(recursive: true);
    final key = sha256.convert(
      utf8.encode(jsonEncode([veneraStorageUrl(url), version])),
    );
    File(p.join(scripts.path, key.toString())).writeAsStringSync(js);
  }

  VeneraSource fixture(String key, String body) {
    final url = '$root/$key.js';
    cache(url, '1', 'class Example extends ComicSource { key="$key"; $body }');
    return VeneraSource(key, key, '1', url);
  }

  final galleryTags = List.generate(270, (i) => 'other:atlas$i');
  final galleryHtml = '''
    <h1 id="gn">Botanical atlas</h1><h1 id="gj">植物図譜</h1>
    <div id="gleft"><div id="gd1"><div style="background-image:url(https://ehgt.org/atlas.jpg)"></div></div></div>
    <div id="gdn"><a>Librarian</a></div>
    <div id="gdd"><table><tr><td>Length:</td><td class="gdt2">24 pages</td></tr></table></div>
    <div id="rating_label">Average: 4.8</div>
    <div id="taglist"><div id="td_artist:Ada_Lin" class="gt tup" style="color:#123456;background-color:#aabbcc"><a href="/tag/artist:Ada_Lin">Ada Lin</a></div>
    ${galleryTags.map((t) => '<div id="td_$t"><a href="/tag/$t">$t</a></div>').join()}</div>
  ''';
  String? encounterHref;
  String? lastGalleryHost;
  var newsChallenge = false;

  setUp(() async {
    dir = await Directory.systemTemp.createTemp('source-preview-');
    Config.dirOverride = dir.path;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    root = 'http://127.0.0.1:${server.port}';
    received.clear();
    dailyAccounts.clear();
    encounterHref = null;
    lastGalleryHost = null;
    newsChallenge = false;
    signResult = 0;
    dailyStarted = finishDaily = null;
    jmEndpoint = null;
    serve = (req) async {
      final path = req.uri.path;
      (received[path] ??= []).add(req.headers.value('cookie') ?? '');
      final res = req.response;
      if (path.startsWith('/jm-fixture/')) {
        await jmEndpoint!(req);
      } else if (req.method == 'CONNECT') {
        final tls = galleryServer;
        const sites = {'e-hentai.org:443', 'exhentai.org:443'};
        if (tls != null && sites.contains(req.uri.toString())) {
          final peer = await Socket.connect(
            InternetAddress.loopbackIPv4,
            tls.port,
          );
          final client = await res.detachSocket(writeHeaders: false);
          client.write('HTTP/1.1 200 Connection Established\r\n\r\n');
          await client.flush();
          try {
            await Future.wait([
              client.cast<List<int>>().pipe(peer),
              peer.cast<List<int>>().pipe(client),
            ]);
          } on SocketException {
            // A completed or cancelled source call can close its tunnel first.
          } finally {
            peer.destroy();
            client.destroy();
          }
          return;
        }
        res.statusCode = HttpStatus.badGateway;
      } else if (path.startsWith('/gallery-fixture/')) {
        final host = req.uri.pathSegments[1];
        if (req.headers.host == '127.0.0.1' &&
            const {'e-hentai.org', 'exhentai.org'}.contains(host)) {
          final gallery = Uri(
            scheme: 'http',
            host: host,
            pathSegments: req.uri.pathSegments.skip(2),
          );
          await res.redirect(gallery);
          return;
        }
        res.statusCode = HttpStatus.badRequest;
      } else if (path == '/set') {
        res.cookies.add(Cookie('sid', 'fixture')..path = '/');
        res.cookies.add(Cookie('pref', 'old')..path = '/');
      } else if (path == '/redirect') {
        res.statusCode = HttpStatus.found;
        res.headers.set('location', 'http://localhost:${server.port}/landing');
      } else if (path == '/public/api/categories') {
        res.write('[]');
      } else if (path == '/private/api/categories') {
        res.statusCode = HttpStatus.unauthorized;
      } else if (path == '/art-page') {
        res.write('<img class="comic-thumb" src="$root/art-1.png">'
            '<img class="comic-thumb" data-src="$root/deleted-image" data-fallback="https://backup.jcomic.test/art">');
      } else if (path == '/deleted-image') {
        res.write('file not found');
      } else if (path.startsWith('/art-') && path.endsWith('.png')) {
        res.add(base64Decode('iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAQAAAC1HAwCAAAAC0lEQVR42mNk+A8AAQUBAScY42YAAAAASUVORK5CYII='));
      } else if (path == '/favorites.php') {
        res.write(
          '<div class="gtr0"><a href="https://e-hentai.org/g/42/0123456789/"><b class="glink">Garden</b></a>'
          '<span class="gt" title="artist:Ada" style="background-color:#aabbcc;color:#223344">Ada</span></div>',
        );
      } else if (path.startsWith('/g/42/')) {
        lastGalleryHost = req.headers.host;
        res.write(galleryHtml);
        if (encounterHref != null) {
          res.write(
            '<div id="eventpane"><div><a href="$encounterHref">event</a></div></div>',
          );
        }
      } else if (path.startsWith('/g/43/')) {
        res.write('<title>Login required</title><p>Please sign in</p>');
      } else if (path.startsWith('/g/44/')) {
        res.statusCode = 403;
        res.write('Access denied');
      } else if (path == '/login') {
        res.cookies.add(
          Cookie('user', req.uri.queryParameters['id']!)..path = '/',
        );
      } else if (path == '/encoded-count') {
        final accepted = req.headers.value(HttpHeaders.acceptEncodingHeader) ?? '';
        final plain = utf8.encode('{"page_count":77}');
        if (accepted.contains('deflate')) {
          res.headers.set(HttpHeaders.contentEncodingHeader, 'deflate');
          res.add(zlib.encode(plain));
        } else if (accepted.contains('gzip')) {
          res.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
          res.add(gzip.encode(plain));
        } else {
          res.add(plain);
        }
      } else if (path == '/daily-submit') {
        dailyAccounts.add(req.headers.value('authorization'));
        if (dailyStarted?.isCompleted == false) dailyStarted!.complete();
        await finishDaily?.future;
        res.write(jsonEncode({'errno': signResult, 'msg': '签到完成'}));
      } else if (path == '/daily-search') {
        res.write('{"data":{"list":[]}}');
      } else if (path == '/dawn-news') {
        res.write(
          newsChallenge ? '<title>Just a moment</title>' : '<div id="newsouter"></div><div id="eventpane"><div><p>Dawn</p><p>Fixture dawn reward</p></div></div>',
        );
      } else if (path == '/mirror-list') {
        res.write(
          '<a href="https://first.example.test">1</a><a href="https://second.example.test">2</a>',
        );
      } else if (path == '/private') {
        if (!req.cookies.any((c) => c.name == 'user' && c.value == 'A')) {
          res.statusCode = 401;
        }
      }
      await res.close();
    };
    server.listen(serve);
    if (sdk != null) {
      cache(
        'https://raw.githubusercontent.com/venera-app/venera-prime/056a419a504258e6c6352871f9c888b3fd5bc2f4/assets/init.js',
        '2.8.1',
        File(sdk).readAsStringSync(),
      );
    }
  });

  tearDown(() async {
    await galleryServer?.close(force: true);
    galleryServer = null;
    await server.close(force: true);
    Config.dirOverride = previous;
    await dir.delete(recursive: true);
  });

  test('SDK carries source metadata from search, favorites, details and an offline queued preview', () async {
    final s = fixture('botany', '''
    translation={zh_CN:{botany:'植物学'}};
    books=()=>({comics:[new Comic({id:'b',title:'Botany',title_jpn:'植物図鑑',maxPage:37,cover:'$root/cover',
        authors:['Iris'], stars:0, tags:['botany'], tagStyles:{botany:{background:'#abcdef',vote:'up'}}}),
        new Comic({id:'plain',title:'Plain'})],maxPage:1});
    search={load:this.books};
    favorites={loadComics:this.books};
    comic={loadInfo:id=>new ComicDetails({title:'Botanical atlas',subtitle:'Herbarium',tags:new Map([['作者',['Ada']],['subject',['Flora']]]),uploader:'Library',stars:4.5,chapters:{ch:'Spring'}})};
    ''');
    final search = await library.searchPage(s, 'flowers', 1);
    final favorite = (await library.favorites(s)).books.first;
    expect(search.books.first.title, '植物図鑑');
    expect(favorite.title, '植物図鑑');
    expect(favorite.japaneseTitle, '植物図鑑');
    expect(favorite.pageCount, 37);
    expect(favorite.tagNames['botany'], '植物学');
    expect(favorite.cover, '$root/cover');
    expect(favorite.rating, 0);
    expect(favorite.authors, ['Iris']);
    expect(favorite.tagStyles['botany']?.background, '#abcdef');
    final sparse = search.books.last;
    expect(sparse.pageCount, isNull);
    expect(sparse.tags, isEmpty);
    expect(sparse.rating, isNull);
    final details = (await library.detailsById(s, 'b')).withFallback(favorite);
    expect(details.title, '植物図鑑');
    expect(details.pageCount, 37);
    expect(details.subtitle, 'Herbarium');
    expect(details.cover, favorite.cover);
    expect(details.rating, 4.5);
    expect(details.authors, containsAll(['Iris', 'Ada']));
    expect(details.tags, containsAll(['作者:Ada', 'subject:Flora', 'botany']));
    expect(details.uploader, 'Library');
    expect(details.chapters.single.id, 'ch');
    final req = SourceRequest(
      scriptUrl: s.scriptUrl,
      key: s.key,
      version: '1',
      comicId: 'b',
      title: details.title,
      profileId: 'other',
      metadata: details,
    );
    final saved = SourceRequest.fromJson(jsonDecode(jsonEncode(req.toJson())));
    final offline = await library.previewBook(saved);
    expect(offline.pageCount, 37);
    expect(offline.tagNames['botany'], '植物学');
    expect(offline.title, '植物図鑑');
    expect(offline.tagStyles['botany']?.vote, 'up');
    expect(offline.authors, details.authors);
    final legacy = SourceRequest.fromJson(req.toJson()..remove('metadata'));
    expect(legacy.taskUri, saved.taskUri);
    expect(legacy.metadata, isNull);
  }, skip: sdk == null);

  test(
    'script cookie preferences merge by name and stop at a different origin',
    () async {
      await Config(settings: AppSettings(globalProxy: 'direct')).save();
      final s = fixture('cookies', '''
    comic={loadInfo:async id=>{
      await Network.get('$root/set',{});
      await Network.get('$root/redirect',{cookie:'nw=1; pref=new'});
      return {title:id};
    }};''');
      await library.detailsById(s, 'atlas');
      expect(received['/redirect']!.single.split('; ').toSet(), {
        'nw=1',
        'sid=fixture',
        'pref=new',
      });
      expect(received['/landing'], ['']);
    },
    skip: sdk == null,
  );

  test('official EH script still opens gallery details when optional favorites control is absent', () async {
    await Config(
      settings: AppSettings(globalProxy: root, preferJapaneseTitle: false),
    ).save();
    const s = VeneraSource('ehentai', 'EH', '1.2.0', officialGalleryScript);
    final body = official == null
        ? '''
      class LocalEh extends ComicSource {
        key='ehentai';
        comic={loadInfo:async id=>{
          const r=await Network.get(id,{cookie:'nw=1'});
          if(r.status!==200) throw Error('HTTP '+r.status);
          const doc=new HtmlDocument(r.body);
          const title=doc.querySelector('h1#gn')?.text?.trim();
          const fav=doc.querySelector('div#fav')?.children?.[0]?.text;
          doc.dispose();
          if(!title) throw Error('站点未返回可读取的画廊详情，请检查当前账号和画廊访问权限');
          return {title,...(fav?{fav}:{})};
        }};
      }
    '''
        : File(official).readAsStringSync();
    cache(s.scriptUrl, s.version, '${await galleryFixture()}\n$body');
    final d = await library.detailsById(s, '42/0123456789');
    expect(d.title, 'Botanical atlas');
    expect(d.japaneseTitle, '植物図譜');
    expect(d.pageCount, 24);
    expect(d.rating, 4.8);
    expect(d.uploader, 'Librarian');
    expect(d.authors, contains('Ada Lin'));
    expect(d.cover, 'https://ehgt.org/atlas.jpg');
    expect(d.tagStyles['artist:Ada Lin']?.background, '#aabbcc');
    expect(d.tags, containsAll(galleryTags));
    expect(lastGalleryHost, 'e-hentai.org');
    const path = '/g/42/0123456789/';
    if (tlsDir == null) {
      expect(received['/gallery-fixture/e-hentai.org$path'], ['nw=1']);
      expect(received[path], ['']);
    } else {
      expect(received[path], ['nw=1']);
    }
    await expectLater(
      library.detailsByLink(s, 'https://e-hentai.org/g/43/0123456789/'),
      throwsA(
        isA<StateError>().having(
          (e) => e.toString(),
          'reason',
          isNot(contains('TypeError')),
        ),
      ),
    );
    await expectLater(
      library.detailsById(s, '44/0123456789'),
      throwsStateError,
    );
  }, skip: sdk == null);

  test('EH list retains site tag colors even when optional API enrichment is offline', () async {
    await Config(settings: AppSettings(globalProxy: root)).save();
    const s = VeneraSource(
      'ehentai',
      'Gallery',
      'fixture',
      officialGalleryScript,
    );
    cache(s.scriptUrl, s.version, '''
       class Example extends ComicSource {
         key='ehentai'; search={load:async()=>{
           const r=await Network.get('http://e-hentai.org/favorites.php',{});
           const doc=new HtmlDocument(r.body);
           const title=doc.querySelector('.glink').text;
           doc.dispose();
           return {comics:[new Comic({id:'https://e-hentai.org/g/42/0123456789/',title})],maxPage:1};
         }};
       }
    ''');
    final row = (await library.searchPage(s, 'garden', 1)).books.single;
    expect(row.title, 'Garden');
    expect(row.authors, ['Ada']);
    expect(row.tagStyles['artist:Ada']?.background, '#aabbcc');
    expect(row.tagStyles['artist:Ada']?.color, '#223344');
    expect(library.listGalleryUrl(s, row.id), row.id);
    expect(library.listGalleryUrl(s, '42/0123456789'), row.id);
    expect(library.listGalleryUrl(s, 'bad'), isNull);
    expect(
      library.listGalleryUrl(
        const VeneraSource(
          'ehentai',
          'Other',
          '1',
          'https://example.test/ehentai.js',
        ),
        row.id,
      ),
      isNull,
    );
  }, skip: sdk == null);

  test(
    'per-book localized titles and counts are independent of list pagination',
    () async {
      final s = fixture('localized', '''
      search={load:()=>({comics:[new Comic({id:'a',title:{en:'Spring',ja:'春'},pagesCount:'42'}),new Comic({id:'b',title:'Autumn',subTitle:'Unrelated',maxPage:0})],maxPage:17})};
      comic={loadInfo:()=>new ComicDetails({title:'Spring',altTitles:[{ja:'春'}],pageCount:42})};
    ''');
      final page = await library.searchPage(s, 'season', 1);
      expect(page.books.map((b) => b.title), ['春', 'Autumn']);
      expect(page.books.map((b) => b.pageCount), [42, null]);
      expect(page.hasMore, isTrue);
      expect((await library.detailsById(s, 'a')).title, '春');
      await Config(settings: AppSettings(preferJapaneseTitle: false)).save();
      expect(
        (await library.searchPage(s, 'season', 1)).books.first.title,
        'Spring',
      );
      expect((await library.detailsById(s, 'a')).title, 'Spring');
    },
    skip: sdk == null,
  );

  test('official NH keeps Japanese alternatives from the existing catalog and detail response', () async {
    final s = VeneraSource(
      'nhentai',
      'NH',
      'fixture',
      Uri.parse(defaultVeneraIndex).resolve('nhentai.js').toString(),
    );
    final scripts = Platform.environment['EH2PDF_VENERA_TEST_LOGIN_SOURCES'];
    final file = scripts == null ? null : File(p.join(scripts, 'nhentai.js'));
    final code = file?.existsSync() == true
        ? '''
      ${file!.readAsStringSync()}
      const mockNhReply = (url) => ({status:200,body:JSON.stringify(
        url.includes('/search')
          ? {result:[{id:42,english_title:'Garden',japanese_title:'庭園',num_pages:13,thumbnail:'/1.jpg',tag_ids:[]}],num_pages:3}
          : {id:42,title:{english:'Garden',japanese:'庭園'},num_pages:13,tags:[],pages:[{thumbnail:'/1.jpg'}]}
      )});
      Network.get = async (url) => mockNhReply(url);
      Nhentai.prototype.sendAuthRequest = async (_m, url) => mockNhReply(url);
    '''
        : '''
      class Example extends ComicSource {
        key='nhentai';
        parseComicFromApi(item){return new Comic({id:'42',title:item.english_title,japaneseTitle:item.japanese_title,maxPage:13});}
        search={load:()=>({comics:[this.parseComicFromApi({english_title:'Garden',japanese_title:'庭園'})],maxPage:3})};
        comic={loadInfo:async()=>new ComicDetails({title:'Garden',japaneseTitle:'庭園',maxPage:13})};
      }
    ''';
    cache(s.scriptUrl, s.version, code);
    expect((await library.searchPage(s, 'garden', 1)).books.single.title, '庭園');
    final book = await library.detailsById(s, '42');
    expect(book.title, '庭園');
    expect(book.pageCount, 13);
  }, skip: sdk == null);

  test('NH detail namespaces and all source tags survive queue serialization', () async {
    const groups = {
      'language': 'Languages',
      'artist': 'Artists',
      'group': 'Groups',
      'parody': 'Parodies',
      'character': 'Characters',
      'tag': 'Tags',
    };
    final rows = [
      for (final group in groups.keys)
        for (var i = 0; i < 48; i++) {'type': group, 'name': '$group-$i'},
    ];
    final s = VeneraSource(
      'nhentai', 'NH', 'many-tags',
      Uri.parse(defaultVeneraIndex).resolve('nhentai.js').toString(),
    );
    final scripts = Platform.environment['EH2PDF_VENERA_TEST_LOGIN_SOURCES'];
    final file = scripts == null ? null : File(p.join(scripts, 'nhentai.js'));
    final source = file?.existsSync() == true ? file!.readAsStringSync() : '''
      class Nhentai extends ComicSource {
        key='nhentai';
        comic={loadInfo:async id=>{
          const data=JSON.parse((await this.sendAuthRequest('GET','https://example.test/galleries/'+id)).body);
          const groups=new Map();
          for(const t of data.tags){
            const ns=${jsonEncode(groups)}[t.type];
            if(!groups.has(ns)) groups.set(ns,[]);
            groups.get(ns).push(t.name);
          }
          return new ComicDetails({title:'Atlas',tags:groups});
        }};
      }
    ''';
    cache(s.scriptUrl, s.version, '''
      $source
      Nhentai.prototype.sendAuthRequest=async()=>({status:200,body:JSON.stringify({
        title:{pretty:'Atlas'},tags:${jsonEncode(rows)},num_pages:1,pages:[{thumbnail:'/1.jpg'}]
      })});
    ''');
    final book = await library.detailsById(s, '42');
    final expected = [
      for (final row in rows) "${groups[row['type']]}:${row['name']}",
    ];
    expect(book.tags, expected);
    final request = SourceRequest(
      scriptUrl: s.scriptUrl, key: s.key, version: s.version,
      comicId: '42', title: 'Atlas', metadata: book,
    );
    final restored = SourceRequest.fromJson(jsonDecode(jsonEncode(request.toJson())));
    expect((await library.previewBook(restored)).tags, expected);
    final queued = ConvertTask(
      id: 'atlas', url: request.taskUri.toString(),
      options: const ConvertOptions(), sourceRequest: restored,
    );
    final resumed = ConvertTask.fromJson({
      ...queued.toJson(persist: true),
      'title': 'Atlas',
      'tags': expected.take(4).toList(),
    });
    expect(resumed.meta!.tags, expected);
  }, skip: sdk == null);

  test('MangaDex retains original Japanese and localized tags from the same response', () async {
    final script = Platform.environment['EH2PDF_VENERA_TEST_MANGADEX'];
    final s = VeneraSource(
      'manga_dex',
      'MangaDex',
      'fixture',
      Uri.parse(defaultVeneraIndex).resolve('manga_dex.js').toString(),
    );
    final code = script == null
        ? '''
      class Example extends ComicSource {
        key='manga_dex';
        api={parseComic:data=>({
          id:data.id,
          title:data.attributes.title.en,
          altTitles:data.attributes.altTitles,
          tags:data.attributes.tags.map(t=>t.attributes.name.en),
          tagNames:Object.fromEntries(data.attributes.tags.filter(t=>t.attributes.name.zh).map(t=>[t.attributes.name.en,t.attributes.name.zh])),
        })};
        search={load:()=>({comics:[this.api.parseComic(record)],maxPage:1})};
        comic={loadInfo:()=>{const book=this.api.parseComic(record);return new ComicDetails({title:book.title,altTitles:book.altTitles,tags:{Tags:book.tags},tagNames:book.tagNames});}};
      }
    '''
        : File(script).readAsStringSync();
    cache(s.scriptUrl, s.version, '''
      const record={id:'atlas',relationships:[],attributes:{title:{en:'Sanya'},altTitles:[{'ja-ro':'Sanya'},{ja:'山野'}],
        tags:[{attributes:{name:{en:'Nature',zh:'自然'}}},
              ...Array.from({length:270},(_,i)=>({attributes:{name:{en:'Atlas'+i,zh:'图谱'+i}}}))],status:'completed'}};
      const fetch=async url=>({ok:true,json:async()=>url.includes('/feed?')?{data:[],total:0}:
        url.includes('/statistics/')?{statistics:{}}:url.includes('/manga?')?{data:[record],total:1}:{data:record}});
      $code
    ''');
    final row = (await library.searchPage(s, 'atlas', 1)).books.single;
    expect(row.title, '山野');
    expect(row.tags, contains('Nature'));
    expect(row.tagNames['Nature'], '自然');
    final detail = await library.detailsById(s, 'atlas');
    expect(detail.title, '山野');
    expect(detail.tagNames['Tags:Nature'], '自然');
    final merged = detail.withFallback(row);
    expect(merged.tags, containsAll([for (var i = 0; i < 270; i++) 'Tags:Atlas$i']));
    expect(merged.tags, isNot(contains('Atlas269')));
    expect(merged.tagNames['Tags:Atlas269'], '图谱269');
  }, skip: sdk == null);

  test(
    'counts are shared for one profile and sum only complete chapter manifests',
    () async {
      final s = fixture('manifest', '''
      comic={
        loadInfo:async id=>{
          await Network.get('$root/header/'+id,{});
          return new ComicDetails({title:'Herbarium',maxPage:id==='declared'?46:null,chapters:{first:'Spring',second:'Autumn'}});
        },
        loadEp:async(id,ep)=>{
          await Network.get('$root/manifest/'+ep,{});
          return {images: id==='partial' && ep==='second' ? [] : (ep==='first'?['a','b']:['a','b','c'])};
        }
      };
    ''');
      final other = s.withProfile(library.createAccount(s, 'Second').id);
      expect(library.cachedPageCount(s, 'atlas'), isNull);
      Future<int?> header(String id) => library.resolvePageCount(
        s,
        id,
        CancelToken(),
        includeChapters: false,
      );
      expect(await header('declared'), 46);
      expect(await header('atlas'), isNull);
      expect(await header('atlas'), isNull);
      expect(received['/header/atlas'], hasLength(1));
      expect(received.containsKey('/manifest/first'), isFalse);
      expect(
        await Future.wait([
          library.resolvePageCount(s, 'atlas', CancelToken()),
          library.resolvePageCount(s, 'atlas', CancelToken()),
        ]),
        [5, 5],
      );
      expect(received['/manifest/first'], hasLength(1));
      expect(received['/manifest/second'], hasLength(1));
      expect(library.cachedPageCount(s, 'atlas'), 5);
      expect(library.cachedPageCount(other, 'atlas'), isNull);
      const metadata = BookMetadata(
        japaneseTitle: '植物図鑑',
        tags: ['subject:atlas'],
      );
      final snapshot = library.metadataForQueue(s, 'atlas', metadata)!;
      final reloaded = BookMetadata.fromJson(snapshot.toJson());
      expect(reloaded.pageCount, 5);
      expect(reloaded.tags, metadata.tags);
      expect(reloaded.japaneseTitle, metadata.japaneseTitle);
      expect(
        library.metadataForQueue(other, 'atlas', metadata)?.pageCount,
        isNull,
      );
      expect(library.metadataForQueue(s, 'atlas', null), isNull);
      expect(
        await library.resolvePageCount(other, 'partial', CancelToken()),
        isNull,
      );
      expect(library.cachedPageCount(other, 'partial'), isNull);
      await expectLater(
        library.resolvePageCount(s, 'unused', CancelToken()..cancel()),
        throwsA(anything),
      );
      expect(received.keys, isNot(contains('/a')));
    },
    skip: sdk == null,
  );

  test('known book count, selected chapter and pinned quality have independent caches', () async {
    final s = fixture('scoped', """
      settings={size:{type:'select',default:'normal'}};
      comic={
        loadInfo:async id=>{
          await Network.get('$root/detail');
          return {title:'Field guide',pageCount:83,chapters:{A:'Spring',B:'Autumn'}};
        },
        loadEp:async(_,ep)=>{
          await Network.get('$root/ch/'+ep);
          return {images:Array(ep==='A'?(this.loadSetting('size')==='compact'?2:3):7).fill('leaf')};
        }
      };
    """);
    SourceRequest request(String chapter, [String quality = 'normal']) =>
        SourceRequest(
          key: s.key,
          version: s.version,
          scriptUrl: s.scriptUrl,
          comicId: 'album',
          title: 'Field guide',
          chapterId: chapter,
          qualityKey: 'size',
          qualityValue: quality,
        );
    Future<int?> count(SourceRequest? chapter) => library.resolvePageCount(
      s,
      'album',
      CancelToken(),
      includeChapters: false,
      chapter: chapter,
    );
    expect(await count(null), 83);
    expect(await Future.wait([count(request('A')), count(request('A'))]), [
      3,
      3,
    ]);
    expect(await count(request('B')), 7);
    expect(await count(request('A', 'compact')), 2);
    expect(library.cachedPageCount(s, 'album', chapter: request('A')), 3);
    expect(library.cachedPageCount(s, 'album'), 83);
    expect(received['/detail'], hasLength(1));
    expect(received['/ch/A'], hasLength(2));
    expect(received['/ch/B'], hasLength(1));
    final other = s.withProfile(library.createAccount(s, 'Second').id);
    expect(
      library.cachedPageCount(other, 'album', chapter: request('A')),
      isNull,
    );
  }, skip: sdk == null);

  test('LANraragi metadata labels and numeric aliases describe the work, not list or chapter totals', () async {
    final s = fixture('labels', """
      rows=()=>({maxPage:900,comics:[
        new Comic({id:'1',title:'One',description:'页数: 127 | Read later'}),
        new Comic({id:'2',title:'Two',numPages:21}),
        new Comic({id:'3',title:'Three',total_views:9000,description:'章节数: 8 | Views: 21'}),
        new Comic({id:'4',title:'Four',pagecount:'1,024'}),
        new Comic({id:'5',title:'Five',description:'Pages: 1,2'})
      ]});
      search={load:this.rows}; favorites={loadComics:this.rows};
      comic={loadInfo:id=>new ComicDetails({title:'One',tags:id==='wn'?new Map([['頁數',['36頁']],['章節',['12']]]):{Pages:['127']}})};
    """);
    for (final page in [
      await library.searchPage(s, 'leaf', 1),
      await library.favorites(s),
    ]) {
      expect(page.books.map((b) => b.pageCount), [127, 21, null, 1024, null]);
    }
    expect(
      await library.resolvePageCount(
        s,
        '1',
        CancelToken(),
        includeChapters: false,
      ),
      127,
    );
    expect(
      await library.resolvePageCount(
        s,
        'wn',
        CancelToken(),
        includeChapters: false,
      ),
      36,
    );
  }, skip: sdk == null);

  test('a failed refresh reports a safe reason and can be retried', () async {
    final s = fixture('retrycount', """
      comic={loadInfo:async()=>{
        const r=await Network.get('$root/count-retry');
        if(!this.loadData('seen')){
          this.saveData('seen',true);
          throw Error('HTTP 429 from https://invalid.example/?key=private-test-value');
        }
        return {title:'Leaves',pageCount:12};
      }};
    """);
    await expectLater(
      library.resolvePageCount(s, 'leaf', CancelToken()),
      throwsA(
        isA<VeneraPageCountException>()
            .having(
              (e) => e.reason,
              'reason',
              VeneraPageCountFailure.rateLimited,
            )
            .having((e) => e.statusCode, 'http', 429)
            .having(
              (e) => e.toString(),
              'message',
              isNot(contains('private-test-value')),
            ),
      ),
    );
    expect(await library.resolvePageCount(s, 'leaf', CancelToken()), 12);
    expect(received['/count-retry'], hasLength(2));
  }, skip: sdk == null);

  final officialScripts =
      Platform.environment['EH2PDF_VENERA_TEST_LOGIN_SOURCES'];

  VeneraSource withOfficialScript(String id, String transport) {
    final url = Uri.parse(defaultVeneraIndex).resolve('$id.js').toString();
    final script = File(p.join(officialScripts!, '$id.js')).readAsStringSync();
    cache(url, 'daily-fixture', '$script\n$transport');
    return VeneraSource(id, id, 'daily-fixture', url);
  }

  test('official Zaimanhua waits for check-in, retries a business error and isolates concurrent accounts', () async {
    final s = withOfficialScript('zaimanhua', '''
      const send = Network.sendRequest.bind(Network);
      Network.sendRequest = (method,url,...rest) => send(method,
        url.endsWith('/task/sign_in') ? '$root/daily-submit' : '$root/daily-search',...rest);
      const init = Zaimanhua.prototype.init;
      Zaimanhua.prototype.init = function(){
        init.call(this); this.account.login = name=>this.saveData('token',name);
      };
    ''');
    final a = s, b = s.withProfile('B');
    await library.addProfile(s, 'B');
    await library.saveSettings(a, {'signTask': true});
    await library.search(a, 'guest', 1);
    expect(dailyAccounts, isEmpty);
    await library.login(a, ['A', 'fixture']);
    await library.login(b, ['B', 'fixture']);
    await library.saveSettings(b, {'signTask': false});
    await library.search(b, 'disabled', 1);
    expect(dailyAccounts, isEmpty);
    await library.testSource(a);
    expect(dailyAccounts, isEmpty);
    signResult = 7;
    await library.search(a, 'denied', 1);
    expect(dailyAccounts, ['Bearer A']);
    signResult = 0;
    dailyStarted = Completer<void>();
    finishDaily = Completer<void>();
    addTearDown(() {
      if (!finishDaily!.isCompleted) finishDaily!.complete();
    });
    final first = library.search(a, 'first', 1);
    await dailyStarted!.future.timeout(const Duration(seconds: 5));
    await library.search(a, 'second', 1);
    expect(dailyAccounts, ['Bearer A', 'Bearer A']);
    await library.saveSettings(b, {'signTask': true});
    final other = library.search(b, 'separate', 1);
    finishDaily!.complete();
    await Future.wait([first, other]);
    await library.search(a, 'again', 1);
    await library.search(b, 'again', 1);
    expect(dailyAccounts, ['Bearer A', 'Bearer A', 'Bearer B']);
  }, skip: sdk == null || officialScripts == null);

  group('official JM check-in', () {
    late VeneraSource s;
    late List<String> messages, calls;
    late Object record, submission;
    late bool encrypt, markOnSubmit;
    late int submitStatus;
    late String mirror;
    String? rawSubmission;
    Object? recordAfterSubmit;
    late List<DiagnosticEntry> logs;

    Future<void> manual() => library.runSettingAction(
      s,
      'dailyCheckIn',
      onMessage: messages.add,
      onDialog: (_, _, _) async => null,
    );
    Future<void> login() => library.login(s, ['71', 'fixture']);

    Future<void> expectManualFailure(
      List<String> included, {
      List<String> without = const [],
    }) => expectLater(
      manual(),
      throwsA(
        isA<StateError>().having(
          (e) => e.toString(),
          'check-in message',
          allOf([
            for (final text in included) contains(text),
            for (final text in without) isNot(contains(text)),
          ]),
        ),
      ),
    );

    setUp(() {
      messages = [];
      calls = [];
      logs = [];
      final previousSink = Diagnostics.sink;
      Diagnostics.sink = logs.add;
      addTearDown(() => Diagnostics.sink = previousSink);
      encrypt = true;
      markOnSubmit = false;
      rawSubmission = null;
      recordAfterSubmit = null;
      submitStatus = 200;
      mirror = 'fixture.jm.test';
      record = {'daily_id': 12};
      submission = {'msg': 'Jcoin:10 EXP:10'};
      // Only redirect the wire. The real SDK and catalog perform login,
      // mirror discovery, signing, encryption, search and the setting action.
      s = withOfficialScript('jm', '''
        for (const name of ['sendRequest','fetchBytes']) {
          const send = Network[name].bind(Network);
          Network[name] = (method,url,...args) =>
            send(method,'$root/jm-fixture/'+url.slice('https://'.length),...args);
        }
      ''');
      jmEndpoint = (req) async {
        final route = req.uri.pathSegments.last;
        final host = req.uri.pathSegments[1];
        final res = req.response;
        calls.add(route);
        if (route == 'newsvr-2025.txt') {
          res.write(
            _jmCiphertext('diosfjckwpqpdfjkvnqQjsik', {
              'Server': [mirror],
            }),
          );
          return;
        }
        final time = req.headers.value('tokenparam')!.split(',').first;
        const apiKey = '185Hcomic3PAPP7R';
        Object envelope(Object value) => {
          'code': 200,
          'data': _jmCiphertext('$time$apiKey', value),
        };
        if (route == 'login') {
          final body = await utf8.decoder.bind(req).join();
          expect(Uri.splitQueryString(body)['username'], '71');
          res.cookies.add(
            Cookie('session', 'fixture')..path = '/jm-fixture/$host/',
          );
          res.write(jsonEncode(envelope({'uid': '71'})));
        } else if (route == 'setting' || route == 'search') {
          res.write(
            jsonEncode(
              envelope(
                route == 'setting'
                    ? {'img_host': 'images.example.test'}
                    : {'total': 0, 'content': []},
              ),
            ),
          );
        } else {
          expect(['daily', 'daily_chk'], contains(route));
          expect(
            req.headers.value('token'),
            md5.convert(utf8.encode('$time$apiKey')).toString(),
          );
          expect(
            req.cookies.any((c) => c.name == 'session' && c.value == 'fixture'),
            isTrue,
          );
          Object reply;
          if (route == 'daily') {
            expect(req.method, 'GET');
            expect(req.uri.queryParameters, {'user_id': '71'});
            reply = record;
          } else {
            expect(req.method, 'POST');
            expect(
              req.headers.contentType?.mimeType,
              'application/x-www-form-urlencoded',
            );
            expect(Uri.splitQueryString(await utf8.decoder.bind(req).join()), {
              'user_id': '71',
              'daily_id': '12',
            });
            res.statusCode = submitStatus;
            reply = submission;
            if (markOnSubmit) {
              final day = DateTime.now()
                  .toUtc()
                  .add(const Duration(hours: 8))
                  .day;
              record = {
                'code': 200,
                'data': {
                  'daily_id': 12,
                  'record': [
                    [
                      {'date': '$day', 'signed': true},
                    ],
                  ],
                },
              };
            }
            if (recordAfterSubmit != null) record = recordAfterSubmit!;
            if (rawSubmission != null) {
              res.write(rawSubmission);
              return;
            }
          }
          res.write(jsonEncode(encrypt ? envelope(reply) : reply));
        }
      };
    });

    test('signed requests use the login route and a confirmed day is idempotent', () async {
      final fields = await library.sourceSettings(s);
      expect(fields['dailyCheckInTask']['title'], '每日自动签到');
      expect(fields['dailyCheckIn']['buttonText'], '签到');
      await expectLater(manual(), throwsStateError);
      expect(calls, isEmpty);
      await login();
      await library.search(s, 'disabled', 1);
      expect(calls, isNot(contains('daily')));
      await manual();
      expect(messages.last, 'Jcoin:10 EXP:10');
      await library.saveSettings(s, {'dailyCheckInTask': true});
      await library.search(s, 'already', 1);
      await manual();
      expect(messages.last, '今日已签到');
      expect(calls.where((r) => r == 'daily_chk'), hasLength(1));
      await library.logout(s);
      await login();
      await library.search(s, 'auto', 1);
      expect(calls.where((r) => r == 'daily_chk'), hasLength(2));
    });

    test(
      'manual check-in honors startup discovery and the selected route',
      () async {
        await library.saveSettings(s, {'refreshDomainsOnStart': false});
        await login();
        expect(calls, isNot(contains('newsvr-2025.txt')));
        mirror = 'www.cdntwice.org'; // This account's signed-in fallback route.
        await library.saveSettings(s, {'refreshDomainsOnStart': true});
        submitStatus = 401;
        await expectLater(
          manual(),
          throwsA(
            predicate((e) => '$e'.contains('提交签到 · 请重新登录当前 JM 账号 · HTTP 401')),
          ),
        );
        expect(calls.where((r) => r == 'newsvr-2025.txt'), hasLength(1));
        expect(calls.where((r) => r == 'daily'), hasLength(1));
        submitStatus = 200;
        await manual();
        expect(messages.last, 'Jcoin:10 EXP:10');
        expect(calls.where((r) => r == 'newsvr-2025.txt'), hasLength(1));
      },
    );

    test(
      'object calendar, failed submission and duplicate preserve account state',
      () async {
        await login();
        encrypt = false;
        record = {
          'code': 200,
          'data': {'daily_id': '12'},
        };
        submission = {
          'code': 403,
          'data': [],
          'errorMsg': 'private-test-value',
        };
        await expectLater(
          manual(),
          throwsA(
            isA<StateError>().having(
              (e) => e.toString(),
              'safe stage and code',
              contains('提交签到 · 站点拒绝此请求 · HTTP 200 · JM 403'),
            ),
          ),
        );
        expect(
          logs.any((l) => l.level == 'error' && l.scope == 'venera/jm'),
          isTrue,
        );
        expect(
          logs.map((e) => e.text).join(),
          isNot(contains('private-test-value')),
        );
        submission = {
          'code': 200,
          'data': {'msg': '今天已經簽到過了'},
        };
        await manual();
        expect(messages.last, '今日已签到');
        await manual();
        expect(calls.where((r) => r == 'daily_chk'), hasLength(2));
      },
    );

    test('an explicit restriction takes precedence over HTTP errors and login hints', () async {
      await login();
      encrypt = false;
      submitStatus = 401;
      const reason = '您的帳號因長期未登入已被限制';
      submission = {
        'code': 403,
        'data': {'errorMsg': '$reason。請先登入會員。Cookie: session=fixture-private'},
      };
      await expectManualFailure(
        [reason, 'HTTP 401', 'JM 403'],
        without: ['fixture-private'],
      );
      expect(calls.where((r) => r == 'daily'), hasLength(1));
      expect(
        logs.map((e) => e.text).join(),
        isNot(contains('fixture-private')),
      );
      expect(
        logs.any((e) => e.level == 'error' && e.scope == 'venera/jm'),
        isTrue,
      );

      encrypt = true;
      submitStatus = 200;
      submission = {'status': 'fail', 'msg': '账号已冻结', 'reason': '审核尚未完成'};
      await expectManualFailure(['审核尚未完成', '账号已冻结']);
      expect(calls.where((r) => r == 'daily'), hasLength(2));
      expect(messages, isEmpty);
    });

    test('only explicit account restrictions are shown as such', () async {
      await login();
      encrypt = false;
      record = {'code': 'ACCOUNT_RESTRICTED', 'reason': '请先完成账户安全审核'};
      await expectManualFailure(['账号受限', '请先完成账户安全审核']);
      expect(logs.map((e) => e.text).join(), isNot(contains('账户安全审核')));
      for (final text in [
        '如果账号被冻结，请联系客服',
        '账号限制已解除',
        '账号未受限制',
        'IP 请求次数受限',
        'Your account is not suspended',
      ]) {
        record = {'code': 403, 'errorMsg': text, 'data': []};
        await expectManualFailure(['站点拒绝此请求'], without: ['账号受限']);
      }
      expect(calls, isNot(contains('daily_chk')));
    });

    test(
      'only empty successful HTTP responses suggest the official client',
      () async {
        await login();
        encrypt = false;
        for (final body in [
          ' ',
          'null',
          '[]',
          '{}',
          '{"code":200}',
          '{"code":200,"data":null}',
          '{"code":200,"data":""}',
          '{"data":{}}',
          '{"code":200,"status":"ok","msg":"","data":[]}',
          '{"code":200,"msg":"success","data":[]}',
          '{"code":200,"msg":"成功","data":[]}',
        ]) {
          rawSubmission = body;
          calls.clear();
          await expectManualFailure(['官方客户端', 'HTTP 200'], without: ['账号受限']);
          expect(calls.where((r) => r == 'daily_chk'), hasLength(1));
          expect(calls.where((r) => r == 'daily'), hasLength(2));
        }
        rawSubmission = '<html>not an API response</html>';
        await expectManualFailure(['无法识别'], without: ['官方客户端']);
        rawSubmission = '';
        submitStatus = 403;
        await expectManualFailure(['HTTP 403'], without: ['官方客户端']);
        rawSubmission = null;
        submitStatus = 200;
        encrypt = true;
        record = <Object>[];
        calls.clear();
        await expectManualFailure(['查询签到记录', '官方客户端']);
        expect(calls, isNot(contains('daily_chk')));
      },
    );

    test(
      'calendar verification surfaces a new restriction and never resubmits',
      () async {
        await login();
        encrypt = false;
        submission = {'code': 200, 'data': []};
        recordAfterSubmit = {
          'code': 403,
          'error': {
            'message': 'Your account has been suspended pending review',
          },
        };
        await expectManualFailure([
          'account has been suspended pending review',
        ]);
        expect(calls.where((r) => r == 'daily_chk'), hasLength(1));
        expect(calls.where((r) => r == 'daily'), hasLength(2));
      },
    );

    test(
      'unconfirmed automated responses allow a retry and never replay a POST',
      () async {
        await login();
        await library.saveSettings(s, {'dailyCheckInTask': true});
        encrypt = false;
        record = {
          'code': 200,
          'data': {'daily_id': 12},
        };
        submission = {'code': 200, 'data': []};
        final notices = <String>[];
        final sub = library.dailyNotices.listen(
          (notice) => notices.add(notice.message),
        );
        addTearDown(sub.cancel);
        await library.search(s, 'auto', 1);
        expect(calls.where((r) => r == 'daily'), hasLength(2));
        expect(calls.where((r) => r == 'daily_chk'), hasLength(1));
        expect(
          logs.any((l) => l.level == 'warning' && l.scope == 'venera/jm'),
          isTrue,
        );
        await library.search(s, 'retry', 1);
        expect(notices.where((n) => n.contains('官方客户端')), hasLength(1));
        submission = {'account_status': 'restricted', 'message': '审核期间暂时停用'};
        await library.search(s, 'limited', 1);
        await library.search(s, 'limited again', 1);
        expect(notices.where((n) => n.contains('审核期间暂时停用')), hasLength(1));
        expect(logs.map((e) => e.text).join(), isNot(contains('审核期间暂时停用')));
        submission = {'code': 200, 'data': []};
        markOnSubmit = true;
        await manual();
        expect(messages.last, '今日已签到');
        await manual();
        expect(calls.where((r) => r == 'daily_chk'), hasLength(5));
      },
    );

    test(
      'an expired session or invalid record never submits or stamps the day',
      () async {
        await login();
        encrypt = false;
        record = {'code': 200, 'data': [], 'errorMsg': '請先登入會員'};
        await expectLater(
          manual(),
          throwsA(predicate((e) => '$e'.contains('请重新登录当前 JM 账号'))),
        );
        record = {'code': 200, 'data': 'invalid base64'};
        await expectLater(
          manual(),
          throwsA(predicate((e) => '$e'.contains('查询签到记录 · 站点返回无法识别的数据'))),
        );
        final day = DateTime.now().toUtc().add(const Duration(hours: 8)).day;
        record = {
          'daily_id': 12,
          'record': [
            [
              {'date': day, 'signed': true},
            ],
          ],
        };
        await manual();
        expect(messages.last, '今日已签到');
        expect(calls, isNot(contains('daily_chk')));
      },
    );
  }, skip: sdk == null || officialScripts == null);

  test('official EH dawn event completes after a result and uses its UTC day stamp', () async {
    final s = withOfficialScript('ehentai', '''
      Ehentai.prototype.init = function(){
        this.account.login=()=>true;
        this.search={load:()=>{this.checkEHEvent();return {comics:[],maxPage:1};}};
      };
      const get = Network.get.bind(Network);
      Network.get = (url,headers)=>get('$root/dawn-news',headers);
    ''');
    final messages = <String>[];
    final subscription = library.dailyNotices.listen((notice) {
      expect(notice.source.profileId, s.profileId);
      messages.add(notice.message);
    });
    addTearDown(subscription.cancel);
    await library.saveSettings(s, {'ehevent': true});
    await library.search(s, 'guest', 1);
    await library.saveSettings(s, {'ehevent': false});
    await library.login(s, ['fixture', 'fixture']);
    await library.search(s, 'disabled', 1);
    expect(received['/dawn-news'], isNull);
    await library.saveSettings(s, {'ehevent': true});
    newsChallenge = true;
    await library.search(s, 'challenge', 1);
    expect(messages, isEmpty);
    newsChallenge = false;
    await library.search(s, 'a', 1);
    await library.search(s, 'b', 1);
    expect(received['/dawn-news'], hasLength(2));
    expect(messages, ['Fixture dawn reward']);
  }, skip: sdk == null || officialScripts == null);

  test(
    'official WNACG mirror choices survive worker restart only after Apply',
    () async {
      final s = withOfficialScript('wnacg', '''
      const request = Network.fetchBytes.bind(Network);
      Network.fetchBytes = (method,url,...args)=>request(method,'$root/mirror-list',...args);
    ''');
      await library.saveSettings(s, {'refreshDomainsOnStart': false});
      Future<List> options() async =>
          (await library.sourceSettings(s))['domainSelection']['options']
              as List;
      Future<void> refresh(int choice) => library.runSettingAction(
        s,
        'refreshDomains',
        onMessage: (_) {},
        onDialog: (_, _, actions) async {
          expect(actions, hasLength(2));
          return choice;
        },
      );
      expect(await options(), hasLength(1));
      await refresh(0);
      expect(await options(), hasLength(1));
      await refresh(1);
      expect((await options()).last['text'], 'second.example.test');
      await library.saveSettings(s, {'domainSelection': '2'});
      expect(
        Uri.parse(await library.webLoginUrl(s)).host,
        'second.example.test',
      );
      expect(received['/mirror-list'], hasLength(2));
      final b = s.withProfile('B');
      await library.addProfile(s, 'B');
      expect(
        (await library.settings(b))['domainSelection']['options'],
        hasLength(1),
      );
      expect(
        (await library.sourceSettings(b))['domainSelection']['options'],
        hasLength(3),
      );
      await library.sourceSettings(b);
      expect(received['/mirror-list'], hasLength(3));
      await library.saveSettings(b, {'domainSelection': '2'});
      final port = ReceivePort(), previousBroker = SystemRoutes.broker;
      final broker = port.sendPort;
      SystemRoutes.broker = broker;
      addTearDown(() {
        SystemRoutes.broker = previousBroker;
        port.close();
      });
      final base = Config.dirOverride, key = CredentialVault.isolateKey;
      await library.webLoginUrl(b);
      final before = received['/mirror-list']!.length;
      expect(before, 3);
      final url = await _loginUrlInCoordinator(base, key, broker, b);
      expect(Uri.parse(url).host, 'second.example.test');
      expect(received['/mirror-list'], hasLength(before));
    },
    skip: sdk == null || officialScripts == null,
  );

  test('official EH encounter appears only for a permitted gallery event and a signed-in opted-in account', () async {
    await Config(settings: AppSettings(globalProxy: root)).save();
    final s = withOfficialScript('ehentai', '''
      ${await galleryFixture()}
      Ehentai.prototype.init = function(){this.account.login=()=>true;};
    ''');
    Future<VeneraDetails> read() => library.detailsById(s, '42/0123456789');
    encounterHref = 'https://hentaiverse.org/?s=Battle';
    await library.saveSettings(s, {'hvevent': true});
    expect((await read()).encounterUrl, isNull);
    await library.login(s, ['fixture', 'fixture']);
    final details = await read();
    expect(
      details
          .withFallback(const VeneraBook('42', 'book'))
          .encounterUrl
          .toString(),
      encounterHref,
    );
    encounterHref = null;
    expect((await read()).encounterUrl, isNull);
    encounterHref = 'https://alt.hentaiverse.org/';
    final alternate = await library.detailsByLink(
      s,
      'https://exhentai.org/g/42/0123456789/',
    );
    expect(alternate.encounterUrl.toString(), encounterHref);
    expect(lastGalleryHost, 'exhentai.org');
    encounterHref = 'https://hentaiverse.org.other.example/?s=Battle';
    expect((await read()).encounterUrl, isNull);
    encounterHref = 'https://alt.hentaiverse.org/';
    await library.saveSettings(s, {'hvevent': false});
    expect((await read()).encounterUrl, isNull);
  }, skip: sdk == null || officialScripts == null);

  test('Happy exposes its image quality select on home and clears cache via callback', () async {
    final s = withOfficialScript('happy', '');
    final quality = (await library.capabilities(s)).quality!;
    expect(quality.key, 'imageQuality');
    expect(quality.options.map((o) => o.value), ['web', 'original']);
    await library.saveSettings(s, {'imageQuality': 'original'});
    expect((await library.capabilities(s)).quality!.value, 'original');
    expect(
      (await library.sourceSettings(s)).keys,
      unorderedEquals(['commentOrder', 'cacheTTL', 'wipeCache']),
    );
    final messages = <String>[];
    await library.runSettingAction(
      s,
      'wipeCache',
      onDialog: (_, _, _) async => null,
      onMessage: messages.add,
    );
    expect(messages, ['已清除全部缓存']);
  }, skip: sdk == null || officialScripts == null);
  for (final key in ['hitomi', 'jcomic']) {
    test('$key downloads every page in the reader in a fresh worker', () async {
      final url = Uri.parse(defaultVeneraIndex).resolve('$key.js').toString();
      final scriptFile = officialScripts == null
          ? null
          : File(p.join(officialScripts, '$key.js'));
      if (scriptFile?.existsSync() == true && key == 'jcomic') {
        final src = scriptFile!.readAsStringSync();
        cache(url, 'fixture', '''
          $src
          const origGet = Network.get.bind(Network);
          Network.get = (u, h) => origGet(u.includes('/page/') ? '$root/art-page' : u, h);
          const origInit = JComic.prototype.init;
          JComic.prototype.init = function() {
            origInit?.call(this);
            const origOnImageLoad = this.comic.onImageLoad;
            this.comic.onImageLoad = (u, cid, eid) => {
              const cfg = origOnImageLoad(u, cid, eid);
              if (cfg.onLoadFailed) {
                const origFail = cfg.onLoadFailed;
                cfg.onLoadFailed = () => {
                  const next = origFail();
                  return {...next, url: next.url === 'https://backup.jcomic.test/art' ? '$root/art-2.png' : next.url};
                };
              }
              return cfg;
            };
          };
        ''');
      } else {
        final reader = key == 'hitomi' ? '''
          galleryCache=null;
          comic={
            loadInfo:async id=>{
              await Network.get('$root/art-info');
              this.galleryCache={gid:id,files:['$root/art-1.png','$root/art-2.png']};
              return {title:'Atlas'};
            },
            loadEp:async id=>{
              if(!this.galleryCache || String(this.galleryCache.gid)!==String(id)) await this.comic.loadInfo(id);
              return {images:this.galleryCache.files.map(x=>x)};
            }
          };
        ''' : '''
          _fallbacks=new Map();
          comic={
            parallelImageDownloads:true,
            onImageLoad:url=>{
              const fb=this._fallbacks.get(url);
              const cfg={url};
              if(fb) cfg.onLoadFailed=()=>({url:fb==='https://backup.jcomic.test/art'?'$root/art-2.png':fb});
              return cfg;
            },
            loadEp:async()=>{
              const doc=new HtmlDocument((await Network.get('$root/art-page')).body);
              const images=[];
              for(const e of doc.querySelectorAll('img.comic-thumb')){
                const u=(e.attributes.src||e.attributes['data-src']||'').trim();
                if(!u) continue;
                images.push(u);
                const fb=(e.attributes['data-fallback']||'').trim();
                if(fb) this._fallbacks.set(u,fb);
              }
              doc.dispose();
              return {images};
            }
          };
        ''';
        cache(url, 'fixture', "class Atlas extends ComicSource {key='$key'; $reader}");
      }
      final images = await library.download(
        SourceRequest(scriptUrl: url, key: key, version: 'fixture', comicId: '7', title: 'Atlas'),
        Directory(p.join(dir.path, 'images')), CancelToken(), (_, _) {},
      );
      expect(images, hasLength(2));
      expect(received['/art-1.png'], hasLength(1));
      expect(received['/art-2.png'], hasLength(1));
      if (key == 'jcomic') expect(received['/deleted-image'], hasLength(1));
      if (key == 'hitomi') expect(received['/art-info'], hasLength(1));
    }, skip: sdk == null);
  }

  test('LANraragi can read public folders and surfaces a protected server response', () async {
    final url = Uri.parse(defaultVeneraIndex).resolve('lanraragi.js').toString();
    final source = VeneraSource('lanraragi', 'LANraragi', 'fixture', url);
    final guest = source.withProfile(VeneraLibrary.guestProfileId);
    final scriptFile = officialScripts == null
        ? null
        : File(p.join(officialScripts, 'lanraragi.js'));
    if (scriptFile?.existsSync() == true) {
      final src = scriptFile!.readAsStringSync();
      cache(url, source.version, '''
        $src
        const origGet = Network.get.bind(Network);
        Network.get = async (u, h) => {
          if (u.endsWith('/api/categories') && u.startsWith('$root/public')) {
            return {status: 200, body: JSON.stringify([{id: 'shelf', name: 'Shelf', search: ''}])};
          }
          if (u.includes('/api/search?') && u.startsWith('$root/public')) {
            return {status: 200, body: JSON.stringify({data: [{arcid: '1', title: 'Atlas', tags: 'maps', pagecount: 1}], recordsFiltered: 1})};
          }
          return origGet(u, h);
        };
      ''');
      await library.saveSettings(guest, {'api': '$root/public'});
    } else {
      cache(url, source.version, '''
        class Library extends ComicSource {
          key='lanraragi';
          _err=null;
          settings={api:{type:'input',title:'server',default:'$root/public'}};
          account={loginWithCookies:{fields:['apiKey'],validate:()=>false}};
          async init(){
            this._err=null;
            const r=await Network.get(this.loadSetting('api')+'/api/categories');
            if(r.status!==200) this._err=Error('Invalid status code: '+r.status);
          }
          favorites={multiFolder:true,publicFolders:true,
            loadFolders:()=>{if(this._err) throw this._err; return {folders:{shelf:'Shelf'}};},
            loadComics:()=>({comics:[{id:'1',title:'Atlas',tags:['maps']}],maxPage:1})};
        }
      ''');
    }
    expect((await library.capabilities(guest)).publicFavoriteFolders, isTrue);
    expect((await library.favoriteFolders(guest)).single.id, 'shelf');
    expect((await library.favorites(guest, folder: 'shelf')).books.single.tags, ['maps']);
    await library.saveSettings(source, {'api': '$root/private'});
    await expectLater(library.favoriteFolders(source), throwsA(predicate((e) => e.toString().contains('401'))));
    expect(library.isSignedIn(source), isFalse);
  }, skip: sdk == null);

  test('source init can replace a setting definition with its live default', () async {
    final s = fixture('live_default', '''
      settings = {host:{type:'input',title:'host',default:'initial.test'}};
      init() { this.settings.host = 'published.test'; }
      comic = {loadInfo:() => new ComicDetails({title:this.loadSetting('host')})};
    ''');
    expect((await library.detailsById(s, '1')).title, 'published.test');
    await library.saveSettings(s, {'host': 'chosen.test'});
    expect((await library.detailsById(s, '1')).title, 'chosen.test');
  }, skip: sdk == null);

  test('Komga exports all detail tags after its twelve-tag list preview', () async {
    final url = Uri.parse(defaultVeneraIndex).resolve('komga.js').toString();
    final s = VeneraSource('komga', 'Komga', 'fixture', url);
    final script = File(p.join(officialScripts!, 'komga.js')).readAsStringSync();
    cache(url, s.version, '''
      const record={id:'atlas',metadata:{title:'Atlas',tags:Array.from({length:300},(_,i)=>'Tree'+i)},
        media:{status:'READY',mediaType:'application/zip',pagesCount:2}};
      $script
      Komga.prototype.buildUrl=path=>'$root'+path;
      Komga.prototype.getJson=async()=>record;
      Komga.prototype.init=function(){this.search.load=()=>({comics:[this.parseBook(record)],maxPage:1});};
    ''');
    final row = (await library.searchPage(s, 'atlas', 1)).books.single;
    expect(row.tags, hasLength(12));
    final exported = (await library.detailsById(s, row.id)).withFallback(row);
    expect(exported.tags, unorderedEquals([for (var i = 0; i < 300; i++) '标签:Tree$i']));
  }, skip: sdk == null || officialScripts == null);

  test('Picacg merges flat preview tags and categories into their detail groups', () async {
    final url = Uri.parse(defaultVeneraIndex).resolve('picacg.js').toString();
    final s = VeneraSource('picacg', 'Picacg', 'fixture', url);
    final script = File(p.join(officialScripts!, 'picacg.js')).readAsStringSync();
    cache(url, s.version, '''
      const record={_id:'atlas',title:'Atlas',author:'Ada',_creator:{name:'Leaf'},pagesCount:2,
        updated_at:'2025-09-01',thumb:{fileServer:'$root',path:'cover.jpg'},
        tags:Array.from({length:290},(_,i)=>'Hill'+i),categories:['Nature']};
      $script
      Picacg.prototype.init=function(){
        this.search.load=()=>({comics:[this.parseComic(record)],maxPage:1});
        this.buildHeaders=()=>({});
        Network.get=async url=>({status:200,body:JSON.stringify({data:
          url.includes('/eps?')?{eps:{pages:1,docs:[]}}:
          url.endsWith('/recommendation')?{comics:[]}:{comic:record}})});
      };
    ''');
    final row = (await library.searchPage(s, 'atlas', 1)).books.single;
    expect(row.tags, containsAll(['Hill289', 'Nature']));
    final exported = (await library.detailsById(s, row.id)).withFallback(row);
    expect(exported.tags, unorderedEquals([
      'Author:Ada', 'Categories:Nature', for (var i = 0; i < 290; i++) 'Tags:Hill$i',
    ]));
  }, skip: sdk == null || officialScripts == null);

  test('official JM keeps album totals in search, favorites and details without enumerating chapters', () async {
    final url = Uri.parse(defaultVeneraIndex).resolve('jm.js').toString();
    final s = VeneraSource('jm', 'JM', 'fixture', url);
    final script = File(p.join(officialScripts!, 'jm.js')).readAsStringSync();
    // Keep the official list and detail parsers. Replace only its external transport and login.
    cache(
      url,
      'fixture',
      """$script
      JM.prototype.init=function(){this.account.login=()=>true;};
      Object.defineProperty(JM.prototype,'baseUrl',{get:()=>'$root'});
      JM.prototype.get=async function(url){
        await Network.get(url);
        const row={id:51,name:'Field notes',author:'A',category:{},category_sub:{},total_photos:'1053'};
        if(url.includes('/search?')) return JSON.stringify({content:[row],total:160});
        if(url.includes('/favorite?')) return JSON.stringify({list:[row],total:20});
        if(url.includes('/album?id=')) return JSON.stringify({name:'Field notes',total_photos:'1053',total_views:12000,
          tags:Array.from({length:280},(_,i)=>'Field'+i), related_list:[],
          series:[{id:'41',sort:1},{id:'42',sort:2}]});
        if(url.includes('/chapter?id=41')) return JSON.stringify({images:['a.jpg','b.jpg']});
        throw Error('unexpected endpoint');
      };
    """,
    );
    await library.login(s, ['fixture', 'fixture']);
    expect(
      (await library.searchPage(s, 'leaf', 1)).books.single.pageCount,
      1053,
    );
    expect(
      (await library.favorites(s, folder: '0')).books.single.pageCount,
      1053,
    );
    final details = await library.detailsById(s, 'jm51');
    expect(details.pageCount, 1053);
    expect(details.tags, containsAll([for (var i = 0; i < 280; i++) 'Tag:Field$i']));
    expect(
      await library.resolvePageCount(
        s,
        '51',
        CancelToken(),
        includeChapters: false,
      ),
      1053,
    );
    expect(received.containsKey('/chapter'), isFalse);
    final chapter = SourceRequest(
      scriptUrl: url,
      key: s.key,
      version: s.version,
      comicId: '51',
      chapterId: '41',
      title: 'Part one',
    );
    expect(
      await library.resolvePageCount(s, '51', CancelToken(), chapter: chapter),
      2,
    );
    expect(received['/chapter'], hasLength(1));
  }, skip: sdk == null || officialScripts == null);

  test(
    'official HComic keeps num_pages before constructing its catalog records',
    () async {
      final url = Uri.parse(defaultVeneraIndex).resolve('hcomic.js').toString();
      final source = VeneraSource('hcomic', 'HComic', 'fixture', url);
      final script = File(p.join(officialScripts!, 'hcomic.js'))
          .readAsStringSync();
      final className = RegExp(r'class (\w+) extends ComicSource')
          .firstMatch(script)![1];
      cache(url, source.version, '''$script
      $className.prototype.getHtml = async function(url) {
        const row={id:12,title:{display:'Field guide'},comic_source:'fixture',media_id:8,num_pages:37};
        const data=url.includes('/comics/')?{comic:row}:{comics:[row]};
        return 'data: [null, '+JSON.stringify({data})+'], form: {}';
      };
    ''');
      final row = (await library.searchPage(source, 'leaf', 1)).books.single;
      expect(row.pageCount, 37);
      expect(
        await library.resolvePageCount(
          source,
          row.id,
          CancelToken(),
          includeChapters: false,
        ),
        37,
      );
    },
    skip: sdk == null || officialScripts == null,
  );

  test('page counts remain readable when sources supply browser compression headers', () async {
    final s = fixture('compression', """
      comic={loadInfo:async id=>{
        const r=await Network.get('$root/encoded-count',{'Accept-Encoding':id});
        return {title:'Leaves',pageCount:JSON.parse(r.body).page_count};
      }};
    """);
    for (final encodings in ['gzip, deflate, br, zstd', 'br', 'identity']) {
      expect(await library.resolvePageCount(s, encodings, CancelToken()), 77);
    }
  }, skip: sdk == null);

  test(
    'gallery diagnostics report a signed-out profile without a site request',
    () async {
      const gallery = VeneraSource(
        'ehentai',
        'EH',
        'local',
        officialGalleryScript,
      );
      final other = gallery.withProfile(
        library.createAccount(gallery, 'Garden').id,
      );
      final check = await library.checkGallerySites(other);
      expect(check.loginDetermined, isTrue);
      expect(check.loggedIn, isFalse);
      expect(check.exhentaiOk, isFalse);
      expect(await library.testAccount(other), VeneraProbeStatus.signedOut);
      const custom = VeneraSource(
        'ehentai',
        'Custom',
        '1',
        'https://example.test/ehentai.js',
      );
      await expectLater(
        library.checkGallerySites(custom),
        throwsUnsupportedError,
      );
      expect(received, isEmpty);
    },
  );

  test('probes distinguish a successful public API, rejected and verified profiles, and unsupported checks', () async {
    final s = fixture('checks', '''
      search={load:async()=>{await Network.get('$root/search',{});return {comics:[]};}};
      account={login:async(user)=>{await Network.get('$root/login?id='+user,{});return true;}};
      favorites={loadComics:async()=>{const r=await Network.get('$root/private',{});if(r.status===401)throw Error('Login expired');return {comics:[]};}};
    ''');
    final other = s.withProfile(library.createAccount(s, 'Another').id);
    expect(await library.testSource(s), VeneraProbeStatus.available);
    expect(await library.testAccount(s), VeneraProbeStatus.signedOut);
    await library.login(s, ['A', 'fixture']);
    await library.login(other, ['B', 'fixture']);
    expect(await library.testAccount(s), VeneraProbeStatus.available);
    expect(await library.testAccount(other), VeneraProbeStatus.signedOut);
    expect(library.isSignedIn(other), isTrue);
    expect(received['/private'], ['user=A', 'user=B']);
    final noProbe = fixture('offline', "comic={loadInfo: id=>({title:id})};");
    expect(await library.testSource(noProbe), VeneraProbeStatus.unsupported);
    expect(await library.testAccount(noProbe), VeneraProbeStatus.unsupported);
    final noEndpoint = fixture('local', "search={load:()=>({comics:[]})};");
    expect(
      await library.testSource(noEndpoint),
      VeneraProbeStatus.inconclusive,
    );
  }, skip: sdk == null);
}
