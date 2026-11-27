part of 'cover.dart';

const _ink = PdfColor.fromInt(0xFF171E1A);
const _muted = PdfColor.fromInt(0xFF4E5E55);
const _accent = PdfColor.fromInt(0xFF1E4D3B);
const _rule = PdfColor.fromInt(0xFFD2DBD5);
const _matBg = PdfColor.fromInt(0xFFF6F7F4);
const _matBorder = PdfColor.fromInt(0xFFDCE3DE);

pw.Widget _buildCoverLayout(
    _CoverContent c, pw.Context context, double width, double height) {
  final pad = math.max(width, height) >= 760 ? 38.0 : 34.0;
  final innerW = math.max(1.0, width - pad * 2);
  final innerH = math.max(1.0, height - pad * 2);
  final isLandscape = width >= height * 1.15;
  final compactH = height < 700;
  final title = c.title.trim();
  final authors = c.authors.trim();
  final art = c.artwork;
  final facts = c.facts;
  final sourceName = c.sourceName;
  final sourceUrl = c.sourceUrl;
  final hasTags = c.tagCount > 0;
  final hasFooter = hasTags || sourceName.isNotEmpty || sourceUrl != null;

  pw.Widget rule(double w) => pw.Container(width: w, height: 0.6, color: _rule);
  pw.Widget artworkBox(pw.ImageProvider image, double w, double matPad) =>
      pw.Container(
        width: w,
        padding: pw.EdgeInsets.all(matPad),
        decoration: pw.BoxDecoration(
            color: _matBg,
            border: pw.Border.all(color: _matBorder, width: 0.75)),
        alignment: pw.Alignment.center,
        child: pw.Image(image, fit: pw.BoxFit.contain),
      );

  pw.Widget header(double w, double titleSize, int titleLines,
          double authorSize, double barW) =>
      pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          pw.Container(width: barW, height: 2.5, color: _accent),
          if (title.isNotEmpty) ...[
            pw.SizedBox(height: 10),
            c.text(title,
                size: titleSize,
                minSize: 24,
                width: w,
                lines: titleLines,
                color: _ink,
                bold: true)
          ],
          if (authors.isNotEmpty) ...[
            pw.SizedBox(height: 7),
            c.text(authors, size: authorSize, width: w, lines: 2, color: _muted)
          ],
        ],
      );

  pw.Widget factCell(
          ({String label, String value}) f, double w, bool compact) =>
      pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          if (f.label.trim().isNotEmpty) ...[
            c.text(f.label.trim(), size: 10.5, width: w, color: _muted),
            pw.SizedBox(height: 2)
          ],
          c.text(f.value,
              size: 13, width: w, lines: compact ? 1 : 2, color: _ink),
        ],
      );

  pw.Widget factsGrid(double w, bool compact) {
    if (facts.length == 1) return factCell(facts.first, w, compact);
    final colW = ((w - 18.0) / 2).floorToDouble();
    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < facts.length; i += 2) ...[
          if (i > 0) pw.SizedBox(height: compact ? 9 : 13),
          pw.Row(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              pw.SizedBox(
                  width: colW, child: factCell(facts[i], colW, compact)),
              pw.SizedBox(width: 18),
              if (i + 1 < facts.length)
                pw.SizedBox(
                    width: colW, child: factCell(facts[i + 1], colW, compact)),
            ],
          ),
        ],
      ],
    );
  }

  pw.Widget sideFactsColumn(double w) {
    final valW = math.max(1.0, w - 66.0);
    return pw.Column(
      mainAxisAlignment: pw.MainAxisAlignment.center,
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        for (var i = 0; i < facts.length; i++) ...[
          if (i > 0) pw.SizedBox(height: compactH ? 8 : 13),
          if (compactH && facts[i].label.trim().isNotEmpty)
            pw.Row(children: [
              pw.SizedBox(
                  width: 58,
                  child: c.text(facts[i].label.trim(),
                      size: 11, width: 58, color: _muted)),
              pw.SizedBox(width: 8),
              pw.SizedBox(
                  width: valW,
                  child: c.text(facts[i].value,
                      size: 13, width: valW, color: _ink)),
            ])
          else
            factCell(facts[i], w, compactH),
        ],
      ],
    );
  }

  pw.Widget footer(double w, bool compact) {
    final hasLabels = c.tagGroups.keys.any((label) => label.isNotEmpty);
    final valW = math.max(1.0, w - (hasLabels ? 72.0 : 0.0));
    final valLines = c.tagGroups.length <= 2 || !compact ? 2 : 1;
    final (rows: tagRows, :hidden) = c.fitTags(context, valW, valLines);
    final linkW = math.max(1.0, w - 40.0);
    final srcText = _formatSourceText(sourceName, sourceUrl);
    final srcWidget = srcText.isEmpty
        ? null
        : c.text(srcText,
            size: 11.5,
            width: linkW,
            color: sourceUrl != null ? _accent : _muted,
            bold: sourceUrl != null);
    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        rule(w),
        pw.SizedBox(height: compact ? 10 : 13),
        for (var i = 0; i < tagRows.length; i++) ...[
          if (i > 0) pw.SizedBox(height: compact ? 5 : 6),
          pw.Row(
            crossAxisAlignment: pw.CrossAxisAlignment.start,
            children: [
              if (hasLabels) ...[
                pw.SizedBox(
                  width: 62,
                  child: tagRows[i].label.trim().isEmpty
                      ? pw.SizedBox.shrink()
                      : c.text(tagRows[i].label.trim(),
                          size: 11.5, width: 62, color: _accent, bold: true),
                ),
                pw.SizedBox(width: 10),
              ],
              pw.SizedBox(
                  width: valW,
                  child: c.text(tagRows[i].value,
                      size: 12, width: valW, lines: valLines, color: _ink)),
            ],
          ),
        ],
        if (hidden > 0) ...[
          if (tagRows.isNotEmpty) pw.SizedBox(height: 6),
          c.text('另有 $hidden 项标签未列出（共 ${c.tagCount} 项）',
              size: 11, width: w, color: _muted)
        ],
        if (srcWidget != null) ...[
          if (hasTags) pw.SizedBox(height: compact ? 8 : 10),
          pw.Row(children: [
            pw.SizedBox(
                width: 32,
                child: c.text('来源', size: 11.5, width: 32, color: _muted)),
            pw.SizedBox(width: 8),
            pw.SizedBox(
                width: linkW,
                child: sourceUrl != null
                    ? pw.UrlLink(destination: sourceUrl, child: srcWidget)
                    : srcWidget),
          ]),
        ],
      ],
    );
  }

  pw.Widget infoColumn(double w, {required bool hero, required bool sparse}) {
    final topFlex = hero
        ? (hasFooter || facts.length >= 3 ? 1 : 2)
        : (!hasFooter ? (sparse ? 2 : 1) : 0);
    final bottomFlex =
        hero ? (hasFooter ? 2 : 3) : (hasFooter ? 1 : (sparse ? 3 : 2));
    final titleSize = hero
        ? (compactH ? 34.0 : 38.0)
        : (sparse ? (w >= 360 ? 34.0 : 32.0) : (w >= 420 ? 33.0 : 32.0));
    return pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        if (topFlex > 0) pw.Spacer(flex: topFlex),
        header(w, titleSize, hero && !compactH ? 4 : 3,
            hero ? (compactH ? 15.5 : 16.5) : 15.0, hero ? 42 : 34),
        if (facts.isNotEmpty) ...[
          pw.SizedBox(height: hero ? (compactH ? 18 : 26) : (sparse ? 20 : 16)),
          if (hero || sparse) ...[
            rule(w),
            pw.SizedBox(height: hero && !compactH ? 18 : 14)
          ],
          factsGrid(w, hero ? compactH : !sparse),
        ],
        pw.Spacer(flex: bottomFlex),
        if (hasFooter) footer(w, hero ? compactH : true),
      ],
    );
  }

  late final pw.Widget body;
  if (art == null) {
    final colW = math.min(innerW, 560.0);
    body = pw.Center(
        child: pw.SizedBox(
            width: colW,
            height: innerH,
            child: infoColumn(colW,
                hero: true, sparse: !hasFooter && facts.length <= 2)));
  } else if (isLandscape) {
    final sparse = !hasFooter && facts.length <= 2;
    final gutter = innerW >= 820 ? 32.0 : 26.0;
    final artW = ((innerW - gutter) * (sparse ? 0.50 : 0.43)).floorToDouble();
    final infoW = innerW - gutter - artW;
    body = pw.Row(
      crossAxisAlignment: pw.CrossAxisAlignment.stretch,
      children: [
        artworkBox(art, artW, 14),
        pw.SizedBox(width: gutter),
        pw.SizedBox(
            width: infoW, child: infoColumn(infoW, hero: false, sparse: sparse))
      ],
    );
  } else {
    final sideFacts = facts.length >= 3;
    final sparse = facts.length <= 2 && !hasTags;
    final colW = math.min(196.0, (innerW * 0.36).floorToDouble());
    body = pw.Column(
      crossAxisAlignment: pw.CrossAxisAlignment.start,
      children: [
        header(innerW, compactH ? 32.0 : (sparse ? 36.0 : 34.0),
            compactH ? 2 : 3, compactH ? 14.5 : 15.5, 34),
        pw.SizedBox(height: compactH ? 14 : 20),
        pw.Expanded(
          child: sideFacts
              ? pw.Row(
                  crossAxisAlignment: pw.CrossAxisAlignment.stretch,
                  children: [
                    artworkBox(art, innerW - colW - 20, compactH ? 10 : 14),
                    pw.SizedBox(width: 20),
                    pw.SizedBox(width: colW, child: sideFactsColumn(colW))
                  ],
                )
              : artworkBox(art, innerW, compactH ? 12 : 16),
        ),
        if (!sideFacts && facts.isNotEmpty) ...[
          pw.SizedBox(height: compactH ? 12 : 16),
          if (!hasFooter) ...[rule(innerW), pw.SizedBox(height: 10)],
          factsGrid(innerW, false),
        ],
        if (hasFooter) ...[
          pw.SizedBox(height: compactH ? 12 : 18),
          footer(innerW, compactH)
        ],
      ],
    );
  }

  return pw.ClipRect(
    child: pw.Container(
        width: width,
        height: height,
        color: PdfColors.white,
        padding: pw.EdgeInsets.all(pad),
        child: body),
  );
}

String _formatSourceText(String name, String? url) {
  if (url == null) return name;
  final uri = Uri.tryParse(url);
  final host = uri?.host ?? '';
  final path = (uri?.path ?? '').replaceFirst(RegExp(r'/+$'), '');
  final shortUrl = host.isEmpty ? url : (path.isEmpty ? host : '$host$path');
  if (name.isEmpty) return shortUrl;
  final lower = name.toLowerCase();
  return (lower == host.toLowerCase() ||
          lower == shortUrl.toLowerCase() ||
          lower == url.toLowerCase())
      ? shortUrl
      : '$name · $shortUrl';
}
