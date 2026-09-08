/// 封面页：标题、链接、元信息与汉化标签。页面尺寸由调用方决定。
library;

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../models.dart';
import '../tags/db.dart';
import '../tags/translate.dart';
import 'emoji.dart';

String humanReadableSize(int bytes) {
  if (bytes < 1024) return '$bytes B';
  if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
  if (bytes < 1024 * 1024 * 1024) {
    return '${(bytes / 1024 / 1024).toStringAsFixed(1)} MB';
  }
  return '${(bytes / 1024 / 1024 / 1024).toStringAsFixed(2)} GB';
}

String _formatDate(int? epochSeconds) {
  if (epochSeconds == null || epochSeconds <= 0) return '-';
  final dt =
      DateTime.fromMillisecondsSinceEpoch(epochSeconds * 1000, isUtc: true)
          .toLocal();
  String two(int v) => v.toString().padLeft(2, '0');
  return '${dt.year}-${two(dt.month)}-${two(dt.day)}';
}

/// 以 A4 短边为排版基准，随目标页面尺寸等比缩放封面字号与间距。
/// 下限避免极小/异常图片不可读，上限避免病态尺寸生成过大的字体对象。
double coverTypographyScale(PdfPageFormat pageFormat) {
  final shortEdge = pageFormat.width < pageFormat.height
      ? pageFormat.width
      : pageFormat.height;
  return (shortEdge / PdfPageFormat.a4.width).clamp(0.65, 12.0).toDouble();
}

/// 保留 Unicode（包括补充平面 emoji），仅移除不可打印的控制字符。
String _sanitize(String input) {
  return input.replaceAll(RegExp(r'[\x00-\x08\x0B-\x1F\x7F-\x9F]'), '');
}

class CoverBuilder {
  const CoverBuilder._();

  /// 构建封面页。[font] 需支持 CJK;[tagDb] 为空时标签显示原文。
  static pw.Page buildPage({
    required GalleryMeta meta,
    required pw.Font font,
    CoverEmojiFont? emojiFont,
    TagDb? tagDb,
    PdfPageFormat pageFormat = PdfPageFormat.a4,
  }) {
    final scale = coverTypographyScale(pageFormat);
    double scaled(double value) => value * scale;
    // 关键:CJK 回退字体(如 DroidSansFallback)通常不含拉丁字形,
    // pw.Text 遇到不支持的字符会静默丢弃 → 必须提供 fontFallback。
    // 拉丁/ASCII 由内建 Helvetica 兜底,CJK 仍走 [font]。
    final style = (double size, {PdfColor? color}) => pw.TextStyle(
          font: font,
          fontFallback: [pw.Font.helvetica()],
          fontSize: size,
          color: color ?? PdfColors.black,
        );

    pw.Widget text(String value, {required pw.TextStyle style}) =>
        emojiFont == null
            ? pw.Text(value, style: style)
            : pw.RichText(
                text: pw.TextSpan(
                  style: style,
                  children: emojiFont.spans(value, style),
                ),
              );

    final metaLines = <String>[
      if (meta.uploader != null && meta.uploader!.isNotEmpty)
        '上传者: ${_sanitize(meta.uploader!)}',
      '发布时间: ${_formatDate(meta.posted)}',
      if (meta.filecount != null) '页数: ${meta.filecount}',
      if (meta.filesize != null) '体积: ${humanReadableSize(meta.filesize!)}',
      if (meta.rating != null) '评分: ${meta.rating}',
      if (meta.category != null) '分类: ${_sanitize(meta.category!)}',
    ];

    final tagLines = <String>[];
    if (tagDb != null && meta.tags.isNotEmpty) {
      for (final (_, items) in groupByNamespace(meta.tags, tagDb)) {
        final nsZh = items.first.nsZh;
        final label = items.first.ns.isEmpty ? '(无命名空间)' : nsZh;
        final joined = items.map((t) => _sanitize(t.tagZh)).join(', ');
        tagLines.add('${_sanitize(label)}: $joined');
      }
    } else if (meta.tags.isNotEmpty) {
      tagLines.add(_sanitize(meta.tags.join(', ')));
    }

    return pw.Page(
      pageFormat: pageFormat,
      margin: pw.EdgeInsets.all(
        (pageFormat.width < pageFormat.height
                ? pageFormat.width
                : pageFormat.height) *
            0.06,
      ),
      build: (ctx) => pw.Column(
        crossAxisAlignment: pw.CrossAxisAlignment.start,
        children: [
          text(_sanitize(meta.title), style: style(scaled(20))),
          pw.SizedBox(height: scaled(6)),
          pw.Text(
            meta.galleryUrl,
            style: style(scaled(9), color: PdfColors.grey700),
          ),
          pw.SizedBox(height: scaled(10)),
          pw.Divider(),
          for (final line in metaLines) ...[
            pw.SizedBox(height: scaled(2)),
            text(line, style: style(scaled(9.5))),
          ],
          pw.SizedBox(height: scaled(10)),
          pw.Divider(),
          pw.SizedBox(height: scaled(6)),
          pw.Text(
            '标签 (${meta.tags.length})',
            style: style(scaled(11)),
          ),
          pw.SizedBox(height: scaled(4)),
          for (final line in tagLines) ...[
            pw.SizedBox(height: scaled(2)),
            text(line, style: style(scaled(8.5))),
          ],
        ],
      ),
    );
  }
}
