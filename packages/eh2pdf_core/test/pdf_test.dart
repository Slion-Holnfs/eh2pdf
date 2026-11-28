import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:eh2pdf_core/pdf/native_pdf.dart' as native;
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

import 'fixtures/pdf_images.dart';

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
  test('native PDF paths, dimensions and pixel ranges are checked', () async {
    final dir = await Directory.systemTemp.createTemp('pdf-boundary-');
    addTearDown(() => dir.delete(recursive: true));
    final input = File('${dir.path}/图像.jpg')..writeAsBytesSync(_jpeg(8, 6, 30));
    expect(native.probePdfImage(input.path).size, (width: 8, height: 6));
    expect(
      () => native.probePdfImage('${input.path}\u0000suffix'),
      throwsFormatException,
    );
    expect(() => native.probePdfImage(''), throwsFormatException);
    expect(native.probePdfBytes(Uint8List(0)).kind, native.PdfImageKind.other);
    const page = native.PdfImageObject(
      (parent: 1, page: 2, image: 3, contents: 4, mask: 5, profile: 6),
      8,
      6,
      false,
      null,
    );
    final output = '${dir.path}/page';
    expect(
      () => page.writePixels(output, Uint8List(4), 2, 2, (width: 2, height: 2)),
      throwsArgumentError,
    );
    expect(
      () => page.write(
        output,
        input: input.path,
        target: (width: 0x100000001, height: 6),
      ),
      throwsArgumentError,
    );
    expect(File(output).existsSync(), isFalse);
  });

  test(
    'mixed JPEG and PNG pages keep source pixels and normalized page order',
    () async {
      final dir = await Directory.systemTemp.createTemp('pdf_mixed_order_');
      addTearDown(() => dir.delete(recursive: true));
      final pool = IsolatePool(size: 3);
      addTearDown(pool.dispose);
      final paths = <String>[];
      final originals = <Uint8List>[];
      final progress = <int>[];
      for (var i = 0; i < 12; i++) {
        final small = i == 0 || i == 8;
        final isPng = i == 0 || i == 7;
        final encode = isPng ? _png : _jpeg;
        originals.add(encode(small ? 24 : 32, small ? 36 : 48, 15 + i * 15));
        final file = File('${dir.path}/$i.${isPng ? 'png' : 'jpg'}')
          ..writeAsBytesSync(originals.last);
        paths.add(file.path);
      }
      final out = await PdfBuilder.build(
        imagePaths: paths,
        outPath: '${dir.path}/mixed.pdf',
        pool: pool,
        onProgress: (done, total) {
          expect(total, paths.length);
          progress.add(done);
        },
      );
      expect(progress, List.generate(paths.length, (i) => i + 1));
      expect(_mediaBoxes(out.path), List.filled(paths.length, (24.0, 36.0)));
      final images = pdfPageImages(out);
      expect(images, hasLength(paths.length));
      for (var i = 0; i < images.length; i++) {
        final page = images[i];
        final small = i == 0 || i == 8;
        expect((page.width, page.height), small ? (24, 36) : (32, 48));
        if (i == 0 || i == 7) {
          expectPdfPixels(page, img.decodePng(originals[i])!);
        } else {
          expect(page.filter, 'DCTDecode');
          expect(page.bytes, originals[i]);
        }
      }
    },
  );

  test('灰度 PNG 的亮度和透明度逐像素保留', () async {
    final dir = await Directory.systemTemp.createTemp('pdf_gray_');
    addTearDown(() => dir.delete(recursive: true));
    final paths = <String>[];
    final sources = <img.Image>[];
    for (final channels in [1, 2]) {
      final image = img.Image(width: 48, height: 32, numChannels: channels);
      for (final pixel in image) {
        pixel.r = pixel.x < 24 ? 32 : 224;
        if (channels == 2) pixel.a = pixel.x < 24 ? 0 : 255;
      }
      final input = File('${dir.path}/gray$channels.png');
      await input.writeAsBytes(img.encodePng(image));
      paths.add(input.path);
      sources.add(image);
    }
    final output = await PdfBuilder.build(
      imagePaths: paths,
      outPath: '${dir.path}/gray.pdf',
      normalizeImageSize: false,
    );
    final images = pdfPageImages(output);
    expect(images, hasLength(paths.length));
    for (var i = 0; i < images.length; i++) {
      expectPdfPixels(images[i], sources[i]);
    }
  });

  test('流式 PDF 的交叉引用逐项指向对象，原始版面与嵌入像素可独立限幅', () async {
    final dir = await Directory.systemTemp.createTemp('pdf_xref_');
    addTearDown(() => dir.delete(recursive: true));
    final jpg = File('${dir.path}/large.jpg')
      ..writeAsBytesSync(_jpeg(11000, 22, 121));
    for (final compress in [false, true]) {
      final out = await PdfBuilder.build(
          imagePaths: [jpg.path],
          outPath: '${dir.path}/book.pdf',
          compress: compress,
          normalizeImageSize: false);
      final pdf = latin1.decode(await out.readAsBytes());
      expect(_mediaBoxes(out.path), [(8250.0, 16.5)]);
      final image = pdfPageImages(out).single;
      expect((image.width, image.height), (10000, 20));
      expect(image.samples, hasLength(10000 * 20 * 3));
      final offset = int.parse(
          RegExp(r'startxref\s+(\d+)\s+%%EOF').firstMatch(pdf)!.group(1)!);
      final lines = pdf.substring(offset).split('\n');
      expect(lines.first, 'xref');
      final count = int.parse(lines[1].split(' ')[1]);
      for (var id = 1; id < count; id++) {
        final row = lines[2 + id];
        if (row.contains(' n ')) {
          expect(pdf.startsWith('$id 0 obj', int.parse(row.substring(0, 10))),
              isTrue);
        }
      }
    }
  });

  test('imageDimensions:JPEG 头解析(横/竖)', () {
    expect(imageDimensions(_jpeg(200, 100, 10)), (200, 100));
    expect(imageDimensions(_jpeg(100, 200, 10)), (100, 200));
  });

  test('AVIF pages keep their dimensions and pixel colors in the PDF', () async {
    final bytes = base64Decode(
      'AAAAHGZ0eXBhdmlmAAAAAG1pZjFhdmlmbWlhZgAAANZtZXRhAAAAAAAAACFoZGxy'
      'AAAAAAAAAABwaWN0AAAAAAAAAAAAAAAAAAAAACJpbG9jAAAAAERAAAEAAQAAAAAA'
      '+gABAAAAAAAAACIAAAAjaWluZgAAAAAAAQAAABVpbmZlAgAAAAABAABhdjAxAAAA'
      'AA5waXRtAAAAAAABAAAAVmlwcnAAAAA4aXBjbwAAAAxhdjFDgUBsAAAAABRp'
      'c3BlAAAAAAAAAAgAAAAFAAAAEHBpeGkAAAAAAwwMDAAAABZpcG1hAAAAAAAAAAEA'
      'AQOBAgMAAAAqbWRhdBIACglYCLxjQENBuEAyExJAAggghAAAaNMKhlGR4AhphYA=',
    );
    expect(imageDimensions(bytes), (8, 5));
    final owned = native.readAvifPage(bytes, decode: true).image!;
    expect(
      () => native.readAvifPage(Uint8List(3), decode: true),
      throwsFormatException,
    );
    final swatch = owned.getPixel(4, 2);
    expect(swatch.r, closeTo(35, 5));
    expect(swatch.g, closeTo(119, 5));
    expect(swatch.b, closeTo(154, 5));
    final dir = await Directory.systemTemp.createTemp('pdf_avif_');
    addTearDown(() => dir.delete(recursive: true));
    final page = File('${dir.path}/page.avif')..writeAsBytesSync(bytes);
    final pdf = await PdfBuilder.build(
      imagePaths: [page.path],
      outPath: '${dir.path}/output.pdf',
      normalizeImageSize: false,
    );
    expect(_mediaBoxes(pdf.path), [(6.0, 3.75)]);
    final fullDepth = native
        .readAvifPage(bytes, decode: true, preserveDepth: true)
        .image!;
    expect(fullDepth.bitsPerChannel, 16);
    expectPdfPixels(pdfPageImages(pdf).single, fullDepth);
    final pixel = fullDepth.getPixel(4, 2);
    for (var c = 0; c < 3; c++) {
      expect(pixel[c] / 257, closeTo(swatch[c], 1));
    }
  });

  test('超大图片页面限制在查看器兼容尺寸并保持比例', () {
    final format = imagePageFormatForDimensions(24000, 12000);
    expect(format.width, maxPdfPagePoints);
    expect(format.height, maxPdfPagePoints / 2);
    expect(format.width / format.height, closeTo(2, 0.0001));
  });

  test('超大或大体积图片需要兼容性重编码', () {
    expect(
      shouldNormalizePdfImage(byteLength: 1024, width: 2000, height: 3000),
      isFalse,
    );
    expect(
      shouldNormalizePdfImage(
        byteLength: maxPdfEmbeddedImageBytes + 1,
        width: 2000,
        height: 3000,
      ),
      isTrue,
    );
    expect(
      shouldNormalizePdfImage(byteLength: 1024, width: 8000, height: 5000),
      isTrue,
    );
    expect(
      shouldNormalizePdfImage(byteLength: 1024, width: 12000, height: 1000),
      isTrue,
    );
  });

  test('大体积 JPEG 经兼容性重编码后仍生成正常图片页', () async {
    final dir = await Directory.systemTemp.createTemp('eh2pdf_large_jpeg');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    final path = '${dir.path}/001.jpg';
    final jpeg = _jpeg(100, 150, 120);
    final padded = BytesBuilder(copy: false)
      ..add(jpeg)
      // JPEG 允许 EOI 后有尾随数据；借此低内存覆盖“大体积需重编码”路径。
      ..add(Uint8List(maxPdfEmbeddedImageBytes + 1));
    File(path).writeAsBytesSync(padded.takeBytes());
    final out = '${dir.path}/out.pdf';

    await PdfBuilder.build(imagePaths: [path], outPath: out);

    final output = await File(out).readAsBytes();
    expect(output, isNotEmpty);
    expect(output.length, lessThan(maxPdfEmbeddedImageBytes));
    final page = pdfPageImages(File(out)).single;
    expect((page.width, page.height, page.filter), (100, 150, 'FlateDecode'));
    final samples = page.samples;
    final expected = img.decodeJpg(jpeg)!.getPixel(0, 0);
    // JPEG decoders can differ by one rounding unit.
    for (var c = 0; c < 3; c++) {
      expect(samples[c], closeTo(expected[c], 1));
    }
    final boxes = _mediaBoxes(out);
    expect(boxes.single.$1, closeTo(75, 0.5));
    expect(boxes.single.$2, closeTo(112.5, 0.5));
  });

  test('混合方向 PDF:横向页宽>高,竖向页高>宽(需求 5 核心断言)', () async {
    final dir = await Directory.systemTemp.createTemp('eh2pdf_test');
    final landscape = '${dir.path}/001.jpg';
    final portrait = '${dir.path}/002.jpg';
    File(landscape).writeAsBytesSync(_jpeg(200, 100, 200));
    File(portrait).writeAsBytesSync(_jpeg(100, 200, 50));
    final out = '${dir.path}/out.pdf';

    await PdfBuilder.build(
      imagePaths: [landscape, portrait],
      outPath: out,
      normalizeImageSize: false,
    );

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

  test('PNG 页面保留精确像素和输入页序', () async {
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
      await PdfBuilder.build(
        imagePaths: paths,
        outPath: out,
        pool: pool,
        normalizeImageSize: false,
      );
    } finally {
      pool.dispose();
    }

    final pages = pdfPageImages(File(out));
    expect(pages, hasLength(widths.length));
    for (var i = 0; i < pages.length; i++) {
      expectPdfPixels(pages[i], img.decodePng(File(paths[i]).readAsBytesSync())!);
    }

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
