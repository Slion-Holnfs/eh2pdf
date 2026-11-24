import 'dart:async';
import 'dart:math';
import 'dart:io';
import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  final rng = Random.secure();
  CredentialVault.attach(
    Uint8List.fromList(List.generate(32, (_) => rng.nextInt(256))),
  );
  final dir = Directory.systemTemp.createTempSync('eh2pdf-flutter-test-');
  Config.dirOverride = dir.path;
  try {
    await testMain();
  } finally {
    if (dir.existsSync()) dir.deleteSync(recursive: true);
  }
}
