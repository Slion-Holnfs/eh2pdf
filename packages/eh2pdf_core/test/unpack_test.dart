import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' as ar;
import 'package:eh2pdf_core/eh2pdf_core.dart';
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
final _png = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A]);
final _webp = Uint8List.fromList(
    [0x52, 0x49, 0x46, 0x46, 0, 0, 0, 0, 0x57, 0x45, 0x42, 0x50, 0x00]);

void main() {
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

  test('zip 炸弹防护(超上限抛错)', () async {
    final zip = _zip({'01_a.jpg': Uint8List.fromList(List.filled(64, 1))});
    final dir = await Directory.systemTemp.createTemp('unpack_test');
    expect(
      () => Unpacker(maxTotalBytes: 32)
          .unpackToCache(zip, 999, dir.path),
      throwsStateError,
    );
    await dir.delete(recursive: true);
  });
}
