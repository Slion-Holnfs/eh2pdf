// 时间分解基准:JPEG 直嵌(无转码)与 compress 开关对 build 时间的影响。
import 'dart:io';
import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;

Future<List<String>> gen(String dir, String ext, int n) async {
  final paths = <String>[];
  for (var i = 0; i < n; i++) {
    final image = img.Image(width: 1280, height: 1810);
    img.fill(image,
        color: img.ColorRgb8((i * 37) % 255, (i * 53) % 255, (i * 71) % 255));
    final p = '$dir/p${i.toString().padLeft(3, '0')}.$ext';
    File(p).writeAsBytesSync(Uint8List.fromList(
        ext == 'jpg' ? img.encodeJpg(image, quality: 90) : img.encodePng(image)));
    paths.add(p);
  }
  return paths;
}

Future<double> bench(IsolatePool pool, List<String> paths, String out,
    {bool compress = true, bool report = true}) async {
  final sw = Stopwatch()..start();
  await PdfBuilder.build(
      imagePaths: paths, outPath: out, quality: 95, pool: pool,
      compress: compress);
  sw.stop();
  return sw.elapsedMilliseconds / paths.length;
}

void main(List<String> args) async {
  final n = args.isEmpty ? 100 : int.parse(args.first);
  final root = '${Platform.environment['HOME']}/eh2pdf-build-bench';
  await Directory(root).create(recursive: true);
  final dir = Directory('$root/${DateTime.now().millisecondsSinceEpoch}');
  await dir.create(recursive: true);
  print('bench dir: ${dir.path}');
  final pool = IsolatePool();
  final jpg = await gen(dir.path, 'jpg', n);
  final png = await gen(dir.path, 'png', n);

  var ms = await bench(pool, jpg, '$dir/jpg.pdf');
  print('JPEG direct (compress=on ) : ${ms.toStringAsFixed(1)} ms/page  (${millis(ms, n)} total)');
  ms = await bench(pool, jpg, '$dir/jpg2.pdf', compress: false);
  print('JPEG direct (compress=off) : ${ms.toStringAsFixed(1)} ms/page  (${millis(ms, n)} total)');
  ms = await bench(pool, png, '$dir/png.pdf');
  print('PNG transcode(compress=on ) : ${ms.toStringAsFixed(1)} ms/page  (${millis(ms, n)} total)');

  final jpgSize = File('$dir/jpg.pdf').lengthSync() ~/ 1024;
  final jpgSize2 = File('$dir/jpg2.pdf').lengthSync() ~/ 1024;
  print('output: jpg.off=${jpgSize2}KB vs jpg.on=${jpgSize}KB');
  pool.dispose();
  print('done');
  try { dir.deleteSync(recursive: true); } catch (_) {}
}

String millis(double ms, int n) => '${(ms * n).round()} ms';
