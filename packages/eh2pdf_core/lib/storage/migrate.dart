import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'package:path/path.dart' as p;

import '../config.dart';
import 'credential_vault.dart';

// Cache roots and legacy XDG data folders can be shared with other apps.
// Identify our JSON structures before changing an ambiguously named file.
void _upgradeMatching(File file, String label, bool Function(Object?) owns) {
  if (FileSystemEntity.typeSync(file.path, followLinks: false) !=
      FileSystemEntityType.file) return;
  try {
    final text = file.readAsStringSync();
    if (text.startsWith(CredentialVault.prefix)) return;
    if (!owns(jsonDecode(text))) return;
    CredentialVault.atomicText(file, CredentialVault.encrypt(text, label));
  } on FormatException {
    return;
  }
}

/// Upgrade idle as well as active profiles before starting any download worker.
Future<void> migrateCredentials() {
  final config = Config.load();
  final configDir = Config.configDirPath;
  final data = Config.dataDirPath;
  final sharedXdg = Config.dirOverride == null &&
      data == Platform.environment['XDG_DATA_HOME'];
  final cache = config.cacheRootDir;
  final key = CredentialVault.isolateKey;
  return Isolate.run(() {
    CredentialVault.attach(key);
    Directory(configDir).createSync(recursive: true);
    final lock = File(p.join(configDir, 'vault-v1.json.lock'))
        .openSync(mode: FileMode.append);
    try {
      lock.lockSync(FileLock.blockingExclusive);
      _migrateRecords(configDir, data, cache, sharedXdg);
    } finally {
      lock.closeSync();
    }
  });
}

void _migrateRecords(
    String configDir, String data, String cache, bool sharedXdg) {
  final marker = File(p.join(data, '.credentials-v1'));

  void upgrade(File f, String label) {
    if (f.existsSync()) CredentialVault.migrateFile(f, label);
  }

  upgrade(File(p.join(configDir, 'config.json')), 'config');
  if (marker.existsSync()) return;
  final jobs = File(p.join(data, 'jobs.json'));
  final history = File(p.join(data, 'search_history.json'));
  if (sharedXdg) {
    _upgradeMatching(
        jobs,
        'jobs',
        (v) =>
            v is Map &&
            v['tasks'] is List &&
            (v['tasks'] as List).every((t) =>
                t is Map &&
                t['options'] is Map &&
                t.containsKey('page_done') &&
                t.containsKey('page_total')));
    _upgradeMatching(
        history,
        'search-history',
        (v) =>
            v is List && v.length <= 10 && v.every((term) => term is String));
  } else {
    upgrade(jobs, 'jobs');
    upgrade(history, 'search-history');
  }
  final log = File(p.join(data, 'eh2pdf.log'));
  if (log.existsSync()) {
    final lines = log.readAsLinesSync();
    if (lines
        .any((l) => l.isNotEmpty && !l.startsWith(CredentialVault.prefix))) {
      CredentialVault.atomicText(
          log,
          lines
                  .where((l) => l.isNotEmpty)
                  .map((l) => l.startsWith(CredentialVault.prefix)
                      ? l
                      : CredentialVault.encrypt(l, 'event-log'))
                  .join('\n') +
              '\n');
    }
  }
  final root = Directory(p.join(data, 'venera'));
  if (root.existsSync()) {
    for (final f in root
        .listSync(recursive: true, followLinks: false)
        .whereType<File>()) {
      final rel = p.split(p.relative(f.path, from: root.path));
      final name = rel.last;
      if (name == 'search_history.json') {
        upgrade(f, 'search-history');
        continue;
      }
      if (name == '.history-migrated') continue;
      final digest = RegExp(r'^[0-9a-f]{64}$').hasMatch(name);
      if (digest || name.endsWith('.json') || name == 'active_session') {
        upgrade(f, 'venera/${rel.join('/')}');
      }
    }
  }
  void gallery(Directory d) {
    final gid = p.basename(d.path);
    if (!RegExp(r'^\d+$').hasMatch(gid)) return;
    for (final f in d.listSync(followLinks: false).whereType<File>()) {
      final name = p.basename(f.path);
      if (name == 'manifest.json') {
        _upgradeMatching(
            f,
            'gallery-manifest/$gid',
            (v) =>
                v is Map &&
                v['gid'].toString() == gid &&
                v['token'] is String &&
                v['pages'] is List);
      }
      if (RegExp(r'^\.(?:aah(?:[.\w-]*)|official-[\w-]+)\.json$')
          .hasMatch(name)) {
        _upgradeMatching(
            f,
            'archive-resume/$name',
            (v) =>
                v is Map && v['gid'].toString() == gid && v['url'] is String);
      }
    }
  }

  final downloads = Directory(cache);
  if (downloads.existsSync()) {
    for (final d
        in downloads.listSync(followLinks: false).whereType<Directory>()) {
      if (p.basename(d.path) != 'venera') {
        gallery(d);
        continue;
      }
      for (final task
          in d.listSync(followLinks: false).whereType<Directory>()) {
        final id = p.basename(task.path);
        if (!RegExp(r'^\d+-\d+$').hasMatch(id)) continue;
        upgrade(File(p.join(task.path, '.venera-archive.json')),
            'venera/$id/.venera-archive.json');
        for (final g
            in task.listSync(followLinks: false).whereType<Directory>()) {
          gallery(g);
        }
      }
    }
  }
  CredentialVault.atomicText(marker, '1');
}
