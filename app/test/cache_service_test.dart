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

    final result = await CacheService.clearDownloadCache(rootPath: root.path);

    expect(result.directories, 1);
    expect(result.bytes, 32);
    expect(gallery.existsSync(), isFalse);
    expect(File('${unrelated.path}/keep.txt').existsSync(), isTrue);
  });
}
