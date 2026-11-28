import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

@Native<Uint32 Function(Uint32, Pointer<Uint8>, Size)>(
  assetId: 'package:eh2pdf_core/eh2pdf_pdf',
  symbol: 'eh2pdf_crc32',
  isLeaf: true,
)
external int _crc32(int previous, Pointer<Uint8> data, int size);

/// Extend [previous] with [bytes] in bounded leaf calls. The VM can move the
/// underlying buffer between calls and the native engine never retains it.
int archiveCrc32(Uint8List bytes, [int previous = 0]) {
  var crc = previous;
  for (var start = 0; start < bytes.length;) {
    final end = math.min(start + 64 * 1024, bytes.length);
    final chunk = Uint8List.sublistView(bytes, start, end);
    crc = _crc32(crc, chunk.address, chunk.length);
    start = end;
  }
  return crc;
}
