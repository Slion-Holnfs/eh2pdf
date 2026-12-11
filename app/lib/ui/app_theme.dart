import 'package:material_ui/material_ui.dart';

/// EH To PDF 视觉规范：高信息密度的印本归档工作台。
///
/// 采用纸张/墨色表面层级与 1px 结构线，将强调色留给主提交动作与活动状态，
/// 兼容深浅模式、系统动态色、自定义种子色与跨平台 CJK 字体。
class AppTheme {
  const AppTheme._();

  static const defaultSeedColor = Color(0xFF566843);
  static const double _actionHeight = 40;
  static const double _actionMinWidth = 48;
  static const double _actionRadius = 10;
  static const double _actionIconSize = 18;

  static const _cjkFallbacks = <String>[
    'Noto Sans CJK SC',
    'Source Han Sans SC',
    'PingFang SC',
    'Microsoft YaHei',
    'sans-serif',
  ];

  static ThemeData light({
    ColorScheme? colorScheme,
    Color seedColor = defaultSeedColor,
  }) => _build(Brightness.light, colorScheme, seedColor);

  static ThemeData dark({
    ColorScheme? colorScheme,
    Color seedColor = defaultSeedColor,
  }) => _build(Brightness.dark, colorScheme, seedColor);

  static ThemeData _build(
    Brightness brightness,
    ColorScheme? colorScheme,
    Color seedColor,
  ) {
    final light = brightness == Brightness.light;
    final generated = ColorScheme.fromSeed(
      seedColor: seedColor,
      brightness: brightness,
    );
    final scheme =
        colorScheme ??
        (seedColor == defaultSeedColor
            ? generated.copyWith(
                surface: light
                    ? const Color(0xFFF6F4EE)
                    : const Color(0xFF121411),
                surfaceContainerLowest: light
                    ? Colors.white
                    : const Color(0xFF0E100D),
                surfaceContainerLow: light
                    ? const Color(0xFFFCFAF5)
                    : const Color(0xFF181B16),
                surfaceContainer: light
                    ? const Color(0xFFF0EDE5)
                    : const Color(0xFF1E211B),
                surfaceContainerHigh: light
                    ? const Color(0xFFE9E5DB)
                    : const Color(0xFF252922),
                surfaceContainerHighest: light
                    ? const Color(0xFFE1DDD1)
                    : const Color(0xFF2E332A),
                outlineVariant: light
                    ? const Color(0xFFD5CFC2)
                    : const Color(0xFF33382E),
              )
            : generated);

    final base = ThemeData(
      colorScheme: scheme,
      brightness: brightness,
      useMaterial3: true,
      visualDensity: VisualDensity.standard,
      materialTapTargetSize: MaterialTapTargetSize.padded,
    );

    TextStyle? withFallback(TextStyle? style, {bool tabular = false}) =>
        style?.copyWith(
          fontFamilyFallback: _cjkFallbacks,
          fontFeatures: tabular ? const [FontFeature.tabularFigures()] : null,
        );

    final rawText = base.textTheme;
    final textTheme = rawText.copyWith(
      headlineSmall: withFallback(rawText.headlineSmall)?.copyWith(
        fontWeight: FontWeight.w700,
        letterSpacing: -0.4,
        height: 1.35,
      ),
      titleLarge: withFallback(rawText.titleLarge)?.copyWith(
        fontWeight: FontWeight.w600,
        fontSize: 19,
        letterSpacing: -0.2,
        height: 1.4,
      ),
      titleMedium: withFallback(rawText.titleMedium)
          ?.copyWith(fontWeight: FontWeight.w600, fontSize: 15, height: 1.5),
      titleSmall: withFallback(rawText.titleSmall)
          ?.copyWith(fontWeight: FontWeight.w600, fontSize: 14, height: 1.5),
      bodyLarge: withFallback(rawText.bodyLarge)?.copyWith(height: 1.55),
      bodyMedium: withFallback(rawText.bodyMedium)
          ?.copyWith(fontSize: 13.5, height: 1.55),
      bodySmall: withFallback(rawText.bodySmall)
          ?.copyWith(fontSize: 12, height: 1.5),
      labelLarge: withFallback(
        rawText.labelLarge,
        tabular: true,
      )?.copyWith(fontWeight: FontWeight.w600, fontSize: 13, height: 1.5),
      labelMedium: withFallback(
        rawText.labelMedium,
        tabular: true,
      )?.copyWith(fontSize: 12, height: 1.5),
      labelSmall: withFallback(
        rawText.labelSmall,
        tabular: true,
      )?.copyWith(fontSize: 11, height: 1.5),
    );

    final outline = scheme.outlineVariant;
    final actionShape = RoundedRectangleBorder(
      borderRadius: BorderRadius.circular(_actionRadius),
    );
    const actionVisualDensity = VisualDensity.standard;
    const actionTapTargetSize = MaterialTapTargetSize.padded;
    final outlinedSide = WidgetStateProperty.resolveWith<BorderSide?>(
      (states) => BorderSide(
        color: states.contains(WidgetState.disabled)
            ? outline.withAlpha(115)
            : outline,
      ),
    );
    return base.copyWith(
      scaffoldBackgroundColor: scheme.surface,
      textTheme: textTheme,
      appBarTheme: AppBarTheme(
        elevation: 0,
        scrolledUnderElevation: 0,
        centerTitle: false,
        toolbarHeight: 52,
        shape: Border(bottom: BorderSide(color: outline)),
        backgroundColor: scheme.surface,
        surfaceTintColor: Colors.transparent,
        titleTextStyle: textTheme.titleLarge?.copyWith(
          color: scheme.onSurface,
          fontSize: 18,
          fontWeight: FontWeight.w700,
        ),
      ),
      cardTheme: CardThemeData(
        elevation: 0,
        color: scheme.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(14),
          side: BorderSide(color: outline),
        ),
      ),
      inputDecorationTheme: InputDecorationTheme(
        isDense: true,
        filled: true,
        fillColor: scheme.surfaceContainerHigh,
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: outline),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: outline),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(10),
          borderSide: BorderSide(color: scheme.primary, width: 1.5),
        ),
        contentPadding: const EdgeInsets.symmetric(
          horizontal: 12,
          vertical: 12,
        ),
      ),
      filledButtonTheme: FilledButtonThemeData(
        style: FilledButton.styleFrom(
          minimumSize: const Size(_actionMinWidth, _actionHeight),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          shape: actionShape,
          textStyle: textTheme.labelLarge,
          iconSize: _actionIconSize,
          visualDensity: actionVisualDensity,
          tapTargetSize: actionTapTargetSize,
        ),
      ),
      outlinedButtonTheme: OutlinedButtonThemeData(
        style: OutlinedButton.styleFrom(
          minimumSize: const Size(_actionMinWidth, _actionHeight),
          padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
          shape: actionShape,
          textStyle: textTheme.labelLarge,
          iconSize: _actionIconSize,
          visualDensity: actionVisualDensity,
          tapTargetSize: actionTapTargetSize,
        ).copyWith(side: outlinedSide),
      ),
      textButtonTheme: TextButtonThemeData(
        style: TextButton.styleFrom(
          minimumSize: const Size(_actionMinWidth, _actionHeight),
          padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
          shape: actionShape,
          textStyle: textTheme.labelLarge,
          iconSize: _actionIconSize,
          visualDensity: actionVisualDensity,
          tapTargetSize: actionTapTargetSize,
        ),
      ),
      iconButtonTheme: IconButtonThemeData(
        style: IconButton.styleFrom(
          minimumSize: const Size(_actionHeight, _actionHeight),
          padding: const EdgeInsets.all(10),
          shape: actionShape,
          iconSize: _actionIconSize,
          visualDensity: actionVisualDensity,
          tapTargetSize: actionTapTargetSize,
        ),
      ),
      segmentedButtonTheme: SegmentedButtonThemeData(
        style:
            SegmentedButton.styleFrom(
              visualDensity: actionVisualDensity,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              shape: actionShape,
              textStyle: textTheme.labelLarge,
            ).copyWith(
              minimumSize: const WidgetStatePropertyAll(
                Size(_actionMinWidth, _actionHeight),
              ),
              side: outlinedSide,
              iconSize: const WidgetStatePropertyAll(_actionIconSize),
              tapTargetSize: actionTapTargetSize,
            ),
      ),
      chipTheme: base.chipTheme.copyWith(
        side: BorderSide(color: outline),
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(8)),
        labelStyle: textTheme.labelMedium,
      ),
      dividerTheme: DividerThemeData(color: outline, thickness: 1, space: 1),
      navigationRailTheme: NavigationRailThemeData(
        backgroundColor: scheme.surfaceContainerLow,
        indicatorColor: scheme.secondaryContainer,
        useIndicator: true,
        labelType: NavigationRailLabelType.all,
        selectedLabelTextStyle: textTheme.labelMedium?.copyWith(
          color: scheme.onSurface,
          fontWeight: FontWeight.w600,
        ),
        unselectedLabelTextStyle: textTheme.labelMedium?.copyWith(
          color: scheme.onSurfaceVariant,
        ),
      ),
      popupMenuTheme: PopupMenuThemeData(
        color: scheme.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(12),
          side: BorderSide(color: outline),
        ),
      ),
      bottomSheetTheme: BottomSheetThemeData(
        backgroundColor: scheme.surface,
        surfaceTintColor: Colors.transparent,
        showDragHandle: true,
        shape: const RoundedRectangleBorder(
          borderRadius: BorderRadius.vertical(top: Radius.circular(20)),
        ),
      ),
      dialogTheme: DialogThemeData(
        backgroundColor: scheme.surfaceContainerLow,
        surfaceTintColor: Colors.transparent,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(16),
          side: BorderSide(color: outline),
        ),
      ),
      snackBarTheme: SnackBarThemeData(
        behavior: SnackBarBehavior.floating,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
      ),
    );
  }
}
