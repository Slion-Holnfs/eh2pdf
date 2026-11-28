import 'vault_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

Uint8List _jpeg(int w, int h, int red) {
  final image = img.Image(width: w, height: h);
  img.fill(image, color: img.ColorRgb8(red, 80, 80));
  return Uint8List.fromList(img.encodeJpg(image, quality: 90));
}

List<(double, double)> _mediaBoxes(String pdfPath) {
  final text =
      latin1.decode(File(pdfPath).readAsBytesSync(), allowInvalid: true);
  return RegExp(r'/MediaBox\s*\[\s*0\s+0\s+([\d.]+)\s+([\d.]+)')
      .allMatches(text)
      .map((m) => (double.parse(m.group(1)!), double.parse(m.group(2)!)))
      .toList();
}

void main() {
  useTestVault();
  test('封装中取消：终止转码和 CBZ，清理临时文件，保留旧产物与图片', () async {
    final dir = await Directory.systemTemp.createTemp('pdf_cancel_');
    addTearDown(() => dir.delete(recursive: true));
    final input = File('${dir.path}/page.png');
    await input.writeAsBytes(img.encodePng(img.Image(width: 512, height: 512)));
    final pdf = File('${dir.path}/output.pdf');
    final cbz = File('${dir.path}/output.cbz');
    await pdf.writeAsString('existing PDF');
    await cbz.writeAsString('existing CBZ');
    final pool = IsolatePool(size: 2);
    addTearDown(pool.dispose);
    for (final compress in [false, true]) {
      final token = CancelToken();
      await expectLater(
          PdfBuilder.buildInWorker(
            packPool: pool,
            cancelToken: token,
            options: PdfBuildOptions(
                imagePaths: List.filled(100, input.path),
                outPath: pdf.path,
                cbzPath: cbz.path,
                compressImages: compress),
            onProgress: (done, total) {
              if (done > 0 && done < total) token.cancel();
            },
          ).timeout(const Duration(seconds: 15)),
          throwsA(isA<IsolateTaskCancelled>()));
      expect(await pdf.readAsString(), 'existing PDF');
      expect(await cbz.readAsString(), 'existing CBZ');
      expect(await input.exists(), isTrue);
      expect(await dir.list().where((e) => e is Directory).toList(), isEmpty);
    }
    // 同一封装池仍可承接后续任务。
    await PdfBuilder.buildInWorker(
        packPool: pool,
        options: PdfBuildOptions(
            imagePaths: [input.path], outPath: '${dir.path}/next.pdf'));
    expect(await File('${dir.path}/next.pdf').exists(), isTrue);
  });
  test('后页先解码失败时，两种入口均回滚并只向调用者报告错误', () async {
    final dir = await Directory.systemTemp.createTemp('pdf_bad_page_');
    addTearDown(() => dir.delete(recursive: true));
    final first = File('${dir.path}/first.png')
      ..writeAsBytesSync(img.encodePng(img.Image(width: 480, height: 640)));
    final bad = File('${dir.path}/bad')..writeAsStringSync('bad');
    final paths = [first.path, bad.path, bad.path];
    final out = File('${dir.path}/out.pdf')..writeAsStringSync('old');
    final pack = IsolatePool(size: 1);
    addTearDown(pack.dispose);
    await expectLater(
        PdfBuilder.build(
            imagePaths: paths, outPath: out.path, normalizeImageSize: false),
        throwsA(anything));
    await expectLater(
        PdfBuilder.buildInWorker(
            packPool: pack,
            options: PdfBuildOptions(
                imagePaths: paths,
                outPath: out.path,
                cbzPath: '${dir.path}/out.cbz',
                normalizeImageSize: false)),
        throwsA(anything));
    expect(await out.readAsString(), 'old');
    expect(File('${dir.path}/out.cbz').existsSync(), isFalse);
    expect(dir.listSync().whereType<Directory>(), isEmpty);
  });

  test('Android pack and page limits follow RAM, CPU and saved settings', () {
    PdfConcurrency mobile(int cores, int? ram, {bool low = false}) =>
        PdfConcurrency.forDevice(
            android: true, processors: cores, memoryMiB: ram, lowRam: low);
    expect(mobile(8, 8192, low: true).maxPacks, 1);
    expect(mobile(8, 2048).pageWorkers, 1);
    expect(mobile(1, 8192).effectivePacks(16), 1);
    expect(mobile(8, null).effectivePacks(16), 2);
    expect(mobile(8, 4096).effectivePacks(16), 2);
    expect(mobile(8, 8192).effectivePacks(16), 4);
    expect(mobile(8, 8192).pageWindow, 2);
    expect(mobile(8, 8192).effectivePacks(0), 1);
    expect(mobile(3, 8192).effectivePacks(16), 2);
    expect(effectivePdfPackConcurrency(8, android: false), 8);
    expect(effectivePdfPackConcurrency(99, android: false), 16);
  });

  test('parallel archives share page workers and cancellation is scoped',
      () async {
    final dir = await Directory.systemTemp.createTemp('shared-pack-');
    addTearDown(() => dir.delete(recursive: true));
    final png = File('${dir.path}/page.png')
      ..writeAsBytesSync(img.encodePng(img.Image(width: 240, height: 300)));
    final events = ReceivePort();
    var started = 0;
    events.listen((e) {
      if (e[0] == 'spawn') started++;
    });
    addTearDown(events.close);
    final pack = IsolatePool(size: 2);
    final pages = IsolatePool(size: 2, lifecyclePort: events.sendPort);
    addTearDown(pack.dispose);
    addTearDown(pages.dispose);
    final policy =
        PdfConcurrency.forDevice(android: true, processors: 8, memoryMiB: 4096);
    Future<File> build(String name, int count,
            {CancelToken? token, void Function(int, int)? progress}) =>
        PdfBuilder.buildInWorker(
            packPool: pack,
            pagePool: pages,
            concurrency: policy,
            cancelToken: token,
            onProgress: progress,
            options: PdfBuildOptions(
                imagePaths: List.filled(count, png.path),
                outPath: '${dir.path}/$name.pdf',
                cbzPath: '${dir.path}/$name.cbz'));
    await Future.wait([build('first', 8), build('second', 8)]);
    expect(started, 2);
    final token = CancelToken();
    final cancel = expectLater(
        build('cancelled', 100, token: token, progress: (done, _) {
          if (done == 1) token.cancel();
        }),
        throwsA(isA<IsolateTaskCancelled>()));
    await Future.wait<Object?>([cancel, build('survivor', 15)]);
    expect(_mediaBoxes('${dir.path}/survivor.pdf'), hasLength(15));
    expect(File('${dir.path}/survivor.cbz').existsSync(), isTrue);
    expect(File('${dir.path}/cancelled.pdf').existsSync(), isFalse);
    expect(File('${dir.path}/cancelled.cbz').existsSync(), isFalse);
    expect(dir.listSync().whereType<Directory>(), isEmpty);
  });

  test('folder tasks use Android pack slots from the queue through publication',
      () async {
    final dir = await Directory.systemTemp.createTemp('mobile-packs-');
    addTearDown(() => dir.delete(recursive: true));
    final coordinator = Coordinator(
        config: const Config(settings: AppSettings(packConcurrency: 12)),
        persistJobs: false,
        jobsDir: dir.path,
        pdfConcurrency: PdfConcurrency.forDevice(
            android: true, processors: 8, memoryMiB: 4096));
    addTearDown(coordinator.dispose);
    final image = img.encodePng(img.Image(width: 100, height: 150));
    final folders = [
      for (var i = 0; i < 4; i++) Directory('${dir.path}/book-$i')..createSync()
    ];
    for (final folder in folders) {
      for (var j = 0; j < 4; j++) {
        File('${folder.path}/$j.png').writeAsBytesSync(image);
      }
    }
    final ready = Completer<void>(), finished = Completer<void>();
    final states = <String, String>{};
    var peak = 0;
    final sub = coordinator.events.listen((event) {
      if (event.data?['task'] case final Map task) {
        states[task['id'] as String] = task['stage'] as String;
        if (states.values.where((s) => s == 'review_pages').length ==
                folders.length &&
            !ready.isCompleted) ready.complete();
        final active = states.values.where((s) => s == 'building').length;
        if (active > peak) peak = active;
        if (states.values.where((s) => s == 'done' || s == 'failed').length ==
                folders.length &&
            !finished.isCompleted) finished.complete();
      }
    });
    addTearDown(sub.cancel);
    final tasks = [
      for (final folder in folders)
        coordinator.submitFolder(
            folder.path, ConvertOptions(cover: false, outputDir: dir.path))
    ];
    await ready.future.timeout(const Duration(seconds: 5));
    for (final task in tasks) {
      expect(coordinator.confirmPageOrder(task.id, [3, 1, 0, 2]), isTrue);
    }
    await finished.future.timeout(const Duration(seconds: 10));
    expect(peak, 2);
    for (final task in tasks) {
      expect(task.state, TaskState.done);
      expect(_mediaBoxes(task.outputPath!), hasLength(4));
    }
  });

  test('buildInWorker:混合方向页序保持 + DCTDecode 直嵌(CBZ 并行)', () async {
    final dir = await Directory.systemTemp.createTemp('eh2pdf_pack');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    final a = '${dir.path}/001.jpg';
    final b = '${dir.path}/002.jpg';
    final c = '${dir.path}/003.jpg';
    File(a).writeAsBytesSync(_jpeg(200, 100, 200));
    File(b).writeAsBytesSync(_jpeg(100, 200, 100));
    File(c).writeAsBytesSync(_jpeg(150, 150, 50));

    final packPool = IsolatePool(size: 2);
    final out = await PdfBuilder.buildInWorker(
      packPool: packPool,
      options: PdfBuildOptions(
        imagePaths: [a, b, c],
        outPath: '${dir.path}/out.pdf',
        cbzPath: '${dir.path}/out.cbz',
        meta: const GalleryMeta(
          gid: 1,
          token: 'aaaaaaaaaa',
          title: 'pack test',
          tags: ['language:chinese'],
          site: EhSite.ehentai,
        ),
      ),
    );
    packPool.dispose();
    expect(out.existsSync(), isTrue);
    final boxes = _mediaBoxes('${dir.path}/out.pdf');
    expect(boxes.length, 3);
    expect(boxes[0].$1, greaterThan(boxes[0].$2)); // 横
    expect(boxes[1].$2, greaterThan(boxes[1].$1)); // 竖
    expect(boxes[2].$1, closeTo(boxes[2].$2, 0.5)); // 方
    // CBZ 并行产物
    final cbz = File('${dir.path}/out.cbz');
    expect(cbz.existsSync(), isTrue);
    expect(String.fromCharCodes(cbz.readAsBytesSync().sublist(0, 2)), 'PK');
  });

  test('buildInWorker 与 build 输出一致(同源图库 MediaBox 相同)', () async {
    final dir = await Directory.systemTemp.createTemp('eh2pdf_pack2');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    final paths = <String>[];
    for (var i = 0; i < 3; i++) {
      final p = '${dir.path}/p$i.jpg';
      File(p).writeAsBytesSync(_jpeg(120 + i * 30, 90, i * 80));
      paths.add(p);
    }
    final pool = IsolatePool(size: 2);
    await PdfBuilder.build(imagePaths: paths, outPath: '${dir.path}/old.pdf');
    final packPool = IsolatePool(size: 2);
    await PdfBuilder.buildInWorker(
      packPool: packPool,
      options:
          PdfBuildOptions(imagePaths: paths, outPath: '${dir.path}/new.pdf'),
    );
    packPool.dispose();
    pool.dispose();
    expect(
        _mediaBoxes('${dir.path}/old.pdf'), _mediaBoxes('${dir.path}/new.pdf'));
  });

  test('buildInWorker:内存护栏超限报错(不是静默 OOM)', () async {
    final dir = await Directory.systemTemp.createTemp('eh2pdf_pack3');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    final a = '${dir.path}/001.jpg';
    File(a).writeAsBytesSync(_jpeg(100, 100, 10));
    final packPool = IsolatePool(size: 1);
    await expectLater(
      PdfBuilder.buildInWorker(
        packPool: packPool,
        options: PdfBuildOptions(
          imagePaths: [a],
          outPath: '${dir.path}/x.pdf',
          maxTotalInputBytes: 1,
        ),
      ),
      throwsA(isA<StateError>()),
    );
    packPool.dispose();
  });

  test('buildInWorker:PNG 走转码路径(Isolate.run 桥函数,unsendable 回归)', () async {
    final dir = await Directory.systemTemp.createTemp('eh2pdf_pack4');
    addTearDown(() {
      try {
        dir.deleteSync(recursive: true);
      } catch (_) {}
    });
    final a = '${dir.path}/001.png';
    final b = '${dir.path}/002.png';
    for (final (p, red) in [(a, 10), (b, 20)]) {
      final im = img.Image(width: 64, height: 48);
      img.fill(im, color: img.ColorRgb8(red, 80, 80));
      File(p).writeAsBytesSync(img.encodePng(im));
    }
    final packPool = IsolatePool(size: 1);
    final out = await PdfBuilder.buildInWorker(
      packPool: packPool,
      options:
          PdfBuildOptions(imagePaths: [a, b], outPath: '${dir.path}/png.pdf'),
    );
    packPool.dispose();
    expect(out.existsSync(), isTrue);
    expect(_mediaBoxes('${dir.path}/png.pdf').length, 2);
  });
}
