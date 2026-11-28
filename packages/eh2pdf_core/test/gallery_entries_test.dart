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

  test('gallery tag links distinguish spaces from encoded literal plus signs', () {
    final gallery = parseUrl('https://e-hentai.org/g/42/0123456789/')!;
    final result = client.parseGalleryPage('''
      <div id="taglist"><div id="td_other:ai_generated">
      <a href="/tag/other:ai+generated">AI generated</a></div>
      <a href="/tag/other:A%2BB?from=gallery">A+B</a></div>
    ''', gallery, gallery.token);
    expect(result.tags, ['other:ai generated', 'other:A+B']);
  });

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

  test('列表标签解析:title=ns:key + My Tags 内联样式(JHenTai 对齐)', () {
    const fixture = '''
<html><body>
<table class="itg gltc"><tr class="gtr0">
  <td class="gl1c"><div class="cn">Doujinshi</div></td>
  <td class="gl2c"><div class="glink"><a href="https://e-hentai.org/g/444444/aaaaaaaaaa/">T</a></div>
    <div class="gt" title="language:english"><a href="/tag/language:english">english</a></div>
    <div class="gt" title="artist:someone" style="color:#ffffff;background:radial-gradient(#4a148c,#2b0a4a)"><a href="/tag/artist:someone">someone</a></div>
    <div class="gt" title="male:yaoi"><a href="/tag/male:yaoi">yaoi</a></div>
  </td>
</tr></table>
</body></html>
''';
    final entries = client.parseGalleryEntries(fixture, EhSite.ehentai);
    final e = entries.single;
    expect(e.gid, 444444);
    expect(e.tags, ['language:english', 'artist:someone', 'male:yaoi']);
    expect(e.tagStyles['artist:someone']?.color, '#ffffff');
    expect(e.tagStyles['artist:someone']?.background, '#2b0a4a');
    // 无内联样式的普通标签不进 tagStyles
    expect(e.tagStyles.containsKey('language:english'), isFalse);
  });

  test('GalleryEntry JSON round-trip 保留 tags/tagStyles', () {
    const e = GalleryEntry(
      gid: 1,
      token: 'aaaaaaaaaa',
      site: EhSite.ehentai,
      title: 'T',
      tags: ['artist:someone'],
      tagStyles: {
        'artist:someone': GalleryTagStyle(
            color: '#ffffff', background: '#2b0a4a', vote: 'up'),
      },
    );
    final r = GalleryEntry.fromJson(e.toJson().cast<String, dynamic>());
    expect(r.tags, ['artist:someone']);
    expect(r.tagStyles['artist:someone']?.background, '#2b0a4a');
    expect(r.tagStyles['artist:someone']?.vote, 'up');
  });

  test('extractTagStyles:画廊页 #taglist(My Tags 高亮/投票)', () {
    const fixture = '''
<html><body>
<table id="taglist"><tbody><tr>
  <td class="tc">artist:</td>
  <td><div id="td_artist:someone" class="gt" style="color:#ffffff;background:radial-gradient(#4a148c,#2b0a4a)"><a class="tup" href="/tag/artist:someone">someone</a></div>
      <div id="td_artist:another" class="gt"><a href="/tag/artist:another">another</a></div>
      <div id="td_language:english" class="gt"><a class="tdn" href="/tag/language:english">english</a></div>
  </td>
</tr></tbody></table>
</body></html>
''';
    final styles = EhClient.extractTagStyles(fixture);
    expect(styles['artist:someone']?.color, '#ffffff');
    expect(styles['artist:someone']?.background, '#2b0a4a');
    expect(styles['artist:someone']?.vote, 'up');
    expect(styles['language:english']?.vote, 'down');
    // 普通标签无样式/无投票 → 不收录
    expect(styles.containsKey('artist:another'), isFalse);
  });

  test('收藏夹布局(无 gtr 类):tr 回退后缩略图/标签齐备', () {
    const fixture = '''
<html><body>
<table class="itg"><tbody>
<tr>
  <td class="gl2c glthumb"><a href="https://e-hentai.org/g/3917062/e583d916e5/"><img alt="thumb" src="https://ehgt.org/w/02/374/90342-drytvzet.webp" style="height:348px;width:250px"/></a></td>
  <td class="gl3c glname">
    <a href="https://e-hentai.org/g/3917062/e583d916e5/">
      <div class="glink">Some Title</div>
      <div><div class="gt" style="color:#090909;border-color:#DA85FF;background:radial-gradient(#DA85FF,#ba65df) !important" title="female:lolicon">f:lolicon</div><div class="gt" title="parody:original">original</div></div>
    </a>
  </td>
</tr>
</tbody></table>
</body></html>
''';
    final entries = client.parseGalleryEntries(fixture, EhSite.ehentai);
    final e = entries.single;
    expect(e.gid, 3917062);
    // 修复:无 gtr 类时容器回退到 <tr>,缩略图取到缩略图单元格的 img
    expect(e.thumbUrl, 'https://ehgt.org/w/02/374/90342-drytvzet.webp');
    expect(e.tags, ['female:lolicon', 'parody:original']);
    expect(e.tagStyles['female:lolicon']?.color, '#090909');
    expect(e.tagStyles['female:lolicon']?.background, '#ba65df');
  });

  test('协议相对缩略图 URL 归一化为 https', () {
    const fixture = '''
<html><body>
<div class="gld">
  <div class="gl1e"><a href="https://e-hentai.org/g/555555/aaaaaaaaaa/"><img data-src="//ehgt.org/g/x/1.webp" src=""/></a></div>
  <div class="gl4e"><a href="https://e-hentai.org/g/555555/aaaaaaaaaa/">T</a></div>
</div>
</body></html>
''';
    final e = client.parseGalleryEntries(fixture, EhSite.ehentai).single;
    expect(e.thumbUrl, 'https://ehgt.org/g/x/1.webp');
  });

  test('列表下一页使用站点 next gid 游标', () {
    const fixture = '''
<html><body>
  <div id="uprevnext"><a id="unext"
    href="https://e-hentai.org/?f_search=test&amp;next=4153087">Next &gt;</a></div>
</body></html>
''';
    expect(client.parseNextGalleryCursor(fixture), '4153087');
    expect(
      client.parseNextGalleryCursor(
        '<a id="unext" href="https://example.com/?next=bad">Next</a>',
      ),
      isNull,
    );
  });

  test('搜索与收藏请求把 next 游标写入查询参数', () {
    final session = EhSession();
    final search = session.searchPageUri(
      EhSite.ehentai,
      'artist:"some one"',
      cursor: '4153087',
    );
    expect(search.queryParameters['f_search'], 'artist:"some one"');
    expect(search.queryParameters['next'], '4153087');
    expect(search.queryParameters.containsKey('page'), isFalse);

    final favorites = session.favoritesPageUri(
      EhSite.exhentai,
      cursor: '123456',
    );
    expect(favorites.path, '/favorites.php');
    expect(favorites.queryParameters['next'], '123456');
  });
}
