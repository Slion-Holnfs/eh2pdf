import 'dart:convert';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  group('pickDownloadCandidates(图片尺寸选择)', () {
    final info = const ImagePageInfo(
      url: 'https://ehgt.org/r/aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa.jpg',
      width: 1280,
      height: 1810,
      originalUrl:
          'https://ehgt.org/bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb-1280-1810-png_original.jpg',
      originalHash: 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb',
      resampleHash: 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa',
    );

    test('默认(resample)仅下载重采样图(与 JHenTai 默认行为一致)', () {
      final c = pickDownloadCandidates(info, 'resample');
      expect(c.length, 1);
      expect(c.first.url, info.url);
      expect(c.first.hash, info.resampleHash);
    });

    test('original 优先原图,存在回退候选', () {
      final c = pickDownloadCandidates(info, 'original');
      expect(c.length, 2);
      expect(c.first.url, info.originalUrl);
      expect(c.first.hash, info.originalHash);
      expect(c.last.url, info.url);
    });

    test('无原图链接时 original 回退重采样', () {
      final noOriginal = ImagePageInfo(
        url: info.url,
        resampleHash: info.resampleHash,
      );
      final c = pickDownloadCandidates(noOriginal, 'original');
      expect(c.length, 1);
      expect(c.single.url, info.url);
      expect(c.single.hash, info.resampleHash);
    });
  });

  group('ManifestPage 尺寸标记', () {
    test('JSON 往返保留请求尺寸与实际尺寸,旧清单缺省 null', () {
      final j = const ManifestPage(
        page: 3,
        sha1: 'abc',
        file: '003.webp',
        size: 'resample',
        requestedSize: 'original',
      ).toJson();
      expect(j['size'], 'resample');
      expect(j['requested_size'], 'original');
      final r = ManifestPage.fromJson(j);
      expect(r.size, 'resample');
      expect(r.requestedSize, 'original');

      // 旧清单(无 size 字段)兼容
      final legacy = ManifestPage.fromJson({
        'page': 1,
        'sha1': 'x',
        'file': '001.jpg',
      });
      expect(legacy.size, isNull);
      expect(isManifestEntryCompatible(legacy, 'resample'), isFalse);
    });
  });

  test('ConvertOptions.imageSize 默认重采样且 JSON 往返', () {
    const o = ConvertOptions();
    expect(o.imageSize, 'resample');
    expect(ConvertOptions.fromJson(const {}).imageSize, 'resample');
    final j = jsonDecode(jsonEncode(o.toJson())) as Map<String, dynamic>;
    expect(j['image_size'], 'resample');
    final r = ConvertOptions.fromJson(j);
    expect(r.imageSize, 'resample');
    final orig = ConvertOptions.fromJson({'image_size': 'original'});
    expect(orig.imageSize, 'original');
  });
}
