import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;
import 'package:test/test.dart';

Uint8List _png(int w, int h, [int red = 10]) {
  final image = img.Image(width: w, height: h);
  img.fill(image, color: img.ColorRgb8(red, 90, 200));
  return Uint8List.fromList(img.encodePng(image));
}

/// 收集 PDF 文本证据:
/// 1) 内容流中的字面文本(Helvetica/WinAnsi 段,如 'Toby')
/// 2) ToUnicode 映射的 Unicode 码点(CJK 段,如 你)
Map<String, Object> _extractPdfEvidence(String raw) {
  final literals = <String>[];
  final uniPoints = <String>{};
  final streamRe = RegExp(r'stream\r?\n(.*?)endstream', dotAll: true);
  for (final m in streamRe.allMatches(raw)) {
    final rawData = m.group(1)!.codeUnits;
    List<int>? dec;
    try {
      dec = zlib.decode(rawData);
    } catch (_) {
      dec = rawData; // compress:false 时内容流未压缩
    }
    final s = String.fromCharCodes(dec);
    // 捕获所有字面字符串(含 [(T)]TJ 数组形式)
    for (final lm in RegExp(r'\(((?:[^()\\]|\\.)*)\)').allMatches(s)) {
      literals.add(lm.group(1)!);
    }
    if (s.contains('beginbfchar')) {
      for (final em
          in RegExp(r'<([0-9a-fA-F]+)>\s*<([0-9a-fA-F]+)>').allMatches(s)) {
        uniPoints.add(em.group(2)!.toUpperCase());
      }
    }
  }
  // 逐字符拆分的 TJ 数组需要拼接后才能匹配单词(如 T+o+b+y)
  return {'literals': literals.join(), 'uni': uniPoints};
}

void main() {
  test('封面字号随页面短边等比缩放', () {
    expect(coverTypographyScale(PdfPageFormat.a4), closeTo(1, 0.0001));
    expect(
      coverTypographyScale(
        PdfPageFormat(
          PdfPageFormat.a4.width * 3,
          PdfPageFormat.a4.height * 3,
        ),
      ),
      closeTo(3, 0.0001),
    );
    expect(
      coverTypographyScale(const PdfPageFormat(100, 200)),
      0.65,
    );
  });

  test('封面与第一张图片尺寸一致 + PNG 转码页', () async {
    final font = await FontResolver().resolve();
    if (font == null) {
      markTestSkipped('本机无 CJK 字体,跳过封面测试');
      return;
    }

    const meta = GalleryMeta(
      gid: 1,
      token: 'aaaaaaaaaa',
      site: EhSite.ehentai,
      title: '测试画廊',
      uploader: 'tester',
      tags: ['language:chinese', 'female:tanlines'],
      filecount: 1,
    );
    final dir = await Directory.systemTemp.createTemp('pdf_cover_test');
    final png = '${dir.path}/001.png';
    final firstImage = _png(800, 1200);
    File(png).writeAsBytesSync(firstImage);
    final cover = CoverBuilder.buildPage(
      meta: meta,
      font: font,
      pageFormat: imagePageFormat(firstImage),
      // A caller compiled against the previous cover API may still pass an image.
      // ignore: deprecated_member_use_from_same_package
      artwork: pw.MemoryImage(firstImage),
    );
    final out = '${dir.path}/out.pdf';

    await PdfBuilder.build(
      imagePaths: [png],
      outPath: out,
      coverPage: cover,
      meta: meta,
      compress: false,
    );

    final text =
        latin1.decode(await File(out).readAsBytes(), allowInvalid: true);
    expect(RegExp(r'/Subtype\s*/Image\b').allMatches(text), hasLength(1));
    final boxes = RegExp(r'/MediaBox\s*\[\s*0\s+0\s+([\d.]+)\s+([\d.]+)')
        .allMatches(text)
        .map((m) => (double.parse(m.group(1)!), double.parse(m.group(2)!)))
        .toList();
    expect(boxes.length, 2, reason: '封面 1 页 + 图片 1 页');
    final (cw, ch) = boxes[0];
    expect(cw, closeTo(600.0, 0.5), reason: '封面宽度跟随首图');
    expect(ch, closeTo(900.0, 0.5), reason: '封面高度跟随首图');
    final (bodyWidth, bodyHeight) = boxes[1];
    expect(bodyWidth, closeTo(600.0, 0.5), reason: '800px@96dpi = 600pt');
    expect(bodyHeight, closeTo(900.0, 0.5));
    await dir.delete(recursive: true);
  });

  test('回归:封面不丢拉丁字符(混合标题完整渲染)', () async {
    final font = await FontResolver().resolve();
    if (font == null) {
      markTestSkipped('本机无 CJK 字体,跳过');
      return;
    }
    const meta = GalleryMeta(
      gid: 2,
      token: 'bbbbbbbbbb',
      site: EhSite.ehentai,
      title: '[Toby (TobyArt)] Shitty Date (你好世界)',
      authors: ['Inkteam'],
      uploader: 'glamorganking',
      sourceName: 'Catalogue',
      sourceUrl: 'https://archive.example:8443/gallery/42/?view=small#page',
      tags: ['artist:toby', 'language:chinese'],
      tagNames: {'language:chinese': '语种:汉语'},
      filecount: 0,
    );
    final cover = CoverBuilder.buildPage(meta: meta, font: font);
    final dir = await Directory.systemTemp.createTemp('pdf_nodrop_test');
    final out = '${dir.path}/out.pdf';
    await PdfBuilder.build(
      imagePaths: const [],
      outPath: out,
      coverPage: cover,
      meta: meta,
      compress: false,
    );
    final raw = String.fromCharCodes(await File(out).readAsBytes());
    final ev = _extractPdfEvidence(raw);
    final literals = ev['literals'] as String;
    final uni = ev['uni'] as Set<String>;

    // 拉丁段必须经由 Helvetica 以字面文本写入,不能消失
    expect(literals, contains('Toby'), reason: '标题拉丁部分不得丢失');
    expect(literals, contains('glamorganking'));
    expect(literals, contains('Inkteam'));
    expect(literals, contains('Catalogue'));
    expect(literals, contains('archive.example:8443/gallery/42'));
    expect(literals, isNot(contains('view=small')));
    expect(raw, contains('/URI(${meta.sourceUrl})'));
    // CJK 段必须有对应 Unicode 映射
    expect(uni, contains('4F60'), reason: '标题中文部分(你)不得丢失');
    expect(uni, contains('6C49'), reason: '图源提供的标签译名应保留');
    await dir.delete(recursive: true);
  });

  test(
      'the title page contains only metadata and preserves approved page order',
      () async {
    if (await FontResolver().resolve() == null) {
      markTestSkipped('需要 CJK 字体');
      return;
    }
    final dir = await Directory.systemTemp.createTemp('pdf_cover_order');
    addTearDown(() => dir.delete(recursive: true));
    final pool = IsolatePool(size: 1);
    addTearDown(pool.dispose);
    final first = File('${dir.path}/003.png')
      ..writeAsBytesSync(_png(18, 12, 25));
    final second = File('${dir.path}/001.png')
      ..writeAsBytesSync(_png(12, 18, 130));
    final third = File('${dir.path}/002.png')
      ..writeAsBytesSync(_png(12, 18, 230));
    const meta =
        GalleryMeta(gid: 0, token: '', site: EhSite.ehentai, title: 'Local');
    for (final (withCover, normalize) in [
      (false, false),
      (true, false),
      (true, true)
    ]) {
      final file = await PdfBuilder.buildInWorker(
          packPool: pool,
          options: PdfBuildOptions(
              imagePaths: [first.path, second.path, third.path],
              meta: meta,
              coverEnabled: withCover,
              normalizeImageSize: normalize,
              outPath: '${dir.path}/$withCover-$normalize.pdf'));
      final raw = latin1.decode(await file.readAsBytes());
      final objects = {
        for (final match in RegExp(r'(\d+) 0 obj\b(.*?)endobj', dotAll: true)
            .allMatches(raw))
          match[1]!: match[2]!,
      };
      final kids = RegExp(r'/Kids\s*\[([^\]]+)\]').firstMatch(raw)![1]!;
      final pages = [
        for (final ref in RegExp(r'(\d+) 0 R').allMatches(kids))
          objects[ref[1]]!,
      ];
      final imageRefs = RegExp(r'/I\d+\s+(\d+) 0 R');
      if (withCover) {
        final cover = pages.removeAt(0);
        expect(imageRefs.hasMatch(cover), isFalse);
        final box = RegExp(r'/MediaBox\s*\[\s*0\s+0\s+([\d.]+)\s+([\d.]+)')
            .firstMatch(cover)!;
        expect((double.parse(box[1]!), double.parse(box[2]!)),
            normalize ? (9.0, 13.5) : (13.5, 9.0));
      }
      final sizes = <(int, int)>[];
      final reds = <num>[];
      for (final page in pages) {
        final image = objects[imageRefs.allMatches(page).single[1]]!;
        int field(String name) =>
            int.parse(RegExp('/$name\\s+(\\d+)').firstMatch(image)![1]!);
        final length = field('Length');
        final start = image.indexOf('stream\n') + 'stream\n'.length;
        final stream = latin1.encode(image.substring(start, start + length));
        final jpeg = img.decodeJpg(stream)!;
        expect((jpeg.width, jpeg.height), (field('Width'), field('Height')));
        sizes.add((jpeg.width, jpeg.height));
        reds.add(jpeg.getPixel(0, 0).r);
      }
      expect(sizes, [normalize ? (12, 8) : (18, 12), (12, 18), (12, 18)]);
      expect(reds, [closeTo(25, 2), closeTo(130, 2), closeTo(230, 2)]);
      expect(RegExp(r'/DCTDecode\b').allMatches(raw), hasLength(3));
      expect(raw, isNot(contains('/URI')));
    }
  });

  test(
    'all tag groups and long tags are printed before the image pages',
    () async {
      final font = await FontResolver().resolve();
      if (font == null) {
        markTestSkipped('需要 CJK 字体');
        return;
      }
      final dir = await Directory.systemTemp.createTemp('pdf_cover_tags');
      addTearDown(() => dir.delete(recursive: true));
      final tags = [
        for (var g = 0; g < 8; g++)
          for (var i = 0; i < 40; i++)
            'group$g:Atlas-${g}_${i.toString().padLeft(2, '0')}',
      ];
      final longGroup = List.filled(170, 'GroupKey').join(' ');
      final meta = GalleryMeta(
        gid: 0,
        token: '',
        site: EhSite.ehentai,
        title: 'Catalogue ☆ ★ ♡ ♪ →',
        sourceUrl: 'file:///example/archive',
        tags: [
          ...tags,
          'genre:LongStart${'W' * 250}LongEnd',
          '$longGroup:SingleEntry',
        ],
      );
      final pool = IsolatePool(size: 1);
      addTearDown(pool.dispose);
      final page = File('${dir.path}/page.png')..writeAsBytesSync(_png(96, 64));
      final file = await PdfBuilder.buildInWorker(
        packPool: pool,
        options: PdfBuildOptions(
          imagePaths: [page.path],
          coverEnabled: true,
          outPath: '${dir.path}/summary.pdf',
          meta: meta,
        ),
      );
      final raw = latin1.decode(await file.readAsBytes());
      final evidence = _extractPdfEvidence(raw);
      final printed = evidence['literals'] as String;
      for (final tag in tags) {
        final value = tag.split(':').last;
        expect(value.allMatches(printed), hasLength(1), reason: value);
      }
      expect(printed, contains('LongStart'));
      expect(printed, contains('LongEnd'));
      expect('GroupKey'.allMatches(printed), hasLength(170));
      expect('SingleEntry'.allMatches(printed), hasLength(1));
      expect(
        evidence['uni'] as Set<String>,
        containsAll(['2606', '2605', '2661', '266A', '2192']),
      );
      final objects = {
        for (final m in RegExp(
          r'(\d+) 0 obj\b(.*?)endobj',
          dotAll: true,
        ).allMatches(raw))
          m[1]!: m[2]!,
      };
      final kids = RegExp(r'/Kids\s*\[([^\]]+)\]').firstMatch(raw)![1]!;
      final pages = [
        for (final ref in RegExp(r'(\d+) 0 R').allMatches(kids))
          objects[ref[1]]!,
      ];
      expect(pages.length, greaterThan(2));
      expect(pages.last, contains('/XObject'));
      expect(
        pages
            .take(pages.length - 1)
            .where((s) => RegExp(r'/I\d+\s+\d+ 0 R').hasMatch(s)),
        isEmpty,
      );
      expect(raw, isNot(contains('/URI')));
    },
  );

  test('text symbols remain selectable without a CJK or emoji font', () async {
    final doc = pw.Document(compress: false);
    doc.addPage(
      CoverBuilder.buildPage(
        meta: const GalleryMeta(
          gid: 0,
          token: '',
          site: EhSite.ehentai,
          title: '☆︎ ★ ♡ ♫ →',
          sourceUrl: '',
        ),
        font: pw.Font.helvetica(),
      ),
    );
    final raw = latin1.decode(await doc.save());
    expect(
      _extractPdfEvidence(raw)['uni'] as Set<String>,
      containsAll(['2606', '2605', '2661', '266B', '2192']),
    );
    expect(raw, isNot(contains('/Subtype/Image')));
  });
}
