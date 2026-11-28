import 'dart:io';

import 'package:eh2pdf_app/services/cache_service.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('只清理数字 gid 缓存目录，保留自定义目录中的其他内容', () async {
    final root = await Directory.systemTemp.createTemp('cache_service_test');
    addTearDown(() => root.deleteSync(recursive: true));
    final gallery = Directory('${root.path}/1185166')..createSync();
    File('${gallery.path}/001.jpg').writeAsBytesSync(List.filled(32, 1));
    final unrelated = Directory('${root.path}/photos')..createSync();
    File('${unrelated.path}/keep.txt').writeAsStringSync('keep');

    final mixed = Directory('${root.path}/1223')..createSync();
    final exported = File('${mixed.path}/album.pdf')..writeAsStringSync('pdf');
    final note = File('${mixed.path}/notes.txt')..writeAsStringSync('note');
    File('${mixed.path}/002.png').writeAsBytesSync([1, 2, 3]);
    final foreign = Directory('${root.path}/2026')..createSync();
    final foreignFile = File('${foreign.path}/budget.csv')
      ..writeAsStringSync('budget');

    final result = await CacheService.clearDownloadCache(rootPath: root.path);

    expect(result.directories, 2);
    expect(result.bytes, 35);
    expect(exported.readAsStringSync(), 'pdf');
    expect(note.readAsStringSync(), 'note');
    expect(foreignFile.existsSync(), isTrue);
    expect(gallery.existsSync(), isFalse);
    expect(File('${unrelated.path}/keep.txt').existsSync(), isTrue);
  });

  test('清理 venera/<taskId>/<gid> 后移除空任务外壳目录并保留含外部文件的目录', () async {
    final root = await Directory.systemTemp.createTemp('cache_venera_test');
    addTearDown(() => root.deleteSync(recursive: true));
    final emptyOuter = Directory('${root.path}/venera/1700000-1/123456')
      ..createSync(recursive: true);
    File('${emptyOuter.path}/001.jpg').writeAsBytesSync(List.filled(16, 2));

    final keptOuter = Directory('${root.path}/venera/1700000-2/654321')
      ..createSync(recursive: true);
    File('${keptOuter.path}/001.jpg').writeAsBytesSync(List.filled(8, 3));
    File('${root.path}/venera/1700000-2/custom.txt').writeAsStringSync('keep');

    final result = await CacheService.clearDownloadCache(rootPath: root.path);

    expect(result.directories, 2);
    expect(result.bytes, 24);
    expect(Directory('${root.path}/venera/1700000-1').existsSync(), isFalse);
    expect(keptOuter.existsSync(), isFalse);
    expect(
      File('${root.path}/venera/1700000-2/custom.txt').readAsStringSync(),
      'keep',
    );
  });
}
