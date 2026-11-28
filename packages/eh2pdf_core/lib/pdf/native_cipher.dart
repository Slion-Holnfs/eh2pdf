import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

@Native<
  Int Function(Pointer<Uint8>, Size, Pointer<Uint8>, Size, Pointer<Uint8>, Size)
>(
  assetId: 'package:eh2pdf_core/eh2pdf_pdf',
  symbol: 'eh2pdf_encrypt_cbc_v2',
  isLeaf: true,
)
external int _encryptCbc(
  Pointer<Uint8> key,
  int keyLength,
  Pointer<Uint8> iv,
  int ivLength,
  Pointer<Uint8> data,
  int length,
);

/// The caller owns the output and supplies three non-overlapping ranges.
/// Limit each pinned leaf call so even software AES on a phone yields the VM
/// a safepoint between chunks. CBC continues from the last ciphertext block.
void encryptPdfBlocks(Uint8List key, Uint8List iv, Uint8List data) {
  if (iv.length != 16 ||
      data.length % 16 != 0 ||
      (key.length != 16 && key.length != 32)) {
    throw ArgumentError('Invalid PDF AES parameters');
  }
  for (var start = 0; start < data.length;) {
    final end = math.min(start + 64 * 1024, data.length);
    final chunk = Uint8List.sublistView(data, start, end);
    if (_encryptCbc(
          key.address,
          key.length,
          iv.address,
          iv.length,
          chunk.address,
          chunk.length,
        ) !=
        0) {
      throw StateError('PDF AES encryption failed');
    }
    iv = Uint8List.sublistView(data, end - 16, end);
    start = end;
  }
}
