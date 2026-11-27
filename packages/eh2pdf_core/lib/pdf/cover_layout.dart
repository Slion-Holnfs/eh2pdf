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

pw.Widget _buildCoverLayout(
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
  final hasTags = c.tagGroups.isNotEmpty;
  final hasTagLabels = c.tagGroups.keys.any((k) => k.isNotEmpty);
  final hasSource = c.sourceLink != null || c.sourceName.isNotEmpty;

  final smallGap = compact ? 10.0 : 14.0;
  final sectionGap = compact ? 14.0 : 20.0;
  final tagRowGap = compact ? 6.5 : 9.0;
  final titleSize = compact ? 24.0 : 28.0;
  final titleLines = height >= 740 ? 4 : 3;
  final authorSize = compact ? 13.5 : 15.0;

  final factCols =
      c.facts.length <= 3 ? c.facts.length : (c.facts.length == 4 ? 2 : 3);
  final factRows = hasFacts ? (c.facts.length / factCols).ceil() : 0;

  final headerHeight = !hasHeader
      ? 0.0
      : 2.2 +
          smallGap +
          (hasTitle ? titleLines * titleSize * 1.42 : 0.0) +
          (hasAuthors
              ? (hasTitle ? smallGap : 0.0) + 2 * authorSize * 1.42
              : 0.0);
  final primaryRuleHeight =
      hasHeader && (hasFacts || hasTags) ? sectionGap * 2 + 0.7 : 0.0;
  final factsHeight =
      !hasFacts ? 0.0 : factRows * 36.0 + (factRows - 1) * smallGap + 16.0;
  final softRuleHeight = hasFacts && hasTags ? smallGap * 2 + 0.5 : 0.0;
  final sourceHeight = !hasSource
      ? 0.0
      : (compact ? 21.0 : 28.0) +
          (c.sourceName.isNotEmpty && c.sourceLink != null ? 48.0 : 30.0);
  final hintReserve = hasTags && c.tagCount > 1 ? 22.0 : 0.0;
  final tagBudget = contentHeight -
      headerHeight -
      primaryRuleHeight -
      factsHeight -
      softRuleHeight -
      sourceHeight -
      hintReserve;

  final doubleLineHeight = 2 * 12.0 * 1.42 + tagRowGap;
  final tagLines = !hasTags
      ? 1
      : (c.tagGroups.length == 1 && 3 * 12.0 * 1.42 <= tagBudget
          ? 3
          : (c.tagGroups.length * doubleLineHeight - tagRowGap <= tagBudget
              ? 2
              : 1));

  final body = <pw.Widget>[
    if (hasHeader) ...[
      pw.Container(width: 28, height: 2.2, color: _leafAccent),
      pw.SizedBox(height: smallGap),
      if (hasTitle)
        c.text(c.title,
            size: titleSize,
            minSize: 18,
            width: contentWidth,
            lines: titleLines,
            color: _leafInk,
            bold: true),
      if (hasTitle && hasAuthors) pw.SizedBox(height: smallGap),
      if (hasAuthors)
        c.text(c.authors,
            size: authorSize,
            minSize: 12,
            width: contentWidth,
            lines: 2,
            color: _leafSub),
    ],
    if (hasHeader && (hasFacts || hasTags)) ...[
      pw.SizedBox(height: sectionGap),
      pw.Container(width: contentWidth, height: 0.7, color: _leafRule),
      pw.SizedBox(height: sectionGap),
    ],
    if (hasFacts) _buildFactsGrid(c, contentWidth, factCols, smallGap, compact),
    if (hasFacts && hasTags) ...[
      pw.SizedBox(height: smallGap),
      pw.Container(width: contentWidth, height: 0.5, color: _leafSoftRule),
      pw.SizedBox(height: smallGap),
    ],
    if (hasTags)
      _buildTagsBlock(
          c, context, contentWidth, hasTagLabels, tagLines, tagRowGap, compact),
  ];

  return pw.Center(
    child: pw.SizedBox(
      width: contentWidth,
      height: contentHeight,
      child: pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Spacer(flex: 2),
          ...body,
          pw.Spacer(flex: 3),
          if (hasSource) ...[
            pw.SizedBox(height: compact ? 12 : 16),
            _buildSourceFooter(c, contentWidth,
                hasTagLabels ? _leafTagLabelWidth : 28.0, compact),
          ],
        ],
      ),
    ),
  );
}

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
  final rows = <pw.Widget>[];
  for (var i = 0; i < c.facts.length; i += cols) {
    if (i > 0) rows.add(pw.SizedBox(height: rowGap));
    final end = math.min(i + cols, c.facts.length);
    final cells = <pw.Widget>[];
    for (var j = i; j < end; j++) {
      if (j > i) cells.add(pw.SizedBox(width: colGap));
      final fact = c.facts[j];
      cells.add(pw.SizedBox(
        width: cellWidth,
        child: pw.Column(
          mainAxisSize: pw.MainAxisSize.min,
          crossAxisAlignment: pw.CrossAxisAlignment.start,
          children: [
            c.text(fact.label, size: 10.5, width: cellWidth, color: _leafMuted),
            pw.SizedBox(height: 3),
            c.text(fact.value,
                size: valueSize,
                minSize: 11,
                width: cellWidth,
                lines: 2,
                color: _leafInk),
          ],
        ),
      ));
    }
    rows.add(pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: cells,
    ));
  }
  return pw.Column(
    mainAxisSize: pw.MainAxisSize.min,
    crossAxisAlignment: pw.CrossAxisAlignment.start,
    children: rows,
  );
}

pw.Widget _buildTagsBlock(
  _CoverContent c,
  pw.Context context,
  double contentWidth,
  bool hasLabels,
  int tagLines,
  double rowGap,
  bool compact,
) {
  final valueWidth = hasLabels
      ? contentWidth - _leafTagLabelWidth - _leafColGap
      : contentWidth;
  final fitted = c.fitTags(context, valueWidth, tagLines);
  final children = <pw.Widget>[];

  for (var i = 0; i < fitted.rows.length; i++) {
    if (i > 0) children.add(pw.SizedBox(height: rowGap));
    final row = fitted.rows[i];
    final valueWidget = pw.SizedBox(
      width: valueWidth,
      child: c.text(row.value,
          size: 12, width: valueWidth, lines: tagLines, color: _leafBody),
    );
    children.add(!hasLabels
        ? valueWidget
        : pw.Row(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.SizedBox(
                width: _leafTagLabelWidth,
                child: row.label.isEmpty
                    ? pw.SizedBox()
                    : pw.Padding(
                        padding: pw.EdgeInsets.only(top: 1),
                        child: c.text(row.label,
                            size: 10.5,
                            minSize: 9.5,
                            width: _leafTagLabelWidth,
                            color: _leafMuted),
                      ),
              ),
              pw.SizedBox(width: _leafColGap),
              valueWidget,
            ],
          ));
  }

  if (fitted.hidden > 0) {
    if (children.isNotEmpty) children.add(pw.SizedBox(height: compact ? 7 : 9));
    final hint = c.text(
      '另有 ${fitted.hidden} 项标签未列出（共 ${c.tagCount} 项）',
      size: 10.5,
      minSize: 9.5,
      width: valueWidth,
      color: _leafMuted,
    );
    children.add(hasLabels
        ? pw.Padding(
            padding: pw.EdgeInsets.only(left: _leafTagLabelWidth + _leafColGap),
            child: hint,
          )
        : hint);
  }

  return pw.Column(
    mainAxisSize: pw.MainAxisSize.min,
    crossAxisAlignment: pw.CrossAxisAlignment.start,
    children: children,
  );
}

pw.Widget _buildSourceFooter(
  _CoverContent c,
  double contentWidth,
  double labelWidth,
  bool compact,
) {
  final rawUrl = c.sourceLink?.toString();
  final bodyWidth = contentWidth - labelWidth - _leafColGap;
  final pw.Widget detail;
  if (rawUrl == null) {
    detail = c.text(c.sourceName,
        size: 11, minSize: 9.5, width: bodyWidth, color: _leafBody);
  } else {
    final link = pw.UrlLink(
      destination: rawUrl,
      child: c.text(c.sourceAddress,
          size: 10.5,
          minSize: 9.5,
          width: bodyWidth,
          lines: 2,
          color: _leafLink),
    );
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
