/// 图片魔数检测(按字节内容,不信任扩展名)。
library;

import 'dart:typed_data';

/// 字节是否为常见图片格式(按魔数)。
bool isImageMagic(Uint8List b) =>
    (b.length >= 3 && b[0] == 0xFF && b[1] == 0xD8) || // jpeg
    (b.length >= 4 && b[0] == 0x89 && b[1] == 0x50) || // png
    (b.length >= 4 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) || // gif
    (b.length >= 12 &&
        b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 && // webp
        b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50);

/// 返回规范扩展名(jpg/png/gif/webp),未知时返回 'jpg'。
String detectImageExt(Uint8List b) {
  if (b.length >= 3 && b[0] == 0xFF && b[1] == 0xD8) return 'jpg';
  if (b.length >= 4 && b[0] == 0x89 && b[1] == 0x50) return 'png';
  if (b.length >= 4 && b[0] == 0x47 && b[1] == 0x49 && b[2] == 0x46) return 'gif';
  if (b.length >= 12 &&
      b[0] == 0x52 && b[1] == 0x49 && b[2] == 0x46 && b[3] == 0x46 &&
      b[8] == 0x57 && b[9] == 0x45 && b[10] == 0x42 && b[11] == 0x50) {
    return 'webp';
  }
  return 'jpg';
}

bool isJpeg(Uint8List b) => b.length > 2 && b[0] == 0xFF && b[1] == 0xD8;
