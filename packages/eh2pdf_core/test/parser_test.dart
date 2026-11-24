import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  test(
      'workspace accepts identifiers and image links and reports exact invalid lines',
      () {
    final rows = parseEhGalleryInputs(
        '42/0123456789\nhttps://exhentai.org/s/0123456789/42-2\n\n42\nhttps://example.com/g/1/0123456789/\nhttps://e-hentai.org/g/42/01234567890/');
    expect(rows.urls, [
      'https://e-hentai.org/g/42/0123456789/',
      'https://exhentai.org/s/0123456789/42-2'
    ]);
    expect(rows.errors.map((e) => e.line), [4, 5, 6]);
  });
  test('E-Hentai 画廊 URL', () {
    final u = parseUrl('https://e-hentai.org/g/2231376/a7584a5932/');
    expect(u, isNotNull);
    expect(u!.site, EhSite.ehentai);
    expect(u.gid, 2231376);
    expect(u.token, 'a7584a5932');
    expect(u.isImagePage, isFalse);
    expect(u.pageNum, isNull);
  });

  test('ExHentai 画廊 URL', () {
    final u = parseUrl('https://exhentai.org/g/123456/abcdef0123/');
    expect(u, isNotNull);
    expect(u!.site, EhSite.exhentai);
    expect(u.gid, 123456);
    expect(u.token, 'abcdef0123');
  });

  test('/s/ 图页链接 → 标记 isImagePage', () {
    final u = parseUrl('https://e-hentai.org/s/40bc07a79a/618395-11');
    expect(u, isNotNull);
    expect(u!.isImagePage, isTrue);
    expect(u.gid, 618395);
    expect(u.pageNum, 11);
  });

  test('带查询参数的 URL 可解析', () {
    final u = parseUrl('https://e-hentai.org/g/2231376/a7584a5932/?p=1');
    expect(u, isNotNull);
  });

  test('非法输入返回 null', () {
    expect(parseUrl('https://example.com/x'), isNull);
    expect(parseUrl('hello'), isNull);
    expect(parseUrl(''), isNull);
    expect(parseUrl('https://e-hentai.org/g/123/short/'), isNull);
  });

  test('超出 int 范围的畸形 gid 不抛异常,返回 null(回归:int.parse 溢出)', () {
    expect(
        parseUrl('https://e-hentai.org/g/99999999999999999999999999/'
            'a7584a5932/'),
        isNull);
    expect(
        parseUrl('https://e-hentai.org/s/40bc07a79a/'
            '99999999999999999999999999-11'),
        isNull);
    expect(
        parseUrl('https://e-hentai.org/s/40bc07a79a/618395-'
            '99999999999999999999999999'),
        isNull);
  });
}
