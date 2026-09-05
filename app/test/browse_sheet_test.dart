import 'package:eh2pdf_app/ui/browse_sheet.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter_test/flutter_test.dart';

GalleryEntry _entry(int gid) => GalleryEntry(
  gid: gid,
  token: 'aaaaaaaaaa',
  site: EhSite.ehentai,
  title: 'Gallery $gid',
);

void main() {
  test('无限滚动分页按 gid 去重并保持顺序', () {
    final merged = appendUniqueGalleryEntries(
      [_entry(1), _entry(2)],
      [_entry(2), _entry(3)],
    );
    expect(merged.map((e) => e.gid), [1, 2, 3]);
  });

  test('无限滚动在接近底部且空闲时请求下一页', () {
    expect(
      shouldRequestNextBrowsePage(
        extentAfter: 120,
        hasMore: true,
        loading: false,
      ),
      isTrue,
    );
    expect(
      shouldRequestNextBrowsePage(
        extentAfter: 500,
        hasMore: true,
        loading: false,
      ),
      isFalse,
    );
    expect(
      shouldRequestNextBrowsePage(extentAfter: 0, hasMore: true, loading: true),
      isFalse,
    );
    expect(
      shouldRequestNextBrowsePage(
        extentAfter: 0,
        hasMore: false,
        loading: false,
      ),
      isFalse,
    );
  });
}
