import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;

final _thumbnails = IsolatePool(size: 2);

Future<Uint8List> decodeTiffPreview(String path, int? width, int? height) =>
    _thumbnails.run(() async {
      final file = File(path);
      if (await file.length() > 128 << 20) throw FormatException('图片超过预览大小限制');
      final bytes = await file.readAsBytes();
      final decoder = img.TiffDecoder();
      final info = decoder.startDecode(bytes);
      if (info == null || info.width * info.height > 48 << 20) {
        throw FormatException('无法预览该图片尺寸');
      }
      final page = decoder.decodeFrame(0);
      if (page == null) throw FormatException('图片解码失败');
      final scale = min(
        1.0,
        min((width ?? 4096) / page.width, (height ?? 4096) / page.height),
      );
      final thumb = scale < 1
          ? img.copyResize(
              page,
              width: max(1, (page.width * scale).round()),
              height: max(1, (page.height * scale).round()),
            )
          : page;
      return img.encodePng(thumb);
    });
