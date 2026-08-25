/// 图片魔数检测(按字节内容,不信任扩展名)。
library;

import 'dart:typed_data';

/// 字节是否为常见图片格式(按魔数)。
///
/// 覆盖 JPEG/PNG/GIF/WebP + AVIF/BMP/TIFF:后三者虽不常见于 EH 图廊,
/// 但把「合法图片」误判为站点错误页(pause+reParse)比转码失败更糟——
/// 转码阶段会给出明确的「图片解码失败」。
bool isImageMagic(Uint8List b) =>
    _isJpeg(b) ||
    (b.length >= 4 && b[0] == 0x89 && b[1] == 0x50) || // png
    (b.length >= 4 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) || // gif
    (b.length >= 12 &&
        b[0] == 0x52 &&
        b[1] == 0x49 &&
        b[2] == 0x46 &&
        b[3] == 0x46 && // webp
        b[8] == 0x57 &&
        b[9] == 0x45 &&
        b[10] == 0x42 &&
        b[11] == 0x50) ||
    _isAvif(b) ||
    _isBmp(b) ||
    _isTiff(b);

bool _isJpeg(Uint8List b) => b.length > 2 && b[0] == 0xFF && b[1] == 0xD8;

/// JPEG 魔数判断(供 PDF 直嵌分支复用)。
bool isJpeg(Uint8List b) => _isJpeg(b);

/// AVIF/HEIF:ISO BMFF box 类型 ftyp 且 major brand 为 avif/heic。
bool _isAvif(Uint8List b) {
  if (b.length < 12) return false;
  if (!(b[4] == 0x66 && b[5] == 0x74 && b[6] == 0x79 && b[7] == 0x70)) {
    return false; // ftyp
  }
  final brand =
      String.fromCharCodes(b.sublist(8, b.length < 12 ? b.length : 12));
  return brand.startsWith('avif') ||
      brand.startsWith('avis') ||
      brand.startsWith('heic') ||
      brand.startsWith('heix');
}

/// BMP:'BM' + 文件大小。
bool _isBmp(Uint8List b) => b.length > 2 && b[0] == 0x42 && b[1] == 0x4D;

/// TIFF:II*\0 或 MM\0*。
bool _isTiff(Uint8List b) =>
    b.length > 4 &&
    ((b[0] == 0x49 && b[1] == 0x49 && b[2] == 0x2A && b[3] == 0x00) ||
        (b[0] == 0x4D && b[1] == 0x4D && b[2] == 0x00 && b[3] == 0x2A));

/// 返回规范扩展名(jpg/png/gif/webp/avif/bmp/tiff),未知时返回 'jpg'。
String detectImageExt(Uint8List b) {
  if (_isJpeg(b)) return 'jpg';
  if (b.length >= 4 && b[0] == 0x89 && b[1] == 0x50) return 'png';
  if (b.length >= 4 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46)
    return 'gif';
  if (b.length >= 12 &&
      b[0] == 0x52 &&
      b[1] == 0x49 &&
      b[2] == 0x46 &&
      b[3] == 0x46 &&
      b[8] == 0x57 &&
      b[9] == 0x45 &&
      b[10] == 0x42 &&
      b[11] == 0x50) {
    return 'webp';
  }
  if (_isAvif(b)) return 'avif';
  if (_isBmp(b)) return 'bmp';
  if (_isTiff(b)) return 'tiff';
  return 'jpg';
}
