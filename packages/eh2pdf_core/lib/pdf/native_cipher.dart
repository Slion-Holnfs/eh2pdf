import 'dart:ffi';
import 'dart:math' as math;
import 'dart:typed_data';

final class _R6Input extends Struct {
  @Uint8()
  external int passwordLength;
  @Uint8()
  external int userLength;
  @Array(127)
  external Array<Uint8> password;
  @Array(8)
  external Array<Uint8> salt;
  @Array(48)
  external Array<Uint8> user;
}

final class _R6Digest extends Struct {
  @Uint8()
  external int valid;
  @Array(32)
  external Array<Uint8> bytes;
}

@Native<_R6Digest Function(_R6Input)>(
  assetId: 'package:eh2pdf_core/eh2pdf_pdf',
  symbol: 'eh2pdf_password_hash_r6_v1',
)
external _R6Digest _passwordHash(_R6Input input);

/// Pass fixed-size copies by value, so the adaptive hash rounds run without
/// pinning Dart memory or holding a native allocation on behalf of the isolate.
Uint8List derivePdfPasswordHash(
  Uint8List password,
  Uint8List salt,
  Uint8List userValue,
) {
  if (password.isEmpty ||
      password.length > 127 ||
      salt.length != 8 ||
      (userValue.isNotEmpty && userValue.length != 48)) {
    throw ArgumentError('Invalid PDF password hash parameters');
  }
  final storage = Uint8List(sizeOf<_R6Input>());
  final input = Struct.create<_R6Input>(storage);
  try {
    input.passwordLength = password.length;
    input.userLength = userValue.length;
    input.password.elements.setRange(0, password.length, password);
    input.salt.elements.setAll(0, salt);
    input.user.elements.setRange(0, userValue.length, userValue);
    final result = _passwordHash(input);
    if (result.valid != 1) throw StateError('PDF password hashing failed');
    return result.bytes.elements;
  } finally {
    storage.fillRange(0, storage.length, 0);
  }
}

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
