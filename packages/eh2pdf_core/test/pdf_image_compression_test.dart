import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

import 'fixtures/pdf_images.dart';

img.Image _pattern(int w, int h) {
  final image = img.Image(width: w, height: h);
  for (final p in image) {
    final detail = (p.x * 83 + p.y * 47 + p.x * p.y) % 51;
    p.setRgb(
      (p.x < w ~/ 2 ? 40 : 170) + detail,
      (p.y < h ~/ 2 ? 150 : 55) + detail,
      55 + detail * 2,
    );
  }
  return image;
}

List<Uint8List> _pdfImages(File file) {
  final images = pdfPageImages(file);
  expect(images.map((i) => i.filter), everyElement('DCTDecode'));
  return [for (final image in images) image.bytes];
}

(int, int) _size(Uint8List bytes) {
  final image = img.decodeJpg(bytes)!;
  return (image.width, image.height);
}

void main() {
  test(
    'continuous-tone gray and RGB PDF streams retain every sample',
    () async {
      final dir = await Directory.systemTemp.createTemp('pdf-predicted-');
      addTearDown(() => dir.delete(recursive: true));
      final sources = <img.Image>[];
      final paths = <String>[];
      for (final channels in [1, 3]) {
        final source = img.Image(
          width: 443,
          height: 301,
          numChannels: channels,
        );
        var state = 75486132;
        int jitter() {
          state = (state * 1664525 + 1013904223) & 0xffffffff;
          return state >> 28;
        }

        for (final p in source) {
          p.setRgb(
            (p.x + p.y * 7 + jitter()) & 255,
            (2 * p.x - p.y * 3 + jitter()) & 255,
            (3 * p.x + p.y + jitter()) & 255,
          );
        }
        final path = '${dir.path}/$channels.png';
        File(path).writeAsBytesSync(img.encodePng(source));
        paths.add(path);
        sources.add(source);
      }
      final output = await PdfBuilder.build(
        imagePaths: paths,
        outPath: '${dir.path}/pages.pdf',
      );
      final images = pdfPageImages(output);
      expect(images, hasLength(sources.length));
      for (var i = 0; i < images.length; i++) {
        expect(images[i].dictionary, contains('/Predictor 15'));
        expectPdfPixels(images[i], sources[i]);
      }
    },
  );

  test(
    'PNG passthrough keeps stream size close to source, preserves indexed palettes and works encrypted',
    () async {
      final dir = await Directory.systemTemp.createTemp('pdf-png-passthrough-');
      addTearDown(() => dir.delete(recursive: true));

      // 1) Continuous-tone RGB PNG (multi-filter)
      final rgb = img.Image(width: 256, height: 192, numChannels: 3);
      for (final p in rgb) {
        p.setRgb(
          (p.x * 3 + p.y) & 255,
          (p.x + p.y * 5) & 255,
          ((p.x ^ p.y) + 64) & 255,
        );
      }
      final rgbBytes = img.encodePng(rgb, level: 9);
      final rgbFile = File('${dir.path}/rgb.png')..writeAsBytesSync(rgbBytes);

      // 2) Indexed (palette) 8-bit PNG
      final indexed = img.Image(width: 128, height: 96, withPalette: true);
      for (var i = 0; i < 16; i++) {
        indexed.palette!.setRgb(i, i * 16, 255 - i * 16, (i * 37) & 255);
      }
      for (final p in indexed) {
        p.index = (p.x ~/ 8 + p.y ~/ 6) % 16;
      }
      final indexedBytes = img.encodePng(indexed, level: 9);
      final indexedFile = File('${dir.path}/indexed.png')
        ..writeAsBytesSync(indexedBytes);

      // 3) Opaque RGBA PNG (must drop unused alpha and apply Predictor 15)
      final opaqueRgba = img.Image(width: 200, height: 160, numChannels: 4);
      for (final p in opaqueRgba) {
        p.setRgba(
          (p.x * 2 + p.y) & 255,
          (p.y * 3 + 17) & 255,
          (p.x + p.y * 2) & 255,
          255,
        );
      }
      final rgbaBytes = img.encodePng(opaqueRgba, level: 6);
      final rgbaFile = File('${dir.path}/opaque_rgba.png')
        ..writeAsBytesSync(rgbaBytes);

      final out = await PdfBuilder.build(
        imagePaths: [rgbFile.path, indexedFile.path, rgbaFile.path],
        outPath: '${dir.path}/passthrough.pdf',
        normalizeImageSize: false,
      );
      final pages = pdfPageImages(out);
      expect(pages, hasLength(3));

      // RGB PNG passes through its IDAT zlib stream directly.
      expect(pages[0].dictionary, contains('/Predictor 15'));
      expect(pages[0].bytes.length, lessThanOrEqualTo(rgbBytes.length));
      expectPdfPixels(pages[0], rgb);

      // Indexed PNG stays /Indexed without 3x RGB expansion.
      expect(pages[1].colorSpace, 'Indexed');
      expect(pages[1].dictionary, contains('/Predictor 15'));
      expect(pages[1].bytes.length, lessThanOrEqualTo(indexedBytes.length));
      expectPdfPixels(pages[1], indexed);

      // Opaque RGBA omits /SMask, predicts with Predictor 15, and stays compact.
      expect(pages[2].mask, isNull);
      expect(pages[2].dictionary, contains('/Predictor 15'));
      expect(pages[2].bytes.length, lessThan(rgbaBytes.length * 1.15));
      expectPdfPixels(pages[2], opaqueRgba);

      // Also verify encrypted PDF with indexed + RGB PNG via Poppler pdfimages & pdftoppm.
      const password = 'indexed-pass-42';
      final encrypted = await PdfBuilder.build(
        imagePaths: [rgbFile.path, indexedFile.path, rgbaFile.path],
        outPath: '${dir.path}/encrypted.pdf',
        password: password,
        normalizeImageSize: false,
      );
      try {
        final extract = await Process.run('pdfimages', [
          '-upw',
          password,
          '-png',
          encrypted.path,
          '${dir.path}/ext',
        ]);
        expect(extract.exitCode, 0, reason: extract.stderr.toString());
        final render = await Process.run('pdftoppm', [
          '-upw',
          password,
          '-r',
          '96',
          '-png',
          encrypted.path,
          '${dir.path}/enc',
        ]);
        expect(render.exitCode, 0, reason: render.stderr.toString());
      } on ProcessException {
        return;
      }
      final extractedRgb = img.decodePng(
        File('${dir.path}/ext-000.png').readAsBytesSync(),
      )!;
      expect(
        extractedRgb.getBytes(order: img.ChannelOrder.rgb),
        rgb.getBytes(order: img.ChannelOrder.rgb),
      );
      final extractedIndexed = img.decodePng(
        File('${dir.path}/ext-001.png').readAsBytesSync(),
      )!;
      expect(
        extractedIndexed.getBytes(order: img.ChannelOrder.rgb),
        indexed
            .convert(format: img.Format.uint8, numChannels: 3)
            .getBytes(order: img.ChannelOrder.rgb),
      );
      final extractedRgba = img.decodePng(
        File('${dir.path}/ext-002.png').readAsBytesSync(),
      )!;
      expect(
        extractedRgba.getBytes(order: img.ChannelOrder.rgb),
        opaqueRgba
            .convert(format: img.Format.uint8, numChannels: 3)
            .getBytes(order: img.ChannelOrder.rgb),
      );
      final renderedIndexed = img.decodePng(
        File('${dir.path}/enc-2.png').readAsBytesSync(),
      )!;
      expect((renderedIndexed.width, renderedIndexed.height), (128, 96));
      final swatch = renderedIndexed.getPixel(4, 3);
      expect([swatch.r, swatch.g, swatch.b], [0, 255, 0]);
      final swatch2 = renderedIndexed.getPixel(12, 3);
      expect([swatch2.r, swatch2.g, swatch2.b], [16, 239, 37]);
    },
  );

  test(
    'opt-in compresses JPEGs at the chosen quality and encodes PNGs once',
    () async {
      final dir = await Directory.systemTemp.createTemp('pdf-jpeg-quality-');
      addTearDown(() => dir.delete(recursive: true));
      final image = _pattern(180, 120);
      final jpeg = img.encodeJpg(image, quality: 100);
      final png = img.encodePng(image);
      final jpgPath = File('${dir.path}/photo.jpg')..writeAsBytesSync(jpeg);
      final pngPath = File('${dir.path}/texture.png')..writeAsBytesSync(png);
      final paths = [jpgPath.path, pngPath.path];
      Future<File> export(String name, {bool compress = false, int? quality}) =>
          PdfBuilder.build(
            imagePaths: paths,
            outPath: '${dir.path}/$name.pdf',
            compressImages: compress,
            quality: quality,
          );
      for (final quality in [null, 1, 95, 100]) {
        final off = pdfPageImages(await export('off', quality: quality));
        expect(off, hasLength(2));
        expect(off.first.filter, 'DCTDecode');
        expect(off.first.bytes, jpeg);
        expectPdfPixels(off.last, image);
      }
      final low = _pdfImages(await export('low', compress: true, quality: 30));
      final high = _pdfImages(
        await export('high', compress: true, quality: 90),
      );
      final normal = _pdfImages(await export('default', compress: true));
      final at80 = _pdfImages(await export('80', compress: true, quality: 80));
      expect(normal, at80);
      for (var i = 0; i < paths.length; i++) {
        expect(low[i].length, lessThan(high[i].length));
        expect(_size(low[i]), (180, 120));
      }
      expect(high.first.length, lessThan(jpeg.length));
      expect(jpgPath.readAsBytesSync(), jpeg);
      expect(pngPath.readAsBytesSync(), png);
      expect(dir.listSync().whereType<Directory>(), isEmpty);
    },
  );

  test(
    'worker retains every 16-bit color and alpha sample plus the ICC profile',
    () async {
      final dir = await Directory.systemTemp.createTemp('pdf-16bit-');
      addTearDown(() => dir.delete(recursive: true));
      final images = <img.Image>[];
      final paths = <String>[];
      for (final channels in [2, 4]) {
        final image = img.Image(
          width: 11,
          height: 7,
          format: img.Format.uint16,
          numChannels: channels,
        );
        for (final pixel in image) {
          final i = pixel.y * image.width + pixel.x;
          pixel.r = (0x701 + i * 521) & 0xffff;
          if (channels == 4) {
            pixel.g = (0xbb80 + i * 287) & 0xffff;
            pixel.b = (0x8128 - i * 349) & 0xffff;
          }
          pixel[channels - 1] = [0, 0x0180, 0x7fa1, 0xffe2, 0xffff][i % 5];
        }
        if (channels == 4) {
          // The standard sRGB display profile generated by Little CMS.
          image.iccProfile = img.IccProfile(
            'sRGB',
            img.IccProfileCompression.deflate,
            base64Decode(
              'eNqVkb1Lw1AUxU9bRdFKBx1EHDJUcWhBFMRR69ClSKkVrLo0r0krJGlIUqS4Ci4OBQfR'
              'xa/B/0BXwVWhICiCiH+DX4uUeNIUWkQH7+Pl/jh553LffUAwpQnd7poDdMOxMsmEtJJb'
              'lXrqCHA1Iy9scz6dTuHP+Lz3z97FvVr4X/QXFFsAgV7yjDAth8xukNp0TI93yUOilC+Q'
              'j8kxiw2Sbzxd9vnF46LP7x5b2cwCEPRqSsUOljtYlCydPEGO6lpFtPrxbhJWjOUl5hHu'
              'UdjIIIkEJMioYAMaHMSZDc7sd99k07eIMj2CXxNVWHQUUaI3RrXCqgqzSl3h0lD15v5'
              'znrY6PeVXDyeA7mfXfRsDevaARs11v05ct3EKhJ6AK6PtL3NOsx/Ua20tegREtoGL67Y'
              'm7wOXO8Dwo5m38k0pxB1UVeD1HBjIAYN1oG/Nn1XrP84egOwWn+gWODgExnk+sv4NBP1'
              'nlg==',
            ),
          );
        }
        final file = File('${dir.path}/$channels.png')
          ..writeAsBytesSync(img.encodePng(image));
        paths.add(file.path);
        images.add(image);
      }
      final pool = IsolatePool(size: 1);
      addTearDown(pool.dispose);
      final cbz = File('${dir.path}/book.cbz');
      final output = await PdfBuilder.buildInWorker(
        packPool: pool,
        options: PdfBuildOptions(
          imagePaths: paths,
          outPath: '${dir.path}/book.pdf',
          cbzPath: cbz.path,
          quality: 1,
        ),
      );
      final pages = pdfPageImages(output);
      expect(pages, hasLength(images.length));
      final entries = ZipDecoder().decodeBytes(cbz.readAsBytesSync()).files;
      expect(entries.map((e) => e.name), ['2.png', '4.png']);
      for (var i = 0; i < images.length; i++) {
        expectPdfPixels(pages[i], images[i]);
        expect(entries[i].content, File(paths[i]).readAsBytesSync());
      }
    },
  );

  test(
    'lossless and lossy WebP retain their decoded pixels in the PDF',
    () async {
      final dir = await Directory.systemTemp.createTemp('pdf-webp-samples-');
      addTearDown(() => dir.delete(recursive: true));
      // A VP8L color pattern and a VP8 lossy grayscale ramp, both 8 by 5.
      final files = [
        for (final (name, encoded) in [
          (
            'vp8l',
            'UklGRkgAAABXRUJQVlA4TDwAAAAvBwABADmFAAKgoInof7yLwpe//wGFANAwG'
                'KEkklCmwbSDICQg3ND9X2CcQIB4EaDIq7WYAAmzo4LV/wc=',
          ),
          (
            'vp8',
            'UklGRj4AAABXRUJQVlA4IDIAAACQAQCdASoIAAUAAkA4JaQAApe1C0AA/DyAs'
                '+VDkfZmeLgVb2JmPoP7z8M+oMoNusgAAA==',
          ),
        ])
          File('${dir.path}/$name.webp')
            ..writeAsBytesSync(base64Decode(encoded)),
      ];
      final pdf = await PdfBuilder.build(
        imagePaths: [for (final file in files) file.path],
        outPath: '${dir.path}/book.pdf',
        quality: 15,
      );
      final pages = pdfPageImages(pdf);
      expect(pages, hasLength(files.length));
      for (var i = 0; i < files.length; i++) {
        expectPdfPixels(pages[i], img.decodeWebP(files[i].readAsBytesSync())!);
      }
    },
  );

  test('an encrypted PDF can recover straight RGB and its soft mask', () async {
    final dir = await Directory.systemTemp.createTemp('pdf-encrypted-alpha-');
    addTearDown(() => dir.delete(recursive: true));
    final source = img.Image(width: 11, height: 5, numChannels: 4);
    for (final p in source) {
      p.setRgba(p.x * 23, p.y * 41, 149, [0, 63, 127, 255][(p.x + p.y) % 4]);
    }
    final file = File('${dir.path}/ink.png')
      ..writeAsBytesSync(img.encodePng(source));
    const password = 'lossless-73';
    final pdf = await PdfBuilder.build(
      imagePaths: [file.path],
      outPath: '${dir.path}/ink.pdf',
      password: password,
    );
    final page = pdfPageImages(pdf).single;
    expect(page.filter, 'FlateDecode');
    expect(page.mask?.filter, 'FlateDecode');
    final plain = pdfPageImages(
      await PdfBuilder.build(
        imagePaths: [file.path],
        outPath: '${dir.path}/plain.pdf',
      ),
    ).single;
    for (final (encrypted, clear) in [
      (page, plain),
      (page.mask!, plain.mask!),
    ]) {
      // The AESV3 stream starts with a 16-byte IV and ends with PKCS#7 padding.
      expect(encrypted.bytes.length, 16 + (clear.bytes.length ~/ 16 + 1) * 16);
    }
    try {
      final result = await Process.run('pdfimages', [
        '-upw',
        password,
        '-png',
        pdf.path,
        '${dir.path}/stream',
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
    } on ProcessException {
      return;
    }
    final rgb = img.decodePng(
      File('${dir.path}/stream-000.png').readAsBytesSync(),
    )!;
    final alpha = img.decodePng(
      File('${dir.path}/stream-001.png').readAsBytesSync(),
    )!;
    expect(
      rgb.getBytes(order: img.ChannelOrder.rgb),
      source.getBytes(order: img.ChannelOrder.rgb),
    );
    expect(alpha.map((p) => p.r), [for (final p in source) p.a]);
  });

  test('a smaller original JPEG stays byte-identical', () async {
    final tiny = base64Decode(
      '/9j/4AAQSkZJRgABAQAAAQABAAD/2wBDAAgGBgcGBQgHBwcJCQgKDBQNDAsLDBkSEw8U'
      'HRofHh0aHBwgJC4nICIsIxwcKDcpLDAxNDQ0Hyc5PTgyPC4zNDL/2wBDAQkJCQwLDBgN'
      'DRgyIRwhMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIyMjIy'
      'MjIyMjL/wAARCAAIAAgDAREAAhEBAxEB/8QAFAABAAAAAAAAAAAAAAAAAAAABv/EABQQ'
      'AQAAAAAAAAAAAAAAAAAAAAD/xAAVAQEBAAAAAAAAAAAAAAAAAAAEBv/EABQRAQAAAAAA'
      'AAAAAAAAAAAAAAD/2gAMAwEAAhEDEQA/AAwqlf/Z',
    );
    final dir = await Directory.systemTemp.createTemp('pdf-small-jpeg-');
    addTearDown(() => dir.delete(recursive: true));
    final input = File('${dir.path}/tiny.jpeg')..writeAsBytesSync(tiny);
    final pdf = await PdfBuilder.build(
      imagePaths: [input.path],
      outPath: '${dir.path}/tiny.pdf',
      compressImages: true,
      quality: 95,
    );
    expect(_pdfImages(pdf).single, tiny);
  });

  test('an encrypted worker PDF and CBZ share matching rasters and keep the CBZ resolution', () async {
    final dir = await Directory.systemTemp.createTemp('pdf-cbz-quality-');
    addTearDown(() => dir.delete(recursive: true));
    final rotated = _pattern(144, 96)..exif.imageIfd.orientation = 6;
    final inputs = {
      'big.png': img.encodePng(_pattern(192, 288)),
      'rotated.jpeg': img.encodeJpg(rotated, quality: 100),
      'small.png': img.encodePng(_pattern(96, 144)),
    };
    final files = [
      for (final entry in inputs.entries)
        File('${dir.path}/${entry.key}')..writeAsBytesSync(entry.value),
    ];
    final paths = [for (final file in files) file.path];
    final pool = IsolatePool(size: 1);
    addTearDown(pool.dispose);
    const password = 'Fixture-73';
    final cbz = File('${dir.path}/album.cbz');
    final pdf = await PdfBuilder.buildInWorker(
      packPool: pool,
      options: PdfBuildOptions(
        imagePaths: paths,
        outPath: '${dir.path}/album.pdf',
        cbzPath: cbz.path,
        password: password,
        compressImages: true,
        quality: 62,
        meta: const GalleryMeta(
          gid: 1,
          token: 'fixture',
          title: 'Album',
          site: EhSite.ehentai,
        ),
      ),
    );
    final archive = ZipDecoder().decodeBytes(cbz.readAsBytesSync());
    expect(archive.files.map((file) => file.name), [
      'ComicInfo.xml',
      'big.jpg',
      'rotated.jpg',
      'small.jpg',
    ]);
    expect(
      utf8.decode(archive.first.content),
      contains('<PageCount>3</PageCount>'),
    );
    final pages = [for (final entry in archive.files.skip(1)) entry.content];
    final reference = await PdfBuilder.build(
      imagePaths: paths,
      outPath: '${dir.path}/original-size.pdf',
      quality: 62,
      compressImages: true,
      normalizeImageSize: false,
    );
    expect(pages, _pdfImages(reference));
    expect(_size(pages[0]), (192, 288));
    expect(_size(pages[1]), (96, 144));
    expect(pages[1].length, lessThan(inputs['rotated.jpeg']!.length));
    final encrypted = latin1.decode(await pdf.readAsBytes());
    expect(encrypted, contains('/Encrypt'));
    expect(encrypted, isNot(contains(latin1.decode(pages[1]))));
    for (var i = 0; i < paths.length; i++) {
      expect(files[i].readAsBytesSync(), inputs.values.elementAt(i));
    }
    expect(dir.listSync().whereType<Directory>(), isEmpty);

    try {
      final extracted = await Process.run('pdfimages', [
        '-j',
        '-upw',
        password,
        pdf.path,
        '${dir.path}/body',
      ]);
      expect(extracted.exitCode, 0, reason: extracted.stderr.toString());
      final rendered = await Process.run('pdftoppm', [
        '-upw',
        password,
        '-f',
        '2',
        '-l',
        '2',
        '-singlefile',
        '-r',
        '96',
        '-png',
        pdf.path,
        '${dir.path}/rotated',
      ]);
      expect(rendered.exitCode, 0, reason: rendered.stderr.toString());
    } on ProcessException {
      return;
    }
    expect(_size(File('${dir.path}/body-000.jpg').readAsBytesSync()), (
      96,
      144,
    ));
    expect(File('${dir.path}/body-001.jpg').readAsBytesSync(), pages[1]);
    expect(File('${dir.path}/body-002.jpg').readAsBytesSync(), pages[2]);
    final rendered = img.decodePng(
      File('${dir.path}/rotated.png').readAsBytesSync(),
    )!;
    final original = img.decodeJpg(inputs['rotated.jpeg']!)!;
    expect(
      (rendered.width, rendered.height),
      (original.width, original.height),
    );
    for (final x in [24, 70]) {
      for (final y in [35, 105]) {
        // The quadrant's mean is separated from its neighbors despite JPEG loss.
        expect(
          rendered.getPixel(x, y).r > 120,
          original.getPixel(x, y).r > 120,
        );
        expect(
          rendered.getPixel(x, y).g > 130,
          original.getPixel(x, y).g > 130,
        );
      }
    }
  });

  test('resizing a CMYK JPEG keeps its ink channels and rendered color', () async {
    // Paper white and cyan in a Pillow Adobe CMYK JPEG (APP14 transform 0).
    final cyan = base64Decode(
      '/9j/7gAOQWRvYmUAZAAAAAAA/9sAQwACAQECAQECAgICAgICAgMFAwMDAwMGBAQDBQcGBwcH'
      'BgcHCAkLCQgICggHBwoNCgoLDAwMDAcJDg8NDA4LDAwM/8AAFAgAGAAgBEMRAE0RAFkRAEsR'
      'AP/EABYAAQEBAAAAAAAAAAAAAAAAAAAKCf/EABQQAQAAAAAAAAAAAAAAAAAAAAD/2gAOBEMA'
      'TQBZAEsAAD8A38b+N/G/gAjfAAFkAAAjfAAFkAAAjfAAH//Z',
    );
    final dir = await Directory.systemTemp.createTemp('pdf-cmyk-resize-');
    addTearDown(() => dir.delete(recursive: true));
    final input = File('${dir.path}/cyan.jpg')..writeAsBytesSync(cyan);
    final anchor = File('${dir.path}/anchor.png')
      ..writeAsBytesSync(img.encodePng(img.Image(width: 16, height: 12)));
    final straight = await PdfBuilder.build(
      imagePaths: [input.path],
      outPath: '${dir.path}/original.pdf',
    );
    expect(pdfPageImages(straight).single.bytes, cyan);
    final resized = await PdfBuilder.build(
      imagePaths: [anchor.path, anchor.path, input.path],
      outPath: '${dir.path}/scaled.pdf',
      compressImages: true,
    );
    final compressed = _pdfImages(resized).last;
    final decoder = img.JpegDecoder()..startDecode(compressed);
    expect(decoder.info!.numComponents, 4);
    expect((decoder.info!.width, decoder.info!.height), (16, 12));
    final swatches = <img.Color>[];
    try {
      for (final (pdf, page) in [(straight, '1'), (resized, '3')]) {
        final prefix = '${dir.path}/swatch';
        final render = await Process.run('pdftoppm', [
          '-f',
          page,
          '-l',
          page,
          '-singlefile',
          '-r',
          '96',
          '-png',
          pdf.path,
          prefix,
        ]);
        expect(render.exitCode, 0, reason: render.stderr.toString());
        final result = img.decodePng(File('$prefix.png').readAsBytesSync())!;
        final paper = result.getPixel(result.width ~/ 4, result.height ~/ 2);
        expect([paper.r, paper.g, paper.b], everyElement(greaterThan(245)));
        swatches.add(
          result.getPixel(3 * result.width ~/ 4, result.height ~/ 2),
        );
      }
    } on ProcessException {
      return;
    }
    for (var c = 0; c < 3; c++) {
      expect(swatches.last[c], closeTo(swatches.first[c], 4));
    }
  });

  test('compressed PDF and CBZ composite transparent ink onto white', () async {
    final dir = await Directory.systemTemp.createTemp('pdf-cbz-alpha-');
    addTearDown(() => dir.delete(recursive: true));
    final paths = <String>[];
    for (final channels in [2, 4]) {
      final image = img.Image(width: 96, height: 32, numChannels: channels);
      for (final pixel in image) {
        final alpha = [0, 128, 255][pixel.x ~/ 32];
        if (channels == 2) {
          pixel.r = 0;
          pixel.a = alpha;
        } else {
          pixel.setRgba(0, 40, 120, alpha);
        }
      }
      final file = File('${dir.path}/ink-$channels.png')
        ..writeAsBytesSync(img.encodePng(image));
      paths.add(file.path);
    }
    final pool = IsolatePool(size: 1);
    addTearDown(pool.dispose);
    final cbz = File('${dir.path}/ink.cbz');
    final pdf = await PdfBuilder.buildInWorker(
      packPool: pool,
      options: PdfBuildOptions(
        imagePaths: paths,
        outPath: '${dir.path}/ink.pdf',
        cbzPath: cbz.path,
        compressImages: true,
        quality: 90,
      ),
    );
    final pages = _pdfImages(pdf);
    final entries = ZipDecoder().decodeBytes(cbz.readAsBytesSync()).files;
    expect(entries.map((entry) => entry.content), pages);
    for (var i = 0; i < pages.length; i++) {
      final decoded = img.decodeJpg(pages[i])!;
      final ink = i == 0 ? [0, 0, 0] : [0, 40, 120];
      for (final (x, alpha) in [(16, 0), (48, 128), (80, 255)]) {
        final pixel = decoded.getPixel(x, 16);
        for (var c = 0; c < 3; c++) {
          final expected = 255 - alpha + ink[c] * alpha / 255;
          expect(
            pixel[c],
            closeTo(expected, 3),
            reason: 'page $i, x=$x, channel $c',
          );
        }
      }
    }
  });

  test('CBZ preserves original animations while its static frames compress', () async {
    final dir = await Directory.systemTemp.createTemp('cbz-animation-');
    addTearDown(() => dir.delete(recursive: true));
    final image = _pattern(80, 50);
    final still = img.encodeGif(image);
    image.addFrame(img.flipHorizontal(img.Image.from(image)));
    final gif = img.encodeGif(image);
    final apng = img.encodePng(image);
    final webp = base64Decode(
      'UklGRoYAAABXRUJQVlA4WAoAAAACAAAADwAACwAAQU5JTQYAAAD/////AABB'
      'Tk1GKgAAAAAAAAAAAAcAAAsAAGQAAAJWUDhMEQAAAC8HwAIAB9CMqham/4GI6'
      'H8AAEFOTUYoAAAAAAAAAAAADwAACwAAZAAAAFZQOEwPAAAALw/AAgAH0P+I/gciov8BAA==',
    );
    final files = {
      'still.gif': still,
      'moving.jpeg': gif,
      'frames.apng': apng,
      'canvas.webp': webp,
    };
    final paths = [
      for (final entry in files.entries)
        (File('${dir.path}/${entry.key}')..writeAsBytesSync(entry.value)).path,
    ];
    final pool = IsolatePool(size: 1);
    addTearDown(pool.dispose);
    for (final compress in [false, true]) {
      final cbz = File('${dir.path}/$compress.cbz');
      final pdf = await PdfBuilder.buildInWorker(
        packPool: pool,
        options: PdfBuildOptions(
          imagePaths: paths,
          outPath: '${dir.path}/$compress.pdf',
          cbzPath: cbz.path,
          compressImages: compress,
          normalizeImageSize: false,
        ),
      );
      final entries = ZipDecoder().decodeBytes(cbz.readAsBytesSync()).files;
      if (compress) {
        expect(entries.map((e) => e.name), [
          'still.jpg',
          'moving.gif',
          'frames.apng',
          'canvas.webp',
        ]);
        expect(entries.first.content, _pdfImages(pdf).first);
        expect(entries.skip(1).map((e) => e.content), files.values.skip(1));
      } else {
        expect(entries.map((e) => e.name), files.keys);
        expect(entries.map((e) => e.content), files.values);
      }
      final images = pdfPageImages(pdf);
      expect(images, hasLength(4));
      expect(
        images.map((i) => i.filter),
        everyElement(compress ? 'DCTDecode' : 'FlateDecode'),
      );
    }
  });
}
