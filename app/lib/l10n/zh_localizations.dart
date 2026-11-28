import 'package:flutter/cupertino.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    show
        CupertinoLocalizationZh,
        MaterialLocalizationZh,
        WidgetsLocalizationZh;
// `intl` is provided by `flutter_localizations`; its public CLDR initializer
// avoids hand-copied date tables while tree-shaking Flutter's other locales.
import 'package:intl/date_symbol_data_local.dart' show initializeDateFormatting;
import 'package:intl/intl.dart' show DateFormat, NumberFormat;

const String _zhLocale = 'zh_CN';

/// Targeted Simplified Chinese (`zh_CN`) localization delegates backed by
/// Flutter's official `*Zh` translation classes and `intl`'s CLDR data.
abstract final class ZhLocalizations {
  static const LocalizationsDelegate<CupertinoLocalizations> cupertinoDelegate =
      _ZhDelegate<CupertinoLocalizations>(_loadCupertino);

  static const LocalizationsDelegate<MaterialLocalizations> materialDelegate =
      _ZhDelegate<MaterialLocalizations>(_loadMaterial);

  static const LocalizationsDelegate<WidgetsLocalizations> widgetsDelegate =
      _ZhDelegate<WidgetsLocalizations>(_loadWidgets);

  static const List<LocalizationsDelegate<dynamic>> delegates =
      <LocalizationsDelegate<dynamic>>[
        cupertinoDelegate,
        materialDelegate,
        widgetsDelegate,
      ];

  static Future<void> Function([String? locale]) _dateInitializer =
      initializeDateFormatting;
  static Future<void>? _dateInit;
  static MaterialLocalizations? _material;
  static CupertinoLocalizations? _cupertino;
  static final Future<WidgetsLocalizations> _widgets =
      SynchronousFuture<WidgetsLocalizations>(const WidgetsLocalizationZh());

  static Future<T> _loadWithIntl<T>(
    T? Function() readCache,
    void Function(T value) writeCache,
    T Function() create,
    T fallback,
  ) {
    final cached = readCache();
    if (cached != null) return SynchronousFuture<T>(cached);
    return _loadIntlAsync(readCache, writeCache, create, fallback);
  }

  static Future<T> _loadIntlAsync<T>(
    T? Function() readCache,
    void Function(T value) writeCache,
    T Function() create,
    T fallback,
  ) async {
    final init = _dateInit ??= Future<void>.sync(
      () => _dateInitializer(_zhLocale),
    );
    try {
      await init;
      final value = readCache() ?? create();
      writeCache(value);
      return value;
    } catch (_) {
      if (identical(_dateInit, init)) _dateInit = null;
      return fallback;
    }
  }

  static Future<MaterialLocalizations> _loadMaterial() => _loadWithIntl(
    () => _material,
    (v) => _material = v,
    () => MaterialLocalizationZh(
      fullYearFormat: DateFormat.y(_zhLocale),
      compactDateFormat: DateFormat.yMd(_zhLocale),
      shortDateFormat: DateFormat.yMMMd(_zhLocale),
      mediumDateFormat: DateFormat.MMMEd(_zhLocale),
      longDateFormat: DateFormat.yMMMMEEEEd(_zhLocale),
      yearMonthFormat: DateFormat.yMMMM(_zhLocale),
      shortMonthDayFormat: DateFormat.MMMd(_zhLocale),
      decimalFormat: NumberFormat.decimalPattern(_zhLocale),
      twoDigitZeroPaddedFormat: NumberFormat('00', _zhLocale),
    ),
    const DefaultMaterialLocalizations(),
  );

  static Future<CupertinoLocalizations> _loadCupertino() => _loadWithIntl(
    () => _cupertino,
    (v) => _cupertino = v,
    () => CupertinoLocalizationZh(
      fullYearFormat: DateFormat.y(_zhLocale),
      dayFormat: DateFormat.d(_zhLocale),
      weekdayFormat: DateFormat.E(_zhLocale),
      mediumDateFormat: DateFormat.MMMEd(_zhLocale),
      singleDigitHourFormat: DateFormat('HH', _zhLocale),
      singleDigitMinuteFormat: DateFormat.m(_zhLocale),
      doubleDigitMinuteFormat: DateFormat('mm', _zhLocale),
      singleDigitSecondFormat: DateFormat.s(_zhLocale),
      decimalFormat: NumberFormat.decimalPattern(_zhLocale),
    ),
    const DefaultCupertinoLocalizations(),
  );

  static Future<WidgetsLocalizations> _loadWidgets() => _widgets;

  @visibleForTesting
  static void debugReset({
    Future<void> Function([String? locale])? dateInitializer,
  }) {
    _dateInitializer = dateInitializer ?? initializeDateFormatting;
    _dateInit = null;
    _material = null;
    _cupertino = null;
  }
}

class _ZhDelegate<T> extends LocalizationsDelegate<T> {
  const _ZhDelegate(this._load);

  final Future<T> Function() _load;

  @override
  bool isSupported(Locale locale) => locale.languageCode == 'zh';

  @override
  Future<T> load(Locale locale) {
    assert(isSupported(locale));
    return _load();
  }

  @override
  bool shouldReload(_ZhDelegate<T> old) => false;
}
