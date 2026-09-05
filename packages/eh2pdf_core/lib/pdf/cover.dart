/// 封面页：标题、链接、元信息与汉化标签。页面尺寸由调用方对齐首图。
library;

import 'package:pdf/pdf.dart';
import 'package:pdf/widgets.dart' as pw;

import '../models.dart';
import '../tags/db.dart';
import '../tags/translate.dart';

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

/// 以 A4 短边为排版基准，随首图页面尺寸等比缩放封面字号与间距。
/// 下限避免极小/异常图片不可读，上限避免病态尺寸生成过大的字体对象。
double coverTypographyScale(PdfPageFormat pageFormat) {
  final shortEdge = pageFormat.width < pageFormat.height
      ? pageFormat.width
      : pageFormat.height;
  return (shortEdge / PdfPageFormat.a4.width).clamp(0.65, 12.0).toDouble();
}

/// 净化文本:剔除 Helvetica(WinAnsi)与常见 CJK 字体都不覆盖的字符
/// (emoji、生僻文字等),替换为 '?',避免 pw.Text 静默丢弃造成"缺字/乱码"。
String _sanitize(String input) {
  const extraWinAnsi = {
    0x2013,
    0x2014,
    0x2018,
    0x2019,
    0x201C,
    0x201D,
    0x2020,
    0x2021,
    0x2022,
    0x2026,
    0x2030,
    0x2039,
    0x203A,
    0x20AC,
    0x2122,
  };

  bool supported(int r) {
    if (r == 0x0A || r == 0x09) return true; // 换行/制表
    if (r >= 0x20 && r <= 0x7E) return true; // ASCII
    if (r >= 0xA0 &&
        r <= 0xFF &&
        r != 0x81 &&
        r != 0x8D &&
        r != 0x8F &&
        r != 0x90 &&
        r != 0x9D) {
      return true; // Latin-1(cp1252 可映射部分)
    }
    if (extraWinAnsi.contains(r)) return true;
    if (r >= 0x3000 && r <= 0x30FF) return true; // CJK 标点 + 假名
    if (r >= 0x31F0 && r <= 0x31FF) return true; // 片假名扩展
    if (r >= 0x3400 && r <= 0x4DBF) return true; // CJK Ext A
    if (r >= 0x4E00 && r <= 0x9FFF) return true; // CJK 基本
    if (r >= 0xF900 && r <= 0xFAFF) return true; // CJK 兼容
    if (r >= 0xFF00 && r <= 0xFFEF) return true; // 全角形式
    if (r >= 0x2E80 && r <= 0x2FDF) return true; // 部首
    if (r >= 0x1100 && r <= 0x11FF) return true; // 谚文字母
    if (r >= 0x3130 && r <= 0x318F) return true; // 谚文兼容
    if (r >= 0xAC00 && r <= 0xD7AF) return true; // 谚文音节
    return false;
  }

  final out = StringBuffer();
  for (final r in input.runes) {
    out.writeCharCode(supported(r) ? r : 0x3F); // '?'
  }
  return out.toString();
}

class CoverBuilder {
  const CoverBuilder._();

  /// 构建封面页。[font] 需支持 CJK;[tagDb] 为空时标签显示原文。
  static pw.Page buildPage({
    required GalleryMeta meta,
    required pw.Font font,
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
          pw.Text(_sanitize(meta.title), style: style(scaled(20))),
          pw.SizedBox(height: scaled(6)),
          pw.Text(
            meta.galleryUrl,
            style: style(scaled(9), color: PdfColors.grey700),
          ),
          pw.SizedBox(height: scaled(10)),
          pw.Divider(),
          for (final line in metaLines) ...[
            pw.SizedBox(height: scaled(2)),
            pw.Text(line, style: style(scaled(9.5))),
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
            pw.Text(line, style: style(scaled(8.5))),
          ],
        ],
      ),
    );
  }
}
