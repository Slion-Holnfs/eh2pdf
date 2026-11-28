import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:eh2pdf_core/pdf/native_pdf.dart' as native;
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
      (parent: 1, page: 2, image: 3, contents: 4),
      8,
      6,
      false,
      null,
    );
    final output = '${dir.path}/page';
    expect(
      () => page.writePixels(output, Uint8List(4), 2, 2, (
        width: 2,
        height: 2,
        quality: 90,
      )),
      throwsArgumentError,
    );
    expect(
      () => page.write(
        output,
        input: input.path,
        target: (width: 0x100000001, height: 6, quality: 90),
      ),
      throwsArgumentError,
    );
    expect(File(output).existsSync(), isFalse);
  });

  test(
    'mixed passthrough and normalized JPEG pages keep input and progress order',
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
        originals.add(_jpeg(small ? 24 : 32, small ? 36 : 48, 15 + i * 15));
        final file = File('${dir.path}/$i.jpg')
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
      final bytes = await out.readAsBytes();
      final images = RegExp(r'/Filter/DCTDecode/Length (\d+)>>\nstream\n')
          .allMatches(latin1.decode(bytes))
          .toList();
      expect(images, hasLength(paths.length));
      for (var i = 0; i < images.length; i++) {
        final start = images[i].end;
        final image = Uint8List.sublistView(
          bytes,
          start,
          start + int.parse(images[i][1]!),
        );
        if (i != 0 && i != 8) expect(image, originals[i]);
        final decoded = img.decodeJpg(image)!;
        expect((decoded.width, decoded.height), (32, 48));
        expect(decoded.getPixel(12, 12).r, closeTo(15 + i * 15, 3));
      }
    },
  );

  test('灰度及带透明度的灰度 PNG 保持原亮度并嵌入三分量 RGB JPEG', () async {
    final dir = await Directory.systemTemp.createTemp('pdf_gray_');
    addTearDown(() => dir.delete(recursive: true));
    final paths = <String>[];
    for (final channels in [1, 2]) {
      final image = img.Image(width: 48, height: 32, numChannels: channels);
      for (final pixel in image) {
        pixel.r = pixel.x < 24 ? 32 : 224;
        if (channels == 2) pixel.a = pixel.x < 24 ? 0 : 255;
      }
      final input = File('${dir.path}/gray$channels.png');
      await input.writeAsBytes(img.encodePng(image));
      paths.add(input.path);
    }
    final output = await PdfBuilder.build(
      imagePaths: paths,
      outPath: '${dir.path}/gray.pdf',
      normalizeImageSize: false,
    );
    final bytes = await output.readAsBytes();
    final images = RegExp(
      r'/ColorSpace/DeviceRGB\s+/Filter/DCTDecode/Length (\d+)>>\nstream\n',
    ).allMatches(latin1.decode(bytes)).toList();
    expect(images, hasLength(paths.length));
    for (final image in images) {
      final end = image.end + int.parse(image.group(1)!);
      final encoded = Uint8List.sublistView(bytes, image.end, end);
      final decoder = img.JpegDecoder()..startDecode(encoded);
      expect(decoder.info!.numComponents, 3);
      final jpeg = img.decodeJpg(encoded)!;
      for (final (x, expected) in [(6, 32), (38, 224)]) {
        final pixel = jpeg.getPixel(x, 12);
        expect([pixel.r, pixel.g, pixel.b], everyElement(closeTo(expected, 2)));
      }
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
      expect(pdf, matches(RegExp(r'/Width\s*10000\b')));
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
    expect(owned.getPixel(4, 2).g, closeTo(119, 5));
    final dir = await Directory.systemTemp.createTemp('pdf_avif_');
    addTearDown(() => dir.delete(recursive: true));
    final page = File('${dir.path}/page.avif')..writeAsBytesSync(bytes);
    final pdf = await PdfBuilder.build(
      imagePaths: [page.path],
      outPath: '${dir.path}/output.pdf',
      normalizeImageSize: false,
    );
    expect(_mediaBoxes(pdf.path), [(6.0, 3.75)]);
    final contents = await pdf.readAsBytes();
    final jpegStart = latin1.decode(contents).indexOf('\u00ff\u00d8\u00ff');
    expect(jpegStart, isNonNegative);
    final decoded = img.decodeJpg(Uint8List.sublistView(contents, jpegStart))!;
    expect((decoded.width, decoded.height), (8, 5));
    final pixel = decoded.getPixel(4, 2);
    expect(pixel.r, closeTo(35, 5));
    expect(pixel.g, closeTo(119, 5));
    expect(pixel.b, closeTo(154, 5));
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
    final padded = BytesBuilder(copy: false)
      ..add(_jpeg(100, 150, 120))
      // JPEG 允许 EOI 后有尾随数据；借此低内存覆盖“大体积需重编码”路径。
      ..add(Uint8List(maxPdfEmbeddedImageBytes + 1));
    File(path).writeAsBytesSync(padded.takeBytes());
    final out = '${dir.path}/out.pdf';

    await PdfBuilder.build(imagePaths: [path], outPath: out);

    final output = await File(out).readAsBytes();
    expect(output, isNotEmpty);
    expect(output.length, lessThan(maxPdfEmbeddedImageBytes));
    expect(latin1.decode(output, allowInvalid: true), contains('/DCTDecode'));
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
      await PdfBuilder.build(
        imagePaths: paths,
        outPath: out,
        pool: pool,
        normalizeImageSize: false,
      );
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
