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
      expect(db.searchTags('双').single.key, 'two words');
      update('second');
      expect((await SearchTags.load()).version, 'second');
    },
  );
}
