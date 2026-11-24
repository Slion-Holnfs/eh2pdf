import 'dart:io';
import 'dart:ui' as ui;

import 'package:flutter/widgets.dart';

import '../services/page_thumbnail.dart';

bool _isTiff(String path) {
  final lower = path.toLowerCase();
  return lower.endsWith('.tif') || lower.endsWith('.tiff');
}

Widget pageImage(
  File file, {
  double? width,
  double? height,
  BoxFit? fit,
  int? cacheWidth,
  int? cacheHeight,
  ImageErrorWidgetBuilder? errorBuilder,
  ImageFrameBuilder? frameBuilder,
  FilterQuality filterQuality = FilterQuality.medium,
  bool gaplessPlayback = false,
  AlignmentGeometry alignment = Alignment.center,
  String? semanticLabel,
  bool excludeFromSemantics = false,
}) {
  if (!_isTiff(file.path)) {
    return Image.file(
      file,
      width: width,
      height: height,
      fit: fit,
      cacheWidth: cacheWidth,
      cacheHeight: cacheHeight,
      errorBuilder: errorBuilder,
      frameBuilder: frameBuilder,
      filterQuality: filterQuality,
      gaplessPlayback: gaplessPlayback,
      alignment: alignment,
      semanticLabel: semanticLabel,
      excludeFromSemantics: excludeFromSemantics,
    );
  }
  return Image(
    image: ResizeImage.resizeIfNeeded(
      cacheWidth,
      cacheHeight,
      _TiffFileImage(file, cacheWidth: cacheWidth, cacheHeight: cacheHeight),
    ),
    width: width,
    height: height,
    fit: fit,
    errorBuilder: errorBuilder,
    frameBuilder: frameBuilder,
    filterQuality: filterQuality,
    gaplessPlayback: gaplessPlayback,
    alignment: alignment,
    semanticLabel: semanticLabel,
    excludeFromSemantics: excludeFromSemantics,
  );
}

class _TiffFileImage extends FileImage {
  const _TiffFileImage(super.file, {this.cacheWidth, this.cacheHeight});
  final int? cacheWidth;
  final int? cacheHeight;

  @override
  ImageStreamCompleter loadImage(FileImage key, ImageDecoderCallback decode) =>
      MultiFrameImageStreamCompleter(
        codec: _load(key, decode),
        scale: key.scale,
        debugLabel: key.file.path,
      );

  Future<ui.Codec> _load(FileImage key, ImageDecoderCallback decode) async {
    assert(key == this);
    final bytes = await decodeTiffPreview(file.path, cacheWidth, cacheHeight);
    if (bytes.isEmpty) {
      PaintingBinding.instance.imageCache.evict(key);
      throw StateError('${file.path} is empty and cannot be loaded.');
    }
    return decode(await ui.ImmutableBuffer.fromUint8List(bytes));
  }

  @override
  bool operator ==(Object other) =>
      other is _TiffFileImage &&
      other.file.path == file.path &&
      other.scale == scale &&
      other.cacheWidth == cacheWidth &&
      other.cacheHeight == cacheHeight;

  @override
  int get hashCode => Object.hash(file.path, scale, cacheWidth, cacheHeight);
}
