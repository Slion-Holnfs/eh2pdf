import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';

/// 让保存后的主题设置无需重启即可应用。
class AppAppearance extends ChangeNotifier {
  AppAppearance._();

  static final AppAppearance instance = AppAppearance._();

  String _themeMode = Config.load().settings.themeMode;
  bool _dynamicColor = Config.load().settings.dynamicColor;
  int _themeSeedColor = Config.load().settings.themeSeedColor;

  ThemeMode get themeMode => switch (_themeMode) {
    'light' => ThemeMode.light,
    'dark' => ThemeMode.dark,
    _ => ThemeMode.system,
  };

  bool get dynamicColor => _dynamicColor;
  Color get themeSeedColor => Color(_themeSeedColor);

  void reload() {
    final settings = Config.load().settings;
    _themeMode = settings.themeMode;
    _dynamicColor = settings.dynamicColor;
    _themeSeedColor = settings.themeSeedColor;
    notifyListeners();
  }
}
