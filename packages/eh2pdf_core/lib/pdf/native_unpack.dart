part of 'native_pdf.dart';

@Native<Int32 Function(Pointer<Uint8>, Size, Uint8, Pointer<Uint8>, Size)>(
  assetId: _asset,
  symbol: 'eh2pdf_zip_validate',
)
external int _zipValidate(
  Pointer<Uint8> input,
  int inputLength,
  int isPath,
  Pointer<Uint8> error,
  int capacity,
);

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Size,
    Uint8,
    Pointer<Uint8>,
    Size,
    Int64,
    Int64,
    Uint64,
    Pointer<Uint8>,
    Size,
    Pointer<Size>,
    Pointer<Uint8>,
    Size,
  )
>(assetId: _asset, symbol: 'eh2pdf_zip_extract')
external int _zipExtract(
  Pointer<Uint8> input,
  int inputLength,
  int flags,
  Pointer<Uint8> staging,
  int stagingLength,
  int galleryId,
  int expected,
  int limit,
  Pointer<Uint8> marker,
  int markerLength,
  Pointer<Size> count,
  Pointer<Uint8> error,
  int capacity,
);

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Size,
    Uint8,
    Pointer<Uint8>,
    Size,
    Uint64,
    Pointer<Uint8>,
    Size,
  )
>(assetId: _asset, symbol: 'eh2pdf_gzip_extract')
external int _gzipExtract(
  Pointer<Uint8> input,
  int inputLength,
  int isPath,
  Pointer<Uint8> output,
  int outputLength,
  int limit,
  Pointer<Uint8> error,
  int capacity,
);

void _checkArchive(int status, Pointer<Uint8> error) {
  if (status == 0) return;
  final message = _errorText(error);
  throw StateError(message.isEmpty ? 'Invalid archive arguments' : message);
}

// A file input passes only its UTF-8 path across the ABI. In-memory inputs
// are owned by the arena for the duration of these non-leaf calls.
void validateNativeZip(Uint8List source, {required bool isPath}) {
  _withPdfArena((arena) {
    final (data, size) = _nativeBytes(arena, source);
    final error = arena<Uint8>(_errorCapacity);
    _checkArchive(
      _zipValidate(data, size, isPath ? 1 : 0, error, _errorCapacity),
      error,
    );
  });
}

int extractNativeZip(
  Uint8List source, {
  required bool isPath,
  required String staging,
  required int maxTotalBytes,
  int? galleryId,
  int? expectCount,
  String? cancelMarker,
}) {
  if (maxTotalBytes < 0) throw StateError('Invalid ZIP size limit');
  return _withPdfArena((arena) {
    final (data, size) = _nativeBytes(arena, source);
    final (dir, dirSize) = _nativeBytes(arena, utf8.encode(staging));
    final (marker, markerSize) = _nativeBytes(
      arena,
      utf8.encode(cancelMarker ?? ''),
    );
    final count = arena<Size>();
    final error = arena<Uint8>(_errorCapacity);
    final flags =
        (isPath ? 1 : 0) |
        (galleryId == null ? 0 : 2) |
        (expectCount == null ? 0 : 4);
    _checkArchive(
      _zipExtract(
        data,
        size,
        flags,
        dir,
        dirSize,
        galleryId ?? 0,
        expectCount ?? 0,
        maxTotalBytes,
        marker,
        markerSize,
        count,
        error,
        _errorCapacity,
      ),
      error,
    );
    return count.value;
  });
}

void extractNativeGzip(
  Uint8List source, {
  required bool isPath,
  required String stagedOutput,
  required int maxTotalBytes,
}) {
  if (maxTotalBytes < 0) throw StateError('Invalid gzip size limit');
  _withPdfArena((arena) {
    final (data, size) = _nativeBytes(arena, source);
    final (dest, destSize) = _nativeBytes(arena, utf8.encode(stagedOutput));
    final error = arena<Uint8>(_errorCapacity);
    _checkArchive(
      _gzipExtract(
        data,
        size,
        isPath ? 1 : 0,
        dest,
        destSize,
        maxTotalBytes,
        error,
        _errorCapacity,
      ),
      error,
    );
  });
}
