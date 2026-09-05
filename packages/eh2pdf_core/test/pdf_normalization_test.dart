import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Uint8List _png(int width, int height) {
  final image = img.Image(width: width, height: height);
  img.fill(image, color: img.ColorRgb8(30, 120, 210));
  return Uint8List.fromList(img.encodePng(image));
}

List<(double, double)> _pageSizes(Uint8List pdf) => RegExp(
      r'/MediaBox\s*\[\s*0\s+0\s+([\d.]+)\s+([\d.]+)',
    )
        .allMatches(latin1.decode(pdf, allowInvalid: true))
        .map((match) => (
              double.parse(match.group(1)!),
              double.parse(match.group(2)!),
            ))
        .toList();

File _bugArchive() {
  var current = Directory.current;
  while (true) {
    final candidate = File(p.join(current.path, 'bug.zip'));
    if (candidate.existsSync()) return candidate;
    final parent = current.parent;
    if (parent.path == current.path) break;
    current = parent;
  }
  throw StateError('未找到 bug.zip 回归样本');
}

void main() {
  test('画廊基准采用首次出现的尺寸众数', () {
    final plan = gallerySizePlan(const [
      (width: 900, height: 1200),
      (width: 2000, height: 4000),
      (width: 2000, height: 4000),
      (width: 900, height: 1200),
      (width: 8000, height: 4000),
    ]);
    expect(plan.base, (width: 900, height: 1200));
    expect(plan.hasPortrait, isTrue);
    expect(plan.hasLandscape, isTrue);
  });

  test('横竖混排保持比例和方向，横图宽度对齐竖图宽度', () {
    final plan = gallerySizePlan(const [
      (width: 2000, height: 4000),
      (width: 2000, height: 4000),
      (width: 8000, height: 4000),
    ]);
    expect(
      normalizedGalleryImageSize(
        (width: 2000, height: 4000),
        plan,
      ),
      (width: 2000, height: 4000),
    );
    expect(
      normalizedGalleryImageSize(
        (width: 8000, height: 4000),
        plan,
      ),
      (width: 2000, height: 1000),
    );
  });

  test('PDF 页面使用规范化后的实际尺寸；关闭时保留原始尺寸', () async {
    final dir = await Directory.systemTemp.createTemp('pdf_size_plan_');
    addTearDown(() => dir.delete(recursive: true));
    final paths = <String>[];
    for (final (index, size) in const [
      (0, (width: 200, height: 400)),
      (1, (width: 200, height: 400)),
      (2, (width: 400, height: 200)),
      (3, (width: 100, height: 300)),
    ]) {
      final path = p.join(dir.path, '$index.png');
      await File(path).writeAsBytes(_png(size.width, size.height));
      paths.add(path);
    }

    final normalized = p.join(dir.path, 'normalized.pdf');
    await PdfBuilder.build(imagePaths: paths, outPath: normalized);
    final normalizedPages = _pageSizes(await File(normalized).readAsBytes());
    expect(normalizedPages[0], (150.0, 300.0));
    expect(normalizedPages[1], (150.0, 300.0));
    expect(normalizedPages[2], (150.0, 75.0));
    expect(normalizedPages[3].$1, closeTo(99.75, 0.1));
    expect(normalizedPages[3].$2, closeTo(300.0, 0.1));

    final original = p.join(dir.path, 'original.pdf');
    await PdfBuilder.build(
      imagePaths: paths,
      outPath: original,
      normalizeImageSize: false,
    );
    final originalPages = _pageSizes(await File(original).readAsBytes());
    expect(originalPages[2], (300.0, 150.0));
    expect(originalPages[3], (75.0, 225.0));
  });

  test('bug.zip 灰度 PNG 转换为标准 RGB PDF 图片', () async {
    final zip = ZipDecoder().decodeBytes(await _bugArchive().readAsBytes());
    final imageBytes = Uint8List.fromList(zip.files.first.content);
    final dir = await Directory.systemTemp.createTemp('pdf_gray_png_');
    addTearDown(() => dir.delete(recursive: true));
    final imagePath = p.join(dir.path, '001.png');
    await File(imagePath).writeAsBytes(imageBytes);
    final out = p.join(dir.path, 'out.pdf');

    await PdfBuilder.build(imagePaths: [imagePath], outPath: out);

    final raw =
        latin1.decode(await File(out).readAsBytes(), allowInvalid: true);
    expect(raw, contains('/ColorSpace/DeviceRGB'));
    expect(raw, isNot(contains('/ColorSpace/DeviceGray')));
  });

  test('worker 构建持续报告图片转换进度并以 100% 结束', () async {
    final dir = await Directory.systemTemp.createTemp('pdf_progress_');
    addTearDown(() => dir.delete(recursive: true));
    final paths = <String>[];
    for (var i = 0; i < 3; i++) {
      final path = p.join(dir.path, '$i.png');
      await File(path).writeAsBytes(_png(80, 120));
      paths.add(path);
    }
    final pool = IsolatePool(size: 1);
    addTearDown(pool.dispose);
    final events = <(int, int)>[];
    await PdfBuilder.buildInWorker(
      packPool: pool,
      options: PdfBuildOptions(
        imagePaths: paths,
        outPath: p.join(dir.path, 'out.pdf'),
      ),
      onProgress: (done, total) => events.add((done, total)),
    );
    expect(events, isNotEmpty);
    expect(events.last, (3, 3));
  });
}
