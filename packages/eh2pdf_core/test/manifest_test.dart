import 'vault_fixture.dart';
import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  useTestVault();
  group('GalleryManifest(本地图片哈希清单,等价 JHenTai 服务端哈希特性)', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('eh2pdf_manifest');
    });

    tearDown(() async {
      await tmp.delete(recursive: true);
    });

    test('sha1Hex 输出 40 位小写十六进制', () {
      final h = sha1Hex(utf8.encode('hello'));
      expect(h.length, 40);
      expect(h, 'aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d');
    });

    test('保存/加载往返', () {
      final m = GalleryManifest(gid: 4143087, token: 'b6f80c73df');
      m.pages[1] = ManifestPage(
          page: 1,
          sha1: 'a' * 40,
          file: '001.webp',
          fshash: 'b' * 40,
          url: 'https://e-hentai.org/s/aaaaaaaaaa/4143087-1');
      m.save(tmp.path);
      expect(File(p.join(tmp.path, '4143087', 'manifest.json')).existsSync(),
          isTrue);

      final loaded = GalleryManifest.load(tmp.path, 4143087);
      expect(loaded.token, 'b6f80c73df');
      expect(loaded.pages[1]!.sha1, 'a' * 40);
      expect(loaded.pages[1]!.file, '001.webp');
      expect(loaded.pages[1]!.fshash, 'b' * 40);
      expect(
          loaded.pages[1]!.url, 'https://e-hentai.org/s/aaaaaaaaaa/4143087-1');
    });

    test('损坏的清单不致命', () {
      final dir = Directory(p.join(tmp.path, '999999'));
      dir.createSync(recursive: true);
      File(p.join(dir.path, 'manifest.json')).writeAsStringSync('{broken');
      final m = GalleryManifest.load(tmp.path, 999999, token: 'x');
      expect(m.pages, isEmpty);
      expect(m.token, 'x');
    });

    test('清单缺失返回空对象', () {
      final m = GalleryManifest.load(tmp.path, 123, token: 't');
      expect(m.pages, isEmpty);
    });

    test('尺寸不同的清单条目不可复用', () {
      final original = ManifestPage(
          page: 1, sha1: 'a' * 40, file: '001.jpg', size: 'original');
      final legacy = ManifestPage(page: 1, sha1: 'a' * 40, file: '001.jpg');
      expect(isManifestEntryCompatible(original, 'resample'), isFalse);
      expect(isManifestEntryCompatible(original, 'original'), isTrue);
      expect(isManifestEntryCompatible(legacy, 'resample'), isFalse,
          reason: '旧清单尺寸未知，不能冒充当前选择的尺寸');
    });

    test('token 变化会使旧清单失效', () {
      final m = GalleryManifest(gid: 4143087, token: 'oldtoken');
      m.pages[1] = ManifestPage(page: 1, sha1: 'a' * 40);
      m.save(tmp.path);
      final loaded = GalleryManifest.load(tmp.path, 4143087, token: 'newtoken');
      expect(loaded.token, 'newtoken');
      expect(loaded.pages, isEmpty);
    });
  });
}
