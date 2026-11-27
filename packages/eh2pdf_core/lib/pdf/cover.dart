/// Optional typographic title page for an exported gallery.
library;

import 'dart:math' as math;

import 'package:characters/characters.dart';
import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../models.dart';
import '../tags/db.dart';
import '../tags/translate.dart';
import '../tasks/book_metadata.dart';
import 'emoji.dart';

part 'cover_layout.dart';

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
  _CoverContent(this.meta, this.font, this.emoji, this.pageCount, TagDb? db) {
    const empty = TagDb(namespaces: {}, tags: {}, version: '');
    for (final raw in meta.tags) {
      final rawTag = translateTag(raw, db ?? empty);
      final sourceLabel = _oneLine(meta.tagNames[raw]);
      final tag =
          sourceLabel.isEmpty ? rawTag : translateTag(sourceLabel, db ?? empty);
      final value = _oneLine(tag.tagZh);
      if (value.isEmpty) continue;
      tagCount++;
      final label = _oneLine(tag.nsZh.isEmpty ? rawTag.nsZh : tag.nsZh);
      if (!tagGroups.containsKey(label) && tagGroups.length == 4) continue;
      final values = tagGroups.putIfAbsent(label, () => []);
      if (values.length < 4) values.add(value);
    }
  }

  final GalleryMeta meta;
  final int? pageCount;
  final pw.Font font;
  final CoverEmojiFont? emoji;
  final _latin = pw.Font.helvetica();
  final _latinBold = pw.Font.helveticaBold();

  String get title => _oneLine(meta.title);
  late final String authors = (meta.authors.isNotEmpty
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
      uri.toString()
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
        value: score.toStringAsFixed(2).replaceFirst(RegExp(r'0$'), '')
      ),
  ];
  final tagGroups = <String, List<String>>{};
  int tagCount = 0;

  ({List<_CoverField> rows, int hidden}) fitTags(
      pw.Context context, double width, int lines) {
    final rows = <_CoverField>[];
    var hidden = tagCount;
    for (final group in tagGroups.entries) {
      var count = group.value.length;
      var value = group.value.join(' · ');
      // Prefer complete tag names. A single unusually long tag can still
      // use the same ellipsis as a long title without concealing later tags.
      while (count > 1 &&
          _textLines(context, value, width, 12, lines, PdfColors.black, false)
              .clipped) {
        count--;
        value = group.value.take(count).join(' · ');
      }
      rows.add((label: group.key, value: value));
      hidden -= count;
    }
    return (rows: rows, hidden: hidden);
  }

  pw.Widget text(String value,
          {required double size,
          required double width,
          int lines = 1,
          double? minSize,
          PdfColor color = PdfColors.black,
          bool bold = false}) =>
      pw.LayoutBuilder(builder: (context, constraints) {
        final available = math.min(width, constraints!.maxWidth);
        if (available <= 0 || value.isEmpty) return pw.SizedBox();
        var fontSize = size;
        var fitted =
            _textLines(context, value, available, fontSize, lines, color, bold);
        while (fitted.clipped && minSize != null && fontSize > minSize) {
          fontSize = math.max(minSize, fontSize - 2);
          fitted = _textLines(
              context, value, available, fontSize, lines, color, bold);
        }
        final rows = fitted.rows;
        if (rows.length == 1) return rows.single;
        return pw.Column(
            mainAxisSize: pw.MainAxisSize.min,
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: rows);
      });

  ({List<pw.Widget> rows, bool clipped}) _textLines(
      pw.Context ctx,
      String value,
      double available,
      double size,
      int lines,
      PdfColor color,
      bool bold) {
    final style = pw.TextStyle(
        font: font,
        fontSize: size,
        color: color,
        fontFallback: [bold ? _latinBold : _latin]);
    pw.RichText line(String s) => pw.RichText(
        text: emoji == null
            ? pw.TextSpan(text: s, style: style)
            : pw.TextSpan(style: style, children: emoji!.spans(s, style)),
        softWrap: false,
        overflow: pw.TextOverflow.clip);

    // Only inspect a bounded prefix of an unusually long title or tag.
    // Fit with the actual PDF font and emoji metrics before adding an ellipsis.
    final cap = (available / size * 8).ceil() * lines + 1;
    final glyphs = value.characters.take(cap + 1).toList();
    final ellipsis = font.getFont(ctx).isRuneSupported(0x2026) ? '…' : '...';
    bool fits(String s) =>
        (line(s)..layout(ctx, const pw.BoxConstraints())).box!.width <=
        available;
    final rows = <pw.Widget>[];
    var start = 0;
    while (rows.length < lines && start < glyphs.length) {
      final rest = glyphs.getRange(start, glyphs.length).join();
      if (glyphs.length <= cap && fits(rest)) {
        rows.add(line(rest));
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
        if (fits(ellipsis)) rows.add(line(ellipsis));
        break;
      }
      if (!last &&
          end < glyphs.length &&
          _word.hasMatch(glyphs[end - 1]) &&
          _word.hasMatch(glyphs[end])) {
        final space = glyphs.lastIndexOf(' ', end - 1);
        if (space > start) end = space;
      }
      rows.add(line(prefix(end)));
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
    final content = _CoverContent(meta, font, emojiFont, pageCount, tagDb);
    final scale = _pageScale(pageFormat);
    final width = math.min(1000.0, pageFormat.width / scale);
    final height = math.min(940.0, pageFormat.height / scale);
    return pw.Page(
        pageTheme: pw.PageTheme(
            pageFormat: pageFormat,
            margin: pw.EdgeInsets.zero,
            buildBackground: (context) =>
                _buildCoverPaper(context.page.pageFormat)),
        build: (context) => pw.Align(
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
                        child: _buildCoverLayout(
                            content, context, width, height))))));
  }
}
