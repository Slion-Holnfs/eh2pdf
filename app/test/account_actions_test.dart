import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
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
      await tester.binding.setSurfaceSize(const Size(720, 1200));
      addTearDown(() async {
        Config.dirOverride = previous;
        await tester.binding.setSurfaceSize(null);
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
        account={loginWithCookies:{fields:['ipb_member_id','ipb_pass_hash','igneous','star'],validate:async values=>{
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
        const MaterialApp(home: VeneraAccountsPage(source: source)),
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
      expect(label('查询余额'), findsOneWidget);
      expect(label('站点校验'), findsOneWidget);
      expect(label('测试账号'), findsOneWidget);
      expect(find.text('从剪贴板导入 Cookie'), findsNothing);
      await tester.ensureVisible(label('账号登录'));
      await tester.tap(label('账号登录'));
      final clipboard = find.text('从剪贴板导入 Cookie');
      await until(() => clipboard.evaluate().isNotEmpty);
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
}
