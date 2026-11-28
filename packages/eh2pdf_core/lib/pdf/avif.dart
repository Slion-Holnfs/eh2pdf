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

@Native<Pointer<Pointer<Uint8>> Function()>(
  assetId: _asset,
  symbol: 'eh2pdf_avif_output_new',
  isLeaf: true,
)
external Pointer<Pointer<Uint8>> _newOutput();

@Native<Void Function(Pointer<Void>)>(
  assetId: _asset,
  symbol: 'eh2pdf_avif_output_free',
)
external void _freeOutput(Pointer<Void> output);

final class _AvifOutput implements Finalizable {
  _AvifOutput() : slot = _newOutput() {
    if (slot == nullptr) throw OutOfMemoryError();
    _finalizer.attach(this, slot.cast(), detach: this);
  }
  final Pointer<Pointer<Uint8>> slot;
  static final _finalizer = NativeFinalizer(
    Native.addressOf<NativeFunction<Void Function(Pointer<Void>)>>(_freeOutput),
  );

  void close() {
    _finalizer.detach(this);
    _freeOutput(slot.cast());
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
  final output = decode ? _AvifOutput() : null;
  try {
    final result = _page(
      input,
      bytes.length,
      dimensions,
      output?.slot ?? nullptr,
    );
    if (result != 0)
      throw FormatException('AVIF decoding failed (libavif $result)');
    return consume(dimensions[0], dimensions[1], output?.slot.value ?? nullptr);
  } finally {
    output?.close();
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
