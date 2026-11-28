import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:image/image.dart' as img;

part 'native_avif.dart';
part 'native_animation.dart';
part 'native_cbz.dart';
part 'native_unpack.dart';

const _asset = 'package:eh2pdf_core/eh2pdf_pdf';
const _errorCapacity = 1024;

enum PdfImageKind { raster, jpeg, avif, other }

typedef PdfImageHeader = ({
  int bytes,
  ({int width, int height}) size,
  PdfImageKind kind,
});

typedef PdfObjectIds = ({
  int parent,
  int page,
  int image,
  int contents,
  int mask,
  int profile,
});
typedef PdfObjectOffsets = ({
  int image,
  int contents,
  int page,
  int mask,
  int profile,
});
typedef PdfRasterSize = ({int width, int height});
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
  @Uint32()
  external int mask;
  @Uint32()
  external int profile;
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
  @Uint64()
  external int mask;
  @Uint64()
  external int profile;
}

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Size,
    Pointer<_ImageInfo>,
    Pointer<Uint8>,
    Size,
  )
>(assetId: _asset, symbol: 'eh2pdf_pdf_probe_v2')
external int _probe(
  Pointer<Uint8> file,
  int fileLength,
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
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<_PageSpec>,
    Pointer<_Target>,
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Uint32,
    Uint32,
    Uint8,
    Pointer<Uint8>,
    Size,
    Pointer<_Offsets>,
    Pointer<Uint8>,
    Size,
  )
>(assetId: _asset, symbol: 'eh2pdf_pdf_write_page_v3')
external int _writePage(
  Pointer<Uint8> input,
  int inputLength,
  Pointer<Uint8> output,
  int outputLength,
  Pointer<_PageSpec> spec,
  Pointer<_Target> target,
  Pointer<Uint8> key,
  int keyLength,
  Pointer<Uint8> rgba,
  int rgbaLength,
  int width,
  int height,
  int bits,
  Pointer<Uint8> icc,
  int iccLength,
  Pointer<_Offsets> offsets,
  Pointer<Uint8> error,
  int capacity,
);

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<_Target>,
    Pointer<Uint8>,
    Size,
    Uint32,
    Uint32,
    Uint8,
    Pointer<Uint8>,
    Pointer<Uint8>,
    Size,
  )
>(assetId: _asset, symbol: 'eh2pdf_pdf_encode_jpeg')
external int _encodeJpeg(
  Pointer<Uint8> input,
  int inputLength,
  Pointer<Uint8> output,
  int outputLength,
  Pointer<_Target> target,
  Pointer<Uint8> rgba,
  int rgbaLength,
  int width,
  int height,
  int canKeepOriginal,
  Pointer<Uint8> kept,
  Pointer<Uint8> error,
  int capacity,
);

@Native<
  Int32 Function(
    Pointer<Uint8>,
    Size,
    Pointer<Uint8>,
    Size,
    Pointer<Uint64>,
    Pointer<Uint8>,
    Size,
  )
>(assetId: _asset, symbol: 'eh2pdf_pdf_append_fragment_v2')
external int _appendFragment(
  Pointer<Uint8> input,
  int inputLength,
  Pointer<Uint8> output,
  int outputLength,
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

T _withPdfArena<T>(T Function(Arena) action) {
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
  final message = _errorText(error);
  if (status == -2) throw UnsupportedPdfRaster(message);
  throw FormatException(
    message.isEmpty ? 'Invalid native PDF arguments' : message,
  );
}

String _errorText(Pointer<Uint8> error) {
  final bytes = error.asTypedList(_errorCapacity);
  return utf8.decode(
    bytes.takeWhile((b) => b != 0).toList(),
    allowMalformed: true,
  );
}

PdfImageHeader _probeHeader(
  int Function(Arena, Pointer<_ImageInfo>, Pointer<Uint8>) read,
) => _withPdfArena((arena) {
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

(Pointer<Uint8>, int) _nativeBytes(Arena arena, Uint8List bytes) {
  final pointer = arena<Uint8>(bytes.isEmpty ? 1 : bytes.length);
  pointer.asTypedList(bytes.length).setAll(0, bytes);
  return (pointer, bytes.length);
}

PdfImageHeader probePdfImage(String path) => _probeHeader((arena, out, error) {
  final (name, length) = _nativeBytes(arena, utf8.encode(path));
  return _probe(name, length, out, error, _errorCapacity);
});

PdfImageHeader probePdfBytes(Uint8List bytes) =>
    _probeHeader((arena, out, error) {
      final (input, length) = _nativeBytes(arena, bytes);
      return _probeBytes(input, length, out, error, _errorCapacity);
    });

Pointer<_Target> _nativeTarget(
  Arena arena,
  int width,
  int height, {
  int? quality,
}) {
  if (width <= 0 ||
      height <= 0 ||
      width > 10000 ||
      height > 10000 ||
      width * height > 32010000) {
    throw ArgumentError('Invalid PDF raster dimensions');
  }
  final native = arena<_Target>();
  native.ref
    ..width = width
    ..height = height
    ..quality = quality?.clamp(1, 100) ?? 0;
  return native;
}

void _checkRgba(int length, int width, int height, int bits) {
  final bytesPerPixel = bits == 16 ? 8 : 4;
  final pixels = length ~/ bytesPerPixel;
  if (width <= 0 ||
      height <= 0 ||
      (bits != 8 && bits != 16) ||
      length % bytesPerPixel != 0 ||
      pixels ~/ width != height ||
      pixels % width != 0 ||
      width > 0xffffffff ||
      height > 0xffffffff) {
    throw ArgumentError('RGBA dimensions do not match the pixel buffer');
  }
}

bool _encodePdfJpeg(
  Arena arena,
  String output,
  PdfRasterTarget target, {
  String? input,
  bool canKeepOriginal = false,
  (Pointer<Uint8>, int)? rgba,
  int width = 0,
  int height = 0,
}) {
  final source = input == null
      ? (nullptr.cast<Uint8>(), 0)
      : _nativeBytes(arena, utf8.encode(input));
  final dest = _nativeBytes(arena, utf8.encode(output));
  final kept = arena<Uint8>();
  final error = arena<Uint8>(_errorCapacity);
  _check(
    _encodeJpeg(
      source.$1,
      source.$2,
      dest.$1,
      dest.$2,
      _nativeTarget(
        arena,
        target.width,
        target.height,
        quality: target.quality,
      ),
      rgba?.$1 ?? nullptr,
      rgba?.$2 ?? 0,
      width,
      height,
      canKeepOriginal ? 1 : 0,
      kept,
      error,
      _errorCapacity,
    ),
    error,
  );
  return kept.value != 0;
}

String encodePdfJpeg(
  String input,
  String output,
  PdfRasterTarget target, {
  required bool canKeepOriginal,
}) => _withPdfArena((arena) {
  final kept = _encodePdfJpeg(
    arena,
    output,
    target,
    input: input,
    canKeepOriginal: canKeepOriginal,
  );
  return kept ? input : output;
});

void encodePdfPixelsJpeg(
  String output,
  Uint8List rgba,
  int width,
  int height,
  PdfRasterTarget target,
) {
  _checkRgba(rgba.length, width, height, 8);
  _withPdfArena((arena) {
    _encodePdfJpeg(
      arena,
      output,
      target,
      rgba: _nativeBytes(arena, rgba),
      width: width,
      height: height,
    );
  });
}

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
    required String input,
    PdfRasterSize? target,
  }) => _withPdfArena(
    (arena) => _write(arena, output, input: input, target: target),
  );

  PdfObjectOffsets writePixels(
    String output,
    Uint8List rgba,
    int width,
    int height,
    PdfRasterSize target, {
    int bits = 8,
    Uint8List? icc,
  }) {
    _checkRgba(rgba.length, width, height, bits);
    return _withPdfArena(
      (arena) => _write(
        arena,
        output,
        target: target,
        rgba: _nativeBytes(arena, rgba),
        rawWidth: width,
        rawHeight: height,
        bits: bits,
        icc: icc == null ? null : _nativeBytes(arena, icc),
      ),
    );
  }

  PdfObjectOffsets _write(
    Arena arena,
    String output, {
    String? input,
    PdfRasterSize? target,
    (Pointer<Uint8>, int)? rgba,
    int rawWidth = 0,
    int rawHeight = 0,
    int bits = 0,
    (Pointer<Uint8>, int)? icc,
  }) {
    final spec = arena<_PageSpec>();
    spec.ref
      ..width = width
      ..height = height
      ..parent = ids.parent
      ..page = ids.page
      ..image = ids.image
      ..contents = ids.contents
      ..mask = ids.mask
      ..profile = ids.profile
      ..compress = compress;
    final nativeTarget = target == null
        ? nullptr.cast<_Target>()
        : _nativeTarget(arena, target.width, target.height);
    var nativeKey = nullptr.cast<Uint8>();
    if (key case final key?) {
      if (key.length != 32) throw ArgumentError('Invalid PDF file key length');
      nativeKey = arena<Uint8>(32);
      nativeKey.asTypedList(32).setAll(0, key);
    }
    final out = arena<_Offsets>();
    final error = arena<Uint8>(_errorCapacity);
    final source = input == null
        ? (nullptr.cast<Uint8>(), 0)
        : _nativeBytes(arena, utf8.encode(input));
    final dest = _nativeBytes(arena, utf8.encode(output));
    _check(
      _writePage(
        source.$1,
        source.$2,
        dest.$1,
        dest.$2,
        spec,
        nativeTarget,
        nativeKey,
        key?.length ?? 0,
        rgba?.$1 ?? nullptr,
        rgba?.$2 ?? 0,
        rawWidth,
        rawHeight,
        bits,
        icc?.$1 ?? nullptr,
        icc?.$2 ?? 0,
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
      mask: out.ref.mask,
      profile: out.ref.profile,
    );
  }
}

int appendPdfFragment(String input, String output) => _withPdfArena((arena) {
  final source = _nativeBytes(arena, utf8.encode(input));
  final dest = _nativeBytes(arena, utf8.encode(output));
  final base = arena<Uint64>();
  final error = arena<Uint8>(_errorCapacity);
  _check(
    _appendFragment(
      source.$1,
      source.$2,
      dest.$1,
      dest.$2,
      base,
      error,
      _errorCapacity,
    ),
    error,
  );
  return base.value;
});
