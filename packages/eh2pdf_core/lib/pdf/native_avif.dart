part of 'native_pdf.dart';

const _avifAsset = 'package:eh2pdf_core/eh2pdf_avif';

final class _AvifPage extends Struct {
  @Uint32()
  external int width;
  @Uint32()
  external int height;
  @Size()
  external int length;
  external Pointer<Uint8> pixels;
  @Uint32()
  external int bits;
  external Pointer<Uint8> icc;
  @Size()
  external int iccLength;
}

enum _AvifDecode { probe, rgba8, nativeDepth }

@Native<Int Function(Pointer<Uint8>, Size, Pointer<_AvifPage>, Int)>(
  assetId: _avifAsset,
  symbol: 'eh2pdf_avif_page_v3',
)
external int _avifPage(
  Pointer<Uint8> bytes,
  int size,
  Pointer<_AvifPage> output,
  int decode,
);

@Native<Pointer<_AvifPage> Function()>(
  assetId: _avifAsset,
  symbol: 'eh2pdf_avif_output_new_v3',
  isLeaf: true,
)
external Pointer<_AvifPage> _newAvifOutput();

@Native<Void Function(Pointer<Void>)>(
  assetId: _avifAsset,
  symbol: 'eh2pdf_avif_output_free_v3',
)
external void _freeAvifOutput(Pointer<Void> output);

final class _AvifOutput implements Finalizable {
  _AvifOutput() : slot = _newAvifOutput() {
    if (slot == nullptr) throw OutOfMemoryError();
    _finalizer.attach(this, slot.cast(), detach: this);
  }
  final Pointer<_AvifPage> slot;
  static final _finalizer = NativeFinalizer(
    Native.addressOf<NativeFunction<Void Function(Pointer<Void>)>>(
      _freeAvifOutput,
    ),
  );

  void close() {
    _finalizer.detach(this);
    _freeAvifOutput(slot.cast());
  }
}

// Consumers copy the image into Dart or synchronously encode the native
// allocation. Its pixel address cannot leave this library.
T _withAvifPage<T>(
  Uint8List bytes,
  _AvifDecode mode,
  T Function(Arena, _AvifPage) consume,
) => _withPdfArena((arena) {
  final (input, size) = _nativeBytes(arena, bytes);
  final owner = mode == _AvifDecode.probe ? null : _AvifOutput();
  try {
    final output = owner?.slot ?? arena<_AvifPage>();
    final result = _avifPage(input, size, output, mode.index);
    if (result != 0) {
      throw FormatException('AVIF decoding failed (libavif $result)');
    }
    return consume(arena, output.ref);
  } finally {
    owner?.close();
  }
});

PdfObjectOffsets writeAvifPdfPage(
  Uint8List bytes,
  PdfImageObject page,
  String fragment,
  PdfRasterSize target,
) => _withAvifPage(
  bytes,
  _AvifDecode.nativeDepth,
  (arena, image) => page._write(
    arena,
    fragment,
    target: target,
    rgba: (image.pixels, image.length),
    rawWidth: image.width,
    rawHeight: image.height,
    bits: image.bits,
    icc: (image.icc, image.iccLength),
  ),
);

void encodeAvifPdfJpeg(
  Uint8List bytes,
  String output,
  PdfRasterTarget target,
) => _withAvifPage(bytes, _AvifDecode.rgba8, (arena, image) {
  _encodePdfJpeg(
    arena,
    output,
    target,
    rgba: (image.pixels, image.length),
    width: image.width,
    height: image.height,
  );
});

({int width, int height, img.Image? image}) readAvifPage(
  Uint8List bytes, {
  bool decode = false,
  bool preserveDepth = false,
}) => _withAvifPage(
  bytes,
  decode
      ? (preserveDepth ? _AvifDecode.nativeDepth : _AvifDecode.rgba8)
      : _AvifDecode.probe,
  (_, image) => (
    width: image.width,
    height: image.height,
    image: decode
        ? img.Image.fromBytes(
            width: image.width,
            height: image.height,
            format: image.bits == 16 ? img.Format.uint16 : img.Format.uint8,
            bytes: image.pixels.asTypedList(image.length).buffer,
            numChannels: 4,
            order: img.ChannelOrder.rgba,
          )
        : null,
  ),
);
