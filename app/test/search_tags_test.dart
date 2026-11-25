import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_app/services/search_tags.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  final suiteDirectory = Config.dirOverride;
  test(
    'source searches share a pending read and see subsequent database updates',
    () async {
      final temp = Directory.systemTemp.createTempSync('search-tags-');
      Config.dirOverride = temp.path;
      addTearDown(() {
        Config.dirOverride = suiteDirectory;
        temp.deleteSync(recursive: true);
      });
      final file = File(p.join(Config.dataDirPath, 'tagdb.json'))
        ..createSync(recursive: true);
      void update(String version) => file.writeAsStringSync(
        jsonEncode({
          'version': version,
          'data': [
            {
              'namespace': 'artist',
              'data': {
                'two words': {'name': '双词'},
              },
            },
          ],
        }),
      );
      update('first');
      final first = SearchTags.load();
      expect(identical(first, SearchTags.load()), isTrue);
      final db = await first;
      expect(await SearchTags.load(), same(db));
      expect(db.searchTags('双').single.key, 'two words');
      expect(
        SearchTags.displayNames.value!.label('artist:Two_Words'),
        'artist:双词',
      );
      expect(SearchTags.displayNames.value!.label('Two Words'), '双词');
      expect(SearchTags.displayNames.value!.label('Tags:Two_Words'), '双词');
      update('second');
      expect((await SearchTags.load()).version, 'second');
    },
  );
  test('bare tags with conflicting meanings keep their original name', () {
    final names = TagDisplayNames(
      const TagDb(
        namespaces: {'artist': '作者', 'other': '其他'},
        tags: {'artist:fern': '费恩', 'other:fern': '蕨类'},
        version: 'local',
      ),
    );
    expect(names.label('Fern'), 'Fern');
    expect(names.label('other:Fern'), '其他:蕨类');
    expect(names.label('画师:Fern'), '作者:费恩');
    expect(names.label('作者:Fern'), '作者:费恩');
    expect(names.label('artist:unlisted'), '作者:unlisted');
    expect(names.label('custom:fern'), 'custom:fern');
  });
}
