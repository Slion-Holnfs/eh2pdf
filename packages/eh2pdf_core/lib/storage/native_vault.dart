part of 'credential_vault.dart';

const _vaultAsset = 'package:eh2pdf_core/eh2pdf_pdf';

@Native<Pointer<Void> Function(Size)>(
  assetId: _vaultAsset,
  symbol: 'eh2pdf_vault_new_v1',
)
external Pointer<Void> _allocateVault(int size);

@Native<Pointer<Uint8> Function(Pointer<Void>, Size)>(
  assetId: _vaultAsset,
  symbol: 'eh2pdf_vault_bytes_v1',
  isLeaf: true,
)
external Pointer<Uint8> _vaultBytes(Pointer<Void> buffer, int expectedSize);

@Native<Int32 Function(Pointer<Void>, Size, Uint8)>(
  assetId: _vaultAsset,
  symbol: 'eh2pdf_vault_crypt_v1',
)
external int _applyVault(Pointer<Void> buffer, int aadLength, int encrypt);

@Native<Void Function(Pointer<Void>)>(
  assetId: _vaultAsset,
  symbol: 'eh2pdf_vault_free_v1',
)
external void _releaseVault(Pointer<Void> buffer);

final class _VaultBuffer implements Finalizable {
  _VaultBuffer(int size) : handle = _allocateVault(size) {
    if (handle == nullptr) throw OutOfMemoryError();
    _free.attach(this, handle, detach: this, externalSize: size);
  }

  final Pointer<Void> handle;
  static final _free = NativeFinalizer(
    Native.addressOf<NativeFunction<Void Function(Pointer<Void>)>>(
      _releaseVault,
    ),
  );

  Uint8List view(int size) {
    final pointer = _vaultBytes(handle, size);
    if (pointer == nullptr) throw StateError('Invalid vault buffer');
    return pointer.asTypedList(size);
  }

  void close() {
    _free.detach(this);
    _releaseVault(handle);
  }
}

// The native buffer is key | AAD | nonce | payload | tag. The two callers
// synchronously encode the sealed envelope or copy authenticated plaintext
// before close erases the entire allocation.
T _withVaultRecord<T>(
  Uint8List key,
  String label,
  Uint8List nonce,
  Uint8List input, {
  required bool encrypt,
  required T Function(Uint8List) consume,
}) {
  const tagLength = 16;
  if (key.length != 32 ||
      nonce.length != 12 ||
      (!encrypt && input.length < tagLength)) {
    throw const FormatException('Invalid vault record length');
  }
  final aad = utf8.encode('org.slion.eh2pdf/v1/$label');
  final envelopeStart = key.length + aad.length;
  final payloadStart = envelopeStart + nonce.length;
  final size = payloadStart + input.length + (encrypt ? tagLength : 0);
  final buffer = _VaultBuffer(size);
  try {
    // The native operation takes ownership of this buffer while it runs.
    // Reacquire its output only after a successful return.
    buffer.view(size)
      ..setAll(0, key)
      ..setAll(key.length, aad)
      ..setAll(envelopeStart, nonce)
      ..setAll(payloadStart, input);
    if (_applyVault(buffer.handle, aad.length, encrypt ? 1 : 0) != 0) {
      throw const FormatException('Vault authentication failed');
    }
    final bytes = buffer.view(size);
    return consume(
      encrypt
          ? Uint8List.sublistView(bytes, envelopeStart)
          : Uint8List.sublistView(bytes, payloadStart, size - tagLength),
    );
  } finally {
    buffer.close();
  }
}
