import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:image/image.dart' as img;
import 'package:test/test.dart';

/// Reads the gallery images in page-tree order using the writer's xref table.
/// Following /SMask keeps transparency separate from the gallery page count.
List<PdfImageStream> pdfPageImages(File file) {
  final bytes = file.readAsBytesSync();
  final pdf = latin1.decode(bytes);
  final start = RegExp(r'startxref\s+(\d+)\s+%%EOF\s*$').firstMatch(pdf)!;
  final xref = pdf.substring(int.parse(start[1]!)).split('\n');
  expect(xref.first, 'xref');

  final header = RegExp(
    r'\d+ 0 obj\b(.*?)(?:\bstream\r?\n|\bendobj\b)',
    dotAll: true,
  );
  Match object(int id) {
    final row = xref[2 + id];
    final offset = int.parse(row.substring(0, 10));
    expect(row, contains(' n '));
    expect(pdf.startsWith('$id 0 obj', offset), isTrue);
    return header.matchAsPrefix(pdf, offset)!;
  }

  Uint8List streamBytes(Match obj) {
    final length = int.parse(
      RegExp(r'/Length\s+(\d+)').firstMatch(obj[1]!)![1]!,
    );
    return Uint8List.sublistView(bytes, obj.end, obj.end + length);
  }

  PdfImageStream image(int id) {
    final obj = object(id);
    final dictionary = obj[1]!;
    expect(dictionary, matches(RegExp(r'/Subtype\s*/Image\b')));
    final mask = RegExp(r'/SMask\s+(\d+) 0 R').firstMatch(dictionary);
    final icc = RegExp(r'/ICCBased\s+(\d+) 0 R').firstMatch(dictionary);
    List<int>? profile;
    if (icc != null) {
      final stream = object(int.parse(icc[1]!));
      final data = streamBytes(stream);
      profile = stream[1]!.contains('/FlateDecode') ? zlib.decode(data) : data;
    }
    return PdfImageStream(
      dictionary,
      streamBytes(obj),
      mask == null ? null : image(int.parse(mask[1]!)),
      profile,
    );
  }

  int ref(String key, String dictionary) =>
      int.parse(RegExp('/$key\\s+(\\d+) 0 R').firstMatch(dictionary)![1]!);
  final catalog = object(ref('Root', xref.join('\n')))[1]!;
  final tree = object(ref('Pages', catalog))[1]!;
  final kids = RegExp(r'/Kids\s*\[([^\]]+)\]').firstMatch(tree)![1]!;
  final resource = RegExp(r'/I0\s+(\d+) 0 R');
  return [
    for (final kid in RegExp(r'(\d+) 0 R').allMatches(kids))
      if (resource.firstMatch(object(int.parse(kid[1]!))[1]!) case final ref?)
        image(int.parse(ref[1]!)),
  ];
}

class PdfImageStream {
  PdfImageStream(this.dictionary, this.bytes, this.mask, this.profile);

  final String dictionary;
  final Uint8List bytes;
  final PdfImageStream? mask;
  final List<int>? profile;

  int _integer(String key) =>
      int.parse(RegExp('/$key\\s+(\\d+)').firstMatch(dictionary)![1]!);
  int get width => _integer('Width');
  int get height => _integer('Height');
  int get bits => _integer('BitsPerComponent');
  String get colorSpace =>
      RegExp(r'/ColorSpace\s*\[?\s*/(\w+)').firstMatch(dictionary)![1]!;
  String get filter => RegExp(r'/Filter\s*/(\w+)').firstMatch(dictionary)![1]!;

  Uint8List? get indexedPalette {
    final match = RegExp(
      r'/ColorSpace\s*\[\s*/Indexed\s+(?:/\w+|\[\s*/ICCBased\s+\d+\s+0\s+R\s*\])\s+\d+\s*<([0-9a-fA-F]+)>\s*\]',
    ).firstMatch(dictionary);
    if (match == null) return null;
    final hex = match[1]!;
    return Uint8List.fromList([
      for (var i = 0; i < hex.length; i += 2)
        int.parse(hex.substring(i, i + 2), radix: 16),
    ]);
  }

  static int _paeth(int a, int b, int c) {
    final p = a + b - c;
    final pa = (p - a).abs();
    final pb = (p - b).abs();
    final pc = (p - c).abs();
    if (pa <= pb && pa <= pc) return a;
    if (pb <= pc) return b;
    return c;
  }

  List<int> get samples {
    expect(filter, 'FlateDecode');
    var raw = zlib.decode(bytes);
    if (dictionary.contains('/DecodeParms')) {
      final predictor = _integer('Predictor');
      expect(_integer('Columns'), width);
      final colors = _integer('Colors');
      final parmsBits = RegExp(r'/DecodeParms<<.*?/BitsPerComponent\s+(\d+)')
          .firstMatch(dictionary);
      final bpc = parmsBits == null ? bits : int.parse(parmsBits[1]!);
      expect(bpc, bits);
      if (predictor == 2) {
        expect(bits, 8);
        final row = colors * width;
        expect(raw.length, row * height);
        for (var start = 0; start < raw.length; start += row) {
          for (var i = start + colors; i < start + row; i++) {
            raw[i] = (raw[i] + raw[i - colors]) & 255;
          }
        }
      } else {
        expect(predictor, inInclusiveRange(10, 15));
        final bpp = (colors * bits + 7) ~/ 8;
        final rowBytes = (width * colors * bits + 7) ~/ 8;
        final stride = rowBytes + 1;
        expect(raw.length, stride * height);
        final out = Uint8List(rowBytes * height);
        for (var y = 0; y < height; y++) {
          final srcOff = y * stride;
          final dstOff = y * rowBytes;
          final prevOff = (y - 1) * rowBytes;
          final filterType = raw[srcOff];
          for (var x = 0; x < rowBytes; x++) {
            final s = raw[srcOff + 1 + x];
            final left = x < bpp ? 0 : out[dstOff + x - bpp];
            final up = y == 0 ? 0 : out[prevOff + x];
            final upLeft = (y == 0 || x < bpp) ? 0 : out[prevOff + x - bpp];
            out[dstOff + x] = switch (filterType) {
              0 => s,
              1 => (s + left) & 255,
              2 => (s + up) & 255,
              3 => (s + ((left + up) >> 1)) & 255,
              4 => (s + _paeth(left, up, upLeft)) & 255,
              _ => throw StateError('unexpected PNG filter $filterType'),
            };
          }
        }
        raw = out;
      }
    }
    if (bits < 8) {
      final colors = colorSpace == 'DeviceRGB' ? 3 : 1;
      final rowBytes = (width * colors * bits + 7) ~/ 8;
      final mask = (1 << bits) - 1;
      final unpacked = <int>[];
      for (var y = 0; y < height; y++) {
        final rowStart = y * rowBytes;
        for (var x = 0; x < width * colors; x++) {
          final bitIndex = x * bits;
          final byte = raw[rowStart + (bitIndex >> 3)];
          final shift = 8 - bits - (bitIndex & 7);
          unpacked.add((byte >> shift) & mask);
        }
      }
      return unpacked;
    }
    if (bits == 8) return raw;
    expect(bits, 16);
    return [for (var i = 0; i < raw.length; i += 2) (raw[i] << 8) | raw[i + 1]];
  }
}

void expectPdfPixels(PdfImageStream page, img.Image source) {
  if (page.colorSpace == 'Indexed') {
    expect((page.width, page.height), (source.width, source.height));
    final palette = page.indexedPalette!;
    final indices = page.samples;
    expect(indices, hasLength(source.width * source.height));
    final expanded = <int>[
      for (final idx in indices) ...[
        palette[idx * 3],
        palette[idx * 3 + 1],
        palette[idx * 3 + 2],
      ],
    ];
    final rgb = source.convert(format: img.Format.uint8, numChannels: 3);
    expect(
      expanded,
      orderedEquals([for (final p in rgb) ...[p.r, p.g, p.b]]),
    );
    return;
  }
  final gray = source.numChannels <= 2;
  expect(
    (page.width, page.height, page.bits),
    (source.width, source.height, source.bitsPerChannel),
  );
  if (source.iccProfile case final profile?) {
    expect(page.colorSpace, 'ICCBased');
    expect(page.profile, orderedEquals(profile.decompressed()));
  } else {
    expect(page.colorSpace, gray ? 'DeviceGray' : 'DeviceRGB');
  }
  expect(
    page.samples,
    orderedEquals([
      for (final pixel in source) ...[
        pixel.r,
        if (!gray) ...[pixel.g, pixel.b],
      ],
    ]),
  );

  final mask = page.mask;
  num alpha(img.Pixel pixel) =>
      source.hasAlpha ? pixel[source.numChannels - 1] : pixel.maxChannelValue;
  if (mask == null) {
    expect(
      source.every((p) => alpha(p) == p.maxChannelValue),
      isTrue,
      reason: 'Translucent source samples need a soft mask',
    );
  } else {
    expect(
      (mask.width, mask.height, mask.bits),
      (page.width, page.height, page.bits),
    );
    expect(mask.colorSpace, 'DeviceGray');
    expect(
      mask.samples,
      orderedEquals([for (final pixel in source) alpha(pixel)]),
    );
  }
}
