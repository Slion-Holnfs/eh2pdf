part of 'native_pdf.dart';

@Native<
  Int32 Function(Pointer<Uint8>, Size, Pointer<Uint8>, Pointer<Uint8>, Size)
>(assetId: _asset, symbol: 'eh2pdf_archive_animation')
external int _archiveAnimation(
  Pointer<Uint8> input,
  int size,
  Pointer<Uint8> kind,
  Pointer<Uint8> error,
  int capacity,
);

String? animatedArchiveExtension(String path) => _withPdfArena((arena) {
  final (input, size) = _nativeBytes(arena, utf8.encode(path));
  final kind = arena<Uint8>();
  final error = arena<Uint8>(_errorCapacity);
  _check(_archiveAnimation(input, size, kind, error, _errorCapacity), error);
  return const [
    null,
    '.gif',
    '.png',
    '.webp',
    '.avif',
    '.heic',
    '.tiff',
  ][kind.value];
});
