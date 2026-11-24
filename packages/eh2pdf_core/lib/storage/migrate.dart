import 'dart:io';
import 'dart:isolate';
import 'package:path/path.dart' as p;

import '../config.dart';
import 'credential_vault.dart';

/// Upgrade idle as well as active profiles before starting any download worker.
Future<void> migrateCredentials() {
  final config = Config.load();
  final configDir = Config.configDirPath;
  final data = Config.dataDirPath;
  final cache = config.cacheRootDir;
  final key = CredentialVault.isolateKey;
  return Isolate.run(() {
    CredentialVault.attach(key);
    final marker = File(p.join(data, '.credentials-v1'));

    void upgrade(File f, String label) {
      if (f.existsSync()) CredentialVault.migrateFile(f, label);
    }

    upgrade(File(p.join(configDir, 'config.json')), 'config');
    if (marker.existsSync()) return;
    upgrade(File(p.join(data, 'jobs.json')), 'jobs');
    upgrade(File(p.join(data, 'search_history.json')), 'search-history');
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
        if (name == 'manifest.json') upgrade(f, 'gallery-manifest/$gid');
        if (RegExp(r'^\.(?:aah(?:[.\w-]*)|official-[\w-]+)\.json$')
            .hasMatch(name)) {
          upgrade(f, 'archive-resume/$name');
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
  });
}
