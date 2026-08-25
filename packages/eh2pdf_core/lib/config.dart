/// 配置加载/保存:CLI 与 Web 同源(~/.config/eh2pdf/config.json)。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;

import 'models.dart';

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
      Platform.environment['HOME'] ?? Platform.environment['USERPROFILE'] ?? '.';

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
    final xdg = Platform.environment['XDG_DATA_HOME'];
    return p.join((xdg != null && xdg.isNotEmpty)
        ? xdg
        : p.join(_home, '.local', 'share', 'eh2pdf'));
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

  /// 加载配置;文件不存在或损坏时返回空配置。
  static Config load() {
    final f = File(p.join(configDirPath, 'config.json'));
    if (!f.existsSync()) {
      return const Config();
    }
    try {
      final json = jsonDecode(f.readAsStringSync()) as Map<String, dynamic>;
      return Config(
        accounts: (json['accounts'] as List? ?? const [])
            .whereType<Map>()
            .map((e) => Account.fromJson(e.cast<String, dynamic>()))
            .toList(growable: false),
        aahKeys: (json['aah_keys'] as List? ?? const [])
            .whereType<Map>()
            .map((e) => AahKey.fromJson(e.cast<String, dynamic>()))
            .toList(growable: false),
        settings: AppSettings.fromJson(
            (json['settings'] as Map?)?.cast<String, dynamic>() ?? const {}),
      );
    } catch (_) {
      return const Config();
    }
  }

  /// 保存配置(POSIX 下尽力设 0600 权限)。
  Future<void> save() async {
    final dir = Directory(configDirPath);
    await dir.create(recursive: true);
    final f = File(p.join(dir.path, 'config.json'));
    await f.writeAsString(jsonEncode({
      'accounts': accounts.map((e) => e.toJson()).toList(),
      'aah_keys': aahKeys.map((e) => e.toJson()).toList(),
      'settings': settings.toJson(),
    }));
    if (!Platform.isWindows) {
      await Process.run('chmod', ['600', f.path]);
    }
  }
}
