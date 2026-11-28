import 'dart:ffi';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:image/image.dart' as img;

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

@Native<Void Function(Pointer<Uint8>)>(
  assetId: _asset,
  symbol: 'eh2pdf_avif_free',
)
external void _release(Pointer<Uint8> pixels);

({int width, int height, img.Image? image}) readAvifPage(
  Uint8List bytes, {
  bool decode = false,
}) => using((arena) {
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
  if (!decode) return (width: width, height: height, image: null);
  try {
    final pixels = output.value.asTypedList(width * height * 4);
    final image = img.Image.fromBytes(
      width: width,
      height: height,
      bytes: pixels.buffer,
      numChannels: 4,
      order: img.ChannelOrder.rgba,
    );
    return (width: width, height: height, image: image);
  } finally {
    _release(output.value);
  }
});
