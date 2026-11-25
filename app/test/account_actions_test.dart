import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/ui/app_theme.dart';
import 'package:eh2pdf_app/ui/source_panel.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final sdk = Platform.environment['EH2PDF_VENERA_TEST_SDK'];
  testWidgets(
    'EH tools live on each card; clipboard login acts on the opened account',
    (tester) async {
      final previous = Config.dirOverride;
      final temp = Directory.systemTemp.createTempSync('account-actions-');
      Config.dirOverride = temp.path;
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(360, 800);
      addTearDown(() async {
        Config.dirOverride = previous;
        tester.view.resetPhysicalSize();
        tester.view.resetDevicePixelRatio();
        temp.deleteSync(recursive: true);
      });
      final cache = Directory(p.join(Config.dataDirPath, 'venera', 'scripts'))
        ..createSync(recursive: true);
      File script(String url, String version) => File(
        p.join(
          cache.path,
          sha256
              .convert(
                utf8.encode(jsonEncode([veneraStorageUrl(url), version])),
              )
              .toString(),
        ),
      );
      File(sdk!).copySync(
        script(
          'https://raw.githubusercontent.com/venera-app/venera-prime/056a419a504258e6c6352871f9c888b3fd5bc2f4/assets/init.js',
          '2.8.1',
        ).path,
      );
      const source = VeneraSource(
        'ehentai',
        'EH',
        'local',
        officialGalleryScript,
      );
      script(source.scriptUrl, source.version).writeAsStringSync('''
      class Fixture extends ComicSource { key='ehentai';
        account={loginWithWebview:{url:'https://example.test/login',checkStatus:()=>false},loginWithCookies:{fields:['ipb_member_id','ipb_pass_hash','igneous','star'],validate:async values=>{
          Network.setCookies('https://e-hentai.org/',[new Cookie({name:'ipb_member_id',value:values[0],domain:'e-hentai.org'}),new Cookie({name:'ipb_pass_hash',value:values[1],domain:'e-hentai.org'})]);return true;
        }}};
        comic={loadInfo:id=>({title:id})};
      }
    ''');
      const lib = VeneraLibrary.instance;
      final second = lib.createAccount(source, 'Garden').id;
      lib.selectProfile(source, 'default');
      final target = source.withProfile(second);
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async => call.method == 'Clipboard.getData'
            ? {'text': 'ipb_member_id=72; ipb_pass_hash=fixture;'}
            : null,
      );
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: const VeneraAccountsPage(source: source),
        ),
      );
      Future<void> tick() async {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 30)),
        );
        await tester.pump(const Duration(milliseconds: 60));
      }

      Future<void> until(bool Function() done) async {
        for (var i = 0; i < 100 && !done(); i++) {
          await tick();
        }
        expect(done(), isTrue);
      }

      final card = find.byKey(ValueKey(second));
      Finder label(String text) =>
          find.descendant(of: card, matching: find.text(text));
      await until(() => label('账号登录').evaluate().isNotEmpty);
      expect(label('刷新 igneous'), findsOneWidget);
      expect(label('账号检查'), findsOneWidget);
      expect(label('查询余额'), findsNothing);
      expect(label('站点校验'), findsNothing);
      expect(label('测试账号'), findsNothing);
      expect(label('网页登录'), findsNothing);
      Finder command(Finder child) => find.ancestor(
        of: child,
        matching: find.byWidgetPredicate((w) => w is ButtonStyleButton),
      );
      final check = command(label('账号检查'));
      expect(tester.getSize(check).height, greaterThanOrEqualTo(48));
      expect(
        tester.getSize(check).height,
        tester.getSize(command(label('刷新 igneous'))).height,
      );
      await tester.ensureVisible(check);
      await tester.tap(check);
      await until(() => find.text('查询余额').evaluate().isNotEmpty);
      expect(command(find.text('查询余额')), findsOneWidget);
      expect(find.byTooltip('全部重新校验'), findsNothing);
      expect(lib.activeSource(source).profileId, 'default');
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(find.text('从剪贴板导入 Cookie'), findsNothing);
      final login = command(label('账号登录'));
      await tester.ensureVisible(login);
      await tester.pumpAndSettle();
      await tester.tap(login.hitTestable());
      final clipboard = find.text('从剪贴板导入 Cookie');
      await until(() => clipboard.evaluate().isNotEmpty);
      expect(command(find.text('网页登录')), findsOneWidget);
      await until(
        () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      await tester.pump(const Duration(milliseconds: 400));
      await tester.ensureVisible(clipboard);
      await tester.tap(clipboard);
      await until(() => lib.isSignedIn(target));
      expect(lib.isSignedIn(source), isFalse);
      expect(lib.activeSource(source).profileId, 'default');
      expect(lib.galleryAccount(target).ipbMemberId, '72');
      await until(
        () => find.byType(CircularProgressIndicator).evaluate().isEmpty,
      );
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.takeException(), isNull);
    },
    skip: sdk == null,
  );
  testWidgets(
    'Picacg login offers account-specific settings and preserves the form after a connection failure',
    (tester) async {
      final previous = Config.dirOverride;
      final temp = Directory.systemTemp.createTempSync('pica-login-route-');
      Config.dirOverride = temp.path;
      addTearDown(() {
        Config.dirOverride = previous;
        temp.deleteSync(recursive: true);
      });
      final cache = Directory(p.join(Config.dataDirPath, 'venera', 'scripts'))
        ..createSync(recursive: true);
      File slot(String url, String version) => File(
        p.join(
          cache.path,
          sha256
              .convert(
                utf8.encode(jsonEncode([veneraStorageUrl(url), version])),
              )
              .toString(),
        ),
      );
      File(sdk!).copySync(
        slot(
          'https://raw.githubusercontent.com/venera-app/venera-prime/056a419a504258e6c6352871f9c888b3fd5bc2f4/assets/init.js',
          '2.8.1',
        ).path,
      );
      final port = await tester.runAsync(() async {
        final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
        final port = server.port;
        await server.close();
        return port;
      });
      final src = VeneraSource(
        'picacg',
        'Picacg',
        'fixture',
        Uri.parse(defaultVeneraIndex).resolve('picacg.js').toString(),
      );
      slot(src.scriptUrl, src.version).writeAsStringSync('''
      class Fixture extends ComicSource { key='picacg';
        settings={base_url:{type:'input',title:'API 地址',default:'https://127.0.0.1:$port'}};
        account={login:(u,p)=>Network.post(this.loadSetting('base_url')+'/auth/sign-in',{},JSON.stringify({u,p}))};
      }
    ''');
      VeneraLibrary.instance.setAccountProxy(src, 'direct');
      Future<void> waitFor(Finder finder) async {
        for (var i = 0; i < 100 && finder.evaluate().isEmpty; i++) {
          await tester.runAsync(
            () => Future<void>.delayed(const Duration(milliseconds: 20)),
          );
          await tester.pump(const Duration(milliseconds: 50));
        }
        expect(finder, findsWidgets);
        await tester.pump(const Duration(milliseconds: 350));
      }

      Future<void> go(Finder target) async {
        await waitFor(target);
        await tester.ensureVisible(target.first);
        await tester.tap(target.first);
        await tester.pump(const Duration(milliseconds: 350));
      }

      await tester.pumpWidget(
        MaterialApp(
          theme: AppTheme.light(),
          home: VeneraAccountsPage(source: src),
        ),
      );
      await go(find.text('账号登录'));
      await waitFor(find.byType(TextField));
      await tester.enterText(find.byType(TextField).first, 'test-user');
      await go(find.widgetWithText(FilledButton, '登录'));
      await waitFor(find.text('请同时填写账号和密码'));
      await tester.enterText(find.byType(TextField).last, 'test-password');
      await go(find.widgetWithText(FilledButton, '登录'));
      await waitFor(find.textContaining('TLS'));
      expect(find.textContaining('127.0.0.1'), findsOneWidget);
      expect(find.textContaining('flutter_qjs'), findsNothing);
      await go(find.text('图源设置'));
      await waitFor(find.text('API 地址'));
      await go(find.text('保存'));
      await waitFor(find.widgetWithText(FilledButton, '登录').hitTestable());
      await tester.pumpAndSettle();
      expect(find.text('API 地址'), findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField).first).controller!.text,
        'test-user',
      );
      expect(
        tester.widget<TextField>(find.byType(TextField).last).controller!.text,
        'test-password',
      );
      final tls = Platform.environment['EH2PDF_VENERA_TEST_TLS_DIR'];
      if (tls != null) {
        final api = await tester.runAsync(() async {
          final context = SecurityContext()
            ..useCertificateChain(p.join(tls, 'ca.pem'))
            ..usePrivateKey(p.join(tls, 'private.pem'));
          final api = await HttpServer.bindSecure(
            InternetAddress.loopbackIPv4,
            0,
            context,
          );
          api.listen((req) async {
            await req.drain<void>();
            req.response.statusCode = 400;
            req.response.write(
              '{"error":"1004","message":"invalid email or password","detail":"private-server-echo"}',
            );
            await req.response.close();
          });
          await VeneraLibrary.instance.saveSettings(src, {
            'base_url': 'https://127.0.0.1:${api.port}',
          });
          return api;
        });
        addTearDown(() => api!.close(force: true));
        await go(find.widgetWithText(FilledButton, '登录'));
        await waitFor(find.textContaining('HTTP 400'));
        expect(find.textContaining('1004'), findsOneWidget);
        expect(find.textContaining('账号或密码'), findsOneWidget);
        expect(find.textContaining('private-server-echo'), findsNothing);
        expect(find.text('图源设置'), findsNothing);
      }
      expect(tester.takeException(), isNull);
    },
    skip: sdk == null,
  );
}
