import 'dart:ffi';
import 'dart:typed_data';

import 'package:image/image.dart' as img;

import 'native_pdf.dart';

const _asset = 'package:eh2pdf_core/eh2pdf_avif';

@Native<
  Int Function(Pointer<Uint8>, Size, Pointer<Uint32>, Pointer<Pointer<Uint8>>)
>(assetId: _asset, symbol: 'eh2pdf_avif_page')
external int _page(
  Pointer<Uint8> bytes,
  int size,
  Pointer<Uint32> dimensions,
  Pointer<Pointer<Uint8>> pixels,
);

@Native<Void Function(Pointer<Void>)>(
  assetId: _asset,
  symbol: 'eh2pdf_avif_free',
)
external void _release(Pointer<Void> pixels);

final class _AvifPixels implements Finalizable {
  _AvifPixels(this.pointer, int size) {
    _finalizer.attach(this, pointer.cast(), detach: this, externalSize: size);
  }
  final Pointer<Uint8> pointer;
  static final _finalizer = NativeFinalizer(
    Native.addressOf<NativeFunction<Void Function(Pointer<Void>)>>(_release),
  );

  void close() {
    _finalizer.detach(this);
    _release(pointer.cast());
  }
}

T withAvifPage<T>(
  Uint8List bytes,
  bool decode,
  T Function(int, int, Pointer<Uint8>) consume,
) => withPdfArena((arena) {
  final input = arena<Uint8>(bytes.length);
  input.asTypedList(bytes.length).setAll(0, bytes);
  final dimensions = arena<Uint32>(2);
  final output = decode
      ? arena<Pointer<Uint8>>()
      : nullptr.cast<Pointer<Uint8>>();
  final result = _page(input, bytes.length, dimensions, output);
  if (result != 0)
    throw FormatException('AVIF decoding failed (libavif $result)');
  final width = dimensions[0], height = dimensions[1];
  if (!decode) return consume(width, height, nullptr);
  final pixels = _AvifPixels(output.value, width * height * 4);
  try {
    return consume(width, height, pixels.pointer);
  } finally {
    pixels.close();
  }
});

({int width, int height, img.Image? image}) readAvifPage(
  Uint8List bytes, {
  bool decode = false,
}) => withAvifPage(
  bytes,
  decode,
  (width, height, pixels) => (
    width: width,
    height: height,
    image: decode
        ? img.Image.fromBytes(
            width: width,
            height: height,
            bytes: pixels.asTypedList(width * height * 4).buffer,
            numChannels: 4,
            order: img.ChannelOrder.rgba,
          )
        : null,
  ),
);
