import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/ui/app_theme.dart';
import 'package:eh2pdf_app/ui/login_sheet.dart';
import 'package:eh2pdf_app/ui/source_book_label.dart';
import 'package:flutter/services.dart';
import 'package:eh2pdf_app/ui/source_panel.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final suiteDirectory = Config.dirOverride;
  testWidgets(
    'browser login tries the embedded window first and exposes an explicit external route',
    (tester) async {
      const channel = MethodChannel('org.slion.eh2pdf/login_browser');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      var resets = 0;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method == 'reset') resets++;
        throw PlatformException(code: 'unavailable');
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(const MaterialApp(home: LoginSheet()));
      final fallback = find.text('应用内浏览器不可用');
      for (var i = 0; i < 100 && fallback.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 60));
      }
      expect(fallback, findsOneWidget);
      await tester.pumpAndSettle();
      expect(resets, greaterThan(0));
      expect(find.text('打开外部浏览器登录'), findsNothing);
      await tester.tap(find.text('改用外部浏览器').first);
      await tester.pumpAndSettle();
      expect(find.text('打开外部浏览器登录'), findsOneWidget);
      expect(find.text('返回应用内浏览器'), findsOneWidget);
    },
  );

  final sdk = Platform.environment['EH2PDF_VENERA_TEST_SDK'];
  testWidgets('source search, favorites, accounts and login use own routes', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(1200, 1000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final temp = Directory.systemTemp.createTempSync('source-routes-');
    Config.dirOverride = temp.path;
    addTearDown(() {
      Config.dirOverride = suiteDirectory;
      temp.deleteSync(recursive: true);
    });
    final cache = Directory(p.join(Config.dataDirPath, 'venera', 'scripts'))
      ..createSync(recursive: true);
    File entry(String url, String v) => File(
      p.join(
        cache.path,
        '${sha256.convert(utf8.encode(jsonEncode([url, v])))}',
      ),
    );
    const sdkUrl =
        'https://raw.githubusercontent.com/venera-app/venera-prime/a5545b17d6a7f4c18f0d612239b56de624cd5738/assets/init.js';
    File(sdk!).copySync(entry(sdkUrl, '2.8.1').path);

    final s = VeneraSource(
      'route_demo',
      'Route Demo',
      '1',
      'https://source.invalid/route_demo.js',
    );
    File(p.join(Config.dataDirPath, 'tagdb.json')).writeAsStringSync(
      jsonEncode({
        'version': 'fixture',
        'data': [
          {
            'namespace': 'artist',
            'frontMatters': {'name': '作者'},
            'data': {
              'two words': {'name': '双词作者'},
            },
          },
        ],
      }),
    );
    entry(s.scriptUrl, s.version).writeAsStringSync(r"""
class Source extends ComicSource {
  key='route_demo';
  settings={quality:{type:'select',title:'图片质量',default:'normal',options:['normal','high']}};
  _who(){const a=this.loadData('account');return Array.isArray(a)?a[0]:(a??'guest');}
  account={login:async()=>true};
  comic={loadInfo:async id=>({title:id,maxPage:id==='f1'?9:(id.startsWith('row')?30+Number(id.slice(3)):null)}),loadEp:async()=>({images:['leaf-1','leaf-2','leaf-3']})};
  search={enableTagsSuggestions:true,onTagSuggestionSelected:(ns,tag)=>ns+'='+tag.replace(/ /g,'_'),load:async kw=>({comics:kw==='viewport'?Array.from({length:20},(_,i)=>({id:'row'+i,title:'Atlas '+i})):[{id:'s1',title:'Search:'+kw+':'+this._who()}],maxPage:1})};
  favorites={loadComics:async()=>({comics:[{id:'f1',title:'Fav:'+this._who()}],maxPage:1})};
}""");

    final lib = VeneraLibrary.instance;
    final accA = lib.createAccount(s, '账号A').id;
    final accB = lib.createAccount(s, '账号B').id;
    await tester.runAsync(() async {
      await lib.login(s.withProfile(accA), ['alice', 'pwA']);
      await lib.login(s.withProfile(accB), ['bob', 'pwB']);
    });
    lib.selectProfile(s, accA);

    Future<void> waitFor(Finder target) async {
      for (var i = 0; i < 150 && target.evaluate().isEmpty; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 40));
      }
      expect(target, findsWidgets);
    }

    Future<void> go(Finder target) async {
      await waitFor(target);
      await tester.ensureVisible(target.first);
      await tester.tap(target.first);
      // Route removal is scheduled after the reverse animation. Native source
      // requests on the newly visible page can still be running.
      for (var frame = 0; frame < 8; frame++) {
        await tester.pump(const Duration(milliseconds: 100));
      }
    }

    Finder enabledBtn(Finder inner) => find.ancestor(
      of: inner,
      matching: find.byWidgetPredicate(
        (w) => w is ButtonStyleButton && w.enabled,
      ),
    );
    final searchField = find.byWidgetPredicate(
      (w) => w is TextField && w.decoration?.hintText == '输入关键词搜索',
    );
    Finder barText(String t) =>
        find.descendant(of: find.byType(AppBar), matching: find.text(t));
    Finder countFor(String id) => find.byWidgetPredicate(
      (widget) => widget is SourceBookPageCount && widget.comicId == id,
    );

    Future<void> checkFavorites(String want, String notWant) async {
      await go(enabledBtn(find.text('收藏夹')));
      expect(barText('收藏夹 · ${s.name}'), findsOneWidget);
      expect(find.text('图片质量'), findsNothing);
      await waitFor(find.text(want));
      await tester.ensureVisible(countFor('f1'));
      await waitFor(find.textContaining('9 页'));
      expect(find.text(notWant), findsNothing);
      await go(find.byType(BackButton));
      expect(find.byType(AppBar), findsNothing);
    }

    await tester.pumpWidget(
      MaterialApp(
        theme: AppTheme.light(),
        home: Scaffold(
          body: SingleChildScrollView(child: SourcePanel(source: s)),
        ),
      ),
    );
    await waitFor(enabledBtn(find.text('搜索')));
    final sourceCheck = enabledBtn(find.text('测试图源'));
    expect(sourceCheck, findsOneWidget);
    expect(tester.getSize(sourceCheck).height, greaterThanOrEqualTo(48));
    expect(
      tester.getSize(sourceCheck).height,
      tester.getSize(enabledBtn(find.text('搜索'))).height,
    );
    expect(searchField, findsNothing);
    expect(find.text('输入关键词后开始检索。'), findsNothing);
    expect(find.byType(AppBar), findsNothing);
    expect(find.text('账号A · 已登录'), findsOneWidget);

    expect(find.text('图片质量'), findsOneWidget);
    await go(enabledBtn(find.text('搜索')));
    await waitFor(searchField);
    expect(barText('搜索 · ${s.name}'), findsOneWidget);
    expect(find.text('图片质量'), findsNothing);
    await tester.enterText(searchField, 'lead -双 tail');
    final controller = tester.widget<TextField>(searchField).controller!;
    controller.selection = const TextSelection.collapsed(offset: 7);
    await waitFor(find.textContaining('双词作者'));
    await go(find.textContaining('双词作者').first);
    await waitFor(
      find.byWidgetPredicate(
        (w) =>
            w is EditableText &&
            w.controller.text == 'lead -artist=two_words tail',
      ),
    );
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await waitFor(find.text('Search:lead -artist=two_words tail:alice'));
    await tester.enterText(searchField, 'neko');
    await tester.pump();
    await tester.tap(enabledBtn(find.text('搜索')));
    await waitFor(find.text('Search:neko:alice'));
    await go(enabledBtn(find.text('获取页数')));
    await waitFor(find.textContaining('3 页'));
    await tester.ensureVisible(searchField);
    await tester.enterText(searchField, 'viewport');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await waitFor(find.text('Atlas 0'));
    await tester.ensureVisible(countFor('row0'));
    await waitFor(find.text('共 30 页'));
    expect(lib.cachedPageCount(s.withProfile(accA), 'row19'), isNull);
    await tester.ensureVisible(countFor('row19'));
    await waitFor(find.text('共 49 页'));
    expect(lib.cachedPageCount(s.withProfile(accB), 'row19'), isNull);
    await go(find.byType(BackButton));
    expect(find.byType(AppBar), findsNothing);
    expect(searchField, findsNothing);

    await checkFavorites('Fav:alice', 'Fav:bob');

    await go(enabledBtn(find.text('账号管理')));
    expect(find.byType(VeneraAccountsPage), findsOneWidget);
    expect(barText('账号管理'), findsOneWidget);
    expect(find.text('账号A'), findsWidgets);
    expect(find.text('账号B'), findsWidgets);
    final checkedCard = find.byKey(ValueKey(accB));
    expect(
      find.descendant(of: checkedCard, matching: find.text('测试账号')),
      findsOneWidget,
    );
    expect(
      find.descendant(of: checkedCard, matching: find.text('账号检查')),
      findsNothing,
    );
    await go(enabledBtn(find.byIcon(Icons.login)));
    await waitFor(find.byType(TextField));
    await tester.pump(const Duration(milliseconds: 400));
    expect(find.byType(Dialog), findsNothing);
    expect(find.byType(VeneraAccountsPage), findsNothing);
    expect(find.byType(AppBar), findsOneWidget);
    expect(barText('账号管理'), findsNothing);
    expect(find.text('登录'), findsWidgets);

    final cancel = enabledBtn(find.text('取消')).evaluate().isNotEmpty
        ? enabledBtn(find.text('取消'))
        : find.byType(CloseButton).evaluate().isNotEmpty
        ? find.byType(CloseButton)
        : find.byType(BackButton);
    await go(cancel);
    expect(find.byType(VeneraAccountsPage), findsOneWidget);
    expect(barText('账号管理'), findsOneWidget);

    final bobCard = find.byKey(ValueKey(accB));
    await go(find.descendant(of: bobCard, matching: find.text('设为当前')));
    expect(lib.activeSource(s).profileId, accB);
    await go(find.byType(BackButton));
    await waitFor(find.text('账号B · 已登录'));
    await checkFavorites('Fav:bob', 'Fav:alice');
  }, skip: sdk == null);
}
