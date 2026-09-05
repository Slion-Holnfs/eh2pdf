import 'dart:convert';
import 'dart:math' as math;

import 'package:dynamic_color/dynamic_color.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:material_color_utilities/hct/hct.dart';

import '../services/app_appearance.dart';
import 'app_theme.dart';

final themeSeedPresets = <Color>[
  AppTheme.defaultSeedColor,
  for (var hue = 0; hue < 360; hue += 20)
    Color(Hct.from(hue.toDouble(), 40, 40).toInt()),
  Color(Hct.from(0, 0, 40).toInt()),
];

int? parseThemeHexColor(String input) {
  var value = input.trim().replaceFirst('#', '');
  if (value.toLowerCase().startsWith('0x')) value = value.substring(2);
  if (value.length != 6 && value.length != 8) return null;
  final parsed = int.tryParse(value, radix: 16);
  if (parsed == null) return null;
  return 0xFF000000 | (parsed & 0x00FFFFFF);
}

String formatThemeHexColor(int color) =>
    '#${(color & 0x00FFFFFF).toRadixString(16).padLeft(6, '0').toUpperCase()}';

class ThemePage extends StatefulWidget {
  const ThemePage({super.key});

  @override
  State<ThemePage> createState() => _ThemePageState();
}

class _ThemePageState extends State<ThemePage> {
  late String _themeMode;
  late bool _dynamicColor;
  late int _seedColor;
  late String _savedDraft;
  bool _allowPop = false;
  bool _prompting = false;

  @override
  void initState() {
    super.initState();
    final settings = Config.load().settings;
    _themeMode = settings.themeMode;
    _dynamicColor = settings.dynamicColor;
    _seedColor = settings.themeSeedColor;
    _savedDraft = _snapshot();
  }

  String _snapshot() => jsonEncode({
    'mode': _themeMode,
    'dynamic': _dynamicColor,
    'seed': _seedColor,
  });

  bool get _hasUnsavedChanges => _snapshot() != _savedDraft;

  Future<bool> _save({bool showSuccess = true}) async {
    try {
      final config = Config.load();
      final settingsJson = Map<String, dynamic>.from(config.settings.toJson());
      final appearance = Map<String, dynamic>.from(
        settingsJson['appearance'] as Map,
      );
      appearance
        ..['theme_mode'] = _themeMode
        ..['dynamic_color'] = _dynamicColor
        ..['seed_color'] = _seedColor;
      settingsJson['appearance'] = appearance;
      await Config(
        accounts: config.accounts,
        aahKeys: config.aahKeys,
        settings: AppSettings.fromJson(settingsJson),
      ).save();
      AppAppearance.instance.reload();
      if (!mounted) return true;
      setState(() => _savedDraft = _snapshot());
      if (showSuccess) {
        ScaffoldMessenger.of(context)
            .showSnackBar(const SnackBar(content: Text('主题已保存')));
      }
      return true;
    } catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('保存主题失败：$error')));
      }
      return false;
    }
  }

  Future<void> _onPopInvoked(bool didPop, Object? result) async {
    if (didPop || _allowPop || _prompting) return;
    _prompting = true;
    _ThemeUnsavedChoice? choice;
    try {
      choice = await showDialog<_ThemeUnsavedChoice>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('保存主题？'),
          content: const Text('主题设置尚未保存。'),
          actions: [
            TextButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, _ThemeUnsavedChoice.cancel),
              child: const Text('取消'),
            ),
            TextButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, _ThemeUnsavedChoice.discard),
              child: const Text('不保存'),
            ),
            FilledButton(
              onPressed: () =>
                  Navigator.pop(dialogContext, _ThemeUnsavedChoice.save),
              child: const Text('保存并退出'),
            ),
          ],
        ),
      );
    } finally {
      _prompting = false;
    }
    if (!mounted || choice == null || choice == _ThemeUnsavedChoice.cancel) {
      return;
    }
    if (choice == _ThemeUnsavedChoice.save &&
        !await _save(showSuccess: false)) {
      return;
    }
    if (!mounted) return;
    setState(() => _allowPop = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) Navigator.of(context).pop(result);
    });
  }

  Future<void> _chooseCustomColor() async {
    final color = await showDialog<int>(
      context: context,
      builder: (_) => _ThemeColorDialog(initialColor: _seedColor),
    );
    if (color == null || !mounted) return;
    setState(() {
      _seedColor = color;
      _dynamicColor = false;
    });
  }

  @override
  Widget build(BuildContext context) {
    return DynamicColorBuilder(
      builder: (lightDynamic, darkDynamic) {
        final platformDark =
            MediaQuery.platformBrightnessOf(context) == Brightness.dark;
        final previewDark =
            _themeMode == 'dark' || (_themeMode == 'system' && platformDark);
        final seed = Color(_seedColor);
        final dynamicScheme = _dynamicColor
            ? (previewDark ? darkDynamic : lightDynamic)
            : null;
        final previewTheme = previewDark
            ? AppTheme.dark(colorScheme: dynamicScheme, seedColor: seed)
            : AppTheme.light(colorScheme: dynamicScheme, seedColor: seed);

        return PopScope<Object?>(
          canPop: _allowPop || !_hasUnsavedChanges,
          onPopInvokedWithResult: _onPopInvoked,
          child: Scaffold(
            appBar: AppBar(
              title: const Text('主题'),
              actions: [
                IconButton(
                  tooltip: '保存',
                  onPressed: _save,
                  icon: const Icon(Icons.save_outlined),
                ),
              ],
            ),
            body: Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 760),
                child: ListView(
                  padding: const EdgeInsets.fromLTRB(20, 8, 20, 36),
                  children: [
                    Theme(data: previewTheme, child: const _ThemePreview()),
                    const SizedBox(height: 24),
                    Text(
                      '显示模式',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 10),
                    SegmentedButton<String>(
                      segments: const [
                        ButtonSegment(
                          value: 'system',
                          icon: Icon(Icons.brightness_auto_outlined),
                          label: Text('跟随系统'),
                        ),
                        ButtonSegment(
                          value: 'light',
                          icon: Icon(Icons.light_mode_outlined),
                          label: Text('日间'),
                        ),
                        ButtonSegment(
                          value: 'dark',
                          icon: Icon(Icons.dark_mode_outlined),
                          label: Text('夜间'),
                        ),
                      ],
                      selected: {_themeMode},
                      showSelectedIcon: false,
                      onSelectionChanged: (value) =>
                          setState(() => _themeMode = value.first),
                    ),
                    const SizedBox(height: 24),
                    Text(
                      '主题颜色',
                      style: Theme.of(context).textTheme.titleMedium,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      _dynamicColor
                          ? '当前使用系统动态色'
                          : '当前颜色 ${formatThemeHexColor(_seedColor)}',
                      style: Theme.of(context).textTheme.bodySmall,
                    ),
                    const SizedBox(height: 12),
                    Wrap(
                      spacing: 10,
                      runSpacing: 10,
                      children: [
                        for (final color in themeSeedPresets)
                          _ThemeColorChoice(
                            color: color,
                            selected:
                                !_dynamicColor &&
                                color.toARGB32() == _seedColor,
                            onTap: () => setState(() {
                              _seedColor = color.toARGB32();
                              _dynamicColor = false;
                            }),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    OutlinedButton.icon(
                      onPressed: _chooseCustomColor,
                      icon: const Icon(Icons.colorize_rounded),
                      label: const Text('自定义颜色'),
                    ),
                    const SizedBox(height: 12),
                    SwitchListTile(
                      contentPadding: EdgeInsets.zero,
                      secondary: const Icon(Icons.wallpaper_rounded),
                      title: const Text('莫奈动态取色'),
                      subtitle: const Text('使用壁纸或系统强调色；不支持时自动回退'),
                      value: _dynamicColor,
                      onChanged: (value) =>
                          setState(() => _dynamicColor = value),
                    ),
                    const SizedBox(height: 20),
                    FilledButton.icon(
                      onPressed: _save,
                      icon: const Icon(Icons.check_rounded),
                      label: const Text('保存主题'),
                    ),
                  ],
                ),
              ),
            ),
          ),
        );
      },
    );
  }
}

class _ThemePreview extends StatelessWidget {
  const _ThemePreview();

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      clipBehavior: Clip.antiAlias,
      child: Padding(
        padding: const EdgeInsets.all(18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Container(
                  width: 52,
                  height: 68,
                  decoration: BoxDecoration(
                    color: colors.primaryContainer,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: Icon(
                    Icons.image_outlined,
                    color: colors.onPrimaryContainer,
                  ),
                ),
                const SizedBox(width: 14),
                const Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        '主题预览',
                        style: TextStyle(fontWeight: FontWeight.w700),
                      ),
                      SizedBox(height: 5),
                      Text('画廊下载任务 · 42 / 100'),
                    ],
                  ),
                ),
                IconButton.filledTonal(
                  onPressed: null,
                  icon: const Icon(Icons.pause_rounded),
                ),
              ],
            ),
            const SizedBox(height: 14),
            const LinearProgressIndicator(value: 0.42),
          ],
        ),
      ),
    );
  }
}

class _ThemeColorChoice extends StatelessWidget {
  const _ThemeColorChoice({
    required this.color,
    required this.selected,
    required this.onTap,
  });

  final Color color;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final chrome = Theme.of(context).colorScheme;
    final source = Hct.fromInt(color.toARGB32());
    final accent1 = Color(
      Hct.from(source.hue, math.max(48, source.chroma), 80).toInt(),
    );
    final accent2 = Color(Hct.from(source.hue, 16, 90).toInt());
    final accent3 = Color(Hct.from(source.hue + 60, 24, 60).toInt());
    return Semantics(
      selected: selected,
      button: true,
      label: formatThemeHexColor(color.toARGB32()),
      child: InkWell(
        onTap: onTap,
        borderRadius: BorderRadius.circular(16),
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 180),
          width: 72,
          height: 72,
          decoration: BoxDecoration(
            color: chrome.surfaceContainer,
            borderRadius: BorderRadius.circular(16),
          ),
          child: Center(
            child: ClipOval(
              child: SizedBox(
                width: 48,
                height: 48,
                child: Stack(
                  alignment: Alignment.center,
                  children: [
                    // Stack 会给无 child 的非定位 ColoredBox 松约束，尺寸会
                    // 收缩为 0，导致圆形色板的上半部透明。显式铺满圆形。
                    Positioned.fill(
                      child: ColoredBox(
                        key: ValueKey('theme-swatch-base-${color.toARGB32()}'),
                        color: accent1,
                      ),
                    ),
                    Positioned(
                      left: 0,
                      bottom: 0,
                      child: SizedBox(
                        width: 24,
                        height: 24,
                        child: ColoredBox(color: accent2),
                      ),
                    ),
                    Positioned(
                      right: 0,
                      bottom: 0,
                      child: SizedBox(
                        width: 24,
                        height: 24,
                        child: ColoredBox(color: accent3),
                      ),
                    ),
                    AnimatedContainer(
                      duration: const Duration(milliseconds: 180),
                      width: selected ? 28 : 0,
                      height: selected ? 28 : 0,
                      decoration: BoxDecoration(
                        color: chrome.primaryContainer,
                        shape: BoxShape.circle,
                      ),
                      child: selected
                          ? Icon(
                              Icons.check_rounded,
                              size: 16,
                              color: chrome.onPrimaryContainer,
                            )
                          : null,
                    ),
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _ThemeColorDialog extends StatefulWidget {
  const _ThemeColorDialog({required this.initialColor});

  final int initialColor;

  @override
  State<_ThemeColorDialog> createState() => _ThemeColorDialogState();
}

class _ThemeColorDialogState extends State<_ThemeColorDialog> {
  late HSVColor _hsv;
  late final TextEditingController _hexController;

  @override
  void initState() {
    super.initState();
    _hsv = HSVColor.fromColor(Color(widget.initialColor));
    _hexController = TextEditingController(
      text: formatThemeHexColor(widget.initialColor),
    );
  }

  @override
  void dispose() {
    _hexController.dispose();
    super.dispose();
  }

  void _setHsv(HSVColor value) {
    setState(() {
      _hsv = value;
      _hexController.text = formatThemeHexColor(value.toColor().toARGB32());
    });
  }

  void _applyHex(String value) {
    final parsed = parseThemeHexColor(value);
    if (parsed != null) _setHsv(HSVColor.fromColor(Color(parsed)));
  }

  @override
  Widget build(BuildContext context) {
    final color = _hsv.toColor();
    return AlertDialog(
      title: const Text('自定义颜色'),
      content: SizedBox(
        width: 420,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              Container(
                height: 72,
                decoration: BoxDecoration(
                  color: color,
                  borderRadius: BorderRadius.circular(18),
                ),
              ),
              const SizedBox(height: 16),
              _ColorSlider(
                label: '色相',
                value: _hsv.hue,
                max: 360,
                onChanged: (value) => _setHsv(_hsv.withHue(value)),
              ),
              _ColorSlider(
                label: '饱和度',
                value: _hsv.saturation,
                onChanged: (value) => _setHsv(_hsv.withSaturation(value)),
              ),
              _ColorSlider(
                label: '亮度',
                value: _hsv.value,
                onChanged: (value) => _setHsv(_hsv.withValue(value)),
              ),
              const SizedBox(height: 8),
              TextField(
                controller: _hexController,
                textCapitalization: TextCapitalization.characters,
                decoration: const InputDecoration(
                  labelText: 'HEX 颜色',
                  hintText: '#667A16',
                ),
                onSubmitted: _applyHex,
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.pop(context),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () {
            final parsed = parseThemeHexColor(_hexController.text);
            Navigator.pop(context, parsed ?? color.toARGB32());
          },
          child: const Text('使用颜色'),
        ),
      ],
    );
  }
}

class _ColorSlider extends StatelessWidget {
  const _ColorSlider({
    required this.label,
    required this.value,
    required this.onChanged,
    this.max = 1,
  });

  final String label;
  final double value;
  final double max;
  final ValueChanged<double> onChanged;

  @override
  Widget build(BuildContext context) => Row(
    children: [
      SizedBox(width: 54, child: Text(label)),
      Expanded(
        child: Slider(value: value, max: max, onChanged: onChanged),
      ),
    ],
  );
}

enum _ThemeUnsavedChoice { cancel, discard, save }
