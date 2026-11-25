import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

Future<Uint8List> readGrayscaleArchive() {
  final core = Isolate.resolvePackageUriSync(
      Uri.parse('package:eh2pdf_core/eh2pdf_core.dart'))!;
  return File.fromUri(core.resolve('../test/fixtures/grayscale-pages.zip'))
      .readAsBytes();
}
