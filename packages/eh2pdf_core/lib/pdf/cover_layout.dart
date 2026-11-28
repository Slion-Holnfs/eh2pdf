part of 'cover.dart';

const _leafPaper = PdfColor.fromInt(0xFFFBF9F5);
const _leafFrame = PdfColor.fromInt(0xFFE3DCD0);
const _leafRule = PdfColor.fromInt(0xFFD2C9BC);
const _leafSoftRule = PdfColor.fromInt(0xFFE4DDD2);
const _leafAccent = PdfColor.fromInt(0xFF8E3B2E);
const _leafInk = PdfColor.fromInt(0xFF181613);
const _leafBody = PdfColor.fromInt(0xFF2D2924);
const _leafSub = PdfColor.fromInt(0xFF4A443C);
const _leafMuted = PdfColor.fromInt(0xFF6E675D);
const _leafLink = PdfColor.fromInt(0xFF234E6B);
const _leafTagLabelWidth = 72.0;
const _leafColGap = 12.0;

// The frame follows the media box even when the text column has a maximum size.
pw.Widget _buildCoverPaper(PdfPageFormat page) => pw.Container(
      width: page.width,
      height: page.height,
      color: _leafPaper,
      padding: pw.EdgeInsets.all(math.min(page.width, page.height) * 0.036),
      child: pw.Container(
        decoration: pw.BoxDecoration(
          border:
              pw.Border.all(color: _leafFrame, width: 0.6 * _pageScale(page)),
        ),
      ),
    );

class _TagRow {
  _TagRow(
    this.widget,
    this.height,
    this.isGroupStart, {
    this.repeatLabel,
    this.value,
  });

  final pw.Widget widget;
  final double height;
  final bool isGroupStart;
  final String? repeatLabel;
  final String? value;
}

double _measureHeight(pw.Widget widget, pw.Context context, double width) {
  widget.layout(
    context,
    pw.BoxConstraints(maxWidth: width),
    parentUsesSize: true,
  );
  return widget.box?.height ?? 0.0;
}

List<pw.Widget> _buildCoverLayouts(
  _CoverContent c,
  pw.Context context,
  double width,
  double height,
) {
  final compact = height < 680;
  final verticalMargin = (height * 0.074).clamp(42.0, 72.0);
  final minSideMargin = math.max(54.0, width * 0.092);
  final contentWidth = math.min(width - 2 * minSideMargin, 600.0);
  final contentHeight = height - 2 * verticalMargin;

  final hasTitle = c.title.isNotEmpty;
  final hasAuthors = c.authors.isNotEmpty;
  final hasHeader = hasTitle || hasAuthors;
  final hasFacts = c.facts.isNotEmpty;
  final hasSource = c.sourceLink != null || c.sourceName.isNotEmpty;

  final smallGap = compact ? 10.0 : 14.0;
  final sectionGap = compact ? 14.0 : 20.0;
  final tagLineGap = compact ? 2.0 : 2.5;
  final tagGroupGap = compact ? 7.5 : 10.0;
  final footerGap = compact ? 12.0 : 16.0;

  final headerWidget = hasHeader
      ? _buildHeader(c, contentWidth, height, smallGap, compact)
      : null;
  final factCols =
      c.facts.length <= 3 ? c.facts.length : (c.facts.length == 4 ? 2 : 3);
  final factsWidget = hasFacts
      ? _buildFactsGrid(c, contentWidth, factCols, smallGap, compact)
      : null;

  final sections = _coverSections(c).toList(growable: false);
  final hasRawTagLabels =
      sections.any((e) => e.key.isNotEmpty && e.value.isNotEmpty);
  final valueWidth = hasRawTagLabels
      ? contentWidth - _leafTagLabelWidth - _leafColGap
      : contentWidth;
  final tagRows =
      _prepareTagRows(c, context, contentWidth, valueWidth, hasRawTagLabels, sections);
  final hasTags = tagRows.isNotEmpty;
  final footerLabelWidth =
      hasTags && hasRawTagLabels ? _leafTagLabelWidth : 28.0;

  pw.Widget wrapPage(List<pw.Widget> children) => pw.SizedBox(
        width: width,
        height: height,
        child: pw.Center(
          child: pw.SizedBox(
            width: contentWidth,
            height: contentHeight,
            child: pw.Column(
              crossAxisAlignment: pw.CrossAxisAlignment.start,
              children: children,
            ),
          ),
        ),
      );

  List<pw.Widget> page1Head(bool includeTags) => [
        if (headerWidget != null) headerWidget,
        if (hasHeader && (hasFacts || includeTags)) ...[
          pw.SizedBox(height: sectionGap),
          pw.Container(width: contentWidth, height: 0.7, color: _leafRule),
          pw.SizedBox(height: sectionGap),
        ],
        if (factsWidget != null) factsWidget,
        if (hasFacts && includeTags) ...[
          pw.SizedBox(height: smallGap),
          pw.Container(width: contentWidth, height: 0.5, color: _leafSoftRule),
          pw.SizedBox(height: smallGap),
        ],
      ];

  List<pw.Widget> sourceFooter({bool flexible = false}) => hasSource
      ? [
          if (flexible) pw.Spacer(),
          pw.SizedBox(height: footerGap),
          _buildSourceFooter(c, contentWidth, footerLabelWidth, compact),
        ]
      : const <pw.Widget>[];

  if (!hasTags) {
    return [
      wrapPage([
        pw.Spacer(flex: 2),
        ...page1Head(false),
        pw.Spacer(flex: 3),
        ...sourceFooter(),
      ]),
    ];
  }

  const fitEps = 0.5;
  final firstHead = page1Head(true);
  final firstHeadHeight = firstHead.isEmpty
      ? 0.0
      : _measureHeight(
          pw.Column(
            mainAxisSize: pw.MainAxisSize.min,
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: firstHead,
          ),
          context,
          contentWidth,
        );
  final footerReserved = !hasSource
      ? 0.0
      : footerGap +
          _measureHeight(
            _buildSourceFooter(
              c,
              contentWidth,
              footerLabelWidth,
              compact,
              linkable: false,
            ),
            context,
            contentWidth,
          );
  final page1Budget = contentHeight - firstHeadHeight - footerReserved - fitEps;

  final runningHead = hasTitle ? c.title : (hasAuthors ? c.authors : '');
  double? cachedContBudget;
  double contBudget() => cachedContBudget ??= contentHeight -
      _measureHeight(
        _buildContinuationHeader(c, contentWidth, runningHead, compact),
        context,
        contentWidth,
      ) -
      fitEps;

  final hasPage1Content = hasHeader || hasFacts || hasSource;
  final pages = <pw.Widget>[];
  var cursor = 0;

  while (cursor < tagRows.length) {
    final isFirst = pages.isEmpty;
    final budget = isFirst ? page1Budget : contBudget();

    pw.Widget? leadWidget;
    double? leadHeight;
    final repeatLabel = tagRows[cursor].repeatLabel;
    if (!isFirst && repeatLabel != null) {
      final candidate = _buildTagRow(
        c,
        repeatLabel,
        tagRows[cursor].value,
        valueWidth,
        true,
      );
      final h = _measureHeight(candidate, context, contentWidth);
      if (h <= budget) {
        leadWidget = candidate;
        leadHeight = h;
      }
    }

    var used = 0.0;
    var end = cursor;
    for (var i = cursor; i < tagRows.length; i++) {
      final row = tagRows[i];
      final gap =
          i == cursor ? 0.0 : (row.isGroupStart ? tagGroupGap : tagLineGap);
      final h = i == cursor && leadHeight != null ? leadHeight : row.height;
      if (used + gap + h > budget) break;
      used += gap + h;
      end = i + 1;
    }

    if (end == cursor && (!isFirst || !hasPage1Content)) {
      end = cursor + 1;
    }

    final hasPageTags = end > cursor;
    final tagSlice = hasPageTags
        ? _buildTagSlice(
            tagRows,
            cursor,
            end,
            tagLineGap,
            tagGroupGap,
            lead: leadWidget,
          )
        : null;

    if (isFirst) {
      final isSinglePage = end == tagRows.length;
      pages.add(wrapPage(isSinglePage
          ? [
              pw.Spacer(flex: 2),
              ...page1Head(true),
              if (tagSlice != null) tagSlice,
              pw.Spacer(flex: 3),
              ...sourceFooter(),
            ]
          : [
              ...page1Head(hasPageTags),
              if (tagSlice != null) tagSlice,
              ...sourceFooter(flexible: true),
            ]));
    } else {
      pages.add(wrapPage([
        _buildContinuationHeader(c, contentWidth, runningHead, compact),
        if (tagSlice != null) tagSlice,
      ]));
    }

    cursor = end;
  }

  return pages;
}

pw.Widget _buildHeader(
  _CoverContent c,
  double contentWidth,
  double pageHeight,
  double smallGap,
  bool compact,
) =>
    pw.Column(
      mainAxisSize: pw.MainAxisSize.min,
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.Container(width: 28, height: 2.2, color: _leafAccent),
        pw.SizedBox(height: smallGap),
        if (c.title.isNotEmpty)
          c.text(c.title,
              size: compact ? 24.0 : 28.0,
              minSize: 18,
              width: contentWidth,
              lines: pageHeight >= 740 ? 4 : 3,
              color: _leafInk,
              bold: true),
        if (c.title.isNotEmpty && c.authors.isNotEmpty)
          pw.SizedBox(height: smallGap),
        if (c.authors.isNotEmpty)
          c.text(c.authors,
              size: compact ? 13.5 : 15.0,
              minSize: 12,
              width: contentWidth,
              lines: 2,
              color: _leafSub),
      ],
    );

pw.Widget _buildContinuationHeader(
  _CoverContent c,
  double contentWidth,
  String title,
  bool compact,
) =>
    pw.Column(
      mainAxisSize: pw.MainAxisSize.min,
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        pw.Container(width: 20, height: 1.8, color: _leafAccent),
        if (title.isNotEmpty) ...[
          pw.SizedBox(height: compact ? 5 : 6),
          c.text(title,
              size: 10.5,
              minSize: 9.5,
              width: contentWidth,
              lines: 1,
              color: _leafMuted),
        ],
        pw.SizedBox(height: compact ? 8 : 10),
        pw.Container(width: contentWidth, height: 0.5, color: _leafSoftRule),
        pw.SizedBox(height: compact ? 12 : 16),
      ],
    );

pw.Widget _buildFactsGrid(
  _CoverContent c,
  double contentWidth,
  int cols,
  double rowGap,
  bool compact,
) {
  const colGap = 20.0;
  final cellWidth = cols == 1
      ? math.min(contentWidth, 280.0)
      : cols == 2
          ? math.min((contentWidth - colGap) / 2, 220.0)
          : (contentWidth - colGap * (cols - 1)) / cols;
  final valueSize = compact ? 12.0 : 12.5;
  return pw.Column(
    mainAxisSize: pw.MainAxisSize.min,
    crossAxisAlignment: pw.CrossAxisAlignment.start,
    children: [
      for (var i = 0; i < c.facts.length; i += cols) ...[
        if (i > 0) pw.SizedBox(height: rowGap),
        pw.Row(
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            for (var j = i; j < math.min(i + cols, c.facts.length); j++) ...[
              if (j > i) pw.SizedBox(width: colGap),
              pw.SizedBox(
                width: cellWidth,
                child: pw.Column(
                  mainAxisSize: pw.MainAxisSize.min,
                  crossAxisAlignment: pw.CrossAxisAlignment.start,
                  children: [
                    c.text(c.facts[j].label,
                        size: 10.5, width: cellWidth, color: _leafMuted),
                    pw.SizedBox(height: 3),
                    c.text(c.facts[j].value,
                        size: valueSize,
                        minSize: 11,
                        width: cellWidth,
                        lines: 2,
                        color: _leafInk),
                  ],
                ),
              ),
            ],
          ],
        ),
      ],
    ],
  );
}

List<_TagRow> _prepareTagRows(
  _CoverContent c,
  pw.Context context,
  double contentWidth,
  double valueWidth,
  bool hasLabels,
  List<MapEntry<String, List<String>>> sections,
) {
  final rows = <_TagRow>[];
  for (final entry in sections) {
    if (entry.value.isEmpty) continue;
    final wrapped = c.wrapTags(context, entry.value, valueWidth, 12).toList();
    if (wrapped.isEmpty) continue;
    final labelLines = hasLabels && entry.key.isNotEmpty
        ? c.wrapTags(context, [entry.key], _leafTagLabelWidth, 10.5).toList()
        : const <String>[];
    final singleLabel = labelLines.length == 1 ? labelLines.first : null;
    final count = math.max(labelLines.length, wrapped.length);
    for (var i = 0; i < count; i++) {
      final label = i < labelLines.length ? labelLines[i] : null;
      final value = i < wrapped.length ? wrapped[i] : null;
      final widget = _buildTagRow(c, label, value, valueWidth, hasLabels);
      rows.add(_TagRow(
        widget,
        _measureHeight(widget, context, contentWidth),
        i == 0,
        repeatLabel: i > 0 && value != null ? singleLabel : null,
        value: value,
      ));
    }
  }
  return rows;
}

pw.Widget _buildTagRow(
  _CoverContent c,
  String? label,
  String? value,
  double valueWidth,
  bool hasLabels,
) {
  final valueWidget =
      value == null ? null : c.line(value, size: 12, color: _leafBody);
  if (!hasLabels) {
    return pw.SizedBox(width: valueWidth, child: valueWidget);
  }
  final labelWidget = label == null
      ? null
      : value == null
          ? c.line(label, size: 10.5, color: _leafMuted)
          : pw.Padding(
              padding: pw.EdgeInsets.only(top: 1),
              child: c.line(label, size: 10.5, color: _leafMuted),
            );
  return pw.Row(
    crossAxisAlignment: pw.CrossAxisAlignment.start,
    children: [
      pw.SizedBox(width: _leafTagLabelWidth, child: labelWidget),
      pw.SizedBox(width: _leafColGap),
      pw.SizedBox(width: valueWidth, child: valueWidget),
    ],
  );
}

pw.Widget _buildTagSlice(
  List<_TagRow> rows,
  int start,
  int end,
  double lineGap,
  double groupGap, {
  pw.Widget? lead,
}) =>
    pw.Column(
      mainAxisSize: pw.MainAxisSize.min,
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        for (var i = start; i < end; i++) ...[
          if (i > start)
            pw.SizedBox(height: rows[i].isGroupStart ? groupGap : lineGap),
          i == start && lead != null ? lead : rows[i].widget,
        ],
      ],
    );

pw.Widget _buildSourceFooter(
  _CoverContent c,
  double contentWidth,
  double labelWidth,
  bool compact, {
  bool linkable = true,
}) {
  final rawUrl = c.sourceLink?.toString();
  final bodyWidth = contentWidth - labelWidth - _leafColGap;
  final pw.Widget detail;
  if (rawUrl == null) {
    detail = c.text(c.sourceName,
        size: 11, minSize: 9.5, width: bodyWidth, color: _leafBody);
  } else {
    final address = c.text(c.sourceAddress,
        size: 10.5,
        minSize: 9.5,
        width: bodyWidth,
        lines: 2,
        color: _leafLink);
    final link =
        linkable ? pw.UrlLink(destination: rawUrl, child: address) : address;
    detail = c.sourceName.isNotEmpty
        ? pw.Column(
            mainAxisSize: pw.MainAxisSize.min,
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              c.text(c.sourceName,
                  size: 11, minSize: 9.5, width: bodyWidth, color: _leafBody),
              pw.SizedBox(height: 3),
              link,
            ],
          )
        : link;
  }
  return pw.Column(
    mainAxisSize: pw.MainAxisSize.min,
    crossAxisAlignment: pw.CrossAxisAlignment.start,
    children: [
      pw.Container(width: contentWidth, height: 0.5, color: _leafRule),
      pw.SizedBox(height: compact ? 8 : 11),
      pw.Row(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.SizedBox(
            width: labelWidth,
            child: pw.Padding(
              padding: pw.EdgeInsets.only(top: 0.5),
              child: c.text('来源',
                  size: 10.5, width: labelWidth, color: _leafMuted),
            ),
          ),
          pw.SizedBox(width: _leafColGap),
          pw.SizedBox(width: bodyWidth, child: detail),
        ],
      ),
    ],
  );
}

Iterable<MapEntry<String, List<String>>> _coverSections(_CoverContent c) sync* {
  final info = c.meta.comicInfo;
  if (info != null) {
    final scalars = <(String, String?)>[
      ('系列', info['Series']),
      ('卷号', info['Volume']),
      ('编号', info['Number']),
      ('出版社', info['Publisher']),
      ('出版品牌', info['Imprint']),
      ('语言', info['LanguageISO']),
      ('发行日期', info.publicationDate),
    ];
    for (final (label, raw) in scalars) {
      final value = _oneLine(raw);
      if (value.isNotEmpty) {
        yield MapEntry(label, [value]);
      }
    }
    const listFields = <String, String>{
      'Inker': '描线',
      'Colorist': '上色',
      'Letterer': '嵌字',
      'CoverArtist': '封面',
      'Editor': '编辑',
      'Translator': '翻译',
      'Characters': '角色',
      'Teams': '团队',
      'Locations': '地点',
      'StoryArc': '故事线',
    };
    for (final entry in listFields.entries) {
      final values = info
          .list(entry.key)
          .map(_oneLine)
          .where((v) => v.isNotEmpty)
          .toList();
      if (values.isNotEmpty) {
        yield MapEntry(entry.value, values);
      }
    }
    final summary = _oneLine(info['Summary']);
    if (summary.isNotEmpty) {
      yield MapEntry('简介', [summary]);
    }
  }
  yield* c.tagGroups.entries;
}
