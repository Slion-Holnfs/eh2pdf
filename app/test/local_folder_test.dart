import 'dart:io';

import 'package:eh2pdf_app/services/local_folder.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  test(
    'folder selection checks the access used by imports and output',
    () async {
      final root = await Directory.systemTemp.createTemp('eh2pdf-folders-');
      addTearDown(() => root.delete(recursive: true));
      final book = await Directory(p.join(root.path, 'Book')).create();
      final empty = await Directory(p.join(root.path, 'empty')).create();
      final page = await File(p.join(book.path, '01.JPG'))
          .writeAsBytes([1, 2, 3]);
      await File(p.join(empty.path, 'notes.txt')).create();

      expect(
        await directoryChildren(root.path),
        unorderedEquals([book.path, empty.path]),
      );
      expect(await checkFolderAccess(root.path, images: true), isFalse);
      expect(await checkFolderAccess(empty.path, images: true), isFalse);
      expect(await checkFolderAccess(book.path, images: true), isTrue);
      expect(await checkFolderAccess(book.path, images: false), isTrue);
      expect(await book.list().map((f) => f.path).toList(), [page.path]);
      expect(await page.readAsBytes(), [1, 2, 3]);
      await expectLater(
        checkFolderAccess(page.path, images: false),
        throwsA(isA<FileSystemException>()),
      );
    },
  );
}
