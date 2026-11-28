import 'dart:convert';
import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

import 'fixtures/pdf_images.dart';

final _colors = [
  img.ColorRgb8(230, 20, 20),
  img.ColorRgb8(20, 210, 20),
  img.ColorRgb8(25, 25, 225),
  img.ColorRgb8(235, 220, 30),
];

void _expectColor(img.Color actual, img.Color expected) {
  expect(actual.r, closeTo(expected.r, 8));
  expect(actual.g, closeTo(expected.g, 8));
  expect(actual.b, closeTo(expected.b, 8));
}

void _corners(img.Image rendered, List<int> colors) {
  for (var i = 0; i < colors.length; i++) {
    final x = (i.isOdd ? 3 : 1) * rendered.width ~/ 4;
    final y = (i >= 2 ? 3 : 1) * rendered.height ~/ 4;
    _expectColor(rendered.getPixel(x, y), _colors[colors[i]]);
  }
}

void main() {
  test(
    'preserve EXIF JPEGs on normalized pages and bake orientation when compressing',
    () async {
      final dir = await Directory.systemTemp.createTemp('pdf-orientation-');
      addTearDown(() => dir.delete(recursive: true));
      final pattern = img.Image(width: 40, height: 24);
      for (final pixel in pattern) {
        pixel.set(_colors[(pixel.x < 20 ? 0 : 1) + (pixel.y < 12 ? 0 : 2)]);
      }
      final inputs = <File>[];
      for (var orientation = 1; orientation <= 8; orientation++) {
        pattern.exif.imageIfd.orientation = orientation;
        final file = File('${dir.path}/方向-$orientation.image');
        await file.writeAsBytes(img.encodeJpg(pattern, quality: 98));
        inputs.add(file);
      }
      final pdf = await PdfBuilder.build(
        imagePaths: [for (final file in inputs) file.path],
        normalizeImageSize: false,
        outPath: '${dir.path}/pass.pdf',
      );
      final raw = latin1.decode(await pdf.readAsBytes());
      for (final file in inputs) {
        expect(raw, contains(latin1.decode(await file.readAsBytes())));
      }
      final anchor = File('${dir.path}/anchor.png')
        ..writeAsBytesSync(img.encodePng(img.Image(width: 48, height: 80)));
      final normalized = await PdfBuilder.build(
        imagePaths: [anchor.path, anchor.path, inputs[5].path],
        outPath: '${dir.path}/scaled.pdf',
      );
      final original = pdfPageImages(normalized).last;
      expect(original.filter, 'DCTDecode');
      expect((original.width, original.height), (40, 24));
      expect(original.bytes, await inputs[5].readAsBytes());
      final compressed = await PdfBuilder.build(
        imagePaths: [anchor.path, anchor.path, inputs[5].path],
        outPath: '${dir.path}/compressed.pdf',
        compressImages: true,
      );
      final scaled = img.decodeJpg(pdfPageImages(compressed).last.bytes)!;
      expect((scaled.width, scaled.height), (48, 80));
      expect(scaled.exif.imageIfd.orientation ?? 1, 1);
      _corners(scaled, [2, 0, 3, 1]);

      // An independent PDF renderer also checks the mirrored/rotated matrices.
      try {
        final render = await Process.run('pdftoppm', [
          '-r',
          '96',
          '-png',
          pdf.path,
          '${dir.path}/rendered',
        ]);
        expect(render.exitCode, 0, reason: render.stderr.toString());
        final renderNormalized = await Process.run('pdftoppm', [
          '-r',
          '96',
          '-png',
          '-f',
          '3',
          '-l',
          '3',
          '-singlefile',
          normalized.path,
          '${dir.path}/normalized',
        ]);
        expect(renderNormalized.exitCode, 0,
            reason: renderNormalized.stderr.toString());
      } on ProcessException {
        return;
      }
      const corners = [
        [0, 1, 2, 3],
        [1, 0, 3, 2],
        [3, 2, 1, 0],
        [2, 3, 0, 1],
        [0, 2, 1, 3],
        [2, 0, 3, 1],
        [3, 1, 2, 0],
        [1, 3, 0, 2],
      ];
      for (var i = 0; i < corners.length; i++) {
        final rendered = img.decodePng(
          await File('${dir.path}/rendered-${i + 1}.png').readAsBytes(),
        )!;
        expect((rendered.width, rendered.height), i < 4 ? (40, 24) : (24, 40));
        _corners(rendered, corners[i]);
      }
      final displayed = img.decodePng(
        await File('${dir.path}/normalized.png').readAsBytes(),
      )!;
      expect((displayed.width, displayed.height), (48, 80));
      _corners(displayed, corners[5]);
    },
  );

  test('in-memory and file probes agree on the displayed dimensions of rotated TIFF', () async {
    // An 8-by-5 TIFF with Orientation=6 and a uniform RGB swatch.
    final bytes = base64Decode(
      'SUkqABoAAAB42kuesJEBG0imsTgARXwINQAQAAABAwABAAAACAAAAAEBAwABAAAABQAAAAIBAwADAAAA4AAAAAMBAwABAAAACAAAAAYBAwABAAAAAgAAAAoBAwABAAAAAQAAABEBBAABAAAACAAAABIBAwABAAAABgAAABUBAwABAAAAAwAAABYBAwABAAAABQAAABcBBAABAAAAEQAAABwBAwABAAAAAQAAACkBAwACAAAAAAABAD0BAwABAAAAAgAAAD4BBQACAAAAFgEAAD8BBQAGAAAA5gAAAAAAAAAIAAgACACF61EAAACAAMP1qAAAAAACzcxMAAAAAAHNzEwAAACAAM3MTAAAAAACj8L1AAAAABA3GqAAAAAAAiuHCgAAACAA',
    );
    expect(imageDimensions(bytes), (5, 8));
    final dir = await Directory.systemTemp.createTemp('pdf-tiff-');
    addTearDown(() => dir.delete(recursive: true));
    final input = File('${dir.path}/page')..writeAsBytesSync(bytes);
    final pdf = await PdfBuilder.build(
      imagePaths: [input.path],
      outPath: '${dir.path}/output.pdf',
    );
    final expected = img.Image(width: 5, height: 8);
    img.fill(expected, color: img.ColorRgb8(99, 144, 177));
    expectPdfPixels(pdfPageImages(pdf).single, expected);
  });

  test('palette TIFF accepted by the original decoder still exports', () async {
    final indexed = img.Image(width: 8, height: 6, withPalette: true);
    indexed.palette!
      ..setRgb(0, 80, 146, 50)
      ..setRgb(1, 148, 129, 51);
    for (final pixel in indexed) {
      pixel.index = pixel.x < 4 ? 0 : 1;
    }
    final bytes = img.encodeTiff(indexed);
    expect(imageDimensions(bytes), (8, 6));
    final dir = await Directory.systemTemp.createTemp('pdf-tiff-palette-');
    addTearDown(() => dir.delete(recursive: true));
    final input = File('${dir.path}/page')..writeAsBytesSync(bytes);
    final pdf = await PdfBuilder.build(
      imagePaths: [input.path],
      outPath: '${dir.path}/page.pdf',
    );
    final expected = img
        .decodeTiff(bytes)!
        .convert(format: img.Format.uint8, numChannels: 3);
    expectPdfPixels(pdfPageImages(pdf).single, expected);
  });

  test('animated WebP embeds the first subframe on its full canvas', () async {
    const fixture =
        'UklGRoYAAABXRUJQVlA4WAoAAAACAAAADwAACwAAQU5JTQYAAAD/////AABB'
        'Tk1GKgAAAAAAAAAAAAcAAAsAAGQAAAJWUDhMEQAAAC8HwAIAB9CMqham/4GI6'
        'H8AAEFOTUYoAAAAAAAAAAAADwAACwAAZAAAAFZQOEwPAAAALw/AAgAH0P+I/gciov8BAA==';
    final bytes = base64Decode(fixture);
    final dir = await Directory.systemTemp.createTemp('pdf-webp-');
    addTearDown(() => dir.delete(recursive: true));
    final input = File('${dir.path}/animation')..writeAsBytesSync(bytes);
    final pdf = await PdfBuilder.build(
      imagePaths: [input.path],
      outPath: '${dir.path}/page.pdf',
    );
    final first = img.decodeWebP(bytes)!;
    expect((first.width, first.height), (16, 12));
    // The VP8X header declares an opaque canvas.
    expectPdfPixels(pdfPageImages(pdf).single, first.convert(numChannels: 3));
  });
}
