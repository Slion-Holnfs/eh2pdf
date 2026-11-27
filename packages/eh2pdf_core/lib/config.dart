/// 配置加载/保存:CLI 与 Web 同源(~/.config/eh2pdf/config.json)。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'diagnostics.dart';
import 'models.dart';
import 'storage/credential_vault.dart';

class Config {
  const Config({
    this.accounts = const [],
    this.aahKeys = const [],
    this.settings = const AppSettings(),
  });

  final List<Account> accounts;
  final List<AahKey> aahKeys;
  final AppSettings settings;

  Account? findAccount(String? name) {
    if (name == null || name.isEmpty) {
      for (final a in accounts) {
        if (a.enabled) return a;
      }
      return null;
    }
    for (final a in accounts) {
      if (a.name == name && a.enabled) return a;
    }
    return null;
  }

  static String get _home =>
      Platform.environment['HOME'] ??
      Platform.environment['USERPROFILE'] ??
      '.';

  /// 移动端注入:app 私有目录(Android/iOS 无 XDG/HOME 语义)。
  /// 设置后 config/data 挂到其下(缓存另见 [androidExternalDir])。
  static String? dirOverride;

  /// 移动端注入:Android 外部应用目录
  /// (/storage/emulated/0/Android/data/<包名>,对应 getExternalFilesDir)。
  /// 由 app 启动时设置;输出/缓存未配置时的默认值挂到其下。
  static String? androidExternalDir;

  static String get configDirPath {
    final base = dirOverride;
    if (base != null) return p.join(base, 'config');
    final xdg = Platform.environment['XDG_CONFIG_HOME'];
    return p.join(
        (xdg != null && xdg.isNotEmpty) ? xdg : p.join(_home, '.config'),
        'eh2pdf');
  }

  static String get dataDirPath {
    final base = dirOverride;
    if (base != null) return p.join(base, 'data');
    return _desktopDataDir;
  }

  static final String _desktopDataDir = _resolveDesktopData();

  static String _resolveDesktopData() {
    final xdg = Platform.environment['XDG_DATA_HOME'];
    if (xdg == null || xdg.isEmpty)
      return p.join(_home, '.local', 'share', 'eh2pdf');
    final directory = p.join(xdg, 'eh2pdf');
    if (Directory(directory).existsSync()) return directory;
    // Older builds used XDG_DATA_HOME itself. Preserve those absolute page and
    // cache paths only if we can identify an existing EH To PDF workspace.
    if (File(p.join(xdg, 'eh2pdf.log')).existsSync() ||
        File(p.join(xdg, '.credentials-v1')).existsSync()) return xdg;
    final profiles = Directory(p.join(xdg, 'venera', 'profiles'));
    try {
      if (profiles.existsSync() &&
          profiles.listSync(followLinks: false).whereType<Directory>().any(
                (d) => RegExp(r'^[a-f0-9]{64}$').hasMatch(p.basename(d.path)),
              )) return xdg;
    } on FileSystemException {
      // Shared data belonging to another application can be unreadable.
    }
    final previous = File(p.join(xdg, 'download_options.json'));
    if (previous.existsSync()) {
      try {
        final value = jsonDecode(previous.readAsStringSync());
        if (value is Map &&
            value.containsKey('dltype') &&
            value.containsKey('archiveSource') &&
            value.containsKey('imageSize')) return xdg;
      } on FormatException {
        // Another application's file can have the same generic name.
      } on FileSystemException {
        // A shared XDG directory can contain unreadable files.
      }
    }
    return _hasLegacyGalleryCache(Directory(p.join(xdg, 'cache')))
        ? xdg
        : directory;
  }

  // A CLI-only installation can have interrupted downloads without ever
  // creating the GUI's preferences, log or queue.
  static bool _hasLegacyGalleryCache(Directory cache) {
    if (!cache.existsSync()) return false;
    final resumeName = RegExp(r'^\.(?:aah[.\w-]*|official-[\w-]+)\.json$');
    try {
      for (final book
          in cache.listSync(followLinks: false).whereType<Directory>()) {
        final gid = int.tryParse(p.basename(book.path));
        if (gid == null) continue;
        for (final file
            in book.listSync(followLinks: false).whereType<File>()) {
          final name = p.basename(file.path);
          if (name != 'manifest.json' && !resumeName.hasMatch(name)) continue;
          try {
            final value = jsonDecode(file.readAsStringSync());
            if (value is Map &&
                value['gid'] == gid &&
                value['token'] is String &&
                (name == 'manifest.json'
                    ? value['pages'] is List
                    : value['url'] is String)) return true;
          } on FormatException {
            continue;
          }
        }
      }
    } on FileSystemException {
      // A directory in the shared cache can be private to another program.
    }
    return false;
  }

  /// 默认缓存根目录:Android 在外部应用目录下(可经系统选择器改),
  /// 桌面跟随 XDG 数据目录。
  String get _defaultCacheDir {
    final ext = androidExternalDir;
    if (ext != null) return p.join(ext, 'cache');
    return p.join(dataDirPath, 'cache');
  }

  /// 默认输出目录:Android 在外部应用目录下(可经系统选择器改)。
  String get _defaultDownloadDir {
    final ext = androidExternalDir;
    if (ext != null) return p.join(ext, 'Download');
    return Directory.current.path;
  }

  /// 图片缓存根目录(其下按 gid 分子目录)。
  String get cacheRootDir => settings.cacheDir ?? _defaultCacheDir;

  /// 输出目录。
  String get downloadDir => settings.downloadDir ?? _defaultDownloadDir;

  /// 加载配置;文件不存在时返回空配置。
  ///
  /// 损坏/畸形条目**逐条跳过**(stderr 提示),不再整包回退为空——
  /// 一条坏账号不应让全部账号/密钥/设置静默丢失。
  static Config load() {
    final f = File(p.join(configDirPath, 'config.json'));
    if (!f.existsSync()) {
      return const Config();
    }
    try {
      final json =
          CredentialVault.readJson(f, 'config') as Map<String, dynamic>;
      var accountWarn = 0, keyWarn = 0;
      final accounts = <Account>[];
      for (final e
          in (json['accounts'] as List? ?? const []).whereType<Map>()) {
        try {
          accounts.add(Account.fromJson(e.cast<String, dynamic>()));
        } catch (_) {
          accountWarn++;
        }
      }
      final aahKeys = <AahKey>[];
      for (final e
          in (json['aah_keys'] as List? ?? const []).whereType<Map>()) {
        try {
          aahKeys.add(AahKey.fromJson(e.cast<String, dynamic>()));
        } catch (_) {
          keyWarn++;
        }
      }
      AppSettings settings;
      try {
        settings = AppSettings.fromJson(
            (json['settings'] as Map?)?.cast<String, dynamic>() ?? const {});
      } catch (e, st) {
        Diagnostics.handled('config', '设置文件无效，已载入默认设置', e, st,
            sensitive: true, level: 'warning');
        settings = const AppSettings();
      }
      if (accountWarn > 0 || keyWarn > 0) {
        Diagnostics.log(
            'warning', 'config', '跳过 $accountWarn 条无效账号和 $keyWarn 条无效密钥');
        if (Diagnostics.sink == null) {
          stderr.writeln('[警告] config.json 中 $accountWarn 条账号、'
              '$keyWarn 条密钥数据损坏,已跳过(可在界面重新编辑保存)');
        }
      }
      return Config(accounts: accounts, aahKeys: aahKeys, settings: settings);
    } on VaultException {
      rethrow;
    } catch (e, st) {
      Diagnostics.handled('config', '读取应用配置失败', e, st, sensitive: true);
      if (Diagnostics.sink == null) {
        stderr.writeln('[警告] config.json 无法解析(可能被其他进程写坏),'
            '已按空配置处理;重新保存前请检查文件内容');
      }
      return const Config();
    }
  }

  /// 保存配置(POSIX 下尽力设 0600 权限)。
  ///
  /// 原子写:先写临时文件(写入前已设 600)再 rename,避免
  /// 「先以 umask 0644 创建再 chmod」的窗口期与写入中断损坏。
  Future<void> save() async {
    try {
      await _save();
      Diagnostics.log('debug', 'config', '应用配置已保存');
    } catch (e, st) {
      Diagnostics.handled('config', '保存应用配置失败', e, st,
          sensitive: e is! FileSystemException);
      rethrow;
    }
  }

  Future<void> _save() async {
    final dir = Directory(configDirPath);
    await dir.create(recursive: true);
    final f = File(p.join(dir.path, 'config.json'));
    CredentialVault.writeJson(
        f,
        {
          'accounts': accounts.map((e) => e.toJson()).toList(),
          'aah_keys': aahKeys.map((e) => e.toJson()).toList(),
          'settings': settings.toJson(),
        },
        'config');
  }
}
