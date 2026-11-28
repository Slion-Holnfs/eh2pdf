part of 'native_pdf.dart';

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Uint32,
    Pointer<Uint8>,
    Size,
  )
>(assetId: _asset, symbol: 'eh2pdf_cbz_write')
external int _writeCbz(
  Pointer<Uint8> output,
  int outputLength,
  Pointer<Uint8> entries,
  int entriesLength,
  int count,
  Pointer<Uint8> xml,
  int xmlLength,
  Pointer<Uint8> cancelMarker,
  int markerLength,
  int dosDateTime,
  Pointer<Uint8> error,
  int capacity,
);

void writeNativeCbz(
  String path,
  List<String> inputs,
  List<String> names,
  String? comicInfo,
  String? cancelMarker,
) {
  if (inputs.length != names.length)
    throw ArgumentError('Invalid CBZ page count');
  final fields = StringBuffer();
  for (var i = 0; i < inputs.length; i++) {
    if (inputs[i].contains('\x00') || names[i].contains('\x00')) {
      throw ArgumentError('CBZ paths and entry names cannot contain NUL');
    }
    fields
      ..write(inputs[i])
      ..writeCharCode(0)
      ..write(names[i])
      ..writeCharCode(0);
  }
  final now = DateTime.now();
  final date =
      ((now.year.clamp(1980, 2107) - 1980) << 9) | (now.month << 5) | now.day;
  final time = (now.hour << 11) | (now.minute << 5) | (now.second ~/ 2);
  _withPdfArena((arena) {
    final (dest, destLen) = _nativeBytes(arena, utf8.encode(path));
    final (entries, entriesLen) = _nativeBytes(
      arena,
      utf8.encode(fields.toString()),
    );
    final (xml, xmlLen) = _nativeBytes(arena, utf8.encode(comicInfo ?? ''));
    final (marker, markerLen) = _nativeBytes(
      arena,
      utf8.encode(cancelMarker ?? ''),
    );
    final error = arena<Uint8>(_errorCapacity);
    final status = _writeCbz(
      dest,
      destLen,
      entries,
      entriesLen,
      inputs.length,
      xml,
      xmlLen,
      marker,
      markerLen,
      (date << 16) | time,
      error,
      _errorCapacity,
    );
    if (status != 0) {
      final message = _errorText(error);
      throw FileSystemException(
        message.isEmpty ? 'Invalid native CBZ arguments' : message,
        path,
      );
    }
  });
}
