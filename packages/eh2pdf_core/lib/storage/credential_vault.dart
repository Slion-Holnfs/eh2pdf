import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart';

import 'system_vault.dart';

class VaultException implements Exception {
  const VaultException(this.message);
  final String message;
  @override
  String toString() => message;
}

class VaultPasswordRequired extends VaultException {
  const VaultPasswordRequired(this.creating) : super('需要主密码以解锁凭据');
  final bool creating;
}

Uint8List _random(int length) {
  final rng = Random.secure();
  return Uint8List.fromList(List.generate(length, (_) => rng.nextInt(256)));
}

Uint8List _crypt(bool encrypt, Uint8List key, Uint8List nonce, String label,
    Uint8List input) {
  final cipher = GCMBlockCipher(AESEngine())
    ..init(
        encrypt,
        AEADParameters(KeyParameter(key), 128, nonce,
            Uint8List.fromList(utf8.encode('org.slion.eh2pdf/v1/$label'))));
  return cipher.process(input);
}

String _seal(Uint8List key, String label, Uint8List value) {
  final nonce = _random(12);
  return base64Encode([...nonce, ..._crypt(true, key, nonce, label, value)]);
}

Uint8List _open(Uint8List key, String label, String value) {
  try {
    final bytes = base64Decode(value);
    return _crypt(false, key, Uint8List.sublistView(bytes, 0, 12), label,
        Uint8List.sublistView(bytes, 12));
  } catch (_) {
    throw const VaultException('凭据认证失败，请检查解锁凭据及加密文件');
  }
}

Future<Uint8List> _derive(String pass, Uint8List salt) => Isolate.run(() {
      final kdf = Argon2BytesGenerator()
        ..init(Argon2Parameters(Argon2Parameters.ARGON2_id, salt,
            memoryPowerOf2: 15, iterations: 3, lanes: 1, desiredKeyLength: 32));
      return kdf.process(Uint8List.fromList(utf8.encode(pass)));
    });

typedef AndroidVault = Future<Uint8List> Function(
    String operation, Uint8List input);

Future<bool> _hasEncryptedRecords(Directory config, Directory? data) async {
  const header = 'eh2pdf:enc:';
  bool sealed(File file) {
    if (!file.existsSync()) return false;
    final input = file.openSync();
    try {
      return ascii.decode(input.readSync(header.length), allowInvalid: true) ==
          header;
    } finally {
      input.closeSync();
    }
  }

  if (sealed(File(p.join(config.path, 'config.json')))) return true;
  if (data == null) return false;
  for (final name in [
    'jobs.json',
    'search_history.json',
    'eh2pdf.log',
    'pdf_passwords.json'
  ]) {
    if (sealed(File(p.join(data.path, name)))) return true;
  }
  final sources = Directory(p.join(data.path, 'venera'));
  if (await sources.exists()) {
    await for (final entry
        in sources.list(recursive: true, followLinks: false)) {
      if (entry is File && sealed(entry)) return true;
    }
  }
  return false;
}

class CredentialVault {
  static Uint8List? _key;
  static const prefix = 'eh2pdf:enc:1:';
  static Uint8List get isolateKey =>
      Uint8List.fromList(_key ?? (throw const VaultException('凭据库尚未解锁')));
  static void attach(Uint8List key) {
    if (key.length != 32) throw const VaultException('无效的凭据密钥');
    _key = Uint8List.fromList(key);
  }

  static Future<void> unlock(Directory directory,
      {Directory? dataDirectory,
      String? passphrase,
      AndroidVault? androidKey}) async {
    await directory.create(recursive: true);
    final file = File(p.join(directory.path, 'vault-v1.json'));
    final lock = await File('${file.path}.lock').open(mode: FileMode.append);
    try {
      await lock.lock(FileLock.blockingExclusive);
      final existing = file.existsSync();
      if (!existing && await _hasEncryptedRecords(directory, dataDirectory)) {
        throw const VaultException('现有数据已加密，请恢复对应的 vault-v1.json 和原解锁凭据');
      }
      final Map<String, dynamic> m = existing
          ? jsonDecode(await file.readAsString()) as Map<String, dynamic>
          : <String, dynamic>{};
      var scheme = m['method'] ??
          (Platform.isAndroid
              ? 'android'
              : Platform.isWindows
                  ? 'dpapi'
                  : 'secret-service');
      final id = existing ? m['id'] as String : base64UrlEncode(_random(24));
      Uint8List key;
      if (!existing && scheme == 'secret-service' && passphrase != null)
        scheme = 'password';
      if (scheme == 'secret-service') {
        try {
          key = existing
              ? await Isolate.run(() => systemSecret(id, null))
              : _random(32);
          if (!existing) await Isolate.run(() => systemSecret(id, key));
        } catch (_) {
          if (existing) throw const VaultException('无法打开系统密钥环，请先解锁原密钥环再重试');
          throw const VaultPasswordRequired(true);
        }
      } else if (scheme == 'password') {
        if (passphrase == null) throw VaultPasswordRequired(!existing);
        if (!existing && passphrase.runes.length < 10)
          throw const VaultException('主密码至少需要 10 个字符');
        final salt = existing ? base64Decode(m['salt']) : _random(16);
        final derived = await _derive(passphrase, salt);
        try {
          key = existing
              ? _open(derived, 'master/$id', m['wrapped'])
              : _random(32);
          if (!existing) {
            m['salt'] = base64Encode(salt);
            m['wrapped'] = _seal(derived, 'master/$id', key);
          }
        } finally {
          derived.fillRange(0, derived.length, 0);
        }
      } else if (scheme == 'android' || scheme == 'dpapi') {
        final bytes = existing ? base64Decode(m['wrapped']) : _random(32);
        final operation = existing ? 'unwrap' : 'wrap';
        final out = scheme == 'android'
            ? await (androidKey ??
                    (throw const VaultException('无法访问 Android Keystore')))(
                operation, bytes)
            : await windowsProtect(operation, bytes);
        key = existing ? out : bytes;
        if (!existing) m['wrapped'] = base64Encode(out);
      } else {
        throw const VaultException('未知的凭据库格式');
      }
      if (existing) {
        _open(key, 'verify/$id', m['check']);
      } else {
        m.addAll({
          'method': scheme,
          'id': id,
          'check': _seal(key, 'verify/$id', Uint8List(0))
        });
        atomicText(file, jsonEncode(m));
      }
      attach(key);
    } on VaultException {
      rethrow;
    } catch (_) {
      throw const VaultException('无法打开凭据库，请检查系统凭据及文件权限');
    } finally {
      await lock.close();
    }
  }

  static String encrypt(String text, String label) =>
      '$prefix${_seal(_key ?? (throw const VaultException('凭据库尚未解锁')), label, Uint8List.fromList(utf8.encode(text)))}';
  static String decrypt(String text, String label) {
    if (!text.startsWith(prefix)) {
      if (text.startsWith('eh2pdf:enc:'))
        throw const VaultException('无法识别的加密格式');
      return text;
    }
    return utf8.decode(_open(_key ?? (throw const VaultException('凭据库尚未解锁')),
        label, text.substring(prefix.length)));
  }

  static void atomicText(File file, String text) {
    file.parent.createSync(recursive: true);
    final tmp = File('${file.path}.tmp.${base64UrlEncode(_random(12))}');
    try {
      tmp.writeAsStringSync(text, flush: true);
      tmp.renameSync(file.path);
    } finally {
      if (tmp.existsSync()) tmp.deleteSync();
    }
  }

  // Reads have no filesystem side effects. Only the explicit post-unlock
  // migration may replace an existing legacy file.
  static String readText(File file, String label) =>
      decrypt(file.readAsStringSync(), label);
  static dynamic readJson(File file, String label) =>
      jsonDecode(readText(file, label));
  static void migrateFile(File file, String label) {
    final stored = file.readAsStringSync();
    if (!stored.startsWith(prefix)) atomicText(file, encrypt(stored, label));
  }

  static void writeJson(File file, Object? value, String label) =>
      atomicText(file, encrypt(jsonEncode(value), label));
}
