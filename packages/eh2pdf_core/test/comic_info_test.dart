import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

void main() {
  late Directory folder;
  setUp(() async {
    folder = await Directory.systemTemp.createTemp('local-comic-info-');
    await File(p.join(folder.path, 'page1.png')).create();
    addTearDown(() => folder.delete(recursive: true));
  });

  test(
    'reads common XML encodings and only direct bibliographic fields',
    () async {
      final note = '夜空☆' * 24000; // cross a decoder chunk inside a text node
      final xml =
          '''<c:ComicInfo xmlns:c="urn:comic">
      <c:Title>Light &amp; 夜空 ☆</c:Title><Writer>Ada, Sen</Writer>
      <Penciller>Sen、Mori</Penciller><Genre>Science</Genre>
      <Summary><![CDATA[$note]]></Summary><Year>2024</Year><Month>2</Month><Day>29</Day>
      <Tags>sky, artist:Mori，星空; sky</Tags><Web>https://example.org/work https://example.net/</Web>
      <CommunityRating>4.75</CommunityRating><PageCount>999</PageCount>
      <Pages><Page><Title>Wrong</Title><Tags>Wrong</Tags></Page></Pages>
    </c:ComicInfo>''';
      for (final encoding in ['utf8', 'utf16le', 'utf16be']) {
        final bytes = switch (encoding) {
          'utf8' => [0xef, 0xbb, 0xbf, ...utf8.encode(xml)],
          'utf16le' => [
            0xff,
            0xfe,
            for (final u in xml.codeUnits) ...[u & 255, u >> 8],
          ],
          _ => [
            0xfe,
            0xff,
            for (final u in xml.codeUnits) ...[u >> 8, u & 255],
          ],
        };
        await File(p.join(folder.path, 'CoMiCiNfO.XmL')).writeAsBytes(bytes);
        final (:meta, :pages) = await readLocalGallery(folder.path);
        expect(meta.title, 'Light & 夜空 ☆', reason: encoding);
        expect(meta.authors, ['Ada', 'Sen', 'Mori']);
        expect(meta.rating, 4.75);
        expect(meta.sourceUrl, 'https://example.org/work');
        expect(meta.comicInfo!.publicationDate, '2024-02-29');
        expect(meta.comicInfo!['Summary'], note);
        expect(meta.tags, ['sky', 'artist:Mori', '星空']);
        expect(meta.filecount, 1);
        expect(pages.map(p.basename), ['page1.png']);
      }
    },
  );

  test('missing, empty-title or unreadable ComicInfo uses the selected folder name', () async {
    final sidecar = File(p.join(folder.path, 'comicinfo.xml'));
    final nested = await Directory(p.join(folder.path, 'other')).create();
    await File(p.join(nested.path, 'ComicInfo.xml'))
        .writeAsString('<ComicInfo><Title>Other</Title></ComicInfo>');
    for (final xml in [
      null,
      '',
      '<Other><Title>Other</Title></Other>',
      '<ComicInfo><Title>Broken</ComicInfo>',
      '<ComicInfo><Title> </Title><Year>2021</Year><Month>2</Month><Day>29</Day></ComicInfo>',
    ]) {
      if (xml != null) await sidecar.writeAsString(xml);
      final result = await readLocalGallery(folder.path);
      expect(result.meta.title, p.basename(folder.path));
      expect(
        result.meta.comicInfo!.publicationDate,
        xml == null || !xml.contains('2021') ? null : '2021-02',
      );
    }
  });
}
