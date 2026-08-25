import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  test('AVIF 魔数识别(修复:合法图片不再被误判为错误页)', () {
    final avif = Uint8List.fromList([
      0, 0, 0, 0x18, 0x66, 0x74, 0x79, 0x70, // size, ftyp
      0x61, 0x76, 0x69, 0x66, // major brand 'avif'
      0, 0, 0, 0,
    ]);
    expect(isImageMagic(avif), isTrue);
    expect(detectImageExt(avif), 'avif');
  });

  test('BMP/TIFF 魔数识别', () {
    final bmp = Uint8List.fromList([0x42, 0x4D, 0, 0, 0, 0]);
    expect(isImageMagic(bmp), isTrue);
    expect(detectImageExt(bmp), 'bmp');
    final tiff = Uint8List.fromList([0x49, 0x49, 0x2A, 0x00, 8, 0, 0, 0]);
    expect(isImageMagic(tiff), isTrue);
    expect(detectImageExt(tiff), 'tiff');
  });

  test('未知内容仍按非图片处理(不影响错误页判定)', () {
    final html = Uint8List.fromList('<html>error</html>'.codeUnits);
    expect(isImageMagic(html), isFalse);
    // 未知格式扩展名回退 jpg(后续转码阶段给出明确解码错误)
    expect(detectImageExt(html), 'jpg');
  });

  test('isJpeg 与 isImageMagic 一致(JPEG 直嵌分支复用)', () {
    final jpg = Uint8List.fromList([0xFF, 0xD8, 0xFF, 0xE0, 0, 0]);
    expect(isJpeg(jpg), isTrue);
    expect(isImageMagic(jpg), isTrue);
  });
}
