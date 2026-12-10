import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

const _fixture = '''
<html><head><title>Test Gallery - E-Hentai Galleries</title></head>
<body>
<div class="gdtm"><div><a href="https://e-hentai.org/s/aaaaaaaaaa/123456-1"><img alt="01"></a></div></div>
<div class="gdtm"><div><a href="https://e-hentai.org/s/bbbbbbbbbb/123456-2"><img alt="02"></a></div></div>
<div id="taglist">
<table><tr><td><a href="https://e-hentai.org/tag/female:tanlines">tanlines</a></td></tr>
<tr><td><a href="https://e-hentai.org/tag/artist:someone">someone</a></td></tr></table>
</div>
</body></html>
''';

void main() {
  final client = EhClient(session: EhSession(), limiter: RateLimiter());

  test('画廊页解析:标题', () {
    final meta = client.parseGalleryPage(
      _fixture,
      ParsedUrl(site: EhSite.ehentai, gid: 123456, token: 'token12345'),
      'token12345',
    );
    expect(meta.title, 'Test Gallery');
  });

  test('画廊页解析:页数(取最大页码)', () {
    final meta = client.parseGalleryPage(
      _fixture,
      ParsedUrl(site: EhSite.ehentai, gid: 123456, token: 'token12345'),
      'token12345',
    );
    expect(meta.filecount, 2);
  });

  test('a partial thumbnail index does not establish the gallery total', () {
    const pager =
        '<table class="ptt"><tr><td><a href="?p=1">2</a></td></tr></table>';
    final gallery =
        ParsedUrl(site: EhSite.ehentai, gid: 123456, token: 'token12345');
    GalleryMeta parse(String extra) =>
        client.parseGalleryPage('$_fixture$pager$extra', gallery, 'token12345');
    expect(parse('').filecount, isNull);
    expect(parse('<p class="gpc">Showing 1 - 2 of 1,034 images</p>').filecount,
        1034);
  });

  test('画廊页解析:标签', () {
    final meta = client.parseGalleryPage(
      _fixture,
      ParsedUrl(site: EhSite.ehentai, gid: 123456, token: 'token12345'),
      'token12345',
    );
    expect(meta.tags, containsAll(['female:tanlines', 'artist:someone']));
  });

  test('画廊页解析:从 #gdd 提取体积、页数与发布时间', () {
    const htmlWithGdd = '''
<html><body>
<h1 id="gn">Sample Gallery</h1>
<div id="gdd"><table>
  <tr><td class="gdt1">Posted:</td><td class="gdt2">2024-06-01 12:34</td></tr>
  <tr><td class="gdt1">File Size:</td><td class="gdt2">83.55 MiB</td></tr>
  <tr><td class="gdt1">Length:</td><td class="gdt2">35 pages</td></tr>
</table></div>
</body></html>
''';
    final meta = client.parseGalleryPage(
      htmlWithGdd,
      ParsedUrl(site: EhSite.ehentai, gid: 4359655, token: 'abcdef1234'),
      'abcdef1234',
    );
    expect(meta.filecount, 35);
    expect(meta.filesize, (83.55 * 1024 * 1024).round());
    expect(
      meta.posted,
      DateTime.utc(2024, 6, 1, 12, 34).millisecondsSinceEpoch ~/ 1000,
    );
  });
}
