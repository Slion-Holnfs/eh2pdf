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
}
