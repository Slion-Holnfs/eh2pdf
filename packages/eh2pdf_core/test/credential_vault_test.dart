import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:path/path.dart' as p;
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
