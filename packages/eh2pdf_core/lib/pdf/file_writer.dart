/// 顺序写入画廊 PDF。图片对象写出后即可释放，页树只需保留页面引用。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/src/pdf/format/stream.dart';
import 'package:pdf/src/pdf/obj/object.dart';
import 'package:pdf/widgets.dart' as pw;

/// pdf 包的 Document.save() 只能返回完整 Uint8List。沿用它的对象编码器、
/// 页面绘制和字体子集逻辑，仅在这里处理文件偏移和标准交叉引用表。
class GalleryPdfWriter {
  GalleryPdfWriter(this.doc, RandomAccessFile file)
      : _stream = _PdfFileStream(file) {
    _stream.putString(
        doc.document.encryption == null ? '%PDF-1.5\n' : '%PDF-2.0\n');
    _stream.putBytes(const [0x25, 0xe2, 0xe3, 0xcf, 0xd3, 0x0a]);
  }

  final pw.Document doc;
  final _PdfFileStream _stream;
  final _offsets = <int, int>{};

  void _write(PdfObject object) {
    _offsets[object.objser] = object.output(_stream);
  }

  PdfImage addImage(Uint8List jpeg, PdfPageFormat format) {
    final pdf = doc.document;
    final page = PdfPage(pdf, pageFormat: format);
    final image = PdfImage.jpeg(pdf, image: jpeg);
    page.getGraphics()
      ..drawBox(PdfRect(0, 0, format.width, format.height))
      ..clipPath()
      ..drawImage(image, 0, 0, format.width, format.height);
    // 先固定页面资源字典中的间接引用，再释放已写出的图片。
    page.prepare();
    for (final object in [image, ...page.contents, page]) {
      if (object.inUse) _write(object);
      pdf.objects.remove(object);
    }
    page.xObjects.clear();
    return image;
  }

  void finish(pw.Page? cover) {
    final pdf = doc.document;
    // 任意调用方提供的封面可引用最终总页数，必须等正文全部注册后再排版。
    cover?.postProcess(doc);
    int? info;
    for (final object in pdf.objects.where((obj) => obj.inUse)) {
      object.prepare();
      if (object is PdfInfo) info = object.objser;
    }
    for (final object in pdf.objects.where((obj) => obj.inUse)) {
      _write(object);
    }
    final start = _stream.offset;
    if (start >= 10000000000) throw StateError('PDF 超出交叉引用表支持的大小');
    final size = pdf.objser;
    final table = StringBuffer('xref\n0 $size\n');
    // 空闲对象按规范构成链表，0 号对象为表头。
    final free = [
      for (var i = 1; i < size; i++)
        if (!_offsets.containsKey(i)) i,
      0
    ];
    var freeIndex = 0;
    for (var i = 0; i < size; i++) {
      final offset = _offsets[i];
      final value = offset ?? free[freeIndex++];
      table.write(value.toString().padLeft(10, '0'));
      table.write(offset != null
          ? ' 00000 n \n'
          : (i == 0 ? ' 65535 f \n' : ' 00000 f \n'));
    }
    final id =
        pdf.documentID.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    table.write('trailer\n<</Size $size /Root ${pdf.catalog.objser} 0 R');
    if (pdf.encryption case final encryption?)
      table.write(' /Encrypt ${encryption.objser} 0 R');
    if (info != null) table.write(' /Info $info 0 R');
    table.write(' /ID [<$id><$id>]>>\nstartxref\n$start\n%%EOF\n');
    _stream.putString(table.toString());
    _stream.flush();
  }
}

/// 合并 PDF 编码器的短写入。大块 JPEG 数据直接写到文件，避免复制整页缓冲。
class _PdfFileStream extends PdfStream {
  _PdfFileStream(this.file);

  final RandomAccessFile file;
  final _buffer = BytesBuilder();
  static const _capacity = 32 * 1024;
  int _written = 0;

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
