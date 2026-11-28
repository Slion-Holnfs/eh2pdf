import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:eh2pdf_core/pdf/native_cipher.dart';
import 'package:eh2pdf_core/pdf/passwords.dart' show pdfPasswordBytes;
import 'package:image/image.dart' as img;
import 'package:path/path.dart' as p;
import 'package:test/test.dart';

import 'vault_fixture.dart';

void main() {
  useTestVault();
  test('PDF revision 6 derives interoperable user and owner hashes', () {
    // pypdf AlgV5.calculate_hash(6, password, salt, user_entry).
    final emptyUser = Uint8List(0);
    final user = derivePdfPasswordHash(
      pdfPasswordBytes('PDF-☆'),
      Uint8List.fromList(List.generate(8, (i) => i)),
      emptyUser,
    );
    final owner = derivePdfPasswordHash(
      Uint8List.fromList(List.generate(127, (i) => i + 1)),
      Uint8List.fromList(ascii.encode('12345678')),
      Uint8List.fromList(List.generate(48, (i) => i)),
    );
    expect(base64Encode(user),
        '8DF2p2uomQlbATkfOXGbrffyu1zPdWgQ39v1U7hNrSQ=');
    expect(base64Encode(owner),
        'ckMCSjet2oT+o6i7fUdmyafNWkhKHbta+kzzCM1WMI4=');
    for (final (p, s, u) in [(0, 8, 0), (128, 8, 0), (1, 7, 0), (1, 8, 47)]) {
      expect(
          () => derivePdfPasswordHash(Uint8List(p), Uint8List(s), Uint8List(u)),
          throwsArgumentError);
    }
  });
  test('PDF AES preserves CBC chaining across pinned buffer boundaries', () {
    // OpenSSL enc -aes-{128,256}-cbc -nopad on the same input.
    const digests = {
      16: 'e204b947b60f94e849ff03e92cfe30faadca375b92e052d976c79de78fc2e75d',
      32: 'de99433e4d7d149dc46a9213541c4bc5c947be475c20eba11fff8e33faac1c97',
    };
    for (final entry in digests.entries) {
      final key = Uint8List.fromList(List.generate(entry.key, (i) => i));
      final iv = Uint8List.fromList(List.generate(16, (i) => i + 16));
      final buffer = Uint8List(2 + 2 * 65536 + 16);
      final data = Uint8List.sublistView(buffer, 1, buffer.length - 1);
      for (var i = 0; i < data.length; i++) {
        data[i] = i * 37 + (i >> 8);
      }
      encryptPdfBlocks(key, iv, data);
      expect(sha256.convert(data).toString(), entry.value);
      expect([buffer.first, buffer.last], [0, 0]);
    }
  });
  test(
      'default off and last password and named favorites are stored encrypted only on request',
      () {
    expect(AppSettings.fromJson({}).pdfEncryption, isFalse);
    expect(
        AppSettings.fromJson(const AppSettings(pdfEncryption: true).toJson())
            .pdfEncryption,
        isTrue);
    const store = PdfPasswordStore();
    const secret = 'Botanical-fixture-only';
    expect(store.rememberLast, isFalse);
    store.record(secret);
    expect(store.last, isNull);
    store.setRememberLast(true);
    store.record(secret);
    store.saveFavorite('Garden', secret);
    expect(store.last, secret);
    expect(store.favorites['Garden'], secret);
    final bytes = File(p.join(Config.dataDirPath, 'pdf_passwords.json'))
        .readAsStringSync();
    expect(bytes, startsWith(CredentialVault.prefix));
    expect(bytes, isNot(contains(secret)));
    expect(bytes, isNot(contains('Garden')));
    store.setRememberLast(false);
    expect(store.last, isNull);
    expect(store.favorites.length, 1);
    store.removeFavorite('Garden');
    expect(store.favorites, isEmpty);
  });
  test(
      'generator includes each selected alphabet and validates length in code points and prepared bytes',
      () {
    for (var i = 0; i < 20; i++) {
      final generated =
          generatePdfPassword(length: 32, symbols: true, extra: '花草');
      expect(generated.runes.length, 32);
      for (final pattern in [
        '[A-Z]',
        '[a-z]',
        '[0-9]',
        r'[^A-Za-z0-9花草]',
        '[花草]'
      ]) {
        expect(generated, matches(RegExp(pattern)));
      }
    }
    expect(
        generatePdfPassword(
            length: 1, upper: false, lower: false, digits: false, extra: '花'),
        '花');
    expect(() => generatePdfPassword(length: 1), throwsFormatException);
    expect(() => generatePdfPassword(upper: false, lower: false, digits: false),
        throwsFormatException);
    expect(isValidPdfPassword(''), isFalse);
    expect(isValidPdfPassword('密' * 43), isFalse);
    expect(isValidPdfPassword('密' * 42), isTrue);
    expect(isValidPdfPassword('A' * 128), isFalse);
    expect(isValidPdfPassword('A\u0000B'), isFalse);
  });

  test(
      'worker enforces PDF password after page approval and restores a waiting task without its password',
      () async {
    final root = Directory(Config.dirOverride!);
    final album = Directory(p.join(root.path, 'album'))..createSync();
    final out = Directory(p.join(root.path, 'out'));
    final pages = <String>[];
    for (final color in [0xff, 0x40]) {
      final image = img.Image(width: 24, height: 36);
      img.fill(image, color: img.ColorRgb8(color, 0x75, 0x45));
      final f = File(p.join(album.path, '$color.jpg'))
        ..writeAsBytesSync(img.encodeJpg(image));
      pages.add(f.path);
    }
    const secret = 'Atlas-植物-82';
    final config =
        Config(settings: AppSettings(cacheDir: root.path, maxConcurrency: 1));
    var coord = Coordinator(config: config, jobsDir: root.path);
    addTearDown(() => coord.dispose());
    final t = coord.submitFolder(
        album.path,
        ConvertOptions(
            encryptPdf: true,
            requireConfirm: false,
            cover: false,
            outputDir: out.path));
    Future<void> until(bool Function() done) async {
      final timer = Stopwatch()..start();
      while (!done() && timer.elapsed.inSeconds < 20) {
        await Future<void>.delayed(const Duration(milliseconds: 20));
      }
      expect(done(), isTrue);
    }

    await until(() => t.stage == 'review_pages');
    expect(coord.confirmPageOrder(t.id, [1, 0]), isTrue);
    await until(() => t.stage == 'pdf_password');
    expect(coord.confirm(t.id), isFalse);
    expect(coord.setPdfPassword(t.id, ''), isFalse);
    expect(out.existsSync(), isFalse);
    await coord.dispose();
    coord = Coordinator(config: config, jobsDir: root.path);
    final resumed = coord.taskById(t.id)!;
    expect(resumed.stage, 'pdf_password');
    expect(coord.setPdfPassword(t.id, secret), isTrue);
    expect(coord.setPdfPassword(t.id, secret), isFalse);
    await until(
        () => {TaskState.done, TaskState.failed}.contains(resumed.state));
    expect(resumed.error, isNull);
    final output = File(resumed.outputPath!);
    expect(utf8.decode(output.readAsBytesSync(), allowMalformed: true),
        startsWith('%PDF-2.0'));
    expect(jsonEncode(resumed.toJson(persist: true)), isNot(contains(secret)));
    expect(
        CredentialVault.readText(File(p.join(root.path, 'jobs.json')), 'jobs'),
        isNot(contains(secret)));
    // Verify against an independent PDF implementation when Poppler is installed.
    try {
      await Process.run('pdfinfo', ['-v']);
    } on ProcessException {
      return;
    }
    expect((await Process.run('pdfinfo', [output.path])).exitCode, isNot(0));
    expect(
        (await Process.run('pdfinfo', ['-upw', 'wrong', output.path])).exitCode,
        isNot(0));
    final info = await Process.run('pdfinfo', ['-upw', secret, output.path]);
    expect(info.exitCode, 0, reason: info.stderr as String);
    expect(info.stdout, contains('AES-256'));
    expect(info.stdout, matches(RegExp(r'Pages:\s*2')));
    // The chosen order reverses the naturally sorted names 64.jpg, 255.jpg.
    final ref = await PdfBuilder.build(
        imagePaths: pages, outPath: p.join(root.path, 'plain.pdf'));
    final enc = p.join(root.path, 'encrypted'),
        expected = p.join(root.path, 'expected');
    Future<void> render(List<String> args) async {
      final run = await Process.run('pdftoppm', args);
      expect(run.exitCode, 0, reason: run.stderr as String);
    }

    await render(['-r', '72', '-upw', secret, output.path, enc]);
    await render(['-r', '72', ref.path, expected]);
    for (final page in [1, 2]) {
      expect(File('$enc-$page.ppm').readAsBytesSync(),
          orderedEquals(File('$expected-$page.ppm').readAsBytesSync()));
    }
  });
}
