import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

const _itgFixture = '''
<html><body>
<table class="itg gltc">
<tr class="gtr0">
  <td class="gl1c glcat"><div class="cs">w</div><div class="cn">Western</div></td>
  <td class="gl2c"><div class="glink"><a href="https://e-hentai.org/g/111111/a1b2c3d4e5/">Some Title A</a></div>
    <div class="gt"><span class="gpc">6 pages</span></div></td>
</tr>
<tr class="gtr1">
  <td class="gl1c glcat"><div class="cs">d</div><div class="cn">Doujinshi</div></td>
  <td class="gl2c"><div class="glink"><a href="https://exhentai.org/g/222222/f6e5d4c3b2/">Title B</a></div></td>
</tr>
</table>
</body></html>
''';

const _gldFixture = '''
<html><body>
<div class="gld">
  <div class="gl1t"><a class="glink" href="https://e-hentai.org/g/333333/0123456789/">Thumb Layout Title</a></div>
</div>
</body></html>
''';

void main() {
  final client = EhClient(session: EhSession(), limiter: RateLimiter());

  test('itg 列表:标题/分类/页数/链接解析', () {
    final entries = client.parseGalleryEntries(_itgFixture, EhSite.ehentai);
    expect(entries.length, 2);
    final a = entries.firstWhere((e) => e.gid == 111111);
    expect(a.title, 'Some Title A');
    expect(a.category, 'Western');
    expect(a.pages, 6);
    expect(a.token, 'a1b2c3d4e5');
    expect(a.galleryUrl, contains('/g/111111/a1b2c3d4e5/'));
  });

  test('重复链接去重(gid 唯一)', () {
    final entries = client.parseGalleryEntries(_itgFixture, EhSite.ehentai);
    final gids = entries.map((e) => e.gid).toSet();
    expect(gids.length, entries.length);
  });

  test('gld 缩略图布局:标题解析', () {
    final entries = client.parseGalleryEntries(_gldFixture, EhSite.ehentai);
    expect(entries.single.title, 'Thumb Layout Title');
    expect(entries.single.gid, 333333);
  });
}
