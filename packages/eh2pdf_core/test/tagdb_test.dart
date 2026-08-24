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
          'data': {'artist': {'name': '画师'}},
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
}
