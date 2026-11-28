import 'dart:io';

import 'package:path/path.dart' as p;

Future<void> _openssl(List<String> args, Directory dir) async {
  final result = await Process.run('openssl', args, workingDirectory: dir.path);
  if (result.exitCode != 0) throw StateError('openssl: ${result.stderr}');
}

Future<SecurityContext> testServerTls(
  String caDir, {
  List<String> subjectAltNames = const ['DNS:localhost', 'IP:127.0.0.1'],
}) async {
  final dir = await Directory.systemTemp.createTemp('eh-test-cert-');
  try {
    await _openssl([
      'req',
      '-new',
      '-newkey',
      'rsa:2048',
      '-nodes',
      '-subj',
      '/CN=fixture',
      '-keyout',
      'key.pem',
      '-out',
      'leaf.csr',
    ], dir);
    await File(p.join(dir.path, 'leaf.ext')).writeAsString(
      'basicConstraints=critical,CA:FALSE\nextendedKeyUsage=serverAuth\n'
      "subjectAltName=${subjectAltNames.join(',')}\n",
    );
    await _openssl([
      'x509',
      '-req',
      '-in',
      'leaf.csr',
      '-CA',
      p.join(caDir, 'ca.pem'),
      '-CAkey',
      p.join(caDir, 'private.pem'),
      '-set_serial',
      DateTime.now().microsecondsSinceEpoch.toString(),
      '-days',
      '1',
      '-extfile',
      'leaf.ext',
      '-out',
      'leaf.pem',
    ], dir);
    return SecurityContext()
      ..useCertificateChain(p.join(dir.path, 'leaf.pem'))
      ..usePrivateKey(p.join(dir.path, 'key.pem'));
  } finally {
    await dir.delete(recursive: true);
  }
}
