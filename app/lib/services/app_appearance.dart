import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';

/// 让保存后的主题设置无需重启即可应用。
class AppAppearance extends ChangeNotifier {
  AppAppearance._();

  static final AppAppearance instance = AppAppearance._();

  String _themeMode = Config.load().settings.themeMode;
  bool _dynamicColor = Config.load().settings.dynamicColor;

  ThemeMode get themeMode => switch (_themeMode) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  bool get dynamicColor => _dynamicColor;

  void reload() {
    final settings = Config.load().settings;
    _themeMode = settings.themeMode;
    _dynamicColor = settings.dynamicColor;
    notifyListeners();
  }
}
