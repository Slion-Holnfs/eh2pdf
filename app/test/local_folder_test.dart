import 'dart:io';

import 'package:eh2pdf_app/services/local_folder.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart' show FontResolver;
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  test('a fresh offline install can use the packaged PDF cover font', () async {
    final root = await Directory.systemTemp.createTemp('eh2pdf-bundled-font-');
    addTearDown(() => root.delete(recursive: true));
    var loads = 0;
    Future<List<int>> load() async {
      loads++;
      final asset = await rootBundle.load('assets/fonts/DroidSansFallbackFull.ttf.gz');
      return gzip.decode(asset.buffer.asUint8List(asset.offsetInBytes, asset.lengthInBytes));
    }
    await FontResolver.installBundledFont(root.path, load);
    await FontResolver.installBundledFont(root.path, load);
    expect(loads, 1);
    final cached = Directory(p.join(root.path, 'fonts')).listSync().single;
    final font = await FontResolver(allowDownload: false).resolve(configured: cached.path);
    expect(font, isNotNull);
    expect(await (cached as File).openRead(0, 4).first, [0, 1, 0, 0]);
  });

  test(
    'folder settings preserve existing paths with trailing spaces',
    () async {
      final root = await Directory.systemTemp.createTemp('eh2pdf-path-');
      addTearDown(() => root.delete(recursive: true));
      final folder = await Directory(p.join(root.path, 'Album ')).create();
      expect(configuredFolderPath(folder.path), folder.path);
      expect(configuredFolderPath('  ${root.path}  '), root.path);
      expect(configuredFolderPath('   '), isNull);
      expect(configuredFolderPath(null), isNull);
    },
    skip: Platform.isWindows,
  );
  test(
    'storage locations preserve platform volume labels and private roots',
    () async {
      const device = MethodChannel('org.slion.eh2pdf/device');
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(device, (call) async {
        expect(call.method, 'storageRoots');
        return [
          {
            'path': '/volume/0',
            'kind': 'shared',
            'volumeName': 'Device Storage',
          },
          {'path': '/mnt/card', 'kind': 'shared', 'volumeName': 'SD'},
          {
            'path': '/volume/0/app',
            'kind': 'externalApp',
            'volumeName': 'Device Storage',
          },
          {'path': '/app', 'kind': 'internalApp', 'volumeName': null},
        ];
      });
      addTearDown(() => messenger.setMockMethodCallHandler(device, null));
      final roots = await androidFolderLocations();
      expect(roots.map((r) => r.path), [
        '/volume/0',
        '/mnt/card',
        '/volume/0/app',
        '/app',
      ]);
      expect(roots.map((r) => r.volumeName), [
        'Device Storage',
        'SD',
        'Device Storage',
        null,
      ]);
      expect(roots.map((r) => r.kind), [
        'shared',
        'shared',
        'externalApp',
        'internalApp',
      ]);
    },
  );

  test(
    'folder selection checks the access used by imports and output',
    () async {
      final root = await Directory.systemTemp.createTemp('eh2pdf-folders-');
      addTearDown(() => root.delete(recursive: true));
      final book = await Directory(p.join(root.path, 'Book')).create();
      final empty = await Directory(p.join(root.path, 'empty')).create();
      final page = await File(p.join(book.path, '01.JPG'))
          .writeAsBytes([1, 2, 3]);
      await File(p.join(empty.path, 'notes.txt')).create();

      expect(
        await directoryChildren(root.path),
        unorderedEquals([book.path, empty.path]),
      );
      expect(await checkFolderAccess(root.path, images: true), isFalse);
      expect(await checkFolderAccess(empty.path, images: true), isFalse);
      expect(await checkFolderAccess(book.path, images: true), isTrue);
      expect(await checkFolderAccess(book.path, images: false), isTrue);
      expect(await book.list().map((f) => f.path).toList(), [page.path]);
      expect(await page.readAsBytes(), [1, 2, 3]);
      await expectLater(
        checkFolderAccess(page.path, images: false),
        throwsA(isA<FileSystemException>()),
      );
    },
  );

  test('directoryPathFromPickedUri handles desktop file URIs and Android SAF tree URIs', () {
    expect(
      directoryPathFromPickedUri(
        Uri.directory('/tmp/Album ', windows: false),
        windows: false,
      ),
      '/tmp/Album ',
    );
    expect(
      directoryPathFromPickedUri(
        Uri.directory('/', windows: false),
        windows: false,
      ),
      '/',
    );
    expect(
      directoryPathFromPickedUri(
        Uri.directory(r'C:\Users\Demo\Output', windows: true),
        windows: true,
      ),
      r'C:\Users\Demo\Output',
    );
    expect(
      directoryPathFromPickedUri(
        Uri.parse(
          'content://com.android.externalstorage.documents/tree/primary%3ADownload%2FEH',
        ),
      ),
      '/storage/emulated/0/Download/EH',
    );
    expect(
      directoryPathFromPickedUri(
        Uri.parse(
          'content://com.android.externalstorage.documents/tree/1234-5678%3AComics',
        ),
      ),
      '/storage/1234-5678/Comics',
    );
    expect(
      directoryPathFromPickedUri(
        Uri.parse(
          'content://com.android.externalstorage.documents/tree/primary%3A..%2Fetc',
        ),
      ),
      isNull,
    );
  });
}
