import 'dart:convert';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

const _asset = 'package:eh2pdf_core/eh2pdf_pdf';
const _errorCapacity = 1024;

enum PdfImageKind { raster, jpeg, avif, other }

typedef PdfImageHeader = ({
  int bytes,
  ({int width, int height}) size,
  PdfImageKind kind,
});

typedef PdfObjectIds = ({int parent, int page, int image, int contents});
typedef PdfObjectOffsets = ({int image, int contents, int page});
typedef PdfRasterTarget = ({int width, int height, int quality});

final class _ImageInfo extends Struct {
  @Uint64()
  external int bytes;
  @Uint32()
  external int width;
  @Uint32()
  external int height;
  @Uint8()
  external int kind;
}

final class _PageSpec extends Struct {
  @Double()
  external double width;
  @Double()
  external double height;
  @Uint32()
  external int parent;
  @Uint32()
  external int page;
  @Uint32()
  external int image;
  @Uint32()
  external int contents;
  @Bool()
  external bool compress;
}

final class _Target extends Struct {
  @Uint32()
  external int width;
  @Uint32()
  external int height;
  @Uint8()
  external int quality;
}

final class _Offsets extends Struct {
  @Uint64()
  external int image;
  @Uint64()
  external int contents;
  @Uint64()
  external int page;
}

@Native<
  Int32 Function(Pointer<Utf8>, Pointer<_ImageInfo>, Pointer<Uint8>, Size)
>(assetId: _asset, symbol: 'eh2pdf_pdf_probe')
external int _probe(
  Pointer<Utf8> file,
  Pointer<_ImageInfo> out,
  Pointer<Uint8> error,
  int capacity,
);

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Size,
    Pointer<_ImageInfo>,
    Pointer<Uint8>,
    Size,
  )
>(assetId: _asset, symbol: 'eh2pdf_pdf_probe_bytes')
external int _probeBytes(
  Pointer<Uint8> bytes,
  int length,
  Pointer<_ImageInfo> out,
  Pointer<Uint8> error,
  int capacity,
);

@Native<
  Int32 Function(
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<_PageSpec>,
    Pointer<_Target>,
    Pointer<Uint8>,
    Pointer<Uint8>,
    Uint32,
    Uint32,
    Pointer<_Offsets>,
    Pointer<Uint8>,
    Size,
  )
>(assetId: _asset, symbol: 'eh2pdf_pdf_write_page')
external int _writePage(
  Pointer<Utf8> input,
  Pointer<Utf8> output,
  Pointer<_PageSpec> spec,
  Pointer<_Target> target,
  Pointer<Uint8> key,
  Pointer<Uint8> rgba,
  int width,
  int height,
  Pointer<_Offsets> offsets,
  Pointer<Uint8> error,
  int capacity,
);

@Native<
  Int32 Function(
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Uint64>,
    Pointer<Uint8>,
    Size,
  )
>(assetId: _asset, symbol: 'eh2pdf_pdf_append_fragment')
external int _appendFragment(
  Pointer<Utf8> input,
  Pointer<Utf8> output,
  Pointer<Uint64> base,
  Pointer<Uint8> error,
  int capacity,
);

// Isolate.kill can skip finally blocks. Attach a native finalizer to all FFI
// allocations so cancellation releases them even if a worker exits in native code.
final class _PdfArena extends Arena implements Finalizable {
  static final _free = NativeFinalizer(calloc.nativeFree);

  @override
  Pointer<T> allocate<T extends NativeType>(int byteCount, {int? alignment}) {
    final pointer = super.allocate<T>(byteCount, alignment: alignment);
    _free.attach(this, pointer.cast(), detach: this, externalSize: byteCount);
    return pointer;
  }

  void close() {
    _free.detach(this);
    releaseAll();
  }
}

T withPdfArena<T>(T Function(Arena) action) {
  final arena = _PdfArena();
  try {
    return action(arena);
  } finally {
    arena.close();
  }
}

final class UnsupportedPdfRaster extends FormatException {
  const UnsupportedPdfRaster(super.message);
}

void _check(int status, Pointer<Uint8> error) {
  if (status == 0) return;
  final bytes = error.asTypedList(_errorCapacity);
  final message = utf8.decode(
    bytes.takeWhile((b) => b != 0).toList(),
    allowMalformed: true,
  );
  if (status == -2) throw UnsupportedPdfRaster(message);
  throw FormatException(message);
}

PdfImageHeader _probeHeader(
  int Function(Arena, Pointer<_ImageInfo>, Pointer<Uint8>) read,
) => withPdfArena((arena) {
  final out = arena<_ImageInfo>();
  final error = arena<Uint8>(_errorCapacity);
  _check(read(arena, out, error), error);
  final info = out.ref;
  return (
    bytes: info.bytes,
    size: (width: info.width, height: info.height),
    kind: PdfImageKind.values[info.kind],
  );
});

PdfImageHeader probePdfImage(String path) => _probeHeader(
  (arena, out, error) =>
      _probe(path.toNativeUtf8(allocator: arena), out, error, _errorCapacity),
);

PdfImageHeader probePdfBytes(Uint8List bytes) =>
    _probeHeader((arena, out, error) {
      final input = arena<Uint8>(bytes.length);
      input.asTypedList(bytes.length).setAll(0, bytes);
      return _probeBytes(input, bytes.length, out, error, _errorCapacity);
    });

class PdfImageObject {
  const PdfImageObject(
    this.ids,
    this.width,
    this.height,
    this.compress,
    this.key,
  );

  final PdfObjectIds ids;
  final double width;
  final double height;
  final bool compress;
  final Uint8List? key;

  PdfObjectOffsets write(
    String output, {
    String? input,
    PdfRasterTarget? target,
    Pointer<Uint8>? rgba,
    int rawWidth = 0,
    int rawHeight = 0,
  }) => withPdfArena((arena) {
    final spec = arena<_PageSpec>();
    spec.ref
      ..width = width
      ..height = height
      ..parent = ids.parent
      ..page = ids.page
      ..image = ids.image
      ..contents = ids.contents
      ..compress = compress;
    final nativeTarget = target == null
        ? nullptr.cast<_Target>()
        : arena<_Target>();
    if (target != null) {
      nativeTarget.ref
        ..width = target.width
        ..height = target.height
        ..quality = target.quality.clamp(1, 100);
    }
    var nativeKey = nullptr.cast<Uint8>();
    if (key case final key?) {
      if (key.length != 32) throw ArgumentError('Invalid PDF file key length');
      nativeKey = arena<Uint8>(32);
      nativeKey.asTypedList(32).setAll(0, key);
    }
    final out = arena<_Offsets>();
    final error = arena<Uint8>(_errorCapacity);
    _check(
      _writePage(
        input?.toNativeUtf8(allocator: arena) ?? nullptr,
        output.toNativeUtf8(allocator: arena),
        spec,
        nativeTarget,
        nativeKey,
        rgba ?? nullptr,
        rawWidth,
        rawHeight,
        out,
        error,
        _errorCapacity,
      ),
      error,
    );
    return (
      image: out.ref.image,
      contents: out.ref.contents,
      page: out.ref.page,
    );
  });
}

int appendPdfFragment(String input, String output) => withPdfArena((arena) {
  final base = arena<Uint64>();
  final error = arena<Uint8>(_errorCapacity);
  _check(
    _appendFragment(
      input.toNativeUtf8(allocator: arena),
      output.toNativeUtf8(allocator: arena),
      base,
      error,
      _errorCapacity,
    ),
    error,
  );
  return base.value;
});
