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
}
