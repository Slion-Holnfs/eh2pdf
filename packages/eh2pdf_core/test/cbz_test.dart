import 'dart:io';

import 'package:archive/archive.dart' as ar;
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  test('staged pages keep their export names, order and original output on error', () async {
    final dir = await Directory.systemTemp.createTemp('cbz_names_');
    addTearDown(() => dir.delete(recursive: true));
    final source = File('${dir.path}/staged')..writeAsBytesSync([1, 2]);
    final paths = [source.path, source.path];
    final out = await CbzExporter.export(
      imagePaths: paths,
      entryNames: const ['cover.jpg', 'p02.jpg'],
      outPath: '${dir.path}/book.cbz',
    );
    final saved = out.readAsBytesSync();
    expect(ar.ZipDecoder().decodeBytes(saved).files.map((f) => f.name),
        ['cover.jpg', 'p02.jpg']);
    await expectLater(CbzExporter.export(
      imagePaths: paths, entryNames: const ['one.jpg'], outPath: out.path,
    ), throwsArgumentError);
    expect(out.readAsBytesSync(), saved);
    await CbzExporter.export(
      imagePaths: paths,
      entryNames: const ['spreads/P01.jpg', 'P01.jpg'],
      outPath: out.path,
    );
    expect(ar.ZipDecoder().decodeBytes(out.readAsBytesSync()).files.map((f) => f.name),
        ['1.jpg', '2.jpg']);
  });

  test('CBZ 往返:条目名与顺序保持', () async {
    final dir = await Directory.systemTemp.createTemp('cbz_test');
    final f1 = File('${dir.path}/001.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF]);
    final f2 = File('${dir.path}/002.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFE]);

    final cbz = await CbzExporter.export(
        imagePaths: [f1.path, f2.path], outPath: '${dir.path}/out.cbz');
    final archive = ar.ZipDecoder().decodeBytes(await cbz.readAsBytes());
    final names =
        archive.files.where((f) => f.isFile).map((f) => f.name).toList();
    expect(names, containsAll(['001.jpg', '002.jpg']));
    await dir.delete(recursive: true);
  });

  test('同名页保留全部原始内容和顺序，失败时保留已有 CBZ', () async {
    final dir = await Directory.systemTemp.createTemp('cbz_repeat_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/a/001.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync([1, 2]);
    final second = File('${dir.path}/b/001.jpg')
      ..createSync(recursive: true)
      ..writeAsBytesSync([3, 4]);
    final out = await CbzExporter.export(
        imagePaths: [second.path, first.path], outPath: '${dir.path}/book.cbz');
    final bytes = await out.readAsBytes();
    final archive = ar.ZipDecoder().decodeBytes(bytes);
    expect(archive.files.map((f) => f.content), [
      [3, 4],
      [1, 2]
    ]);
    expect(archive.files.map((f) => f.name).toSet(), hasLength(2));
    await expectLater(
        CbzExporter.export(
            imagePaths: [first.path, '${dir.path}/missing'], outPath: out.path),
        throwsA(isA<FileSystemException>()));
    expect(await out.readAsBytes(), bytes);
  });

  test('ComicInfo.xml:标题转义 + 页数 + 链接 + 标签', () async {
    final dir = await Directory.systemTemp.createTemp('cbz_info_test');
    final f1 = File('${dir.path}/001.jpg')
      ..writeAsBytesSync([0xFF, 0xD8, 0xFF]);
    const meta = GalleryMeta(
      gid: 3,
      token: 'cccccccccc',
      site: EhSite.ehentai,
      title: 'A & B <C> \"D\"',
      uploader: 'tester',
      posted: 1653702810,
      rating: 4.68,
      tags: ['artist:toby', 'language:chinese', 'language:translated'],
    );
    final cbz = await CbzExporter.export(
      imagePaths: [f1.path],
      outPath: '${dir.path}/out.cbz',
      meta: meta,
    );
    final archive = ar.ZipDecoder().decodeBytes(await cbz.readAsBytes());
    final info = archive.files.firstWhere((f) => f.name == 'ComicInfo.xml');
    final xml = String.fromCharCodes(info.content);
    expect(xml, contains('<Title>A &amp; B &lt;C&gt; &quot;D&quot;</Title>'));
    expect(xml, contains('<Writer>toby</Writer>'));
    expect(xml, contains('<PageCount>1</PageCount>'));
    expect(xml, contains('<Web>https://e-hentai.org/g/3/cccccccccc/</Web>'));
    expect(xml, contains('<LanguageISO>zh</LanguageISO>'));
    expect(xml, contains('<Manga>YesAndRightToLeft</Manga>'));
    expect(xml, contains('<CommunityRating>4.68</CommunityRating>'));
    await dir.delete(recursive: true);
  });

  test('ComicInfo.xml:Western 分类 → Manga No', () {
    const meta = GalleryMeta(
      gid: 4,
      token: 'dddddddddd',
      site: EhSite.ehentai,
      title: 'W',
      category: 'Western',
    );
    final xml = buildComicInfoXml(meta: meta, pageCount: 5);
    expect(xml, contains('<Manga>No</Manga>'));
  });

  test('ComicInfo.xml:TagDb 提供时 Tags 输出汉化标签', () {
    const meta = GalleryMeta(
      gid: 5,
      token: 'eeeeeeeeee',
      site: EhSite.ehentai,
      title: '汉化测试',
      tags: [
        'language:chinese',
        'artist:someartist',
        'female:tanlines',
        'unknown:tag',
      ],
    );
    final db = TagDb(
      namespaces: {
        'language': '语言',
        'artist': '作者',
        'female': '女性',
        'unknown': '未知',
      },
      tags: {
        'language:chinese': '汉语',
        'female:tanlines': '晒痕',
        'unknown:tag': '未知名',
      },
      version: 'test',
    );
    final xml = buildComicInfoXml(meta: meta, pageCount: 1, tagDb: db);
    expect(xml, contains('<Tags>语言:汉语, 作者:someartist, 女性:晒痕, 未知:未知名</Tags>'));
    // 无汉化库时不改变原文行为
    final raw = buildComicInfoXml(meta: meta, pageCount: 1);
    expect(
        raw,
        contains(
            '<Tags>language:chinese, artist:someartist, female:tanlines, unknown:tag</Tags>'));
  });
}
