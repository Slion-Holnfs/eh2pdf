import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

final _fixture = <String, dynamic>{
  'version': '7',
  'data': [
    {
      'namespace': 'rows',
      'frontMatters': {'name': '内容索引'},
      'data': {
        'female': {'name': '女性'},
        'language': {'name': '语言'},
      },
    },
    {
      'namespace': 'female',
      'frontMatters': {'name': '女性'},
      'data': {
        'tanlines': {'name': '晒痕'},
        'ponytail': {'name': '马尾'},
      },
    },
    {
      'namespace': 'language',
      'frontMatters': {'name': '语言'},
      'data': {
        'chinese': {'name': '汉语'},
      },
    },
  ],
};

void main() {
  final db = TagDb.fromReleaseJson(_fixture);

  test('建库:命名空间与标签数量', () {
    expect(db.namespaceCount, 2);
    expect(db.tagCount, 3);
    expect(db.version, '7');
  });

  test('翻译命中:ns 与 tag 都汉化', () {
    final t = translateTag('female:tanlines', db);
    expect(t.translated, isTrue);
    expect(t.display, '女性:晒痕');
  });

  test('未收录标签保留原文(命名空间仍汉化)', () {
    final t = translateTag('female:unknown_tag', db);
    expect(t.tagZh, 'unknown_tag');
    expect(t.display, '女性:unknown_tag');
  });

  test('未收录命名空间保留原文', () {
    final t = translateTag('parody:original', db);
    expect(t.nsZh, 'parody');
    expect(t.display, 'parody:original');
  });

  test('分组保序', () {
    final groups = groupByNamespace(
        ['female:tanlines', 'language:chinese', 'female:ponytail'], db);
    expect(groups.map((g) => g.$1).toList(), ['female', 'language']);
    expect(groups[0].$2.length, 2);
  });
}
