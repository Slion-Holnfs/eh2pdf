import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;
import 'package:pdf/pdf.dart';
import 'package:test/test.dart';

Uint8List _png(int w, int h) {
  final image = img.Image(width: w, height: h);
  img.fill(image, color: img.ColorRgb8(10, 90, 200));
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
    final boxes = RegExp(r'/MediaBox\s*\[\s*0\s+0\s+([\d.]+)\s+([\d.]+)')
        .allMatches(text)
        .map((m) => (double.parse(m.group(1)!), double.parse(m.group(2)!)))
        .toList();
    expect(boxes.length, 2, reason: '封面 1 页 + 图片 1 页');
    final (cw, ch) = boxes[0];
    expect(cw, closeTo(600.0, 0.5), reason: '封面宽度跟随首图');
    expect(ch, closeTo(900.0, 0.5), reason: '封面高度跟随首图');
    final (pw, ph) = boxes[1];
    expect(pw, closeTo(600.0, 0.5), reason: '800px@96dpi = 600pt');
    expect(ph, closeTo(900.0, 0.5));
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
      uploader: 'glamorganking',
      tags: ['artist:toby', 'language:chinese'],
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
    // CJK 段必须有对应 Unicode 映射
    expect(uni, contains('4F60'), reason: '标题中文部分(你)不得丢失');
    await dir.delete(recursive: true);
  });
}
