/// 顺序写入画廊 PDF。图片对象写出后即可释放，页树只需保留页面引用。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/src/pdf/format/stream.dart';
import 'package:pdf/widgets.dart' as pw;

import 'native_pdf.dart';

/// Rust writes the raster page objects. Keep their references in the same
/// document that lays out the cover so links, page counts and fonts work as
/// they do for any other caller-provided pw.Page.
class GalleryPdfWriter {
  GalleryPdfWriter(this.doc, this.output) {
    final version = doc.document.encryption == null ? '%PDF-1.5' : '%PDF-2.0';
    output.writeAsBytesSync([
      ...version.codeUnits,
      10,
      0x25,
      0xe2,
      0xe3,
      0xcf,
      0xd3,
      10,
    ]);
  }

  final pw.Document doc;
  final File output;
  final _offsets = <int, int>{};

  PdfObjectIds reservePage({required bool losslessRaster}) {
    final pdf = doc.document;
    return (
      parent: pdf.pdfPageList.objser,
      page: pdf.genSerial(),
      image: pdf.genSerial(),
      contents: pdf.genSerial(),
      mask: losslessRaster ? pdf.genSerial() : 0,
      profile: losslessRaster ? pdf.genSerial() : 0,
    );
  }

  void addPage(
    PdfObjectIds ids,
    PdfPageFormat format,
    PdfObjectOffsets offsets,
    int base,
  ) {
    final pdf = doc.document;
    final page = PdfPage(pdf, pageFormat: format, objser: ids.page);
    pdf.objects.remove(page);
    _offsets[ids.page] = base + offsets.page;
    _offsets[ids.image] = base + offsets.image;
    _offsets[ids.contents] = base + offsets.contents;
    if (offsets.mask != 0) _offsets[ids.mask] = base + offsets.mask;
    if (offsets.profile != 0) _offsets[ids.profile] = base + offsets.profile;
  }

  void finish(pw.Page? cover) {
    final file = output.openSync(mode: FileMode.append);
    try {
      _finish(cover, _PdfFileStream(file));
      file.flushSync();
    } finally {
      file.closeSync();
    }
  }

  void _finish(pw.Page? cover, _PdfFileStream stream) {
    final pdf = doc.document;
    // 任意调用方提供的封面可引用最终总页数，必须等正文全部注册后再排版。
    cover?.postProcess(doc);
    int? info;
    for (final object in pdf.objects.where((obj) => obj.inUse)) {
      object.prepare();
      if (object is PdfInfo) info = object.objser;
    }
    for (final object in pdf.objects.where((obj) => obj.inUse)) {
      _offsets[object.objser] = object.output(stream);
    }
    final start = stream.offset;
    if (start >= 10000000000) throw StateError('PDF 超出交叉引用表支持的大小');
    final size = pdf.objser;
    final table = StringBuffer('xref\n0 $size\n');
    // 空闲对象按规范构成链表，0 号对象为表头。
    final free = [
      for (var i = 1; i < size; i++)
        if (!_offsets.containsKey(i)) i,
      0,
    ];
    var freeIndex = 0;
    for (var i = 0; i < size; i++) {
      final offset = _offsets[i];
      final value = offset ?? free[freeIndex++];
      table.write(value.toString().padLeft(10, '0'));
      table.write(
        offset != null
            ? ' 00000 n \n'
            : (i == 0 ? ' 65535 f \n' : ' 00000 f \n'),
      );
    }
    final id = pdf.documentID
        .map((b) => b.toRadixString(16).padLeft(2, '0'))
        .join();
    table.write('trailer\n<</Size $size /Root ${pdf.catalog.objser} 0 R');
    if (pdf.encryption case final encryption?)
      table.write(' /Encrypt ${encryption.objser} 0 R');
    if (info != null) table.write(' /Info $info 0 R');
    table.write(' /ID [<$id><$id>]>>\nstartxref\n$start\n%%EOF\n');
    stream.putString(table.toString());
    stream.flush();
  }
}

/// 合并 PDF 编码器的短写入。大块 JPEG 数据直接写到文件，避免复制整页缓冲。
class _PdfFileStream extends PdfStream {
  _PdfFileStream(this.file) : _written = file.positionSync();

  final RandomAccessFile file;
  final _buffer = BytesBuilder();
  static const _capacity = 32 * 1024;
  int _written;

  @override
  int get offset => _written + _buffer.length;

  @override
  void putByte(int value) {
    _buffer.addByte(value);
    if (_buffer.length >= _capacity) flush();
  }

  @override
  void putBytes(List<int> bytes) {
    if (bytes.length >= _capacity) {
      flush();
      file.writeFromSync(bytes);
      _written += bytes.length;
    } else {
      _buffer.add(bytes);
      if (_buffer.length >= _capacity) flush();
    }
  }

  void flush() {
    if (_buffer.isEmpty) return;
    final bytes = _buffer.takeBytes();
    file.writeFromSync(bytes);
    _written += bytes.length;
  }
}
