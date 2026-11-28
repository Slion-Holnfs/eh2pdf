import 'dart:math';
import 'dart:typed_data';

import 'package:pdf/pdf.dart';
import 'package:pdf/src/pdf/format/dict.dart';
import 'package:pdf/src/pdf/format/num.dart';
import 'package:pdf/src/pdf/format/object_base.dart';
import 'package:pdf/src/pdf/format/string.dart';

import 'native_cipher.dart';
import 'passwords.dart';

// ISO 32000-2, Standard Security Handler revision 6 (algorithms 2.B, 8–10).
// RustCrypto implements the hash and AES primitives. Strings and streams use
// the per-file key. The security dictionary and trailer IDs remain clear.
class GalleryPdfEncryption extends PdfEncryption {
  GalleryPdfEncryption(PdfDocument doc, String password) : super(doc) {
    final user = pdfPasswordBytes(password);
    final userEntry = _entry(user, Uint8List(0));
    final ownerEntry = _entry(_random(32), userEntry.$1);
    final perms = Uint8List.fromList([
      0xfc,
      0xff,
      0xff,
      0xff,
      0xff,
      0xff,
      0xff,
      0xff,
      0x54,
      0x61,
      0x64,
      0x62,
      ..._random(4)
    ]);
    // A single block with a zero CBC IV is the ECB block required for /Perms.
    encryptPdfBlocks(_key, Uint8List(16), perms);
    PdfString binary(Uint8List v) => PdfString(v, encrypted: false);
    params.values.addAll({
      '/Filter': const PdfName('/Standard'),
      '/V': const PdfNum(5),
      '/R': const PdfNum(6),
      '/Length': const PdfNum(256),
      '/P': const PdfNum(-4),
      '/U': binary(userEntry.$1),
      '/UE': binary(userEntry.$2),
      '/O': binary(ownerEntry.$1),
      '/OE': binary(ownerEntry.$2),
      '/Perms': binary(perms),
      '/CF': PdfDict({
        '/StdCF': PdfDict({
          '/AuthEvent': const PdfName('/DocOpen'),
          '/CFM': const PdfName('/AESV3'),
          '/Length': const PdfNum(32)
        })
      }),
      '/StmF': const PdfName('/StdCF'),
      '/StrF': const PdfName('/StdCF'),
    });
  }

  static final _rng = Random.secure();
  static Uint8List _random(int n) =>
      Uint8List.fromList(List.generate(n, (_) => _rng.nextInt(256)));
  final _key = _random(32);
  Uint8List get fileEncryptionKey => _key.asUnmodifiableView();

  (Uint8List, Uint8List) _entry(Uint8List password, Uint8List userKey) {
    final validation = _random(8), wrapping = _random(8);
    final entry = Uint8List.fromList([
      ...derivePdfPasswordHash(password, validation, userKey),
      ...validation,
      ...wrapping,
    ]);
    final key = derivePdfPasswordHash(password, wrapping, userKey);
    final wrapped = Uint8List.fromList(_key);
    encryptPdfBlocks(key, Uint8List(16), wrapped);
    return (entry, wrapped);
  }

  @override
  Uint8List encrypt(Uint8List input, PdfObjectBase object) {
    final iv = _random(16), pad = 16 - input.length % 16;
    final out = Uint8List(16 + input.length + pad)
      ..setAll(0, iv)
      ..setAll(16, input);
    out.fillRange(16 + input.length, out.length, pad);
    encryptPdfBlocks(_key, iv, Uint8List.sublistView(out, 16));
    return out;
  }
}
