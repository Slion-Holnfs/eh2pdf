import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:ui' show IsolateNameServer;

import 'package:crypto/crypto.dart';
import 'package:archive/archive.dart' as ar;
import 'package:dio/dio.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/platform/network_route.dart';
import 'package:eh2pdf_app/services/browser_login_snapshot.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;

import 'support/tls_server.dart';

void main() {
  final suiteDirectory = Config.dirOverride;
  const library = VeneraLibrary.instance;
  late Directory temp;
  late HttpServer server;
  late String root;
  final image = img.encodePng(img.Image(width: 8, height: 12));
  var served = 0;
  String? servedQuality, servedAccount;
  Completer<void>? entered, release;
  setUp(() async {
    temp = await Directory.systemTemp.createTemp('venera-library-');
    Config.dirOverride = temp.path;
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    root = 'http://127.0.0.1:${server.port}';
    served = 0;
    entered = release = null;
    servedAccount = null;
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
  settings={enabled:{type:'switch',title:'启用',default:true},
    image_quality:{type:'select',title:'图片质量',default:'/w640',options:[{value:'/w640',text:'640p'},{value:'',text:'原图'}]}
  };
  account={login:async(user,pass)=>{
    await Network.get('$root/session/'+encodeURIComponent(user));
    if(pass!=='valid') throw Error('rejected');
  }};
  favorites={multiFolder:true,
    loadFolders:async()=>({folders:new Map([['reading','Reading']])}),
    loadNext:async(next,folder)=>{
      const r=await Network.get('$root/current');
      return {comics:[{id:next??folder,title:r.body}],next:next?null:'page-two'};
    }
  };
  search={loadNext:async(q,_,next)=>({comics:[new Comic({id:next??'1',title:q})],next:'2'})};
  comic={
    link:{domains:['127.0.0.1'],linkToId:url=>url.split('/').pop()},
    loadInfo:async id=>{
      const doc=new HtmlDocument('<div><p>'+id+'</p></div>');
      const title=doc.querySelector('div').querySelector('p').text;
      doc.dispose();
      return new ComicDetails({title,chapters:new Map([['卷',new Map([['ep','一']])]])});
    },
    loadEp:async()=>({images:['$root/page']}),
    onImageLoad:()=>({headers:{'x-test':'source','x-quality':this.loadSetting('image_quality') || 'original'},onResponse:bytes=>bytes})
  };
}
''');
        case '/session/A':
        case '/session/B':
          res.cookies.add(
            Cookie('active', req.uri.pathSegments.last)..path = '/',
          );
        case '/hold':
          entered?.complete();
          await release?.future;
        case '/current':
          res.write(
            req.cookies.where((c) => c.name == 'active').firstOrNull?.value ??
                'guest',
          );
        case '/external.js':
          res.write('''class WebSource extends ComicSource {
            key='other';
            account={loginWithWebview:{url:'$root/web-login',checkStatus:(url,title)=>url.endsWith('/profile')&&title==='Member'}};
            comic={loadInfo:id=>({title:id})};
          }''');
        case '/web-login':
          res.statusCode = 302;
          res.headers.set(
            'Location',
            req.cookies.any((c) => c.name == 'sid' && c.value == 'valid')
                ? '/profile'
                : '/guest',
          );
        case '/profile':
          res.write('<title>Member</title>');
        case '/guest':
          res.write('<title>Guest</title>');
        case '/daily-event':
          served++;
          res.statusCode = 503;
        case '/metadata':
          served++;
          final body = await utf8.decodeStream(req);
          if (req.method == 'POST' &&
              req.headers.contentType?.mimeType == 'application/json' &&
              req.headers['x-source-flags']?.join(',').replaceAll(' ', '') == 'first,second' &&
              jsonDecode(body)['method'] == 'gdata') {
            res.write('ok');
          } else {
            res.statusCode = 400;
          }
        case '/direct-cover':
          res.add(image);
        case '/archive.zip':
          served++;
          final zip = ar.Archive()
            ..addFile(ar.ArchiveFile.bytes('10.png', image))
            ..addFile(ar.ArchiveFile.bytes('2.png', image));
          res.add(ar.ZipEncoder().encode(zip));
        case '/page':
          if (req.headers.value('x-test') != 'source') {
            res.statusCode = 403;
          } else {
            entered?.complete();
            if (release != null) await release!.future;
            served++;
            servedQuality = req.headers.value('x-quality');
            servedAccount = req.cookies
                .where((c) => c.name == 'active')
                .firstOrNull
                ?.value;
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
    Config.dirOverride = suiteDirectory;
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
  test(
    'catalog preview distinguishes empty, offline, and partial results',
    () async {
      await library.setRepositories([]);
      await expectLater(
        library.watchCatalogPreview(),
        emitsInOrder([isEmpty, emitsDone]),
      );

      await library.setRepositories(['$root/missing']);
      await expectLater(
        library.watchCatalogPreview(),
        emitsInOrder([isEmpty, emitsError(anything), emitsDone]),
      );

      await library.setRepositories(['$root/missing', '$root/catalog']);
      await expectLater(
        library.watchCatalogPreview(),
        emitsInOrder([isEmpty, hasLength(2), emitsError(anything), emitsDone]),
      );
    },
  );
  // Set this to the pinned Prime assets/init.js to run without Internet.
  // A built desktop plugin must also be on the native library search path.
  final sdk = Platform.environment['EH2PDF_VENERA_TEST_SDK'];
  Future<void> seedSdk() async {
    const sdkUrl =
        'https://raw.githubusercontent.com/venera-app/venera-prime/a5545b17d6a7f4c18f0d612239b56de624cd5738/assets/init.js';
    final cache = Directory(p.join(Config.dataDirPath, 'venera', 'scripts'))
      ..createSync(recursive: true);
    final key = sha256.convert(utf8.encode(jsonEncode([sdkUrl, '2.8.1'])));
    await File(sdk!).copy(p.join(cache.path, key.toString()));
  }

  VeneraSource seedSource(String key, String fields, {bool official = false}) {
    final url = official
        ? Uri.parse(defaultVeneraIndex).resolve('$key.js').toString()
        : '$root/$key.js';
    final hash = sha256.convert(
      utf8.encode(jsonEncode([veneraStorageUrl(url), '1'])),
    );
    File(p.join(Config.dataDirPath, 'venera', 'scripts', hash.toString()))
        .writeAsStringSync(
          'class Fixture extends ComicSource { key="$key"; $fields }',
        );
    return VeneraSource(key, key, '1', url);
  }

  test('source settings execute only the chosen callback and keep drafts private to that action', () async {
    await seedSdk();
    final s = seedSource('actions', '''
      translation={zh_CN:{Run:'运行',Apply:'应用',Test:'测试'}};
      settings={
        code:{type:'input',title:'编号',default:'A1',validator:'^[A-Z][0-9]+\$'},
        enabled:{type:'switch',default:true}, amount:{type:'select',default:0,options:[0,2]},
        action:{type:'callback',title:'Test',buttonText:'Run',callback:()=>{
          UI.showDialog('Test','Choose',[{text:'Cancel'}, {text:'Apply',style:'filled',callback:()=>{
            Network.get('$root/current').then(()=>{this.saveData('result',this.loadSetting('code'));
              UI.showMessage(String(this.loadSetting('amount')));});
          }}]);
        }}
      };
      comic={loadInfo:()=>({title:this.loadData('result')??'empty'})};
    ''');
    final fields = await library.sourceSettings(s);
    expect(fields['action'], {
      'type': 'callback',
      'title': '测试',
      'buttonText': '运行',
    });
    expect(fields['amount']['value'], 0);
    expect(fields['code']['validator'], r'^[A-Z][0-9]+$');
    await expectLater(
      library.saveSettings(s, {'enabled': false, 'code': 'secret'}),
      throwsFormatException,
    );
    await expectLater(
      library.saveSettings(s, {'action': true}),
      throwsFormatException,
    );
    expect((await library.settings(s))['enabled']['value'], true);
    final messages = <String>[];
    Future<void> invoke(int? selected) => library.runSettingAction(
      s,
      'action',
      values: {'code': 'D2', 'amount': 2},
      onMessage: messages.add,
      onDialog: (title, content, actions) async {
        expect(title, '测试');
        expect(content, 'Choose');
        expect(actions.last, {'text': '应用', 'style': 'filled'});
        return selected;
      },
    );
    await invoke(null);
    await invoke(0);
    expect(messages, isEmpty);
    expect((await library.detailsById(s, '1')).title, 'empty');
    await invoke(1);
    expect(messages, ['2']);
    expect((await library.detailsById(s, '1')).title, 'D2');
    expect((await library.settings(s))['code']['value'], 'A1');

    final cancel = CancelToken(),
        shown = Completer<void>(),
        choice = Completer<int?>();
    final pending = library.runSettingAction(
      s,
      'action',
      cancel: cancel,
      onMessage: messages.add,
      onDialog: (_, _, _) {
        shown.complete();
        return choice.future;
      },
    );
    await shown.future;
    final stopped = expectLater(pending, throwsA(isA<DioException>()));
    cancel.cancel();
    await stopped;
    choice.complete(1);
    expect(messages, ['2']);
  }, skip: sdk == null);

  test(
    'Android WebView merges HttpOnly cookies and isolates malformed attributes',
    () {
      final url = Uri.parse('https://www.wnacg.com/users-login.html');
      final result = parseAndroidLoginCookies(
        [
          'prefs=dark; Domain=.wnacg.com; Path=/; Secure',
          'obsolete=secret; SameSite=invalid',
          'sid=fixture=token; HttpOnly=invalid',
          'foreign=secret; Domain=foreign.invalid',
        ],
        'sid=fixture=token; prefs=dark; cf_clearance=gate',
        url,
      );
      expect(result.map((c) => c['name']), ['prefs', 'sid', 'cf_clearance']);
      final session = result[1];
      expect(session['value'], 'fixture=token');
      expect(session['httpOnly'], isTrue);
      expect(session['secure'], isTrue);
      expect(session['domain'], isNull);
      expect(session['path'], '/');
      expect(wnacgSessionCookie(result.last), isFalse);
      final scoped = parseAndroidLoginCookies(
        [],
        'sid=fixture',
        url.resolve('/account/login'),
      );
      expect(scoped.single['path'], '/account');
    },
  );

  test(
    'Picacg keeps API failure categories and only returns a safe machine code',
    () {
      PicacgLoginException error(
        int status,
        String message, [
        String code = '1004',
      ]) => PicacgLoginException.fromResponse(
        status,
        jsonEncode({'error': code, 'message': message}),
      )!;
      expect(
        error(400, 'invalid email or password').reason,
        PicacgLoginFailure.credentials,
      );
      expect(error(400, 'invalid timestamp').reason, PicacgLoginFailure.clock);
      expect(error(401, 'request denied', 'some private text').code, isNull);
      expect(error(403, 'request denied').reason, PicacgLoginFailure.denied);
      expect(error(429, '').reason, PicacgLoginFailure.rateLimited);
      expect(error(503, '').reason, PicacgLoginFailure.unavailable);
      expect(
        PicacgLoginException.fromResponse(200, '<html></html>')?.reason,
        PicacgLoginFailure.invalidResponse,
      );
      expect(
        PicacgLoginException.fromResponse(
          400,
          '{"error":"1002","message":"validation error"}',
        )?.code,
        '1002',
      );
      expect(
        PicacgLoginException.fromResponse(200, '{"data":{"token":"ok"}}'),
        isNull,
      );
    },
  );

  test(
    'WNACG publishes only a confirmed browser session for the selected account',
    () async {
      await seedSdk();
      final site = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => site.close(force: true));
      final origin = 'http://127.0.0.1:${site.port}';
      var state = 'signedIn', protectedGets = 0, passwordPosts = 0;
      site.listen((req) async {
        final res = req.response;
        if (req.method == 'POST') passwordPosts++;
        final sid = req.cookies
            .where((c) => c.name == 'session')
            .firstOrNull
            ?.value;
        if (req.uri.path == '/identity') {
          res.write('$sid/${req.headers.value(HttpHeaders.userAgentHeader)}');
        } else {
          protectedGets++;
          if (state == 'challenge') {
            res.statusCode = 403;
          } else if (state == 'expired' || sid != 'valid=token') {
            res.write('<p>您沒有權限，需要登錄！</p>');
          } else if (state == 'mixed' && req.uri.path.contains('users_fav')) {
            res.write('<p>您沒有權限，需要登錄！</p>');
          } else if (state == 'folders' || state == 'mixed') {
            res.write(
              req.uri.path.contains('addfav')
                  ? '<select name="favc_id"></select>'
                  : '<main></main>',
            );
          } else {
            res.write(
              state == 'menu'
                  ? '''<a href="javascript:void(0)" onclick="Mui.box.show('/users-logout.html')">登出</a>'''
                  : '<a href="/users-logout.html">登出</a>',
            );
          }
        }
        await res.close();
      });
      final fields =
          '''
      get _configured(){return (this.loadSetting('server') || '$origin').trim().replace(/\\/+\$/,'');}
      get baseUrl(){const c=this._configured;return /^https:\\/\\/wnacg\\.com(?::443)?\$/i.test(c)&&this.loadData('_browserOrigin')==='https://www.wnacg.com'?'https://www.wnacg.com':c;}
      get loginOrigin(){return this._configured.replace(/^https:\\/\\/wnacg\\.com(?::443)?\$/i,'https://www.wnacg.com');}
      settings={server:{type:'input',default:'$origin'}};
      account=(()=>{const self=this;return {loginWithWebview:{get url(){return self.loginOrigin+'/users-login.html';},checkStatus:(u)=>typeof u==='string'&&u.startsWith(self.loginOrigin+'/')&&!/\\/users-login/.test(u),onLoginSuccess:()=>self.saveData('_browserOrigin',self.loginOrigin)}};})();
      comic={loadInfo:async id=>({title:(await Network.get(this.baseUrl+'/identity',{})).body})};
    ''';
      final source = seedSource('wnacg', fields, official: true);
      final other = source.withProfile(
        library.createAccount(source, 'second').id,
      );
      final caps = await library.capabilities(source);
      expect(caps.formLogin, isFalse);
      expect(caps.webLogin, isTrue);
      final loginForm = await library.webLoginForm(source);
      expect(loginForm.fields, ['Cookie']);
      expect(loginForm.url.toString(), await library.webLoginUrl(source));
      expect(
        (await library.capabilities(seedSource('wnacg', fields))).webLogin,
        isTrue,
      );
      await library.saveSettings(other, {'server': 'https://wnacg.com'});
      expect(
        await library.webLoginUrl(other),
        'https://www.wnacg.com/users-login.html',
      );
      await library.saveSettings(other, {'server': origin});
      BrowserLoginSnapshot page({
        String? url,
        String? session,
        bool logout = false,
        bool form = false,
        bool? membership,
      }) => BrowserLoginSnapshot(
        url: Uri.parse(url ?? '$origin/users-home.html'),
        title: '',
        cookies: [
          {'name': 'cf_clearance', 'value': 'gate', 'path': '/'},
          if (session != null)
            {
              'name': 'session',
              'value': session,
              'httpOnly': true,
              'path': '/',
            },
        ],
        localStorage: {},
        userAgent: 'FixtureWebView',
        hasAccountLogout: logout,
        hasLoginForm: form,
        wnacgMembership: membership,
      );
      final login = await library.beginBrowserLogin(other);
      expect(login.url.toString(), '$origin/users-login.html');
      expect(
        await login.accept(
          page(
            url: 'https://foreign.invalid/',
            session: 'valid=token',
            logout: true,
          ),
        ),
        isFalse,
      );
      expect(
        await login.accept(page(url: '$origin/users-login.html', form: true)),
        isFalse,
      );
      expect(protectedGets, 0);
      expect(
        await login.accept(page(session: 'expired', logout: true)),
        isFalse,
      );
      state = 'challenge';
      expect(await login.accept(page(logout: true)), isFalse);
      await expectLater(
        login.accept(page(session: 'valid=token')),
        throwsStateError,
      );
      expect(library.isSignedIn(other), isFalse);
      expect(
        await login.accept(page(session: 'valid=token', logout: true)),
        isTrue,
      );
      expect(library.isSignedIn(source), isFalse);
      expect(
        (await library.detailsById(other, '1')).title,
        'valid=token/FixtureWebView',
      );
      expect(await library.testAccount(other), VeneraProbeStatus.inconclusive);
      state = 'expired';
      expect(await library.testAccount(other), VeneraProbeStatus.signedOut);
      await expectLater(
        library.loginWebSession(other, {'Cookie': 'session=bad'}),
        throwsStateError,
      );
      final cancelled = await library.beginBrowserLogin(other);
      cancelled.cancel();
      expect(await cancelled.accept(page(session: 'expired')), isFalse);
      expect(
        (await library.detailsById(other, '1')).title,
        'valid=token/FixtureWebView',
      );
      // The AJAX form can stay on screen and a second network client can see
      // a guest page while the WebView's own protected request succeeded.
      state = 'expired';
      final observed = await library.beginBrowserLogin(other);
      final beforeBrowserProof = protectedGets;
      expect(
        await observed.accept(page(membership: true, form: true)),
        isFalse,
      );
      expect(
        await observed.accept(page(session: 'guest', membership: false)),
        isFalse,
      );
      expect(
        await observed.accept(
          page(
            url: 'https://foreign.invalid/users-login.html',
            session: 'valid=token',
            membership: true,
          ),
        ),
        isFalse,
      );
      expect(
        await observed.accept(
          page(
            url: '$origin/users-login.html',
            session: 'valid=token',
            membership: true,
            form: true,
          ),
        ),
        isTrue,
      );
      expect(protectedGets, beforeBrowserProof);
      expect(
        (await library.detailsById(other, '1')).title,
        'valid=token/FixtureWebView',
      );
      expect(await library.testAccount(other), VeneraProbeStatus.signedOut);
      state = 'folders';
      final beforeChange = protectedGets;
      await expectLater(
        library.loginWebSession(source, {
          'Cookie': 'session=valid=token',
        }, expectedUrl: 'https://different.invalid/users-login.html'),
        throwsStateError,
      );
      expect(protectedGets, beforeChange);
      await library.loginWebSession(source, {
        'Cookie': 'Cookie: theme=dark; session=valid=token',
      }, expectedUrl: login.url.toString());
      expect(await library.testAccount(source), VeneraProbeStatus.available);
      state = 'mixed';
      expect(await library.testAccount(source), VeneraProbeStatus.available);
      await expectLater(
        library.loginWebSession(source, {
          'Cookie': 'session=bad\r\nInjected: x',
        }),
        throwsStateError,
      );
      expect(await library.testAccount(source), VeneraProbeStatus.available);
      expect(passwordPosts, 0);
      state = 'menu';
      expect(await library.testAccount(source), VeneraProbeStatus.available);
      final samePage = await library.beginBrowserLogin(source);
      expect(
        await samePage.accept(
          page(
            url: '$origin/users-login.html',
            session: 'valid=token',
            form: true,
          ),
        ),
        isTrue,
      );
    },
    skip: sdk == null,
  );

  test(
    'Venera JSON metadata POSTs keep Content-Type and repeated fields on fixed and automatic routes',
    () async {
      await seedSdk();
      final source = seedSource('metadata', '''
      search={load:async()=>{
        const reply=await Network.post('$root/metadata',{'Content-Type':'application/json','x-source-flags':['first','second']},{method:'gdata'});
        if(reply.status!==200 || reply.body!=='ok') throw Error('Metadata request failed');
        return {comics:[],maxPage:1};
      }};
    ''');
      for (final automatic in [false, true]) {
        await Config(
          settings: AppSettings(
            sourceDirectEnabled: true,
            directSourceUrls: [source.scriptUrl],
            autoRoute: automatic,
          ),
        ).save();
        expect(await library.search(source, 'a', 1), isEmpty);
      }
      expect(served, 2);
    },
    skip: sdk == null,
  );

  test(
    'gallery availability ignores the optional daily event but ordinary searches retain it',
    () async {
      await seedSdk();
      final source = seedSource('ehentai', '''
      settings={ehevent:{type:'switch',title:'Daily event',default:true}};
      search={load:async()=>{
        if(this.loadSetting('ehevent')) await Network.get('$root/daily-event');
        await Network.get('$root/profile');
        return {comics:[],maxPage:1};
      }};
    ''', official: true);
      await library.saveSettings(source, {'ehevent': true});
      expect(await library.testSource(source), VeneraProbeStatus.available);
      expect(served, 0);
      await library.search(source, 'a', 1);
      expect(served, 1);
    },
    skip: sdk == null,
  );

  test(
    'ExHentai access checks and failed searches preserve the signed-in profile',
    () async {
      await seedSdk();
      final source = seedSource('ehentai', '''
      settings={domain:{type:'select',default:'exhentai.org',options:[{value:'exhentai.org'}]}};
      account={login:async()=>{
        Network.setCookies('https://exhentai.org',[{name:'igneous',value:'fixture-ex',path:'/'}]);
      }};
      async onLoadFailed(){
        const ex = await Network.getCookies('https://exhentai.org');
        if (!Array.isArray(ex) || !ex.some(c => c.name === 'igneous' && c.value)) {
          Network.setCookies('https://exhentai.org', []);
        }
        throw Error('You may not have permission to access this page.');
      }
      search={load:async()=>{
        await Network.get('$root/profile');
        await this.onLoadFailed();
      }};
    ''', official: true);
      await library.saveSettings(source, {'domain': 'exhentai.org'});
      expect(await library.testSource(source), VeneraProbeStatus.signedOut);
      await library.login(source, ['fixture', 'fixture']);
      Account account() =>
          library.galleryAccount(source, site: EhSite.exhentai);
      expect(account().igneous, 'fixture-ex');
      expect(await library.testSource(source), VeneraProbeStatus.inconclusive);
      await expectLater(library.search(source, 'a', 1), throwsStateError);
      expect(library.isSignedIn(source), isTrue);
      expect(account().igneous, 'fixture-ex');
    },
    skip: sdk == null,
  );

  test('SDK diagnostics and remote search failures reach the caller with the correct task', () async {
    await seedSdk();
    final source = seedSource('journal', '''
      search={load:async()=>{
        console.warn('cached fixture index');
        await Network.get('$root/missing?access_token=fixture-private-query');
        throw Error('fixture search rejected');
      }};
      account={login:async(user,pass)=>{console.error(pass); throw Error(user==='known'?'failed to login':pass);}};
    ''');
    final entries = <DiagnosticEntry>[];
    final previous = Diagnostics.sink;
    Diagnostics.sink = entries.add;
    addTearDown(() => Diagnostics.sink = previous);
    await Diagnostics.forTask('search-fixture', () => expectLater(
      library.search(source, 'title', 1), throwsStateError));
    expect(entries.any((e) => e.level == 'warning' && e.message.contains('cached fixture index')), isTrue);
    expect(entries.any((e) => e.level == 'warning' && e.message.contains('404')), isTrue);
    final failure = entries.singleWhere((e) => e.level == 'error');
    expect(failure.scope, 'venera/journal');
    expect(failure.taskId, 'search-fixture');
    expect(failure.message, contains('fixture search rejected'));
    expect(failure.stackTrace, contains('journal.js:'));
    expect(entries.any((e) => e.level == 'debug'), isTrue);
    await expectLater(library.login(source, ['fixture-user', 'fixture-private-password']), throwsStateError);
    expect(entries.any((e) => e.level == 'error' && e.message.startsWith('login')), isTrue);
    await expectLater(library.login(source, ['known', 'fixture-private-password']), throwsStateError);
    expect(entries.any((e) => e.level == 'error' && e.message.contains('图源拒绝了登录凭据')), isTrue);
    expect(entries.map((e) => e.text).join('\n'), isNot(contains('fixture-private')));
  }, skip: sdk == null);

  test('official Picacg login reports the failed TLS host without exposing credentials', () async {
    await seedSdk();
    final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(closed.close);
    var attempts = 0;
    closed.listen((socket) {
      attempts++;
      socket.destroy();
    });
    final source = seedSource('picacg', '''
      settings={base_url:{type:'input',default:'https://127.0.0.1:${closed.port}'}};
      get apiBaseUrl(){const v=String(this.loadSetting('base_url')??'').trim();return (v||this.settings.base_url.default).replace(/\\/+\$/,'');}
      account={login:(user,password)=>Network.post(this.apiBaseUrl+'/auth/sign-in',
        {http_client:'dart:io'},JSON.stringify({email:String(user??'').trim(),password}))};
    ''', official: true);
    library.setAccountProxy(source, 'direct');
    await library.saveSettings(source, {'base_url': '   '});
    await expectLater(
      library.login(source, ['fixture-user', 'fixture-password']),
      throwsA(
        isA<VeneraLoginConnectionException>()
            .having((e) => e.host, 'host', '127.0.0.1')
            .having((e) => e.certificateFailure, 'certificate failure', false),
      ),
    );
    expect(attempts, 2);
    expect(library.isSignedIn(source), isFalse);
    await library.saveSettings(source, {'base_url': root});
    await expectLater(library.login(source, ['u', 'p']), throwsStateError);
    expect(library.isSignedIn(source), isFalse);
    library.setAccountProxy(source, 'socks5h://localhost:1080');
    expect(library.accountProxy(source), 'socks5h://localhost:1080');
  }, skip: sdk == null);

  final realScripts = Platform.environment['EH2PDF_VENERA_TEST_LOGIN_SOURCES'];
  test('official catalog scripts expose their working login routes', () async {
    await seedSdk();
    Future<VeneraSource> load(String key) async {
      final src = seedSource(key, '', official: true);
      final hash = sha256.convert(
        utf8.encode(jsonEncode([src.identityUrl, src.version])),
      );
      await File(
        p.join(realScripts!, '$key.js'),
      ).copy(p.join(Config.dataDirPath, 'venera', 'scripts', hash.toString()));
      return src;
    }

    final wn = await load('wnacg');
    expect((await library.capabilities(wn)).formLogin, isFalse);
    expect(
      await library.webLoginUrl(wn),
      'https://www.wnacg.com/users-login.html',
    );
    await library.saveSettings(wn, {'domain0': 'configured.example'});
    expect(
      await library.webLoginUrl(wn),
      'https://configured.example/users-login.html',
    );
    final pica = await load('picacg');
    expect((await library.capabilities(pica)).formLogin, isTrue);
    expect(await library.loginFields(pica), hasLength(2));
    final local = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(local.close);
    local.listen((socket) => socket.destroy());
    library.setAccountProxy(pica, 'direct');
    await library.saveSettings(pica, {
      'base_url': ' https://127.0.0.1:${local.port}/ ',
    });
    await expectLater(
      library.login(pica, ['local-user', 'local-password']),
      throwsA(
        isA<VeneraLoginConnectionException>().having(
          (e) => e.host,
          'host',
          '127.0.0.1',
        ),
      ),
    );
  }, skip: sdk == null || realScripts == null);

  // The optional TLS fixture uses a CA trusted only by the isolated test
  // process. The source worker uses its regular certificate verification.
  final tlsDir = Platform.environment['EH2PDF_VENERA_TEST_TLS_DIR'];
  test('remote HTTP web login is rejected before opening or importing a session', () async {
    await seedSdk();
    final source = seedSource('cleartext', '''
      account={loginWithWebview:{url:'http://login.example.test/login',checkStatus:()=>true},
        loginWithCookies:{fields:['Cookie'],validate:()=>true}};
    ''');
    await expectLater(library.webLoginUrl(source), throwsFormatException);
    await expectLater(library.webLoginFields(source), throwsFormatException);
    await expectLater(library.beginBrowserLogin(source), throwsFormatException);
    await expectLater(
      library.loginWebSession(source, {'Cookie': 'session=fixture'}),
      throwsStateError,
    );
    final moved = seedSource('moved', '''
      account={loginWithWebview:{url:'https://new.example.test/login',checkStatus:()=>true},
        loginWithCookies:{fields:['Cookie'],validate:()=>true}};
    ''');
    await expectLater(
      library.loginWebSession(moved, {'Cookie': 'fixture'}, expectedUrl: 'https://old.example.test/login'),
      throwsStateError,
    );
    expect(library.isSignedIn(moved), isFalse);
    expect(library.isSignedIn(source), isFalse);
  }, skip: sdk == null);

  test('public HTTP sources work while credentials and automatic re-login stay protected', () async {
    await seedSdk();
    final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => proxy.close(force: true));
    final paths = <String>[];
    proxy.listen((request) async {
      paths.add(request.uri.path);
      await request.drain<void>();
      await request.response.close();
    });
    const target = 'http://source.example.test';
    final source = seedSource('legacy', '''
      account={login:async(user,pass)=>{
        if(this.loadData('account')) await Network.post('$target/re-login',{},pass);
        return true;
      }};
      search={load:async(q)=>{
        await Network.get('$target/'+q,q==='private'?{Authorization:'fixture'}:{});
        return {comics:[],maxPage:1};
      }};
      favorites={loadComics:()=>{throw Error('Login expired')}};
    ''');
    library.setAccountProxy(source, 'http://127.0.0.1:${proxy.port}');
    expect(await library.search(source, 'public', 1), isEmpty);
    await expectLater(library.search(source, 'private', 1), throwsStateError);
    await library.login(source, ['local', 'fixture']);
    await expectLater(library.favorites(source), throwsStateError);
    expect(paths, ['/public']);
  }, skip: sdk == null);

  test('Venera rejects HTTPS downgrades and cross-origin login body redirects before the next hop', () async {
    await seedSdk();
    final context = await testServerTls(tlsDir!);
    final secure = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, context);
    final plain = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final other = await HttpServer.bindSecure(InternetAddress.loopbackIPv4, 0, context);
    addTearDown(() => secure.close(force: true));
    addTearDown(() => plain.close(force: true));
    addTearDown(() => other.close(force: true));
    var next = 'http://127.0.0.1:${plain.port}/receive';
    var redirects = 0, received = 0;
    for (final server in [plain, other]) {
      server.listen((req) async {
        received++;
        await req.drain<void>();
        await req.response.close();
      });
    }
    secure.listen((req) async {
      redirects++;
      await req.drain<void>();
      await req.response.redirect(Uri.parse(next), status: 307);
    });
    final target = 'https://127.0.0.1:${secure.port}/start';
    final source = seedSource('redirects', '''
      account={login:async(user,pass)=>{await Network.post('$target',{},pass);}};
      search={load:async()=>{await Network.get('$target');return {comics:[],maxPage:1};}};
    ''');
    library.setAccountProxy(source, 'direct');
    await expectLater(library.login(source, ['local', 'fixture']), throwsStateError);
    await expectLater(library.search(source, 'public', 1), throwsStateError);
    next = 'https://127.0.0.1:${other.port}/receive';
    await expectLater(library.login(source, ['local', 'fixture']), throwsStateError);
    expect(redirects, 3);
    expect(received, 0);
    expect(library.isSignedIn(source), isFalse);
  }, skip: sdk == null || tlsDir == null);

  test('the catalog Picacg login signs one UTF-8 POST and keeps passwords on the selected API', () async {
    await seedSdk();
    final source = seedSource('picacg', '', official: true);
    final hash = sha256.convert(
      utf8.encode(jsonEncode([source.identityUrl, source.version])),
    );
    final catalogScript = await File(p.join(realScripts!, 'picacg.js'))
        .readAsString();
    await File(p.join(Config.dataDirPath, 'venera', 'scripts', hash.toString()))
        .writeAsString(catalogScript);
    final signingKey = RegExp(r"let key = '([^']+)'")
        .firstMatch(catalogScript)![1]!
        .replaceAll(r'\\', '\\');
    final ctx = await testServerTls(tlsDir!);
    final api = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      ctx,
    );
    final other = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      ctx,
    );
    addTearDown(() => api.close(force: true));
    addTearDown(() => other.close(force: true));
    var foreignRequests = 0, loginRequests = 0, redirect = false, status = 200;
    var reply = '{"data":{"token":"fixture-session"}}';
    final tokens = <String?>[];
    other.listen((req) async {
      foreignRequests++;
      await req.response.close();
    });
    api.listen((req) async {
      if (req.uri.path == '/auth/sign-in') {
        loginRequests++;
        // Dart's Set-Cookie exception would include the raw line and conceal
        // the login result entirely if a gateway returned a malformed cookie.
        req.response.headers.add(
          'set-cookie',
          'invalid=private; HttpOnly=not-valid',
        );
        final bytes = await req.fold<List<int>>(
          [],
          (b, chunk) => b..addAll(chunk),
        );
        expect(req.method, 'POST');
        expect(req.contentLength, bytes.length);
        expect(req.headers.value('http_client'), isNull);
        final timestamp = req.headers.value('time')!;
        final nonce = req.headers.value('nonce')!;
        final appId = req.headers.value('api-key')!;
        expect(
          (int.parse(timestamp) - DateTime.now().millisecondsSinceEpoch ~/ 1000)
              .abs(),
          lessThan(15),
        );
        expect(nonce, matches(RegExp(r'^[a-fA-F0-9]{32}$')));
        final input = 'auth/sign-in$timestamp${nonce}POST$appId'.toLowerCase();
        final expected = Hmac(
          sha256,
          utf8.encode(signingKey),
        ).convert(utf8.encode(input));
        expect(req.headers.value('signature'), expected.toString());
        expect(jsonDecode(utf8.decode(bytes)), {
          'email': '本地账号',
          'password': ' fixture-🔐 ',
        });
        if (redirect) {
          req.response.statusCode = 307;
          req.response.headers.set(
            'location',
            'https://127.0.0.1:${other.port}/auth/sign-in',
          );
        } else {
          req.response.statusCode = status;
          req.response.write(reply);
        }
      } else if (req.uri.path == '/users/favourite') {
        tokens.add(req.headers.value('authorization'));
        req.response.write('{"data":{"comics":{"docs":[],"pages":1}}}');
      } else {
        req.response.statusCode = 404;
      }
      await req.response.close();
    });
    await library.saveSettings(source, {
      'base_url': ' https://127.0.0.1:${api.port}/ ',
    });
    library.setAccountProxy(source, 'direct');
    const credentials = [' 本地账号\n', ' fixture-🔐 '];
    await library.login(source, credentials);
    expect(library.isSignedIn(source), isTrue);
    expect((await library.favorites(source)).books, isEmpty);
    redirect = true;
    await expectLater(library.login(source, credentials), throwsStateError);
    redirect = false;
    status = 400;
    reply = '{"code":400,"error":"1002","message":"validation error","detail":"fixture-🔐"}';
    await expectLater(
      library.login(source, credentials),
      throwsA(
        isA<PicacgLoginException>()
            .having(
              (e) => e.reason,
              'reason',
              PicacgLoginFailure.invalidRequest,
            )
            .having((e) => e.status, 'status', 400)
            .having((e) => e.code, 'code', '1002')
            .having(
              (e) => e.toString(),
              'no echoed password',
              isNot(contains('fixture-🔐')),
            ),
      ),
    );
    status = 200;
    reply = '{"data":{"token":"  "},"detail":"private account"}';
    await expectLater(
      library.login(source, credentials),
      throwsA(
        isA<PicacgLoginException>().having(
          (e) => e.reason,
          'reason',
          PicacgLoginFailure.invalidResponse,
        ),
      ),
    );
    expect((await library.favorites(source)).books, isEmpty);
    status = 201;
    reply = '{"data":{"token":"new-session"}}';
    await library.login(source, credentials);
    expect((await library.favorites(source)).books, isEmpty);
    expect(tokens, ['fixture-session', 'fixture-session', 'new-session']);
    expect(loginRequests, 5);
    expect(foreignRequests, 0);
  }, skip: sdk == null || realScripts == null || tlsDir == null);

  test('separates home quality from editable settings and honors source tag syntax', () async {
    await seedSdk();
    const quality = "quality:{type:'select',default:2,options:[1,2,3]}";
    const searchable = "load:(q)=>({comics:[{id:'1',title:q}]})";
    final plain = seedSource(
      'plain',
      "settings={$quality};search={$searchable,enableTagsSuggestions:true};",
    );
    final caps = await library.capabilities(plain);
    expect(caps.settings, isFalse);
    expect(caps.quality!.options.map((o) => o.value), [1, 2, 3]);
    expect(await library.sourceSettings(plain), isEmpty);
    expect(caps.tagSuggestions, isTrue);
    expect(
      await library.formatSearchTag(plain, 'artist', 'two words'),
      "artist:'two words'",
    );
    expect(await library.formatSearchTag(plain, '', 'solo'), 'solo');
    final custom = seedSource(
      'custom',
      '''
      settings={$quality,lang:{type:'input',default:'en'}};search={$searchable,
      enableTagsSuggestions:true,onTagSuggestionSelected:(ns,t)=>ns+'='+t.replace(/ /g,'_')};''',
    );
    expect((await library.capabilities(custom)).settings, isTrue);
    expect((await library.sourceSettings(custom)).keys, ['lang']);
    await library.saveSettings(custom, {'quality': 3});
    await library.saveSettings(custom, {'lang': 'zh'});
    expect((await library.capabilities(custom)).quality!.value, 3);
    final token = await library.formatSearchTag(custom, 'group', 'two words');
    expect(
      (await library.search(custom, 'lead $token', 1)).single.title,
      'lead group=two_words',
    );
    final disabled = seedSource(
      'disabled',
      "search={$searchable,enableTagsSuggestions:false,onTagSuggestionSelected:()=> 'wrong'};",
    );
    expect((await library.capabilities(disabled)).tagSuggestions, isFalse);
    await expectLater(
      library.formatSearchTag(disabled, 'a', 'b'),
      throwsStateError,
    );
    expect(
      (await library.search(disabled, 'artist:typed', 1)).single.title,
      'artist:typed',
    );
  }, skip: sdk == null);

  test('browser login verifies origin, cookies and local storage before replacing its pinned session', () async {
    await seedSdk();
    final source = seedSource('browser', '''
      account={loginWithWebview:{url:'$root/login',
        checkStatus:async(url,title)=>url.endsWith('/member') && title==='Member' &&
          (await Network.getCookies('$root/member')).some(c=>c.name==='sid' && c.value==='valid'),
        onLoginSuccess:async()=>{
          const token=this.loadData('_localStorage')?.access;
          if(!token) throw Error('missing token');
          if(token==='wait') await Network.get('$root/hold');
          this.saveData('token',token);
        }
      }};
      comic={loadInfo:id=>({title:this.loadData('token')||'guest'})};
    ''');
    BrowserLoginSnapshot page(
      String address,
      String token, {
      String cookie = 'valid',
      String title = 'Member',
    }) => BrowserLoginSnapshot(
      url: Uri.parse(address),
      title: title,
      cookies: [
        {'name': 'sid', 'value': cookie, 'httpOnly': true, 'path': '/'},
      ],
      localStorage: {'access': token},
    );
    final account = source.withProfile(
      library.createAccount(source, 'Second').id,
    );
    final login = await library.beginBrowserLogin(account);
    expect(login.url, Uri.parse('$root/login'));
    expect(
      await login.accept(page('https://idp.invalid/member', 'idp')),
      isFalse,
    );
    expect(
      await login.accept(page('$root/member', 'test', title: 'Guest')),
      isFalse,
    );
    expect(
      await login.accept(page('$root/member', 'test', cookie: 'wrong')),
      isFalse,
    );
    await expectLater(login.accept(page('$root/member', '')), throwsStateError);
    expect(library.isSignedIn(account), isFalse);
    expect(await login.accept(page('$root/member', 'second')), isTrue);
    expect(await login.accept(page('$root/member', 'again')), isFalse);
    expect((await library.detailsById(account, '1')).title, 'second');
    expect((await library.detailsById(source, '1')).title, 'guest');

    final cancelled = await library.beginBrowserLogin(account);
    entered = Completer<void>();
    release = Completer<void>();
    final checking = cancelled.accept(page('$root/member', 'wait'));
    await entered!.future.timeout(const Duration(seconds: 5));
    cancelled.cancel();
    release!.complete();
    expect(await checking, isFalse);
    expect((await library.detailsById(account, '1')).title, 'second');
    final stale = await library.beginBrowserLogin(account);
    await library.logout(account);
    await expectLater(
      stale.accept(page('$root/member', 'old')),
      throwsStateError,
    );
    expect(library.isSignedIn(account), isFalse);
  }, skip: sdk == null);

  test('external browser imports use the provider’s cookie validator and preserve optional fields', () async {
    await seedSdk();
    final source = seedSource('manual', '''
      account={loginWithWebview:{url:'$root/login',checkStatus:()=>false},
        loginWithCookies:{fields:['session','optional'],validate:([value,extra])=>{
          if(value!=='a=b'||extra!=='') return false;
          this.saveData('stored',value);return true;
        }}
      };
      comic={loadInfo:id=>({title:this.loadData('stored')})};
    ''');
    final form = await library.webLoginForm(source);
    expect(form.fields, ['session', 'optional']);
    expect(form.url, Uri.parse('$root/login'));
    final fieldsOnly = seedSource('fieldsOnly', '''
      account={loginWithCookies:{fields:['token'],validate:([token])=>token==='test'}};
    ''');
    final manual = await library.webLoginForm(fieldsOnly);
    expect(manual.url, isNull);
    expect(manual.fields, ['token']);
    await library.loginWebSession(fieldsOnly, {'token': 'test'});
    expect(library.isSignedIn(fieldsOnly), isTrue);
    await expectLater(
      library.loginWebSession(source, {'session': 'bad'}),
      throwsStateError,
    );
    expect(library.isSignedIn(source), isFalse);
    await library.loginWebSession(source, {'session': 'a=b'});
    expect(library.isSignedIn(source), isTrue);
    expect((await library.detailsById(source, '1')).title, 'a=b');
  }, skip: sdk == null);

  test('isolates profile sessions and rejects invalid imports without replacing a valid account', () async {
    await seedSdk();
    final sources = await library.catalog('$root/catalog');
    final source = sources.first;
    await library.addProfile(source, 'B');
    final accountB = source.withProfile('B');
    final web = sources.last;
    expect((await library.settings(web)).containsKey('image_quality'), isFalse);
    await expectLater(
      library.saveSettings(web, {'image_quality': 'original'}),
      throwsFormatException,
    );
    await library.saveSettings(source, {'image_quality': ''});
    expect((await library.settings(source))['image_quality']['value'], '');
    expect(
      (await library.settings(accountB))['image_quality']['value'],
      '/w640',
    );
    await expectLater(
      library.saveSettings(source, {
        'enabled': false,
        'image_quality': 'invalid',
      }),
      throwsFormatException,
    );
    expect((await library.settings(source))['enabled']['value'], true);
    final capabilities = await library.capabilities(source);
    expect([
      capabilities.id,
      capabilities.link,
      capabilities.search,
      capabilities.favorites,
      capabilities.folders,
      capabilities.login,
    ], everyElement(true));
    expect(capabilities.loggedIn, isFalse);
    await expectLater(library.favorites(source), throwsStateError);
    expect(await library.profiles(source), ['default', 'B']);
    expect(await library.profiles(web), ['default']);
    await library.login(source, ['A', 'valid']);
    await library.login(accountB, ['B', 'valid']);
    expect((await library.favoriteFolders(source)).single.id, 'reading');
    final a = await library.favorites(source, folder: 'reading');
    expect(a.books.single.title, 'A');
    expect(a.hasMore, isTrue);
    expect(
      (await library.favorites(accountB, folder: 'reading', page: 2)).books,
      isEmpty,
    );
    final b = await library.favorites(accountB, folder: 'reading');
    expect(b.books.single.title, 'B');
    expect(
      (await library.favorites(source, folder: 'different', page: 2)).books,
      isEmpty,
    );
    final next = await library.favorites(source, folder: 'reading', page: 2);
    expect(next.books.single.id, 'page-two');
    expect(next.hasMore, isFalse);
    await expectLater(
      library.login(source, ['B', 'invalid']),
      throwsStateError,
    );
    expect(
      (await library.favorites(source, folder: 'reading')).books.single.title,
      'A',
    );
    await expectLater(
      library.details(source, 'https://elsewhere.invalid/book/1'),
      throwsStateError,
    );
    expect(
      (await library.detailsById(source, 'https://opaque.invalid/17')).id,
      'https://opaque.invalid/17',
    );
    await library.logout(source);
    expect((await library.capabilities(source)).loggedIn, isFalse);
    expect((await library.capabilities(accountB)).loggedIn, isTrue);
    expect(
      (await library.favorites(accountB, folder: 'reading')).books.single.title,
      'B',
    );
    final other = await library.capabilities(web);
    expect([
      other.favorites,
      other.search,
      other.link,
      other.loggedIn,
    ], everyElement(false));
    expect(other.webLogin, isTrue);
    final fields = await library.webLoginFields(web);
    await expectLater(
      library.loginWebSession(web, {fields.first: 'sid', fields.last: 'nope'}),
      throwsStateError,
    );
    expect((await library.capabilities(web)).loggedIn, isFalse);
    await library.loginWebSession(web, {
      fields.first: 'sid',
      fields.last: 'valid',
    });
    expect((await library.capabilities(web)).loggedIn, isTrue);
  }, skip: sdk == null ? 'Requires native QuickJS and the pinned SDK' : false);

  test('recent providers survive removal of the synthetic entry and stay limited to three', () async {
    await library.setRepositories(['$root/catalog']);
    final sources = await library.catalog('$root/catalog');
    final recent = File(p.join(Config.dataDirPath, 'venera', 'recent.json'));
    recent.writeAsStringSync(
      jsonEncode([sources.first.key, sources.first.scriptUrl]),
    );
    expect(library.recentSources().single.name, sources.first.name);
    recent.writeAsStringSync(
      jsonEncode({
        'sources': [null],
      }),
    );
    expect(library.recentSources(), isEmpty);
    await library.rememberSource(sources.last);
    await library.rememberSource(sources.first.withProfile('alternate'));
    expect(library.recentSources().map((s) => s.key), ['test', 'other']);
    for (final url in ['one', 'two']) {
      await library.rememberSource(
        VeneraSource('test', url, '1', '$root/$url.js'),
      );
    }
    await server.close(force: true);
    expect(library.recentSources().map((s) => s.name), [
      'two',
      'one',
      sources.first.name,
    ]);
    await library.setRepositories([]);
    expect(library.recentSources().map((s) => s.name), ['two', 'one']);
    recent.writeAsStringSync('truncated');
    expect(library.recentSources(), isEmpty);
  });

  test('uses jsDelivr and reopens existing default catalog, recents and accounts offline', () async {
    const oldIndex =
        'https://raw.githubusercontent.com/venera-app/venera-configs/main/index.json';
    final rootDir = Directory(p.join(Config.dataDirPath, 'venera'))
      ..createSync(recursive: true);
    final indexes = Directory(p.join(rootDir.path, 'indexes'))..createSync();
    File(p.join(indexes.path, sha256.convert(utf8.encode(oldIndex)).toString()))
        .writeAsStringSync(
          jsonEncode([
            {
              'key': 'ehentai',
              'name': 'ehentai',
              'fileName': 'ehentai.js',
              'version': '1',
            },
          ]),
        );
    expect(await library.repositories(), [defaultVeneraIndex]);
    await library.setRepositories([
      oldIndex,
      defaultVeneraIndex,
      '$root/catalog',
    ]);
    expect(await library.repositories(), [defaultVeneraIndex, '$root/catalog']);
    final official = library.cachedCatalog(defaultVeneraIndex).single;
    expect(official.scriptUrl, officialGalleryScript);
    expect(official.isEhGallery, isTrue);
    for (final alias in [
      'https://raw.githubusercontent.com/Slion-Holnfs/venera-configs/HEAD/ehentai.js',
      'https://cdn.jsdelivr.net/gh/Slion-Holnfs/venera-configs@HEAD/ehentai.js',
      'https://raw.githubusercontent.com/venera-app/venera-configs/main/ehentai.js',
      'https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/ehentai.js',
      'https://raw.githubusercontent.com/venera-app/venera-configs/HEAD/ehentai.js',
      'https://cdn.jsdelivr.net/gh/venera-app/venera-configs@HEAD/ehentai.js',
    ]) {
      expect(veneraStorageUrl(alias), official.identityUrl);
      expect(veneraFetchUrl(alias), officialGalleryScript);
      expect(veneraStorageAliases(official.scriptUrl), contains(alias));
    }
    expect(
      repositoryIndex('https://github.com/Slion-Holnfs/venera-configs')
          .toString(),
      defaultVeneraIndex,
    );
    expect(
      repositoryIndex('https://github.com/venera-app/venera-configs')
          .toString(),
      defaultVeneraIndex,
    );
    final previous = VeneraSource(
      official.key,
      official.name,
      '0',
      official.identityUrl,
    );
    final other = VeneraSource(official.key, 'other', '1', '$root/ehentai.js');
    final account = library.createAccount(previous, '测试');
    library.selectProfile(previous, account.id);
    expect(library.activeSource(official).profileId, account.id);
    expect(library.accounts(other), hasLength(1));
    expect(other.isEhGallery, isFalse);
    final recent = File(p.join(rootDir.path, 'recent.json'));
    recent.writeAsStringSync(
      jsonEncode({
        'sources': [
          null,
          {
            'key': 'ehentai',
            'url': previous.scriptUrl,
            'name': 'OLD',
            'version': '0',
            'repository': oldIndex,
          },
        ],
      }),
    );
    expect(library.recentSources().single.scriptUrl, officialGalleryScript);
    await library.setRepositories([]);
    expect(await library.repositories(), isEmpty);
    expect(library.recentSources(), isEmpty);
  });

  test('explicit migration pins legacy credentials only to the selected official provider', () async {
    final official = VeneraSource('ehentai', 'EH', '1', officialGalleryScript);
    final other = VeneraSource('ehentai', 'Mirror', '1', '$root/ehentai.js');
    await Config(
      accounts: [
        const Account(
          id: 'legacy',
          name: 'Account',
          ipbMemberId: '42',
          ipbPassHash: 'abc',
          igneous: 'ex',
          throttleSeconds: 5,
        ),
      ],
    ).save();
    expect(() => library.legacyGalleryAccounts(other), throwsUnsupportedError);
    expect(library.legacyGalleryAccounts(official).single.name, 'Account');
    await library.importGalleryAccount(official, 'legacy');
    final selected = library.activeSource(official);
    final credentials = library.galleryAccount(selected, site: EhSite.exhentai);
    expect(credentials.igneous, 'ex');
    expect(credentials.ipbMemberId, '42');
    expect(credentials.throttleSeconds, 5);
    expect(library.isSignedIn(selected), isTrue);
    expect(library.isSignedIn(other), isFalse);
    expect(library.legacyGalleryAccounts(official), isEmpty);
    await library.importGalleryAccount(official, 'legacy');
    expect(library.accounts(official), hasLength(2));
    expect(
      library
          .parseGalleryInputs(
            selected,
            '21/0123456789\nhttps://exhentai.org/s/0123456789/35-1/',
          )
          .urls,
      hasLength(2),
    );
    library.setAccountEnabled(selected, selected.profileId, false);
    expect(
      () => library.resolveGalleryProfile(selected.profileId, EhSite.ehentai),
      throwsStateError,
    );
    await library.removeAccount(official, selected.profileId);
    await library.importGalleryAccount(official, 'legacy');
    expect(library.activeSource(official).profileId, isNot(selected.profileId));
    expect(
      () => library.resolveGalleryProfile(selected.profileId, EhSite.ehentai),
      throwsStateError,
    );
  });

  test('executes source archive hooks, reuses the issued download and handles external dispatch', () async {
    await seedSdk();
    final s = seedSource('zipped', """comic={archive:{
      getArchives:()=>[{id:'zip',title:'Book ZIP',description:'Complete'}, {id:'remote',title:'External'}],
      getDownloadUrl:(cid,aid)=>aid==='remote'?'':'$root/archive.zip'}};""");
    expect((await library.capabilities(s)).archives, isTrue);
    expect((await library.archives(s, 'book')).first.description, 'Complete');
    final dir = Directory(p.join(temp.path, 'venera', '10-1'));
    SourceRequest request(String id) => SourceRequest(
      key: s.key,
      version: s.version,
      scriptUrl: s.scriptUrl,
      title: 'Book',
      comicId: 'book',
      archiveId: id,
    );
    final bytes = <int>[], positions = <(int, int)>[];
    final images = await library.download(
      request('zip'),
      dir,
      CancelToken(),
      (done, total) => positions.add((done, total)),
      onBytes: bytes.add,
    );
    final archiveSize = await File(p.join(dir.path, '.venera-archive.zip')).length();
    expect(bytes.last, archiveSize);
    expect(positions.last.$1, archiveSize);
    bytes.clear();
    expect(images.map(p.basename), [
      'archive-000001.png',
      'archive-000002.png',
    ]);
    expect(await File(images.first).readAsBytes(), image);
    expect(
      await library.download(request('zip'), dir, CancelToken(), (_, _) {}, onBytes: bytes.add),
      images,
    );
    expect(served, 1);
    expect(await clearSourcePages(dir), isPositive);
    expect(dir.existsSync(), isFalse);
    expect(
      await library.download(request('remote'), dir, CancelToken(), (_, _) {}, onBytes: bytes.add),
      isEmpty,
    );
    expect(served, 1);
    expect(bytes, isEmpty);
  }, skip: sdk == null ? 'Requires native QuickJS and the pinned SDK' : false);

  test('a resumed source archive meters only the new bytes arriving over the connection', () async {
    await seedSdk();
    final zip = ar.ZipEncoder().encode(
      ar.Archive()..addFile(ar.ArchiveFile.bytes('leaf.png', image)),
    );
    final split = zip.length ~/ 2;
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final hold = Completer<void>(), started = Completer<void>();
    final ranges = <String?>[];
    origin.listen((req) async {
      final res = req.response;
      final range = req.headers.value('range');
      ranges.add(range);
      res.bufferOutput = false;
      res.headers.set('etag', '"fixture"');
      try {
        if (range == null) {
          res.contentLength = zip.length;
          res.add(zip.sublist(0, split));
          await res.flush();
          await hold.future;
          res.add(zip.sublist(split));
        } else {
          res.statusCode = 206;
          res.headers.set(
            'content-range',
            'bytes $split-${zip.length - 1}/${zip.length}',
          );
          res.contentLength = zip.length - split;
          res.add(zip.sublist(split));
        }
        await res.close();
      } on IOException {
        // The initial connection is deliberately cancelled mid-response.
      }
    });
    addTearDown(() async {
      if (!hold.isCompleted) hold.complete();
      await origin.close(force: true);
    });
    final s = seedSource(
      'ranged',
      """comic={archive:{getDownloadUrl:()=> 'http://127.0.0.1:${origin.port}/leaf.zip'}};""",
    );
    final request = SourceRequest(
      key: s.key,
      version: s.version,
      scriptUrl: s.scriptUrl,
      comicId: 'leaves',
      title: 'Leaves',
      archiveId: 'zip',
    );
    final dest = Directory(p.join(temp.path, 'partial'));
    final cancel = CancelToken();
    final first = library.download(
      request,
      dest,
      cancel,
      (_, _) {},
      onBytes: (n) {
        if (n == split && !started.isCompleted) started.complete();
      },
    );
    await started.future.timeout(const Duration(seconds: 5));
    final part = File(p.join(dest.path, '.venera-archive.part'));
    for (
      var i = 0;
      i < 100 && (!part.existsSync() || part.lengthSync() != split);
      i++
    ) {
      await Future<void>.delayed(const Duration(milliseconds: 10));
    }
    expect(part.lengthSync(), split);
    final interrupted = expectLater(first, throwsA(isA<DioException>()));
    cancel.cancel();
    await interrupted;
    hold.complete();
    final reports = <int>[], positions = <(int, int)>[];
    final files = await library.download(
      request,
      dest,
      CancelToken(),
      (a, b) => positions.add((a, b)),
      onBytes: reports.add,
    );
    expect(ranges, [null, 'bytes=$split-']);
    expect(positions.first, (split, zip.length));
    expect(positions.last, (zip.length, zip.length));
    expect(reports.last, zip.length - split);
    expect(await File(files.single).readAsBytes(), image);
  }, skip: sdk == null);

  test('selected chapters retain their order while image hooks download concurrently', () async {
    await seedSdk();
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => origin.close(force: true));
    var active = 0, peak = 0;
    final requests = <String>[];
    var reject = true;
    origin.listen((req) async {
      requests.add(req.uri.path);
      active++;
      if (active > peak) peak = active;
      try {
        await Future<void>.delayed(const Duration(milliseconds: 80));
        if (req.uri.path == '/first/1' && reject) {
          req.response.statusCode = HttpStatus.serviceUnavailable;
        } else {
          req.response.add(image);
        }
        await req.response.close();
      } finally {
        active--;
      }
    });
    final s = seedSource('chapters', '''
      comic={
        loadInfo:()=>({title:'Fixture',pageCount:99}),
        loadEp:(_,chapter)=>{
          this.activeChapter=chapter;
          return {images:Array.from({length:chapter==='second'?4:2},
            (_,i)=>'http://127.0.0.1:${origin.port}/'+chapter+'/'+i)};
        },
        onImageLoad:(url,_,chapter)=>{
          if (chapter!==this.activeChapter) throw Error('chapter state corrupted');
          const i=Number(url.split('/').pop());
          const w=(chapter==='second'?1:5)+i;
          return {modifyImage:`async function modifyImage(image) {
            await new Promise(resolve => setTimeout(resolve, 10));
            return image.copyRange(0,0,${r'${w}'},1);
          }`};
        }
      };
    ''');
    final task = SourceRequest(
      scriptUrl: s.scriptUrl,
      key: s.key,
      version: s.version,
      comicId: 'edition',
      title: 'Edition',
      chapterIds: const ['second', 'first'],
    );
    final dir = Directory(p.join(temp.path, 'merged'));
    final positions = <(int, int)>[];
    Future<List<String>> download() => library.download(
      task,
      dir,
      CancelToken(),
      (done, total) => positions.add((done, total)),
    );
    expect(
      await library.resolvePageCount(
        s,
        'edition',
        CancelToken(),
        chapter: task,
      ),
      6,
    );
    await expectLater(download(), throwsA(isA<StateError>()));
    expect(peak, 4);
    expect(requests.take(4), everyElement(startsWith('/second/')));
    requests.clear();
    reject = false;
    positions.clear();
    final files = await download();
    expect(requests, ['/first/1']);
    expect(files.map((f) => img.decodePng(File(f).readAsBytesSync())!.width), [
      1,
      2,
      3,
      4,
      5,
      6,
    ]);
    expect(files.map((f) => p.basename(f).substring(0, 6)), [
      '000001',
      '000002',
      '000003',
      '000004',
      '000005',
      '000006',
    ]);
    expect(positions.last, (6, 6));
    expect(
      positions.any((pos) => pos.$1 > 0 && pos.$1 < 6 && pos.$2 > 0),
      isTrue,
      reason: '合并多章节在进入最后一章前也应上报非零预估总页数',
    );
  }, skip: sdk == null);

  test('speed is observable while a single image is still in flight', () async {
    await seedSdk();
    final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final hold = Completer<void>(), first = Completer<int>();
    final continueStream = Completer<void>(), second = Completer<int>();
    final split = image.length ~/ 3;
    origin.listen((req) async {
      final res = req.response;
      res.bufferOutput = false;
      res.add(image.sublist(0, split));
      await res.flush();
      await continueStream.future;
      res.add(image.sublist(split, split * 2));
      await res.flush();
      await hold.future;
      res.add(image.sublist(split * 2));
      await res.close();
    });
    addTearDown(() async {
      if (!continueStream.isCompleted) continueStream.complete();
      if (!hold.isCompleted) hold.complete();
      await origin.close(force: true);
    });
    final s = seedSource(
      'streamed',
      """comic={loadEp:()=>({images:['http://127.0.0.1:${origin.port}/leaf.png']})};""",
    );
    final req = SourceRequest(
      key: s.key,
      version: s.version,
      scriptUrl: s.scriptUrl,
      comicId: '1',
      title: 'Leaf',
    );
    final dest = Directory(p.join(temp.path, 'streamed'));
    final progress = <int>[], totals = <int>[];
    final downloading = library.download(
      req,
      dest,
      CancelToken(),
      (done, _) => progress.add(done),
      onBytes: (n) {
        totals.add(n);
        if (!first.isCompleted) first.complete(n);
        if (n == split * 2 && !second.isCompleted) second.complete(n);
      },
    );
    expect(await first.future.timeout(const Duration(seconds: 5)), split);
    continueStream.complete();
    expect(await second.future.timeout(const Duration(seconds: 3)), split * 2);
    expect(progress, [0]);
    hold.complete();
    await downloading;
    expect(totals.last, image.length);
    expect(progress, [0, 1]);
    totals.clear();
    await library.download(
      req,
      dest,
      CancelToken(),
      (_, _) {},
      onBytes: totals.add,
    );
    expect(totals, isEmpty);
  }, skip: sdk == null);

  test('migrates old account IDs, keeps metadata source-scoped and allows a clean guest', () async {
    final src = VeneraSource('shared', 'first', '1', '$root/one.js');
    final other = VeneraSource('shared', 'second', '1', '$root/two.js');
    final names = File(
      p.join(
        Config.dataDirPath,
        'venera',
        'profile_names',
        sha256
            .convert(utf8.encode(jsonEncode([src.key, src.scriptUrl])))
            .toString(),
      ),
    );
    names.parent.createSync(recursive: true);
    names.writeAsStringSync(jsonEncode(['B']));
    expect(library.accounts(src).map((a) => a.id), ['default', 'B']);
    library.selectProfile(src, 'B');
    library.renameAccount(src, 'B', 'Reader');
    expect(const VeneraLibrary().activeSource(src).profileId, 'B');
    expect(library.accounts(other).single.id, 'default');
    expect(() => library.createAccount(src, 'Reader'), throwsStateError);
    final added = library.createAccount(src, 'C');
    expect(added.id, isNot('C'));
    library.setAccountEnabled(src, 'B', false);
    expect(library.activeSource(src).profileId, 'default');
    expect(() => library.selectProfile(src, 'B'), throwsStateError);
    await library.removeAccount(src, 'default');
    expect(library.activeSource(src).profileId, added.id);
    library.setAccountEnabled(src, added.id, false);
    expect(library.activeSource(src).profileId, VeneraLibrary.guestProfileId);
    await expectLater(
      library.login(library.activeSource(src), ['a', 'b']),
      throwsStateError,
    );
    await library.removeAccount(src, 'B');
    final sameName = library.createAccount(src, 'Reader');
    expect(sameName.id, isNot('B'));
    expect(library.activeSource(src).profileId, sameName.id);
    expect(library.accounts(other).single.enabled, isTrue);
  });

  test('queued downloads keep their login after renaming and switching; disabled generations cannot finish', () async {
    await seedSdk();
    final src = (await library.catalog('$root/catalog')).first;
    final account = library.createAccount(src, 'Reader');
    final scoped = src.withProfile(account.id);
    await library.login(src, ['A', 'valid']);
    await library.login(scoped, ['B', 'valid']);
    library.selectProfile(src, account.id);
    expect(library.isSignedIn(scoped), isTrue);
    final request = SourceRequest(
      scriptUrl: src.scriptUrl,
      key: src.key,
      version: src.version,
      profileId: library.activeSource(src).profileId,
      comicId: '42',
      chapterId: 'ep',
      title: 'book',
    );
    library.renameAccount(src, account.id, 'Renamed');
    library.selectProfile(src, 'default');
    await library.download(
      SourceRequest.fromJson(request.toJson()),
      Directory(p.join(temp.path, 'queued')),
      CancelToken(),
      (_, _) {},
    );
    expect(servedAccount, 'B');
    entered = Completer<void>();
    release = Completer<void>();
    final dest = Directory(p.join(temp.path, 'inflight'));
    final interrupted = expectLater(
      library.download(request, dest, CancelToken(), (_, _) {}),
      throwsStateError,
    );
    await entered!.future.timeout(const Duration(seconds: 5));
    library.setAccountEnabled(src, account.id, false);
    library.setAccountEnabled(src, account.id, true);
    release!.complete();
    await interrupted;
    expect(dest.listSync().where((e) => e.path.endsWith('.png')), isEmpty);
    expect(
      (await library.favorites(scoped, folder: 'reading')).books.single.title,
      'B',
    );
    await library.removeAccount(src, account.id);
    final replacement = library.createAccount(src, 'Renamed');
    expect(replacement.id, isNot(account.id));
    await expectLater(
      library.download(request, dest, CancelToken(), (_, _) {}),
      throwsStateError,
    );
    expect(library.isSignedIn(src), isTrue);
    expect(library.isSignedIn(src.withProfile(replacement.id)), isFalse);
  }, skip: sdk == null ? 'Requires native QuickJS and the pinned SDK' : false);

  for (final mode in ['plain', 'hook', 'customFetch', 'failure']) {
    test(
      'image scheduling preserves order, cookies and concurrency: $mode',
      () async {
        await seedSdk();
        await Config(
          settings: AppSettings(directConcurrency: mode == 'failure' ? 1 : 2),
        ).save();
        final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        final base = 'http://127.0.0.1:${origin.port}';
        final release = Completer<void>(), reached = Completer<void>();
        final started = <int>[];
        var active = 0, peak = 0;
        final images = [
          for (var i = 0; i < 5; i++)
            img.encodePng(img.Image(width: 2 + i, height: 3)),
        ];
        origin.listen((request) async {
          final res = request.response;
          if (request.uri.path == '/source.js') {
            final hook = mode == 'hook'
                ? ",onImageLoad:()=>({headers:{'x-sequence':String(this.sequence)},onResponse:bytes=>{this.sequence++;return bytes;}})"
                : '';
            final customFetch = mode == 'customFetch'
                ? '''
            const original = Network.fetchBytes;
            Network.fetchBytes = async (method,url,headers,data) => {
              const reply = await original(method,url,{...headers,'x-sequence':String(counter)},data);
              counter++; return reply;
            }; let counter = 0;
          '''
                : '';
            res.write('''
            $customFetch
            class TestSource extends ComicSource {
              key='sched'; sequence=0;
              comic={loadEp:async()=>{
                await Network.get('$base/auth');
                return {images:[0,1,2,3,4].map(i=>'$base/page/'+i)};
              }$hook};
            }
          ''');
          } else if (request.uri.path == '/auth') {
            res.cookies.add(Cookie('session', 'fixture')..path = '/');
          } else {
            final i = int.parse(request.uri.pathSegments.last);
            started.add(i);
            active++;
            if (active > peak) peak = active;
            if (mode == 'plain' && i == 0) await release.future;
            if (mode == 'plain' && i == 4) reached.complete();
            if (!request.cookies.any((c) => c.name == 'session') ||
                (['hook', 'customFetch'].contains(mode) &&
                    request.headers.value('x-sequence') != '$i')) {
              res.statusCode = 403;
            } else if (mode == 'failure' && i == 0) {
              res.statusCode = 500;
            } else {
              res.add(images[i]);
            }
            await res.close();
            active--;
            return;
          }
          await res.close();
        });
        try {
          final progress = <int>[], bytes = <int>[];
          final download = library.download(
            SourceRequest(
              key: 'sched',
              scriptUrl: '$base/source.js',
              version: '1',
              comicId: 'work',
              title: 'test',
            ),
            Directory(p.join(temp.path, 'ordered')),
            CancelToken(),
            (done, total) => progress.add(done),
            onBytes: bytes.add,
          );
          if (mode == 'failure') {
            await expectLater(download, throwsA(isA<StateError>()));
            expect(started, [0]);
            expect(bytes, isEmpty);
            return;
          }
          if (mode == 'plain') {
            // All other pages finish behind the slow first page, with just two slots.
            await reached.future.timeout(const Duration(seconds: 5));
            release.complete();
          }
          final files = await download;
          expect(peak, mode == 'plain' ? 2 : 1);
          expect(progress, [0, 1, 2, 3, 4, 5]);
          expect(bytes.last, images.fold<int>(0, (n, page) => n + page.length));
          expect(bytes, orderedEquals(bytes.toSet().toList()..sort()));
          for (var i = 0; i < files.length; i++) {
            expect(await File(files[i]).readAsBytes(), images[i]);
          }
        } finally {
          if (!release.isCompleted) release.complete();
          await origin.close(force: true);
        }
      },
      skip: sdk == null ? 'Requires native QuickJS and the pinned SDK' : false,
    );
  }

  test('automatic system proxy changes reach source workers and thumbnails', () async {
    await seedSdk();
    final source = (await library.catalog('$root/catalog')).first;
    await library.capabilities(source);
    final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => proxy.close(force: true));
    final hits = <String>[];
    proxy.listen((request) async {
      hits.add(request.uri.path);
      request.response.statusCode = 502;
      await request.response.close();
    });
    var usingProxy = true;
    final lookups = <String>[];
    final port = ReceivePort();
    const name = 'org.slion.eh2pdf/network-route';
    expect(IsolateNameServer.registerPortWithName(port.sendPort, name), isTrue);
    final original = SystemRoutes.broker;
    addTearDown(() {
      IsolateNameServer.removePortNameMapping(name);
      SystemRoutes.broker = original;
      port.close();
    });
    port.listen((dynamic msg) {
      lookups.add(msg[1] as String);
      (msg[0] as SendPort).send((
        network: usingProxy ? 'wifi' : 'mobile',
        vpn: false,
        proxy: usingProxy ? 'http://127.0.0.1:${proxy.port}' : null,
      ));
    });
    installNetworkRouteClient();
    await const Config(settings: AppSettings(autoRoute: true)).save();
    final cover = VeneraBook('id', 'title', cover: '$root/direct-cover?private=fixture');
    await expectLater(library.thumbnail(source, cover, CancelToken()), throwsA(isA<HttpException>()));
    expect(hits, ['/direct-cover']);
    usingProxy = false;
    expect(await library.thumbnail(source, cover, CancelToken()), image);
    final beforeWorker = lookups.length;
    final files = await library.download(
      SourceRequest(key: source.key, scriptUrl: source.scriptUrl, version: source.version,
          comicId: '1', chapterId: 'ep', title: 'fixture'),
      Directory(p.join(temp.path, 'auto-workers')), CancelToken(), (_, _) {},
    );
    expect(await File(files.single).readAsBytes(), image);
    expect(lookups.length, greaterThan(beforeWorker));
    expect(lookups.toSet(), {root});
    expect(hits, ['/direct-cover']);
  }, skip: sdk == null ? 'Requires native QuickJS and SDK' : false);

  test('selected source uses direct transport for scripts, login, thumbnails and download workers', () async {
    await seedSdk();
    final sources = await library.catalog('$root/catalog');
    final source = sources.first;
    final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => proxy.close(force: true));
    final throughProxy = <String>[];
    proxy.listen((req) async {
      throughProxy.add(req.uri.path);
      req.response.statusCode = 502;
      await req.response.close();
    });
    final proxyUrl = 'http://127.0.0.1:${proxy.port}';
    await Config(
      settings: AppSettings(
        globalProxy: proxyUrl,
        sourceDirectEnabled: true,
        directSourceUrls: [source.identityUrl],
      ),
    ).save();
    await library.login(source, ['A', 'valid']);
    final cover = VeneraBook('id', 'title', cover: '$root/direct-cover');
    expect(await library.thumbnail(source, cover, CancelToken()), image);
    final files = await library.download(
      SourceRequest(
        key: source.key,
        scriptUrl: source.scriptUrl,
        version: source.version,
        comicId: '1',
        chapterId: 'ep',
        title: 'fixture',
      ),
      Directory(p.join(temp.path, 'direct-workers')),
      CancelToken(),
      (_, _) {},
    );
    expect(await File(files.single).readAsBytes(), image);
    expect(servedAccount, 'A');
    expect(throughProxy, isEmpty);
    await expectLater(
      library.thumbnail(sources.last, cover, CancelToken()),
      throwsA(isA<HttpException>()),
    );
    library.setAccountProxy(source, proxyUrl);
    await expectLater(
      library.thumbnail(
        source,
        VeneraBook('another', 'title', cover: '$root/direct-cover?new'),
        CancelToken(),
      ),
      throwsA(isA<HttpException>()),
    );
    expect(throughProxy, ['/direct-cover', '/direct-cover']);
  }, skip: sdk == null ? 'Requires native QuickJS and the pinned SDK' : false);

  test(
    'QuickJS runs a real plugin from search through chapter download and resume',
    () async {
      await seedSdk();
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
        qualityKey: 'image_quality',
        qualityValue: '',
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
      expect(servedQuality, 'original');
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

  test(
    'stateful onLoadFailed retries the original page before advancing',
    () async {
      await seedSdk();
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      final requests = <String>[];
      origin.listen((req) async {
        final path = req.uri.path;
        requests.add(path);
        if (path == '/primary/0') {
          await Future<void>.delayed(const Duration(milliseconds: 150));
          req.response.statusCode = HttpStatus.serviceUnavailable;
        } else {
          final number = int.parse(req.uri.pathSegments.last);
          req.response.add(
            img.encodePng(img.Image(width: number + 1, height: 1)),
          );
        }
        await req.response.close();
      });
      final base = 'http://127.0.0.1:${origin.port}';
      final source = seedSource('review-stateful-recovery', '''
        last = null;
        comic = {
          loadEp:()=>({images:[0,1,2,3].map(i=>'$base/primary/'+i)}),
          onImageLoad: url=>{
            this.last = url.split('/').pop();
            return {onLoadFailed:()=>({url:'$base/recovery/'+this.last})};
          }
        };
      ''');
      final files = await library.download(
        SourceRequest(
          scriptUrl: source.scriptUrl,
          key: source.key,
          version: source.version,
          comicId: 'sample',
          title: 'Synthetic pages',
        ),
        Directory(p.join(temp.path, 'review-outputs')),
        CancelToken(),
        (_, _) {},
      );
      expect(
        files.map((file) => img.decodePng(File(file).readAsBytesSync())!.width),
        [1, 2, 3, 4],
      );
      expect(requests, [
        '/primary/0',
        '/recovery/0',
        '/primary/1',
        '/primary/2',
        '/primary/3',
      ]);
    },
    skip: sdk == null,
  );

  test(
    'onLoadFailed retains the original configuration as this',
    () async {
      await seedSdk();
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      final requests = <String>[];
      origin.listen((req) async {
        requests.add(req.uri.path);
        if (req.uri.path == '/primary') {
          req.response.statusCode = HttpStatus.serviceUnavailable;
        } else {
          req.response.add(image);
        }
        await req.response.close();
      });
      final base = 'http://127.0.0.1:${origin.port}';
      for (final parallel in [false, true]) {
        final source = seedSource('review-receiver-$parallel', '''
          comic = {
            parallelImageDownloads:$parallel,
            loadEp:()=>({images:['$base/primary']}),
            onImageLoad:()=>({
              backup:'$base/recovery',
              onLoadFailed(){return {url:this.backup};}
            })
          };
        ''');
        requests.clear();
        final files = await library.download(
          SourceRequest(
            scriptUrl: source.scriptUrl,
            key: source.key,
            version: source.version,
            comicId: 'sample',
            title: 'Synthetic page',
          ),
          Directory(p.join(temp.path, 'review-receiver-$parallel')),
          CancelToken(),
          (_, _) {},
        );
        expect(File(files.single).readAsBytesSync(), image);
        expect(requests, ['/primary', '/recovery']);
      }
    },
    skip: sdk == null,
  );

  test(
    'onImageLoad GET headers + onLoadFailed streams concurrently in Dart and recovers on error',
    () async {
      await seedSdk();
      await Config(settings: AppSettings(directConcurrency: 4)).save();
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      var active = 0, peak = 0;
      final seenHeaders = <String, String?>{};
      origin.listen((req) async {
        active++;
        if (active > peak) peak = active;
        seenHeaders[req.uri.path] = req.headers.value('x-auth');
        try {
          await Future<void>.delayed(const Duration(milliseconds: 90));
          if (req.uri.path == '/page/2') {
            req.response.statusCode = HttpStatus.forbidden;
          } else if (req.uri.path == '/fallback/2' &&
              req.headers.value('x-auth') == 'retry') {
            req.response.add(image);
          } else if (req.headers.value('x-auth') == 'ok') {
            req.response.add(image);
          } else {
            req.response.statusCode = HttpStatus.unauthorized;
          }
          await req.response.close();
        } finally {
          active--;
        }
      });
      final s = seedSource('stream_hook', '''
        comic={
          parallelImageDownloads:true,
          loadEp:()=>({images:[0,1,2,3].map(i=>'http://127.0.0.1:${origin.port}/page/'+i)}),
          onImageLoad:(url)=>({
            url,
            headers:{'x-auth':'ok'},
            onLoadFailed:()=>({
              url:url.replace('/page/','/fallback/'),
              headers:{'x-auth':'retry'}
            })
          })
        };
      ''');
      final dest = Directory(p.join(temp.path, 'stream_hook'));
      final files = await library.download(
        SourceRequest(
          scriptUrl: s.scriptUrl,
          key: s.key,
          version: s.version,
          comicId: 'c1',
          title: 'StreamHook',
        ),
        dest,
        CancelToken(),
        (_, _) {},
      );
      expect(files, hasLength(4));
      expect(peak, greaterThanOrEqualTo(3),
          reason: '带 onLoadFailed 的 GET 图源应在网络传输阶段并发流式落盘');
      expect(seenHeaders['/page/0'], 'ok');
      expect(seenHeaders['/fallback/2'], 'retry');
      for (final file in files) {
        expect(File(file).readAsBytesSync(), image);
      }
    },
    skip: sdk == null,
  );

  test(
    'legacy 056a419a cached SDK slots still resolve offline and enforce SHA-256 verification',
    () async {
      final cache = Directory(p.join(Config.dataDirPath, 'venera', 'scripts'))
        ..createSync(recursive: true);
      File sdkSlot(String url) => File(
        p.join(
          cache.path,
          sha256.convert(utf8.encode(jsonEncode([url, '2.8.1']))).toString(),
        ),
      );

      final blocker = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(blocker.close);
      var blockedAttempts = 0;
      blocker.listen((socket) {
        blockedAttempts++;
        socket.destroy();
      });

      final source = seedSource(
        'legacy_sdk_compat',
        'comic={loadInfo:id=>({title:"ok:"+id})};',
      );
      library.setAccountProxy(source, 'http://127.0.0.1:${blocker.port}');

      const newRaw =
          'https://raw.githubusercontent.com/venera-app/venera-prime/a5545b17d6a7f4c18f0d612239b56de624cd5738/assets/init.js';
      const legacyUrls = [
        'https://raw.githubusercontent.com/venera-app/venera-prime/056a419a504258e6c6352871f9c888b3fd5bc2f4/assets/init.js',
        'https://cdn.jsdelivr.net/gh/venera-app/venera-prime@056a419a504258e6c6352871f9c888b3fd5bc2f4/assets/init.js',
      ];

      // Each legacy slot resolves cleanly offline and passes SHA-256 verification.
      for (final legacyUrl in legacyUrls) {
        for (final slot in [sdkSlot(newRaw), ...legacyUrls.map(sdkSlot)]) {
          if (slot.existsSync()) slot.deleteSync();
        }
        expect(library.isSourceReadyForEstimate(source), isFalse);
        await File(sdk!).copy(sdkSlot(legacyUrl).path);
        expect(library.isSourceReadyForEstimate(source), isTrue);
        final details = await library.detailsById(source, 'cached');
        expect(details.title, 'ok:cached');
        expect(blockedAttempts, 0);
      }

      // A tampered legacy slot is rejected by SHA-256 and never executed.
      for (final slot in [sdkSlot(newRaw), ...legacyUrls.map(sdkSlot)]) {
        if (slot.existsSync()) slot.deleteSync();
      }
      sdkSlot(legacyUrls.first).writeAsStringSync(
        'class ComicSource { static sources = {}; } // tampered',
      );
      await expectLater(library.detailsById(source, 'bad'), throwsA(anything));
      expect(blockedAttempts, greaterThan(0));

      // New canonical slot takes precedence over a tampered legacy slot.
      blockedAttempts = 0;
      await File(sdk!).copy(sdkSlot(newRaw).path);
      final details = await library.detailsById(source, 'preferred');
      expect(details.title, 'ok:preferred');
      expect(blockedAttempts, 0);
    },
    skip: sdk == null,
  );
}
