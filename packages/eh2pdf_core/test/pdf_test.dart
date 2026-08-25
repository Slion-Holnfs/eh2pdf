import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

Uint8List _jpeg(int w, int h, int red) {
  final image = img.Image(width: w, height: h);
  img.fill(image, color: img.ColorRgb8(red, 80, 80));
  return Uint8List.fromList(img.encodeJpg(image, quality: 90));
}

Uint8List _png(int w, int h, int red) {
  final image = img.Image(width: w, height: h);
  img.fill(image, color: img.ColorRgb8(red, 80, 80));
  return Uint8List.fromList(img.encodePng(image));
}

List<(double, double)> _mediaBoxes(String pdfPath) {
  final text =
      latin1.decode(File(pdfPath).readAsBytesSync(), allowInvalid: true);
  return RegExp(r'/MediaBox\s*\[\s*0\s+0\s+([\d.]+)\s+([\d.]+)')
      .allMatches(text)
      .map((m) => (double.parse(m.group(1)!), double.parse(m.group(2)!)))
      .toList();
}

void main() {
  test('imageDimensions:JPEG 头解析(横/竖)', () {
    expect(imageDimensions(_jpeg(200, 100, 10)), (200, 100));
    expect(imageDimensions(_jpeg(100, 200, 10)), (100, 200));
  });

  test('混合方向 PDF:横向页宽>高,竖向页高>宽(需求 5 核心断言)', () async {
    final dir = await Directory.systemTemp.createTemp('eh2pdf_test');
    final landscape = '${dir.path}/001.jpg';
    final portrait = '${dir.path}/002.jpg';
    File(landscape).writeAsBytesSync(_jpeg(200, 100, 200));
    File(portrait).writeAsBytesSync(_jpeg(100, 200, 50));
    final out = '${dir.path}/out.pdf';

    await PdfBuilder.build(imagePaths: [landscape, portrait], outPath: out);

    final bytes = await File(out).readAsBytes();
    expect(bytes.length, greaterThan(0));
    final text = latin1.decode(bytes, allowInvalid: true);
    final boxes = RegExp(r'/MediaBox\s*\[\s*0\s+0\s+([\d.]+)\s+([\d.]+)')
        .allMatches(text)
        .map((m) => (double.parse(m.group(1)!), double.parse(m.group(2)!)))
        .toList();
    expect(boxes.length, greaterThanOrEqualTo(2), reason: '应含两个页面 MediaBox');

    final (lw, lh) = boxes[0];
    expect(lw, greaterThan(lh), reason: '横向图片 → 横向页');
    expect(lw, closeTo(150.0, 0.5), reason: '200px@96dpi = 150pt');
    expect(lh, closeTo(75.0, 0.5));

    final (w2, h2) = boxes[1];
    expect(h2, greaterThan(w2), reason: '竖向图片 → 竖向页');
    expect(w2, closeTo(75.0, 0.5), reason: '100px@96dpi = 75pt');
    expect(h2, closeTo(150.0, 0.5));

    await dir.delete(recursive: true);
  });

  test('非 JPEG(PNG)走转码分支:DCTDecode 直嵌 + 页序保持', () async {
    final dir = await Directory.systemTemp.createTemp('eh2pdf_test_png');
    // 宽度 100/300/200 px → 75/225/150pt,页序必须与输入一致
    final widths = [100, 300, 200];
    final paths = <String>[];
    for (var i = 0; i < widths.length; i++) {
      final p = '${dir.path}/p$i.png';
      File(p).writeAsBytesSync(_png(widths[i], 100, 30 * (i + 1)));
      paths.add(p);
    }
    final out = '${dir.path}/out.pdf';

    final pool = IsolatePool(size: 3);
    try {
      await PdfBuilder.build(imagePaths: paths, outPath: out, pool: pool);
    } finally {
      pool.dispose();
    }

    final bytes = File(out).readAsBytesSync();
    expect(bytes.length, greaterThan(0));
    // PNG 已被转码为 JPEG 直嵌(而非解码成原始位图嵌入)
    expect(latin1.decode(bytes, allowInvalid: true), contains('/DCTDecode'));

    final boxes = _mediaBoxes(out);
    expect(boxes.length, widths.length);
    final expectedWidthsPt = [75.0, 225.0, 150.0];
    for (var i = 0; i < widths.length; i++) {
      expect(boxes[i].$1, closeTo(expectedWidthsPt[i], 0.5),
          reason: '第 $i 页宽度应对应输入顺序');
    }

    await dir.delete(recursive: true);
  });

  test('内存护栏:输入总大小超限时明确报错而非静默 OOM', () async {
    final dir = await Directory.systemTemp.createTemp('eh2pdf_guard');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    final a = '${dir.path}/001.png';
    final b = '${dir.path}/002.png';
    File(a).writeAsBytesSync(_png(100, 100, 10));
    File(b).writeAsBytesSync(_png(100, 100, 20));
    await expectLater(
      PdfBuilder.build(
        imagePaths: [a, b],
        outPath: '${dir.path}/out.pdf',
        maxTotalInputBytes: 10, // 远小于两张图总和
      ),
      throwsA(isA<StateError>()),
    );
  });
}
