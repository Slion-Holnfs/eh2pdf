/// Noto CBDT emoji：直接嵌入位图，避免 pdf 的逐码点字体回退把
/// 变体选择符画成缺字框，或把肤色/ZWJ 组合拆成多个图标。
library;

import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

class CoverEmojiFont {
  CoverEmojiFont(ByteData bytes) : _font = TtfParser(bytes) {
    if (_font.getBitmap(0x1f600) == null) {
      throw const FormatException('需要 Noto CBDT/CBLC emoji 字体');
    }
    final gsub = _font.tableOffsets['GSUB'];
    if (gsub == null) return;
    int u16(int at) => bytes.getUint16(at);
    final list = gsub + u16(gsub + 8);
    for (var i = 0; i < u16(list); i++) {
      final lookup = list + u16(list + 2 + i * 2);
      for (var j = 0; j < u16(lookup + 4); j++) {
        var table = lookup + u16(lookup + 6 + j * 2);
        var type = u16(lookup);
        if (type == 7) {
          type = u16(table + 2);
          table += bytes.getUint32(table + 4);
        }
        if (type != 4 || u16(table) != 1) continue;
        final coverage = table + u16(table + 2);
        final firstGlyphs = <int>[];
        if (u16(coverage) == 1) {
          for (var k = 0; k < u16(coverage + 2); k++) {
            firstGlyphs.add(u16(coverage + 4 + 2 * k));
          }
        } else if (u16(coverage) == 2) {
          for (var k = 0; k < u16(coverage + 2); k++) {
            final range = coverage + 4 + 6 * k;
            for (var glyph = u16(range); glyph <= u16(range + 2); glyph++) {
              firstGlyphs.add(glyph);
            }
          }
        }
        for (var k = 0; k < u16(table + 4); k++) {
          final set = table + u16(table + 6 + k * 2);
          for (var n = 0; n < u16(set); n++) {
            final lig = set + u16(set + 2 + n * 2);
            final sequence = <int>[firstGlyphs[k]];
            for (var c = 1; c < u16(lig + 2); c++) {
              sequence.add(u16(lig + 2 + c * 2));
            }
            (_ligatures[firstGlyphs[k]] ??= []).add((sequence, u16(lig)));
          }
        }
      }
    }
    for (final entries in _ligatures.values) {
      entries.sort((a, b) => b.$1.length.compareTo(a.$1.length));
    }
  }

  final TtfParser _font;
  final _ligatures = <int, List<(List<int>, int)>>{};
  final _images = <int, pw.MemoryImage>{};

  static final _defaultEmoji = RegExp(
    r'^\p{Emoji_Presentation}$',
    unicode: true,
  );

  List<pw.InlineSpan> spans(
    String text,
    pw.TextStyle style, {
    bool Function(int rune)? canRenderText,
  }) {
    // GSUB does not include presentation selectors. Keep the user's choice
    // alongside the base rune without handing either selector to the PDF font.
    final runes = <int>[], hints = <int, int>{};
    for (final r in text.runes) {
      if (r == 0xfe0e || r == 0xfe0f) {
        if (runes.isNotEmpty) hints[runes.length - 1] = r;
      } else {
        runes.add(r);
      }
    }
    final result = <pw.InlineSpan>[];
    var plain = StringBuffer();
    void flush() {
      if (plain.isNotEmpty) result.add(pw.TextSpan(text: plain.toString()));
      plain = StringBuffer();
    }

    for (var i = 0; i < runes.length;) {
      final glyph = _font.charToGlyphIndexMap[runes[i]];
      var selected = glyph;
      var count = 1;
      for (final lig in _ligatures[glyph] ?? const <(List<int>, int)>[]) {
        if (i + lig.$1.length > runes.length) continue;
        var matches = true;
        for (var j = 0; j < lig.$1.length; j++) {
          if (_font.charToGlyphIndexMap[runes[i + j]] != lig.$1[j]) {
            matches = false;
            break;
          }
        }
        if (matches && _font.bitmapOffsets.containsKey(lig.$2)) {
          selected = lig.$2;
          count = lig.$1.length;
          break;
        }
      }
      final bitmap = _font.bitmapOffsets[selected];
      // A plain heart or arrow is searchable text when the text font has it.
      // Explicit emoji, default color emoji and joined sequences keep CBDT.
      final rune = runes[i], hint = hints[i];
      if (bitmap != null &&
          (count > 1 ||
              (rune > 0x7f &&
                  (hint == 0xfe0f ||
                      (hint != 0xfe0e &&
                          _defaultEmoji.hasMatch(String.fromCharCode(rune))) ||
                      canRenderText?.call(rune) == false)))) {
        flush();
        final metrics = bitmap.metrics * style.fontSize!;
        result.add(
          pw.WidgetSpan(
            baseline: metrics.ascent + metrics.descent - metrics.height,
            child: pw.SizedBox(
              height: style.fontSize,
              child: pw.Image(
                _images.putIfAbsent(
                  selected!,
                  () => pw.MemoryImage(bitmap.data),
                ),
              ),
            ),
          ),
        );
      } else if (runes[i] != 0x200d) {
        plain.writeCharCode(runes[i]);
      }
      i += count;
    }
    flush();
    return result;
  }
}
