/// Optional typographic title page for an exported gallery.
library;

import 'dart:convert';
import 'dart:io' show zlib;
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:characters/characters.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../models.dart';
import '../tags/db.dart';
import '../tags/translate.dart';
import '../tasks/book_metadata.dart';
import 'emoji.dart';

part 'cover_layout.dart';
part 'symbol_font_data.dart';

// Keep the same offline glyphs in Flutter, CLI and pack isolates. Each
// document gets its own font object; only the decoded font bytes are reused.
final _symbolBytes = ByteData.sublistView(
  Uint8List.fromList(zlib.decode(base64Decode(_symbolFontData))),
);

String humanReadableSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}

double _pageScale(PdfPageFormat page) =>
    math.min(page.width, page.height) / PdfPageFormat.a4.width;

/// The bounded short-edge scale used by clients sizing cover type.
double coverTypographyScale(PdfPageFormat pageFormat) =>
    _pageScale(pageFormat).clamp(0.65, 12.0).toDouble();

final _controls = RegExp(r'[\x00-\x08\x0B-\x1F\x7F-\x9F]');
final _whitespace = RegExp(r'\s+');
String _oneLine(String? value) =>
    (value ?? '').replaceAll(_controls, '').replaceAll(_whitespace, ' ').trim();

String? _coverDate(int? epochSeconds) {
  if (epochSeconds == null ||
      epochSeconds <= 0 ||
      epochSeconds > 8640000000000) {
    return null;
  }
  final dt = DateTime.fromMillisecondsSinceEpoch(epochSeconds * 1000);
  String two(int v) => v.toString().padLeft(2, '0');
  return '${dt.year}-${two(dt.month)}-${two(dt.day)}';
}

Uri? _coverLink(String raw) {
  if (_controls.hasMatch(raw) || _whitespace.hasMatch(raw)) return null;
  final uri = Uri.tryParse(raw);
  return uri != null &&
          (uri.scheme == 'https' || uri.scheme == 'http') &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty
      ? uri
      : null;
}

typedef _CoverField = ({String label, String value});

class _CoverContent {
  _CoverContent(
    this.context,
    this.meta,
    this.font,
    this.emoji,
    this.pageCount,
    TagDb? db,
  ) {
    const empty = TagDb(namespaces: {}, tags: {}, version: '');
    for (final raw in meta.tags) {
      final rawTag = translateTag(raw, db ?? empty);
      final sourceLabel = _oneLine(meta.tagNames[raw]);
      final tag = sourceLabel.isEmpty
          ? rawTag
          : translateTag(sourceLabel, db ?? empty);
      final value = _oneLine(tag.tagZh);
      if (value.isEmpty) continue;
      final label = _oneLine(tag.nsZh.isEmpty ? rawTag.nsZh : tag.nsZh);
      tagGroups.putIfAbsent(label, () => []).add(value);
    }
  }

  final pw.Context context;
  final GalleryMeta meta;
  final int? pageCount;
  final pw.Font font;
  final CoverEmojiFont? emoji;
  final _latin = pw.Font.helvetica();
  final _latinBold = pw.Font.helveticaBold();
  late final _symbols = pw.Font.ttf(_symbolBytes);
  late final _primaryFace = font.getFont(context);
  late final _symbolFace = _symbols.getFont(context);

  String get title => _oneLine(meta.title);
  late final String authors =
      (meta.authors.isNotEmpty
              ? meta.authors
              : BookMetadata.authorsFromTags(meta.tags))
          .map(_oneLine)
          .where((s) => s.isNotEmpty)
          .toSet()
          .join('、');
  late final Uri? sourceLink = _coverLink(meta.galleryUrl);
  late final String sourceAddress = sourceLink == null
      ? ''
      : sourceLink!.authority +
            sourceLink!.path.replaceFirst(RegExp(r'/+$'), '');
  late final String sourceName = _sourceName();

  String _sourceName() {
    final name = _oneLine(meta.sourceName);
    final uri = sourceLink;
    if (uri == null || name.isEmpty) return name;
    final lower = name.toLowerCase();
    for (final address in [
      uri.host,
      uri.authority,
      sourceAddress,
      uri.toString(),
    ]) {
      if (lower == address.toLowerCase()) return '';
    }
    return name;
  }

  late final List<_CoverField> facts = [
    if (_oneLine(meta.category).isNotEmpty)
      (label: '分类', value: _oneLine(meta.category)),
    if ((pageCount ?? meta.filecount) case final int pages when pages > 0)
      (label: '页数', value: '$pages 页'),
    if (_coverDate(meta.posted) case final date?) (label: '发布日期', value: date),
    if (_oneLine(meta.uploader).isNotEmpty)
      (label: '上传者', value: _oneLine(meta.uploader)),
    if (meta.filesize case final int bytes when bytes > 0)
      (label: '体积', value: humanReadableSize(bytes)),
    if (meta.rating case final double score when score.isFinite && score >= 0)
      (
        label: '评分',
        value: score.toStringAsFixed(2).replaceFirst(RegExp(r'0$'), ''),
      ),
  ];
  final tagGroups = <String, List<String>>{};

  // The PDF library emits a drawing command per fallback character. Group
  // consecutive glyphs from one font so a long tag remains a text run.
  Iterable<pw.TextSpan> _textRuns(String value, pw.Font latin) sync* {
    int start = 0, offset = 0;
    pw.Font? active;
    for (final rune in value.runes) {
      var face = font;
      if (!_primaryFace.isRuneSupported(rune)) {
        if (rune <= 0xff) {
          face = latin;
        } else if (_symbolFace.isRuneSupported(rune)) {
          face = _symbols;
        }
      }
      if (active != null && !identical(face, active)) {
        yield pw.TextSpan(
          text: value.substring(start, offset),
          style: pw.TextStyle(font: active),
        );
        start = offset;
      }
      active = face;
      offset += rune > 0xffff ? 2 : 1;
    }
    if (active != null) {
      yield pw.TextSpan(
        text: value.substring(start),
        style: pw.TextStyle(font: active),
      );
    }
  }

  pw.RichText line(
    String value, {
    required double size,
    PdfColor color = PdfColors.black,
    bool bold = false,
  }) {
    final latin = bold ? _latinBold : _latin;
    final style = pw.TextStyle(
      font: font,
      fontSize: size,
      color: color,
      fontFallback: [latin, _symbols],
    );
    final spans = emoji?.spans(
      value,
      style,
      canRenderText: (rune) =>
          rune <= 0xff ||
          _primaryFace.isRuneSupported(rune) ||
          _symbolFace.isRuneSupported(rune),
    );
    return pw.RichText(
      text: pw.TextSpan(
        style: style,
        children: spans == null
            ? _textRuns(
                value.replaceAll(_presentationHints, ''),
                latin,
              ).toList()
            : [
                for (final span in spans)
                  if (span is pw.TextSpan)
                    ..._textRuns(span.text!, latin)
                  else
                    span,
              ],
      ),
      softWrap: false,
      overflow: pw.TextOverflow.clip,
    );
  }

  static final _presentationHints = RegExp(r'[\uFE0E\uFE0F]');

  /// Keep whole tags together whenever possible. Split an oversized tag only
  /// at grapheme boundaries and measure it using exactly the font we paint.
  Iterable<String> wrapTags(
    pw.Context ctx,
    Iterable<String> values,
    double width,
    double size,
  ) sync* {
    bool fits(String value) =>
        (line(
          value,
          size: size,
        )..layout(ctx, const pw.BoxConstraints())).box!.width <=
        width;
    var pending = '';
    final window = math.max(1, (width / size * 8).ceil());
    for (final value in values) {
      if (value.isEmpty) continue;
      if (pending.isNotEmpty) {
        if (pending.length + value.length <= window) {
          final combined = '$pending · $value';
          if (fits(combined)) {
            pending = combined;
            continue;
          }
        }
        yield pending;
      }
      if (value.length <= window && fits(value)) {
        pending = value;
        continue;
      }
      final chars = value.characters.toList(growable: false);
      var start = 0;
      while (start < chars.length) {
        var end = start + 1;
        var high = math.min(start + window, chars.length);
        while (end < high) {
          final mid = (end + high + 1) ~/ 2;
          if (fits(chars.getRange(start, mid).join())) {
            end = mid;
          } else {
            high = mid - 1;
          }
        }
        if (end < chars.length && chars[end] != ' ') {
          for (var i = end - 1; i > start; i--) {
            if (chars[i] == ' ') {
              end = i;
              break;
            }
          }
        }
        pending = chars.getRange(start, end).join().trimRight();
        start = end;
        while (start < chars.length && chars[start] == ' ') {
          start++;
        }
        if (start < chars.length) yield pending;
      }
    }
    if (pending.isNotEmpty) yield pending;
  }

  pw.Widget text(
    String value, {
    required double size,
    required double width,
    int lines = 1,
    double? minSize,
    PdfColor color = PdfColors.black,
    bool bold = false,
  }) => pw.LayoutBuilder(
    builder: (context, constraints) {
      final available = math.min(width, constraints!.maxWidth);
      if (available <= 0 || value.isEmpty) return pw.SizedBox();
      var fontSize = size;
      var fitted = _textLines(
        context,
        value,
        available,
        fontSize,
        lines,
        color,
        bold,
      );
      while (fitted.clipped && minSize != null && fontSize > minSize) {
        fontSize = math.max(minSize, fontSize - 2);
        fitted = _textLines(
          context,
          value,
          available,
          fontSize,
          lines,
          color,
          bold,
        );
      }
      final rows = fitted.rows;
      if (rows.length == 1) return rows.single;
      return pw.Column(
        mainAxisSize: pw.MainAxisSize.min,
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: rows,
      );
    },
  );

  ({List<pw.Widget> rows, bool clipped}) _textLines(
    pw.Context ctx,
    String value,
    double available,
    double size,
    int lines,
    PdfColor color,
    bool bold,
  ) {
    pw.RichText row(String s) => line(s, size: size, color: color, bold: bold);

    // Only inspect a bounded prefix of a size-limited title or fact.
    // Fit with the actual PDF font and emoji metrics before adding an ellipsis.
    final cap = (available / size * 8).ceil() * lines + 1;
    final glyphs = value.characters.take(cap + 1).toList();
    final ellipsis = font.getFont(ctx).isRuneSupported(0x2026) ? '…' : '...';
    bool fits(String s) =>
        (row(s)..layout(ctx, const pw.BoxConstraints())).box!.width <=
        available;
    final rows = <pw.Widget>[];
    var start = 0;
    while (rows.length < lines && start < glyphs.length) {
      final rest = glyphs.getRange(start, glyphs.length).join();
      if (glyphs.length <= cap && fits(rest)) {
        rows.add(row(rest));
        return (rows: rows, clipped: false);
      }
      final last = rows.length + 1 == lines;
      final suffix = last ? ellipsis : '';
      String prefix(int end) =>
          glyphs.getRange(start, end).join().trimRight() + suffix;
      var end = start, high = math.min(cap, glyphs.length);
      while (end < high) {
        final mid = (end + high + 1) ~/ 2;
        if (fits(prefix(mid))) {
          end = mid;
        } else {
          high = mid - 1;
        }
      }
      if (end == start) {
        if (fits(ellipsis)) rows.add(row(ellipsis));
        break;
      }
      if (!last &&
          end < glyphs.length &&
          _word.hasMatch(glyphs[end - 1]) &&
          _word.hasMatch(glyphs[end])) {
        final space = glyphs.lastIndexOf(' ', end - 1);
        if (space > start) end = space;
      }
      rows.add(row(prefix(end)));
      start = end;
      while (start < glyphs.length && glyphs[start] == ' ') {
        start++;
      }
    }
    return (rows: rows, clipped: true);
  }

  static final _word = RegExp(r'^[a-zA-Z0-9]$');
}

class CoverBuilder {
  const CoverBuilder._();

  /// A single insertable PDF widget. Overflowing tag groups add metadata
  /// pages at the same insertion point before the gallery images.
  static pw.Page buildPage({
    required GalleryMeta meta,
    required pw.Font font,
    CoverEmojiFont? emojiFont,
    TagDb? tagDb,
    PdfPageFormat pageFormat = PdfPageFormat.a4,
    @Deprecated('The title page uses gallery metadata only.')
    pw.ImageProvider? artwork,
    int? pageCount,
  }) {
    final scale = _pageScale(pageFormat);
    final width = math.min(1000.0, pageFormat.width / scale);
    final height = math.min(940.0, pageFormat.height / scale);
    return pw.MultiPage(
      pageTheme: pw.PageTheme(
        pageFormat: pageFormat,
        margin: pw.EdgeInsets.zero,
        buildBackground: (context) => _buildCoverPaper(context.page.pageFormat),
      ),
      build: (context) {
        final content = _CoverContent(
          context,
          meta,
          font,
          emojiFont,
          pageCount,
          tagDb,
        );
        final pages = _buildCoverLayouts(content, context, width, height);
        return [
          for (var i = 0; i < pages.length; i++) ...[
            if (i > 0) pw.NewPage(),
            pw.SizedBox(
              width: pageFormat.width,
              height: pageFormat.height,
              child: pw.Align(
                alignment: pageFormat.height > height * scale * 1.5
                    ? pw.Alignment.topCenter
                    : pw.Alignment.center,
                child: pw.SizedBox(
                  width: width * scale,
                  height: height * scale,
                  child: pw.FittedBox(
                    child: pw.SizedBox(
                      width: width,
                      height: height,
                      child: pages[i],
                    ),
                  ),
                ),
              ),
            ),
          ],
        ];
      },
    );
  }
}
