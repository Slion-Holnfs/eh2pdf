// PDF 组装性能基准:模拟非 JPEG(WebP/PNG 类)源图的转码+组装全流程。
// 用法:dart run tool/bench_pdf.dart [页数](在 packages/eh2pdf_core 下)
import 'dart:io';
import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;

Future<void> main(List<String> args) async {
  if (args.length == 2) {
    await _benchmarkFiles(Directory(args.first), args.last);
    return;
  }
  final n = args.isEmpty ? 24 : int.parse(args.first);
  final dir = await Directory.systemTemp.createTemp('eh2pdf_bench');
  final pool = IsolatePool(size: 4);
  try {
    // 生成 n 张非 JPEG 图片(走转码分支),尺寸取典型 EH 图页 1280x1810
    final paths = <String>[];
    for (var i = 0; i < n; i++) {
      final image = img.Image(width: 1280, height: 1810);
      img.fill(image,
          color: img.ColorRgb8((i * 37) % 255, (i * 53) % 255, (i * 71) % 255));
      img.drawLine(image,
          x1: i * 50 % 1280,
          y1: 0,
          x2: 0,
          y2: i * 90 % 1810,
          color: img.ColorRgb8(255, 255, 255),
          thickness: 3);
      final p = '${dir.path}/p${i.toString().padLeft(3, '0')}.png';
      File(p).writeAsBytesSync(Uint8List.fromList(img.encodePng(image)));
      paths.add(p);
    }

    final sw = Stopwatch()..start();
    await PdfBuilder.build(
      imagePaths: paths,
      outPath: '${dir.path}/bench.pdf',
      quality: 95,
      pool: pool,
    );
    sw.stop();
    final out = File('${dir.path}/bench.pdf').lengthSync();

    print('pages=$n pool=${pool.size} threads');
    print('build time : ${sw.elapsedMilliseconds} ms');
    print('per page   : ${(sw.elapsedMilliseconds / n).toStringAsFixed(1)} ms');
    print('output size: ${out ~/ 1024} KB');
  } finally {
    pool.dispose();
    await dir.delete(recursive: true);
  }
}

Future<void> _benchmarkFiles(Directory source, String mode) async {
  final extensions = switch (mode) {
    'jpg' || 'cbz' => ['.jpg', '.jpeg'],
    'png' => ['.png'],
    _ => throw ArgumentError.value(mode, 'mode', 'jpg | png | cbz'),
  };
  final paths = await source
      .list()
      .where((entry) =>
          entry is File && extensions.any(entry.path.toLowerCase().endsWith))
      .map((entry) => entry.path)
      .toList()
    ..sort();
  if (paths.isEmpty) throw ArgumentError.value(source.path, 'source');
  final dir = await Directory.systemTemp.createTemp('eh2pdf_pack_bench');
  final pool = IsolatePool(size: 1);
  try {
    final sw = Stopwatch()..start();
    if (mode == 'cbz') {
      await CbzExporter.export(
          imagePaths: paths, outPath: '${dir.path}/out.cbz');
    } else {
      await PdfBuilder.buildInWorker(
          packPool: pool,
          options: PdfBuildOptions(
              imagePaths: paths, outPath: '${dir.path}/out.pdf'));
    }
    print(
        'mode=$mode pages=${paths.length} elapsed_ms=${sw.elapsedMilliseconds}');
  } finally {
    pool.dispose();
    await dir.delete(recursive: true);
  }
}
