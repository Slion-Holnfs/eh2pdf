import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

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
  final pdf = file.readAsBytesSync();
  final markers = RegExp(r'/Filter/DCTDecode/Length (\d+)>>\nstream\n')
      .allMatches(latin1.decode(pdf));
  return [
    for (final m in markers)
      Uint8List.sublistView(pdf, m.end, m.end + int.parse(m[1]!)),
  ];
}

(int, int) _size(Uint8List bytes) {
  final image = img.decodeJpg(bytes)!;
  return (image.width, image.height);
}

void main() {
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
      Future<List<Uint8List>> export(
        String name, {
        bool compress = false,
        int? quality,
      }) async => _pdfImages(
        await PdfBuilder.build(
          imagePaths: paths,
          outPath: '${dir.path}/$name.pdf',
          compressImages: compress,
          quality: quality,
        ),
      );
      final off = await export('off', quality: 30);
      final low = await export('low', compress: true, quality: 30);
      final high = await export('high', compress: true, quality: 90);
      final normal = await export('default', compress: true);
      final at80 = await export('80', compress: true, quality: 80);
      expect(off.first, jpeg);
      expect(low.last, off.last);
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
      expect(_pdfImages(pdf), hasLength(4));
    }
  });
}
