import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:saslprep/saslprep.dart';

import '../config.dart';
import '../diagnostics.dart';
import '../storage/credential_vault.dart';

Uint8List pdfPasswordBytes(String value) {
  // Standard Security Handler revision 6 prepares UTF-8 passwords before
  // hashing. Reject overlong input instead of silently truncating credentials.
  try {
    final normalized = value.codeUnits.every((c) => c >= 32 && c <= 126)
        ? value
        : Saslprep.saslprep(value, options: SaslprepOptions(true));
    final bytes = utf8.encode(normalized);
    if (bytes.isNotEmpty && bytes.length <= 127) return bytes;
  } catch (_) {
    // Some serializers include the offending string in their exception.
  }
  throw const FormatException('PDF 密码须为 1 至 127 个有效 UTF-8 字节');
}

bool isValidPdfPassword(String value) {
  try {
    pdfPasswordBytes(value);
    return true;
  } on FormatException {
    return false;
  }
}

String generatePdfPassword(
    {int length = 20,
    bool upper = true,
    bool lower = true,
    bool digits = true,
    bool symbols = false,
    String extra = ''}) {
  final groups = [
    if (upper) 'ABCDEFGHIJKLMNOPQRSTUVWXYZ',
    if (lower) 'abcdefghijklmnopqrstuvwxyz',
    if (digits) '0123456789',
    if (symbols) r'!@#$%&*+-=?_()[]{}:.,/',
    if (extra.isNotEmpty) extra,
  ].map((s) => s.runes.map(String.fromCharCode).toSet().toList()).toList();
  if (groups.isEmpty ||
      length < groups.length ||
      length > 127 ||
      groups.any((g) => g.any((c) => !isValidPdfPassword(c)))) {
    throw const FormatException('请选择字符组和可用的密码长度');
  }
  final pool = groups.expand((g) => g).toSet().toList();
  final random = Random.secure();
  final bytes = {for (final c in pool) c: pdfPasswordBytes(c).length};
  final slots = [...groups, ...List.filled(length - groups.length, pool)];
  final minBytes =
      slots.map((g) => g.map((c) => bytes[c]!).reduce(min)).toList();
  var reserved = minBytes.fold(0, (a, b) => a + b);
  if (reserved > 127) throw const FormatException('所选字符和长度超过 PDF 密码字节限制');
  var remaining = 127;
  final result = <String>[];
  for (var i = 0; i < slots.length; i++) {
    reserved -= minBytes[i];
    final allowed =
        slots[i].where((c) => bytes[c]! <= remaining - reserved).toList();
    final c = allowed[random.nextInt(allowed.length)];
    result.add(c);
    remaining -= bytes[c]!;
  }
  result.shuffle(random);
  final value = result.join();
  pdfPasswordBytes(value);
  return value;
}

/// Only explicitly saved values enter the encrypted vault. Task events and
/// queue persistence contain no PDF passwords.
class PdfPasswordStore {
  const PdfPasswordStore();
  File get _file => File(p.join(Config.dataDirPath, 'pdf_passwords.json'));
  Map<String, dynamic> _read() {
    try {
      return _file.existsSync()
          ? Map<String, dynamic>.from(
              CredentialVault.readJson(_file, 'pdf-passwords') as Map)
          : {};
    } catch (e, st) {
      Diagnostics.handled('pdf', '读取 PDF 密码库失败', e, st, sensitive: true);
      rethrow;
    }
  }

  void _write(Map data) {
    try {
      CredentialVault.writeJson(_file, data, 'pdf-passwords');
    } catch (e, st) {
      Diagnostics.handled('pdf', '保存 PDF 密码库失败', e, st, sensitive: true);
      rethrow;
    }
  }

  bool get rememberLast => _read()['remember'] == true;
  String? get last {
    final data = _read();
    return data['remember'] == true ? data['last'] as String? : null;
  }

  Map<String, String> get favorites =>
      Map<String, String>.from(_read()['favorites'] as Map? ?? {});
  void setRememberLast(bool enabled) {
    final data = _read()..['remember'] = enabled;
    if (!enabled) data.remove('last');
    _write(data);
  }

  void record(String password) {
    final data = _read();
    if (data['remember'] != true) return;
    pdfPasswordBytes(password);
    _write(data..['last'] = password);
  }

  void saveFavorite(String name, String password) {
    final label = name.trim();
    if (label.isEmpty) throw const FormatException('需要收藏名称');
    pdfPasswordBytes(password);
    final data = _read();
    final values = Map<String, String>.from(data['favorites'] as Map? ?? {});
    _write(data..['favorites'] = (values..[label] = password));
  }

  void removeFavorite(String name) {
    final data = _read();
    final values = Map<String, String>.from(data['favorites'] as Map? ?? {});
    _write(data..['favorites'] = (values..remove(name)));
  }
}
