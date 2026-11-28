import 'vault_fixture.dart';
import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'package:archive/archive.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

Future<void> waitFor(ConvertTask t, TaskState state) async {
  final timeout = Stopwatch()..start();
  while (t.state != state &&
      t.state != TaskState.failed &&
      timeout.elapsed.inSeconds < 12) {
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  expect(t.state, state, reason: t.error);
}

void main() {
  useTestVault();
  test('a merged request round-trips the selected chapters and exports one book',
      () async {
    final dir = await Directory.systemTemp.createTemp('merged-chapters-');
    addTearDown(() => dir.delete(recursive: true));
    const request = SourceRequest(
        scriptUrl: 'https://catalog.example/source.js',
        key: 'fixture',
        version: '1',
        comicId: '9',
        chapterIds: ['vol:2', 'special/1'],
        title: 'Book',
        metadata: BookMetadata(pageCount: 90));
    final restored =
        SourceRequest.fromJson(jsonDecode(jsonEncode(request.toJson())));
    expect(restored.chapterIds, request.chapterIds);
    expect(restored.taskUri, request.taskUri);
    expect(
        SourceRequest.fromJson({
          ...request.toJson(),
          'chapters': restored.chapterIds.reversed.toList()
        }).taskUri,
        isNot(request.taskUri));
    final archiveOrder = ['000001.png', '000002.png'];
    final coordinator = Coordinator(
      config: Config(settings: AppSettings(cacheDir: dir.path)),
      jobsDir: dir.path,
      persistJobs: false,
      sourceDownload: (request, destination, _, progress) async {
        expect(request.chapterIds, restored.chapterIds);
        await destination.create(recursive: true);
        final paths = <String>[];
        for (final (index, name) in archiveOrder.indexed) {
          final page = File(p.join(destination.path, name));
          final pixels = img.Image(width: index + 4, height: 8);
          await page.writeAsBytes(img.encodePng(pixels));
          paths.add(page.path);
        }
        progress(2, 2);
        return paths;
      },
    );
    addTearDown(coordinator.dispose);
    final task = coordinator.submitSource(
        restored,
        ConvertOptions(
            outputDir: dir.path, cover: false, cbz: true, reviewPages: true));
    await waitFor(task, TaskState.awaitingConfirm);
    expect(task.chapterPageCount, 2);
    expect(task.reviewPages.map(p.basename), archiveOrder);
    expect(coordinator.confirmPageOrder(task.id, [0, 1]), isTrue);
    await waitFor(task, TaskState.done);
    expect(File(task.outputPath!).existsSync(), isTrue);
    expect(File(task.cbzPath!).existsSync(), isTrue);
    expect(Directory(dir.path).listSync().where((e) => e.path.endsWith('.pdf')),
        hasLength(1));
    expect(Directory(dir.path).listSync().where((e) => e.path.endsWith('.cbz')),
        hasLength(1));
  });

  test(
      'a provider confirmation releases its slot and survives restart before any archive request',
      () async {
    final dir = await Directory.systemTemp.createTemp('archive-confirm-');
    addTearDown(() => dir.delete(recursive: true));
    var calls = 0;
    Future<List<String>> dispatch(SourceRequest req, Directory dest,
        dynamic cancel, void Function(int, int) progress) async {
      expect(req.archiveId, 'remote');
      calls++;
      return [];
    }

    final config =
        Config(settings: AppSettings(maxConcurrency: 1, cacheDir: dir.path));
    var coord = Coordinator(
        config: config, jobsDir: dir.path, sourceDownload: dispatch);
    const options = ConvertOptions();
    const request = SourceRequest(
        scriptUrl: officialGalleryScript,
        key: 'ehentai',
        version: '1',
        comicId: 'test',
        title: 'Book',
        sourceName: 'EH',
        archiveId: 'remote');
    final task = coord.submitSource(request, options);
    await waitFor(task, TaskState.awaitingConfirm);
    final alias = SourceRequest.fromJson({
      ...request.toJson(),
      'script': veneraStorageUrl(officialGalleryScript)
    });
    expect(coord.submitSource(alias, options), same(task));
    expect(calls, 0);
    await coord.dispose();
    coord = Coordinator(
        config: config, jobsDir: dir.path, sourceDownload: dispatch);
    final restored = coord.taskById(task.id)!;
    await waitFor(restored, TaskState.awaitingConfirm);
    expect(calls, 0);
    expect(coord.confirm(task.id), isTrue);
    await waitFor(restored, TaskState.done);
    expect(restored.outputPath, isNull);
    expect(calls, 1);
    await coord.dispose();
  });

  for (final archive in [false, true]) {
    test(
        'source task shows active transfer speed before the first page, archive=$archive',
        () async {
      final dir = await Directory.systemTemp.createTemp('meter-source-');
      addTearDown(() => dir.delete(recursive: true));
      final first = Completer<void>(), finish = Completer<void>();
      final file = File(p.join(dir.path, 'leaf.png'))
        ..writeAsBytesSync(img.encodePng(img.Image(width: 3, height: 2)));
      Future<List<String>> download(SourceRequest req, Directory dest,
          CancelToken cancel, void Function(int, int) progress,
          {void Function(int)? onBytes}) async {
        progress(archive ? 8192 : 0, archive ? 0 : 3);
        onBytes!(1024);
        progress(archive ? 9216 : 0, archive ? 0 : 3);
        first.complete();
        await finish.future;
        return [file.path];
      }

      final coord = Coordinator(
          config: Config(),
          jobsDir: dir.path,
          persistJobs: false,
          sourceDownload: download);
      addTearDown(coord.dispose);
      final task = coord.submitSource(
          SourceRequest(
              key: 'leaf',
              version: '1',
              scriptUrl: 'https://example.test/leaf.js',
              title: 'Leaf',
              comicId: '7',
              archiveId: archive ? 'zip' : null),
          const ConvertOptions(reviewPages: true));
      await first.future.timeout(const Duration(seconds: 5));
      expect(task.progressText, matches(RegExp(r'[1-9][0-9.]* ?[A-Za-z]+/s')));
      expect(task.progressText,
          contains(archive ? humanReadableSize(9216) : '0 / 3'));
      expect(task.pageDone, 0);
      expect(task.pageTotal, archive ? 0 : 3);
      expect(task.frac, isNull);
      if (!archive) {
        await Future<void>.delayed(const Duration(milliseconds: 2100));
        expect(task.progressText, endsWith('0 B/s'));
      }
      finish.complete();
      await waitFor(task, TaskState.awaitingConfirm);
      expect(task.progressText, isNot(contains('/s')));
    });
  }

  test(
      'enhanced gallery jobs resolve the pinned Venera profile and never fall back to legacy accounts',
      () async {
    final dir = await Directory.systemTemp.createTemp('gallery-profile-');
    addTearDown(() => dir.delete(recursive: true));
    final captured = <(String, EhSite)>[];
    final coord = Coordinator(
        jobsDir: dir.path,
        persistJobs: false,
        config: Config(accounts: [const Account(id: 'old', name: 'old')]),
        galleryAccount: (id, site) {
          captured.add((id, site));
          throw StateError('profile unavailable');
        });
    final options = const ConvertOptions().forGalleryProfile('specific');
    final t = coord.submit('https://exhentai.org/g/42/1234567890/', options);
    await waitFor(t, TaskState.failed);
    expect(captured, [('specific', EhSite.exhentai)]);
    expect(t.error, contains('profile unavailable'));
    expect(
        ConvertTask.fromJson(t.toJson()).options.galleryProfileId, 'specific');
    await coord.dispose();
  });

  test(
      'source tasks and duplicate detection retain the selected profile after restart',
      () async {
    final tmp = await Directory.systemTemp.createTemp('source-accounts-');
    addTearDown(() => tmp.delete(recursive: true));
    final config = Config();
    final page = File(p.join(tmp.path, 'page.png'))
      ..writeAsBytesSync(img.encodePng(img.Image(width: 2, height: 2)));
    final captured = <String>[];
    Future<List<String>> fetch(SourceRequest req, Directory dest,
        dynamic cancel, void Function(int, int) progress) async {
      captured.add(req.profileId);
      return [page.path];
    }

    var coord =
        Coordinator(config: config, jobsDir: tmp.path, sourceDownload: fetch);
    const base = SourceRequest(
        scriptUrl: 'https://catalog.example/test.js',
        key: 'test',
        version: '1',
        comicId: '1',
        metadata: BookMetadata(
            authors: ['Aki'],
            pageCount: 95,
            tags: ['medium:print'],
            tagNames: {'medium:print': '版画'}),
        title: 'one');
    final raw = base.toJson()..remove('profile');
    expect(SourceRequest.fromJson(raw).profileId, 'default');
    final alternate = SourceRequest.fromJson({
      ...raw,
      'profile': '另一账号',
      'quality_key': 'resolution',
      'quality_value': 1500
    });
    final first =
        coord.submitSource(base, const ConvertOptions(reviewPages: true));
    final other =
        coord.submitSource(alternate, const ConvertOptions(reviewPages: true));
    expect(other.id, isNot(first.id));
    expect(
        coord.submitSource(alternate, const ConvertOptions(reviewPages: true)),
        same(other));
    final lower =
        SourceRequest.fromJson({...alternate.toJson(), 'quality_value': 800});
    final small =
        coord.submitSource(lower, const ConvertOptions(reviewPages: true));
    expect(small.id, isNot(other.id));
    await waitFor(small, TaskState.awaitingConfirm);
    await waitFor(first, TaskState.awaitingConfirm);
    await waitFor(other, TaskState.awaitingConfirm);
    expect(captured, unorderedEquals(['default', '另一账号', '另一账号']));
    expect(other.meta!.authors, ['Aki']);
    expect(other.meta!.filecount, 1);
    final legacy = other.toJson(persist: true)
      ..remove('authors')
      ..remove('source_name');
    expect(ConvertTask.fromJson(legacy).meta!.authors, ['Aki']);
    await coord.dispose();
    coord =
        Coordinator(config: config, jobsDir: tmp.path, sourceDownload: fetch);
    addTearDown(coord.dispose);
    expect(coord.taskById(other.id)!.sourceRequest!.profileId, '另一账号');
    expect(coord.taskById(other.id)!.sourceRequest!.qualityValue, 1500);
    expect(coord.taskById(other.id)!.meta!.sourceName, 'test');
    expect(coord.taskById(other.id)!.meta!.tagNames['medium:print'], '版画');
    expect(coord.submitSource(base, const ConvertOptions()).id, first.id);
  });
  test(
      'local pages wait without holding a slot, survive restart, export the exact confirmed order',
      () async {
    final tmp = await Directory.systemTemp.createTemp('eh2pdf-order-');
    addTearDown(() => tmp.delete(recursive: true));
    final photos = Directory(p.join(tmp.path, 'Album'))..createSync();
    final empty = Directory(p.join(tmp.path, 'empty'))..createSync();
    final output = Directory(p.join(tmp.path, 'export'))..createSync();
    final oldPdf = File(p.join(output.path, 'Album.pdf'))
      ..writeAsStringSync('keep');
    for (final n in [10, 1, 2]) {
      final im = img.Image(width: 50, height: 60)
        ..clear(img.ColorRgb8(n * 20, 20, 120));
      File(p.join(photos.path, 'page$n.png'))
          .writeAsBytesSync(img.encodePng(im));
    }
    File(p.join(photos.path, 'ignore.txt')).writeAsStringSync('keep');
    final opts =
        ConvertOptions(cover: false, cbz: true, outputDir: output.path);
    final config = Config(
        settings: AppSettings(
            maxConcurrency: 1, cacheDir: p.join(tmp.path, 'cache')));
    var coord = Coordinator(config: config, jobsDir: tmp.path);
    final task = coord.submitFolder(photos.path, opts);
    expect(coord.submitFolder(photos.path, opts), same(task));
    await waitFor(task, TaskState.awaitingConfirm);
    expect(task.displayTitle, 'Album');
    expect(task.reviewPages.map(p.basename),
        ['page1.png', 'page2.png', 'page10.png']);
    expect(coord.confirm(task.id), isFalse);
    expect(coord.confirmPageOrder(task.id, [1, 1, 2]), isFalse);
    final other = coord.submitFolder(empty.path, opts);
    await waitFor(other, TaskState.failed);
    await coord.dispose();
    coord = Coordinator(config: config, jobsDir: tmp.path);
    addTearDown(coord.dispose);
    final restored = coord.taskById(task.id)!;
    expect(restored.stage, 'review_pages');
    expect(restored.reviewPages, task.reviewPages);
    expect(coord.confirmPageOrder(task.id, [2, 0, 1]), isTrue);
    await waitFor(restored, TaskState.done);
    expect(oldPdf.readAsStringSync(), 'keep');
    expect(File(restored.outputPath!).lengthSync(), greaterThan(500));
    final cbz =
        ZipDecoder().decodeBytes(File(restored.cbzPath!).readAsBytesSync());
    for (final (index, n) in [10, 1, 2].indexed) {
      expect(cbz.findFile('${index + 1}.png')!.content,
          File(p.join(photos.path, 'page$n.png')).readAsBytesSync());
    }
    final render = Platform.environment['EH2PDF_ORDER_TEST_PDF'];
    if (render != null) await File(restored.outputPath!).copy(render);
    expect(coord.removeTask(task.id, deleteFiles: true), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    expect(photos.listSync().length, 4);
    expect(oldPdf.readAsStringSync(), 'keep');
  });

  test('a reviewed folder uses the queued compression settings after restart',
      () async {
    final dir = await Directory.systemTemp.createTemp('folder-compression-');
    addTearDown(() => dir.delete(recursive: true));
    final album = Directory(p.join(dir.path, 'Album'))..createSync();
    final png = img.encodePng(img.Image(width: 24, height: 32));
    final source = File(p.join(album.path, 'cover.png'))..writeAsBytesSync(png);
    var core = Coordinator(config: const Config(), jobsDir: dir.path);
    addTearDown(() => core.dispose());
    final task = core.submitFolder(
      album.path,
      ConvertOptions(
        outputDir: dir.path,
        cover: false,
        cbz: true,
        compressImages: true,
        quality: 63,
      ),
    );
    await waitFor(task, TaskState.awaitingConfirm);
    await core.dispose();
    core = Coordinator(config: const Config(), jobsDir: dir.path);
    final resumed = core.taskById(task.id)!;
    expect(resumed.options.quality, 63);
    expect(core.confirmPageOrder(task.id, [0]), isTrue);
    await waitFor(resumed, TaskState.done);
    final archive = ZipDecoder().decodeBytes(File(resumed.cbzPath!).readAsBytesSync());
    final jpeg = archive.findFile('1.jpg')!.content;
    expect(jpeg.take(2), [0xff, 0xd8]);
    final pdf = latin1.decode(File(resumed.outputPath!).readAsBytesSync());
    expect(pdf, contains(latin1.decode(jpeg)));
    expect(source.readAsBytesSync(), png);
  });

  for (final legacy in [false, true]) {
    test('local ComicInfo reaches the PDF and CBZ after review and restart (legacy=$legacy)', () async {
      final tmp = await Directory.systemTemp.createTemp('comic-info-queue-');
      addTearDown(() => tmp.delete(recursive: true));
      final folder = Directory(p.join(tmp.path, 'Folder'))..createSync();
      final xml = File(p.join(folder.path, 'comicinfo.xml'));
      final tags = List.generate(280, (i) => 'sky:Star$i');
      xml.writeAsStringSync('<ComicInfo><Title>Local Atlas ☆</Title><Writer>Ada</Writer>'
          '<Series>Night Sky</Series><Volume>3</Volume><Number>7A</Number>'
          '<Publisher>Star Press</Publisher><Summary>Observatory Notes</Summary>'
          '<Tags>${tags.join(', ')}</Tags><PageCount>98</PageCount></ComicInfo>');
      for (final n in [1, 2]) {
        File(p.join(folder.path, '$n.png')).writeAsBytesSync(img.encodePng(img.Image(width: 60, height: 90)));
      }
      final cfg = Config();
      var coord = Coordinator(config: cfg, jobsDir: tmp.path);
      final task = coord.submitFolder(folder.path, ConvertOptions(cbz: true, outputDir: tmp.path));
      await waitFor(task, TaskState.awaitingConfirm);
      expect(task.displayTitle, 'Local Atlas ☆');
      expect(task.meta!.filecount, 2);
      expect(task.meta!.tags, tags);
      await coord.dispose();
      if (legacy) {
        final file = File(p.join(tmp.path, 'jobs.json'));
        final state = CredentialVault.readJson(file, 'jobs') as Map;
        final job = (state['tasks'] as List).single as Map;
        job.remove('comic_info');
        job['title'] = 'Folder';
        job['tags'] = [];
        CredentialVault.writeJson(file, state, 'jobs');
      } else {
        await xml.delete(); // the accepted queue snapshot is self-contained
      }
      coord = Coordinator(config: cfg, jobsDir: tmp.path);
      addTearDown(coord.dispose);
      final restored = coord.taskById(task.id)!;
      expect(coord.confirmPageOrder(task.id, [1, 0]), isTrue);
      await waitFor(restored, TaskState.done);
      expect(restored.meta!.tags, tags);
      expect(restored.meta!.comicInfo!['Publisher'], 'Star Press');
      expect(p.basename(restored.outputPath!), 'Local Atlas ☆.pdf');
      final pdf = latin1.decode(await File(restored.outputPath!).readAsBytes());
      expect(pdf, contains('/Type/Page'));
      final archive = ZipDecoder().decodeBytes(await File(restored.cbzPath!).readAsBytes());
      final info = utf8.decode(archive.findFile('ComicInfo.xml')!.content);
      expect(info, contains('<Writer>Ada</Writer>'));
      expect(info, contains('<Series>Night Sky</Series>'));
      expect(info, contains('<PageCount>2</PageCount>'));
      expect(info, contains('sky:Star279'));
    });
  }
}
