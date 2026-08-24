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

  test('画廊页解析:标签', () {
    final meta = client.parseGalleryPage(
      _fixture,
      ParsedUrl(site: EhSite.ehentai, gid: 123456, token: 'token12345'),
      'token12345',
    );
    expect(meta.tags, containsAll(['female:tanlines', 'artist:someone']));
  });
}
