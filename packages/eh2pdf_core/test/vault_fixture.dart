import 'dart:math';
import 'dart:io';
import 'package:test/test.dart';
import 'dart:typed_data';
import 'package:eh2pdf_core/eh2pdf_core.dart';

void useTestVault() {
  setUp(() {
    final dir = Directory.systemTemp.createTempSync('eh2pdf-core-test-');
    Config.dirOverride = dir.path;
    addTearDown(() {
      Config.dirOverride = null;
      dir.deleteSync(recursive: true);
    });
  });
  final rng = Random.secure();
  CredentialVault.attach(
      Uint8List.fromList(List.generate(32, (_) => rng.nextInt(256))));
}
