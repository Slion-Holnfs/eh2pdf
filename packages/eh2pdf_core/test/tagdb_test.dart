/// EhTagTranslation 缓存:version/updated_at 持久化(设置页版本展示与
/// 自动更新间隔判断的依据)。
library;

import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('eh2pdf_tagdb');
  });

  tearDown(() async {
    await tmp.delete(recursive: true);
  });

  test('save/load 保留 version 与 updated_at', () async {
    final db = TagDb.fromReleaseJson(const {
      'version': '2024-07-13',
      'data': [
        {
          'namespace': 'rows',
          'frontMatters': {'name': '内容'},
          'data': {
            'artist': {'name': '画师'}
          },
        },
        {
          'namespace': 'artist',
          'frontMatters': {'name': '画师'},
          'data': {
            'someone': {'name': '某人'},
          },
        },
      ],
    });
    await db.save(tmp.path);
    final loaded = await TagDb.loadOrNull(tmp.path);
    expect(loaded, isNotNull);
    expect(loaded!.version, '2024-07-13');
    expect(loaded.updatedAt, isNotNull);
    expect(loaded.tagCount, 1);
    expect(loaded.namespaces['artist'], '画师');
  });

  test('损坏缓存 → null,不抛出', () async {
    await File('${tmp.path}/tagdb.json').writeAsString('{broken');
    expect(await TagDb.loadOrNull(tmp.path), isNull);
  });

  group('searchTags(移植自 JHenTai tag_translation_service.searchTags)', () {
    final db = TagDb.fromReleaseJson(const {
      'version': 'v',
      'data': [
        {
          'namespace': 'rows',
          'frontMatters': {'name': '内容'},
          'data': {
            'artist': {'name': '画师'},
            'character': {'name': '角色'},
          },
        },
        {
          'namespace': 'artist',
          'frontMatters': {'name': '画师'},
          'data': {
            'somebody': {'name': '某人'},
            'somebody else': {'name': '另一个人'},
          },
        },
        {
          'namespace': 'character',
          'frontMatters': {'name': '角色'},
          'data': {
            'sakura': {'name': '小樱'},
          },
        },
      ],
    });

    test('命名空间缩写 + 键前缀联想', () {
      final r = db.searchTags('artist:some');
      expect(r, isNotEmpty);
      expect(r.first.namespace, 'artist');
      expect(r.first.key, 'somebody');
      expect(r.first.nsZh, '画师');
      expect(r.first.zh, '某人');
      expect(r.first.matchStart, 0);
      // 插入格式:ns:"key$"(EH 精确匹配,与 JHenTai 一致)
      expect(r.first.insert, 'artist:"somebody\$" ');
    });

    test('limited namespace results retain ranking across all four match types', () {
      final ranked = TagDb(namespaces: const {'artist': '画师', 'other': '其他'},
        tags: {
          for (var i = 90; i >= 0; i--) 'artist:artist-$i': '画师$i',
          'artist:long-example': 'Ar译名', 'artist:star': '译名',
          'artist:fallback': '译ar', 'other:ar': '其他',
        }, version: 'test');
      final expected = ranked.searchTags('ar', limit: 200)
          .where((entry) => entry.namespace == 'artist').map((entry) => entry.key).toList();
      for (final limit in [0, 1, 5, 50, 93, 200]) {
        expect(ranked.searchTags('作者:ar', limit: limit).map((entry) => entry.key),
            expected.take(limit));
      }
    });

    test('unscoped suggestions preserve equal-key ordering and Unicode suffixes', () {
      final tags = <String, String>{
        for (final key in ['a', 'aa', 'a☆', 'a𠮷', 'aÉ', 'Ma', 'a🙂'])
          for (final ns in ['artist', 'character', 'other', 'group']) '$ns:$key': key,
      };
      final ranked = TagDb(namespaces: const {}, tags: tags, version: 'fixture');
      final expected = tags.keys.toList()..sort((a, b) {
        final x = a.substring(a.indexOf(':') + 1), y = b.substring(b.indexOf(':') + 1);
        final score = (x.toLowerCase().startsWith('a') ? 0 : 2)
            .compareTo(y.toLowerCase().startsWith('a') ? 0 : 2);
        if (score != 0) return score;
        return x.length == y.length ? x.compareTo(y) : x.length.compareTo(y.length);
      });
      for (final limit in [1, 8, 17, 80]) {
        expect(ranked.searchTags('a', limit: limit).map((e) => '${e.namespace}:${e.key}'),
            expected.take(limit));
      }
    });

    test('中文命名空间(画师:)反查缩写', () {
      final r = db.searchTags('画师:some');
      expect(r, isNotEmpty);
      expect(r.first.namespace, 'artist');
      expect(r.first.nsZh, '画师');
    });

    test('JHenTai 中文别名(作者:)也可反查命名空间', () {
      final r = db.searchTags('作者:some');
      expect(r, isNotEmpty);
      expect(r.first.namespace, 'artist');
    });

    test('中文标签名联想(支持中文)', () {
      final r = db.searchTags('某人');
      expect(r, isNotEmpty);
      expect(r.first.namespace, 'artist');
      expect(r.first.key, 'somebody');
      // 中文前缀命中排在键前缀之后、包含匹配之前
      final r2 = db.searchTags('小樱');
      expect(r2.first.key, 'sakura');
      expect(r2.first.nsZh, '角色');
    });

    test('操作符 -/~ 与 token 区间', () {
      final r = db.searchTags('female:loli -artist:some');
      expect(r, isNotEmpty);
      expect(r.first.operator, '-');
      expect(r.first.matchStart, 12); // '-artist:some' 起点
      expect(r.first.insert, '-artist:"somebody\$" ');
      final r2 = db.searchTags('~character:sak');
      expect(r2.first.operator, '~');
      expect(r2.first.key, 'sakura');
    });

    test('未知命名空间/空输入 → 空', () {
      expect(db.searchTags('nosuchns:x'), isEmpty);
      expect(db.searchTags(''), isEmpty);
      expect(db.searchTags('   '), isEmpty);
    });

    test('带引号与 \$ 后缀的 token(插入后再编辑场景)', () {
      final r = db.searchTags(r'artist:"some$"');
      expect(r, isNotEmpty);
      expect(r.first.key, 'somebody');
    });
  });
}
