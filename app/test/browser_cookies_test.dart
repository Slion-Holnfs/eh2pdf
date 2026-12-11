import 'dart:typed_data';

import 'package:eh2pdf_app/platform/browser_cookies.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:pointycastle/export.dart' as pc;
import 'package:sqlite3/sqlite3.dart';

Uint8List _deriveKey() {
  final d = pc.PBKDF2KeyDerivator(pc.HMac(pc.SHA1Digest(), 64))
    ..init(
      pc.Pbkdf2Parameters(Uint8List.fromList('saltysalt'.codeUnits), 1, 16),
    );
  return d.process(Uint8List.fromList('peanuts'.codeUnits));
}

/// 手工构造 v10 加密值(AES-128-CBC + PKCS7)。
Uint8List _encryptV10(Uint8List key, Uint8List plain) {
  final padLen = 16 - (plain.length % 16);
  final padded = Uint8List(plain.length + padLen)
    ..setAll(0, plain)
    ..fillRange(plain.length, plain.length + padLen, padLen);
  final iv = Uint8List.fromList(List.generate(16, (i) => i + 1));
  final cipher = pc.CBCBlockCipher(
    pc.AESEngine(),
  )..init(true, pc.ParametersWithIV<pc.KeyParameter>(pc.KeyParameter(key), iv));
  final ct = Uint8List(padded.length);
  for (var off = 0; off < padded.length; off += 16) {
    cipher.processBlock(padded, off, ct, off);
  }
  return Uint8List.fromList([...'v10'.codeUnits, ...iv, ...ct]);
}

void main() {
  test('v10 解密:peanuts 派生密钥往返', () {
    final key = _deriveKey();
    final plain = Uint8List.fromList('ipb_member_id=123456'.codeUnits);
    final dec = decryptChromiumV10(_encryptV10(key, plain), [key]);
    expect(dec, isNotNull);
    expect(String.fromCharCodes(dec!), 'ipb_member_id=123456');
  });

  test('v10 解密:错误密钥返回 null', () {
    final key = _deriveKey();
    final wrong = Uint8List.fromList(List.generate(16, (i) => 0xff - i));
    final blob = _encryptV10(key, Uint8List.fromList('abc'.codeUnits));
    expect(decryptChromiumV10(blob, [wrong]), isNull);
  });

  test('v20/短数据返回 null', () {
    final key = _deriveKey();
    expect(
      decryptChromiumV10(Uint8List.fromList('v20'.codeUnits), [key]),
      isNull,
    );
    expect(decryptChromiumV10(Uint8List(10), [key]), isNull);
  });

  test('sqlite3 3.x build hook loads native sqlite3 and closes cleanly', () {
    final db = sqlite3.openInMemory();
    try {
      db.execute('CREATE TABLE cookies (name TEXT, value TEXT)');
      db.execute(
        'INSERT INTO cookies (name, value) VALUES (?, ?)',
        ['ipb_member_id', '123456'],
      );
      final rows = db.select('SELECT name, value FROM cookies');
      expect(rows, hasLength(1));
      expect(rows.single['value'], '123456');
    } finally {
      db.close();
    }
  });
}
