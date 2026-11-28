import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' as ar;
import 'package:eh2pdf_core/download/archive_crc.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:eh2pdf_core/pdf/native_pdf.dart' show extractNativeGzip;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Uint8List _zip(Map<String, Uint8List> files) {
  final archive = ar.Archive();
  final names = files.keys.toList()..sort((a, b) => b.compareTo(a)); // 乱序
  for (final n in names) {
    archive.addFile(ar.ArchiveFile(n, files[n]!.length, files[n]!));
  }
  return Uint8List.fromList(ar.ZipEncoder().encode(archive));
}

final _jpg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0, 0, 0, 0]);
final _png =
    Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
final _webp = Uint8List.fromList(
    [0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50, 0x00]);

void main() {
  test('ZIP CRC preserves offsets and chains across native chunks', () {
    final source = Uint8List(200000);
    for (var i = 0; i < source.length; i++) {
      source[i] = (i * 37) ^ (i >> 8);
    }
    for (final size in [0, 1, 65535, 65536, 65537, 190000]) {
      final view = Uint8List.sublistView(source, 5, 5 + size);
      expect(archiveCrc32(view), ar.getCrc32(view));
    }
  });

  test('file-backed gallery extraction keeps EH numbering and file order', () async {
    final dir = await Directory.systemTemp.createTemp('archive_file_order_');
    addTearDown(() => dir.deleteSync(recursive: true));
    final zip = File(p.join(dir.path, 'archive.part'));
    await zip.writeAsBytes(_zip({'42-2.jpg': _jpg, '42-1.png': _png}));
    final paths = await Unpacker().unpackSourceFile(zip, dir,
        galleryId: 42, expectCount: 2);
    expect(paths.map(p.basename), ['001.png', '002.jpg']);
    expect(File(paths.first).readAsBytesSync(), _png);
    expect(zip.existsSync(), isTrue);
  });

  test('兼容官方与 AAH 的多种归档页码命名', () {
    expect(parsePageNumber('001.jpg', expectCount: 20), 1);
    expect(parsePageNumber('01_hash.jpg', expectCount: 20), 1);
    expect(parsePageNumber('image_12.jpg', expectCount: 20), 12);
    expect(parsePageNumber('0042.jpg', galleryId: 42, expectCount: 384), 42);
    expect(parsePageNumber('image_42.jpg', galleryId: 42, expectCount: 384), 42);
    expect(parsePageNumber('42-3-title.jpg', galleryId: 42, expectCount: 384), 3);
    expect(
      parsePageNumber(
        '1185166-10-title.jpg',
        galleryId: 1185166,
        expectCount: 20,
      ),
      10,
    );
  });

  test('非前缀页码按数值而不是字符串顺序重排', () async {
    final zip = _zip({
      'image_10.jpg': Uint8List.fromList([..._jpg, 10]),
      'image_2.jpg': Uint8List.fromList([..._jpg, 2]),
      'image_1.jpg': Uint8List.fromList([..._jpg, 1]),
    });
    final dir = await Directory.systemTemp.createTemp('unpack_natural_order');
    addTearDown(() => dir.deleteSync(recursive: true));
    final paths = await Unpacker().unpackToCache(
      zip,
      1185166,
      dir.path,
      expectCount: 10,
    );
    expect(File(paths[0]).readAsBytesSync().last, 1);
    expect(File(paths[1]).readAsBytesSync().last, 2);
    expect(File(paths[2]).readAsBytesSync().last, 10);
  });

  test('按 EH 页码重排 + 魔数扩展名', () async {
    final zip = _zip({'03_c.png': _png, '01_a.jpg': _jpg, '02_b.webp': _webp});
    final dir = await Directory.systemTemp.createTemp('unpack_test');
    final paths =
        await Unpacker().unpackToCache(zip, 999, dir.path, expectCount: 3);
    expect(paths.length, 3);
    expect(p.basename(paths[0]), '001.jpg');
    expect(p.basename(paths[1]), '002.webp');
    expect(p.basename(paths[2]), '003.png');
    await dir.delete(recursive: true);
  });

  test('发布后页失败会回滚先前替换的缓存并清理暂存文件', () async {
    final dir = await Directory.systemTemp.createTemp('unpack_rollback_');
    addTearDown(() => dir.delete(recursive: true));
    final cache = Directory(p.join(dir.path, '42'))..createSync();
    final old = File(p.join(cache.path, '001.jpg'))..writeAsStringSync('old');
    Directory(p.join(cache.path, '002.webp')).createSync();
    await expectLater(
        Unpacker().unpackToCache(
            _zip({'1.jpg': _jpg, '2.webp': _webp}), 42, dir.path),
        throwsA(isA<FileSystemException>()));
    expect(await old.readAsString(), 'old');
    expect(cache.listSync().map((f) => p.basename(f.path)),
        unorderedEquals(['001.jpg', '002.webp']));
  });
  test('cancellation before publication leaves cached pages and input intact', () async {
    final dir = await Directory.systemTemp.createTemp('unpack_cancel_');
    addTearDown(() => dir.delete(recursive: true));
    final cached = File(p.join(dir.path, '001.jpg'))..writeAsStringSync('old');
    final zip = File(p.join(dir.path, 'test.zip'))
      ..writeAsBytesSync(_zip({'1.jpg': _jpg}));
    var checked = false;
    await expectLater(Unpacker().unpackSourceFile(zip, dir, galleryId: 42,
        checkCancelled: () {
          if (checked) throw const DownloadInterrupt();
          checked = true;
        }), throwsA(isA<DownloadInterrupt>()));
    expect(await cached.readAsString(), 'old');
    expect(dir.listSync().map((f) => p.basename(f.path)),
        unorderedEquals(['001.jpg', 'test.zip']));
  });

  test('gzip counts concatenated members against one limit and refuses an existing output', () async {
    final dir = await Directory.systemTemp.createTemp('unpack_gzip_limit_');
    addTearDown(() => dir.delete(recursive: true));
    final data = Uint8List.fromList([...gzip.encode([1, 2]), ...gzip.encode([3, 4])]);
    final src = File(p.join(dir.path, 'data.gz'))..writeAsBytesSync(data);
    final out = File(p.join(dir.path, 'staged'));
    void extract(int limit) => extractNativeGzip(utf8.encode(src.path),
        isPath: true, stagedOutput: out.path, maxTotalBytes: limit);
    expect(() => extract(3), throwsStateError);
    expect(await out.length(), lessThanOrEqualTo(3));
    await out.delete();
    extract(4);
    expect(await out.readAsBytes(), [1, 2, 3, 4]);
    expect(() => extract(3), throwsStateError);
    expect(await out.readAsBytes(), [1, 2, 3, 4]);
  });

  test('bundled gzip font validates every member and publishes only complete data', () async {
    final dir = await Directory.systemTemp.createTemp('unpack_font_');
    addTearDown(() => dir.delete(recursive: true));
    final a = gzip.encode(utf8.encode('first')), b = gzip.encode(utf8.encode('second'));
    final font = File(p.join(dir.path, 'fonts', 'DroidSansFallback-bundled.ttf'));
    final corrupt = Uint8List.fromList([...a, ...b])..[a.length+b.length-8] ^= 1;
    await expectLater(FontResolver.installBundledFont(dir.path, () async => corrupt,
        gzipEncoded: true), throwsStateError);
    expect(await font.exists(), isFalse);
    expect(await font.parent.list().toList(), isEmpty);
    await FontResolver.installBundledFont(dir.path, () async => [...a, ...b],
        gzipEncoded: true);
    expect(await font.readAsString(), 'firstsecond');
    await FontResolver.installBundledFont(dir.path, () => throw StateError('already cached'),
        gzipEncoded: true);
  });

  test('zip 炸弹防护(超上限抛错)', () async {
    final zip = _zip({'01_a.jpg': Uint8List.fromList(List.filled(64, 1))});
    final dir = await Directory.systemTemp.createTemp('unpack_test');
    await expectLater(
      Unpacker(maxTotalBytes: 32).unpackToCache(zip, 999, dir.path),
      throwsStateError,
    );
    await dir.delete(recursive: true);
  });

  test('实际解压量二次校验:声明小尺寸大内容也被拦截(zip 炸弹)', () async {
    // 压缩率极高的小文件(内容 1KB,但元数据声明也小)——用 maxTotalBytes
    // 极小值验证「实际解压字节」校验路径生效
    final big = Uint8List.fromList(List.filled(1024, 0x42));
    final zip = _zip({'01_ok.png': big});
    final dir = await Directory.systemTemp.createTemp('unpack_test_bomb');
    try {
      await expectLater(
        Unpacker(maxTotalBytes: 512).unpackToCache(zip, 998, dir.path),
        throwsA(isA<StateError>()),
      );
    } finally {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    }
  });
}
