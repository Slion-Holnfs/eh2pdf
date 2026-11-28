import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;
import 'package:pointycastle/export.dart' show AEADParameters, AESEngine, GCMBlockCipher, KeyParameter;
import 'package:test/test.dart';

void main() {
  test(
      'a restored source profile alone cannot be overwritten by creating a new vault',
      () async {
    final temp = await Directory.systemTemp.createTemp('vault-orphan-');
    addTearDown(() => temp.delete(recursive: true));
    final data = Directory(p.join(temp.path, 'data'));
    final config = Directory(p.join(temp.path, 'config'));
    final profile =
        File(p.join(data.path, 'venera', 'profiles', 'one', 'settings.json'));
    CredentialVault.attach(Uint8List.fromList(List.generate(32, (i) => i)));
    CredentialVault.writeJson(profile, {'token': 'old-account'}, 'profile');
    final before = profile.readAsBytesSync();
    await expectLater(
        CredentialVault.unlock(config,
            dataDirectory: data, passphrase: 'new-password-attempt'),
        throwsA(isA<VaultException>()
            .having((e) => e.message, 'message', contains('vault-v1.json'))));
    expect(File(p.join(config.path, 'vault-v1.json')).existsSync(), isFalse);
    expect(profile.readAsBytesSync(), before);
  });

  test('authenticated records bind the purpose and reject tampering', () {
    CredentialVault.attach(Uint8List.fromList(List.generate(32, (i) => i)));
    final one = CredentialVault.encrypt('private-token', 'account/one');
    expect(one, isNot(contains('private-token')));
    expect(CredentialVault.encrypt('private-token', 'account/one'), isNot(one));
    expect(CredentialVault.decrypt(one, 'account/one'), 'private-token');
    expect(() => CredentialVault.decrypt(one, 'account/two'),
        throwsA(isA<VaultException>()));
    final bytes = base64Decode(one.substring(CredentialVault.prefix.length));
    bytes[14] ^= 1;
    expect(
        () => CredentialVault.decrypt(
            '${CredentialVault.prefix}${base64Encode(bytes)}', 'account/one'),
        throwsA(isA<VaultException>()));
  });

  test('v1 records interoperate with the original GCM encoder in both directions', () {
    final key = Uint8List.fromList(List.generate(32, (i) => i));
    CredentialVault.attach(key);
    const label = 'profile/读者';
    final aad = utf8.encode('org.slion.eh2pdf/v1/$label');
    Uint8List legacy(bool encrypt, Uint8List nonce, Uint8List data) {
      final cipher = GCMBlockCipher(AESEngine())
        ..init(encrypt, AEADParameters(KeyParameter(key), 128, nonce, aad));
      return cipher.process(data);
    }

    for (final text in ['', '密钥🔑', 'a' * 65537]) {
      final plain = utf8.encode(text);
      final nonce = Uint8List(12)..last = plain.length & 255;
      final old = base64Encode([...nonce, ...legacy(true, nonce, plain)]);
      expect(CredentialVault.decrypt('${CredentialVault.prefix}$old', label), text);

      final stored = CredentialVault.encrypt(text, label);
      final bytes = base64Decode(stored.substring(CredentialVault.prefix.length));
      expect(bytes.length, 12 + plain.length + 16);
      expect(legacy(false, Uint8List.sublistView(bytes, 0, 12),
          Uint8List.sublistView(bytes, 12)), plain);
      for (final length in [0, 11, 12, 27, bytes.length - 1]) {
        final partial = base64Encode(Uint8List.sublistView(bytes, 0, length));
        expect(() => CredentialVault.decrypt('${CredentialVault.prefix}$partial', label),
            throwsA(isA<VaultException>()));
      }
    }
    expect(CredentialVault.decrypt('legacy text', label), 'legacy text');
    expect(() => CredentialVault.decrypt('eh2pdf:enc:2:record', label),
        throwsA(isA<VaultException>()));
  });

  test(
      'old credentials, inactive profiles, logs and cached signed links migrate with a recoverable passphrase',
      () async {
    final dir = await Directory.systemTemp.createTemp('vault-upgrade-');
    Config.dirOverride = dir.path;
    addTearDown(() async {
      Config.dirOverride = null;
      await dir.delete(recursive: true);
    });
    final config = Directory(Config.configDirPath)..createSync(recursive: true);
    await CredentialVault.unlock(config,
        passphrase: 'unit-test-private-passphrase');
    const secret = 'CANARY_private_12345';
    File init(String path, Object? value) => File(path)
      ..createSync(recursive: true)
      ..writeAsStringSync(jsonEncode(value));
    final cfg = init(p.join(config.path, 'config.json'), {
      'accounts': [
        {
          'id': 'id',
          'name': 'test',
          'ipb_member_id': '4',
          'ipb_pass_hash': secret
        }
      ],
      'aah_keys': [
        {'id': 'k', 'label': 'k', 'key': secret}
      ],
      'settings': {'global_proxy': 'https://user:$secret@proxy.invalid'}
    });
    final data = Config.dataDirPath;
    final profile = init(
        p.join(
            data, 'venera', 'profiles', 'one', 'cookies', 'values', 'a' * 64),
        {'value': secret});
    final log = init(p.join(data, 'eh2pdf.log'), {'message': secret});
    final jobs =
        init(p.join(data, 'jobs.json'), {'tasks': [], 'extra': secret});
    final state = init(p.join(data, 'cache', '42', '.aah.json'),
        {'gid': 42, 'url': 'https://example.test/?key=$secret'});
    final foreign = init(
        p.join(data, 'cache', '43', 'manifest.json'), {'project': 'unrelated'});
    final oldManifest = foreign.readAsBytesSync();
    expect(Config.load().accounts.single.ipbPassHash, secret);
    expect(cfg.readAsStringSync(), isNot(startsWith(CredentialVault.prefix)));
    await migrateCredentials();
    expect(foreign.readAsBytesSync(), oldManifest);
    for (final f in [cfg, profile, log, jobs, state]) {
      expect(f.readAsStringSync(), startsWith(CredentialVault.prefix),
          reason: f.path);
      expect(f.readAsStringSync(), isNot(contains(secret)));
    }
    final old = cfg.readAsBytesSync();
    await expectLater(
        CredentialVault.unlock(config, passphrase: 'wrong-passphrase'),
        throwsA(isA<VaultException>()));
    expect(cfg.readAsBytesSync(), old);
    await CredentialVault.unlock(config,
        passphrase: 'unit-test-private-passphrase');
    expect(Config.load().accounts.single.ipbPassHash, secret);
  }, skip: Platform.isLinux ? false : 'uses the Linux portable vault');
}
