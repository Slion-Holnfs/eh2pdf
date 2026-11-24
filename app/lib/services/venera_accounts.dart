part of 'venera_library.dart';

class VeneraAccount {
  const VeneraAccount._(this.id, this.name, this.enabled, this._generation);
  final String id, name;
  final bool enabled;
  final int _generation;

  Map<String, Object> toJson() => {
    'id': id,
    'name': name,
    'enabled': enabled,
    'generation': _generation,
  };
}

class _AccountRegistry {
  _AccountRegistry(this.file, this.entries, this.selected, this.retired);

  factory _AccountRegistry.read(Directory root, VeneraSource source) {
    final file = _slot(
      root,
      'profile_names',
      jsonEncode([source.key, source.scriptUrl]),
    );
    final raw = _read(file);
    if (raw == null || raw is List) {
      // Older versions used the display name as the session directory ID.
      return _AccountRegistry(
        file,
        [
          const VeneraAccount._('default', '默认账号', true, 0),
          if (raw is List)
            for (final id in raw.whereType<String>().toSet())
              if (id.isNotEmpty && id != 'default')
                VeneraAccount._(id, id, true, 0),
        ],
        'default',
        {},
      );
    }
    final data = raw as Map;
    return _AccountRegistry(
      file,
      [
        for (final row in data['accounts'] as List)
          VeneraAccount._(
            row['id'] as String,
            row['name'] as String,
            row['enabled'] == true,
            row['generation'] as int? ?? 0,
          ),
      ],
      data['selected'] as String?,
      (data['retired'] as List?)?.cast<String>().toSet() ?? {},
    );
  }

  final File file;
  final List<VeneraAccount> entries;
  String? selected;
  final Set<String> retired;

  VeneraAccount? get active =>
      entries.where((a) => a.enabled && a.id == selected).firstOrNull ??
      entries.where((a) => a.enabled).firstOrNull;

  int index(String id) {
    final i = entries.indexWhere((a) => a.id == id);
    if (i < 0) throw StateError('图源账号已移除');
    return i;
  }

  String name(String input, {String? exceptId}) {
    final name = input.trim();
    if (name.isEmpty ||
        name.length > 100 ||
        name.contains(RegExp(r'[\x00-\x1f]'))) {
      throw const FormatException('无效的账号名称');
    }
    if (entries.any((a) => a.name == name && a.id != exceptId)) {
      throw StateError('同一图源已有同名账号');
    }
    return name;
  }

  void save() => _write(file, {
    'accounts': [for (final a in entries) a.toJson()],
    'selected': active?.id,
    if (retired.isNotEmpty) 'retired': retired.toList(),
  });
}

int _accountGeneration(
  Directory root,
  VeneraSource source, {
  bool allowDisabled = false,
}) {
  if (source.profileId == VeneraLibrary.guestProfileId) return 0;
  final registry = _AccountRegistry.read(root, source);
  final account = registry.entries[registry.index(source.profileId)];
  if (!account.enabled && !allowDisabled) throw StateError('图源账号已停用');
  return account._generation;
}

extension VeneraAccounts on VeneraLibrary {
  List<VeneraAccount> accounts(VeneraSource s) =>
      List.unmodifiable(_AccountRegistry.read(_dir, s).entries);

  VeneraSource activeSource(VeneraSource s) => s.withProfile(
    _AccountRegistry.read(_dir, s).active?.id ?? VeneraLibrary.guestProfileId,
  );

  bool isSignedIn(VeneraSource s) {
    if (s.profileId == VeneraLibrary.guestProfileId) return false;
    final session = _activeSession(_profileLocation(_dir, s));
    return _read(_slot(session, 'state', 'login')) == true;
  }

  void selectProfile(VeneraSource s, String id) {
    final registry = _AccountRegistry.read(_dir, s);
    final account = registry.entries[registry.index(id)];
    if (!account.enabled) throw StateError('图源账号已停用');
    registry.selected = id;
    registry.save();
  }

  VeneraAccount createAccount(VeneraSource s, String name) =>
      _addAccount(s, name, const Uuid().v4());

  VeneraAccount _addAccount(VeneraSource s, String name, String id) {
    final registry = _AccountRegistry.read(_dir, s);
    final account = VeneraAccount._(id, registry.name(name), true, 0);
    if (registry.retired.contains(id) ||
        registry.entries.any((a) => a.id == id)) {
      throw StateError('账号标识已经使用');
    }
    registry.entries.add(account);
    registry.save();
    return account;
  }

  void renameAccount(VeneraSource s, String id, String name) {
    final registry = _AccountRegistry.read(_dir, s);
    final i = registry.index(id), old = registry.entries[i];
    registry.entries[i] = VeneraAccount._(
      id,
      registry.name(name, exceptId: id),
      old.enabled,
      old._generation,
    );
    registry.save();
  }

  void setAccountEnabled(VeneraSource s, String id, bool enabled) {
    final registry = _AccountRegistry.read(_dir, s);
    final i = registry.index(id), old = registry.entries[i];
    if (old.enabled == enabled) return;
    registry.entries[i] = VeneraAccount._(
      id,
      old.name,
      enabled,
      old._generation + 1,
    );
    registry.save();
  }

  Future<void> removeAccount(VeneraSource s, String id) async {
    final registry = _AccountRegistry.read(_dir, s);
    registry.entries.removeAt(registry.index(id));
    registry.retired.add(id);
    final dir = _profileLocation(_dir, s.withProfile(id));
    final trash = dir.existsSync()
        ? dir.renameSync(
            p.join(dir.parent.path, '.removed-${const Uuid().v4()}'),
          )
        : null;
    try {
      registry.save();
    } catch (_) {
      trash?.renameSync(dir.path);
      rethrow;
    }
    if (trash != null) await trash.delete(recursive: true);
  }
}
