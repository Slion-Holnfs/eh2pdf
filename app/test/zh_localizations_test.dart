import 'package:cupertino_ui/cupertino_ui.dart';
import 'package:eh2pdf_app/l10n/zh_localizations.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_localizations/flutter_localizations.dart'
    show WidgetsLocalizationZh;
import 'package:flutter_test/flutter_test.dart';
import 'package:intl/date_symbol_data_local.dart' show initializeDateFormatting;
import 'package:material_ui/material_ui.dart';

void main() {
  const zhCn = Locale('zh', 'CN');
  final sampleDate = DateTime(2026, 3, 5);
  const sampleTime = TimeOfDay(hour: 9, minute: 5);

  tearDown(ZhLocalizations.debugReset);

  testWidgets(
    'falls back cleanly when CLDR initialization fails and recovers without poisoning cache',
    (tester) async {
      var mode = 0; // 0 = sync throw, 1 = async error, 2 = real CLDR init
      ZhLocalizations.debugReset(
        dateInitializer: ([locale]) {
          if (mode == 0) throw StateError('sync init failure');
          if (mode == 1) return Future<void>.error(StateError('async failure'));
          return initializeDateFormatting(locale);
        },
      );

      late MaterialLocalizations material;
      late CupertinoLocalizations cupertino;
      late WidgetsLocalizations widgets;

      Widget buildApp(Key key) => MaterialApp(
        key: key,
        locale: zhCn,
        supportedLocales: const <Locale>[zhCn],
        localizationsDelegates: ZhLocalizations.delegates,
        home: Builder(
          builder: (context) {
            material = MaterialLocalizations.of(context);
            cupertino = CupertinoLocalizations.of(context);
            widgets = WidgetsLocalizations.of(context);
            return const Scaffold(body: Text('ready'));
          },
        ),
      );

      await tester.pumpWidget(buildApp(const ValueKey('sync_fail')));
      await tester.pumpAndSettle();
      expect(find.text('ready'), findsOneWidget);
      expect(material, isA<DefaultMaterialLocalizations>());
      expect(cupertino, isA<DefaultCupertinoLocalizations>());
      expect(widgets, isA<WidgetsLocalizationZh>());
      expect(tester.takeException(), isNull);

      mode = 1;
      await tester.pumpWidget(buildApp(const ValueKey('async_fail')));
      await tester.pumpAndSettle();
      expect(material, isA<DefaultMaterialLocalizations>());
      expect(cupertino, isA<DefaultCupertinoLocalizations>());
      expect(tester.takeException(), isNull);

      // Recovery happens automatically without calling debugReset again.
      mode = 2;
      await tester.pumpWidget(buildApp(const ValueKey('recovered')));
      await tester.pumpAndSettle();
      expect(material, isA<MaterialLocalizationZh>());
      expect(cupertino, isA<CupertinoLocalizationZh>());
      expect(material.formatShortDate(sampleDate), '2026年3月5日');
      expect(cupertino.datePickerYear(2026), '2026年');

      // Subsequent loads are cached and complete synchronously.
      expect(
        ZhLocalizations.materialDelegate.load(zhCn),
        isA<SynchronousFuture<MaterialLocalizations>>(),
      );
      expect(
        ZhLocalizations.cupertinoDelegate.load(zhCn),
        isA<SynchronousFuture<CupertinoLocalizations>>(),
      );
      expect(
        ZhLocalizations.widgetsDelegate.load(zhCn),
        isA<SynchronousFuture<WidgetsLocalizations>>(),
      );
    },
  );

  testWidgets(
    'provides official *Zh Material/Widgets formatting and date picker interactions matching zh_CN',
    (tester) async {
      late MaterialLocalizations material;
      late WidgetsLocalizations widgets;
      DateTime? pickedDate;
      final formKey = GlobalKey<FormState>();

      await tester.pumpWidget(
        MaterialApp(
          locale: zhCn,
          supportedLocales: const <Locale>[zhCn],
          localizationsDelegates: ZhLocalizations.delegates,
          home: Scaffold(
            body: SingleChildScrollView(
              child: Builder(
                builder: (context) {
                  material = MaterialLocalizations.of(context);
                  widgets = WidgetsLocalizations.of(context);
                  return Column(
                    children: [
                      CalendarDatePicker(
                        initialDate: sampleDate,
                        firstDate: DateTime(2026, 3, 1),
                        lastDate: DateTime(2026, 3, 31),
                        onDateChanged: (value) => pickedDate = value,
                      ),
                      Form(
                        key: formKey,
                        child: InputDatePickerFormField(
                          firstDate: DateTime(2026, 3, 1),
                          lastDate: DateTime(2026, 3, 31),
                          initialDate: sampleDate,
                        ),
                      ),
                    ],
                  );
                },
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(material, isA<MaterialLocalizationZh>());
      expect(widgets, isA<WidgetsLocalizationZh>());
      expect(widgets.textDirection, TextDirection.ltr);

      expect(material.formatYear(sampleDate), '2026年');
      expect(material.formatCompactDate(sampleDate), '2026/3/5');
      expect(material.formatShortDate(sampleDate), '2026年3月5日');
      expect(material.formatMediumDate(sampleDate), '3月5日周四');
      expect(material.formatFullDate(sampleDate), '2026年3月5日星期四');
      expect(material.formatMonthYear(sampleDate), '2026年3月');
      expect(material.formatShortMonthDay(sampleDate), '3月5日');
      expect(material.parseCompactDate('2026/3/5'), sampleDate);
      expect(material.parseCompactDate('invalid'), isNull);
      expect(material.parseCompactDate(null), isNull);
      expect(material.narrowWeekdays, ['日', '一', '二', '三', '四', '五', '六']);
      expect(material.firstDayOfWeekIndex, 1);
      expect(material.formatDecimal(1234567), '1,234,567');
      expect(
        material.formatHour(sampleTime, alwaysUse24HourFormat: true),
        '09',
      );
      expect(material.formatMinute(sampleTime), '05');
      expect(material.anteMeridiemAbbreviation, '上午');
      expect(material.postMeridiemAbbreviation, '下午');
      expect(material.copyButtonLabel, '复制');
      expect(material.pasteButtonLabel, '粘贴');
      expect(material.cutButtonLabel, '剪切');
      expect(material.selectAllButtonLabel, '全选');
      expect(widgets.copyButtonLabel, '复制');
      expect(widgets.pasteButtonLabel, '粘贴');

      final officialMaterial = await GlobalMaterialLocalizations.delegate.load(
        zhCn,
      );
      expect(
        material.formatYear(sampleDate),
        officialMaterial.formatYear(sampleDate),
      );
      expect(
        material.formatCompactDate(sampleDate),
        officialMaterial.formatCompactDate(sampleDate),
      );
      expect(
        material.formatShortDate(sampleDate),
        officialMaterial.formatShortDate(sampleDate),
      );
      expect(
        material.formatMediumDate(sampleDate),
        officialMaterial.formatMediumDate(sampleDate),
      );
      expect(
        material.formatFullDate(sampleDate),
        officialMaterial.formatFullDate(sampleDate),
      );
      expect(
        material.formatMonthYear(sampleDate),
        officialMaterial.formatMonthYear(sampleDate),
      );
      expect(
        material.formatShortMonthDay(sampleDate),
        officialMaterial.formatShortMonthDay(sampleDate),
      );
      expect(material.narrowWeekdays, officialMaterial.narrowWeekdays);
      expect(
        material.firstDayOfWeekIndex,
        officialMaterial.firstDayOfWeekIndex,
      );
      expect(
        material.formatDecimal(1234567),
        officialMaterial.formatDecimal(1234567),
      );
      expect(
        material.formatTimeOfDay(sampleTime),
        officialMaterial.formatTimeOfDay(sampleTime),
      );
      expect(
        material.formatTimeOfDay(sampleTime, alwaysUse24HourFormat: true),
        officialMaterial.formatTimeOfDay(
          sampleTime,
          alwaysUse24HourFormat: true,
        ),
      );
      expect(
        material.selectedRowCountTitle(3),
        officialMaterial.selectedRowCountTitle(3),
      );
      expect(
        material.pageRowsInfoTitle(1, 10, 100, false),
        officialMaterial.pageRowsInfoTitle(1, 10, 100, false),
      );

      // CalendarDatePicker renders Chinese header and selects dates.
      expect(find.text('2026年3月'), findsOneWidget);
      await tester.tap(find.text('12'));
      await tester.pumpAndSettle();
      expect(pickedDate, DateTime(2026, 3, 12));

      // InputDatePickerFormField validates bad/out-of-range dates in Chinese.
      final dateField = find.byType(TextFormField);
      await tester.enterText(dateField, 'not-a-date');
      expect(formKey.currentState!.validate(), isFalse);
      await tester.pumpAndSettle();
      expect(find.text(material.invalidDateFormatLabel), findsOneWidget);

      await tester.enterText(dateField, '2026/4/1');
      expect(formKey.currentState!.validate(), isFalse);
      await tester.pumpAndSettle();
      expect(find.text(material.dateOutOfRangeLabel), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'provides official CupertinoLocalizationZh formatting, pickers, and text copy/paste',
    (tester) async {
      var clipboardText = '剪贴板';
      final binding = TestWidgetsFlutterBinding.ensureInitialized();
      binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          switch (call.method) {
            case 'Clipboard.hasStrings':
              return {'value': clipboardText.isNotEmpty};
            case 'Clipboard.getData':
              return {'text': clipboardText};
            case 'Clipboard.setData':
              clipboardText = (call.arguments as Map)['text'] as String;
              return null;
            default:
              return null;
          }
        },
      );
      addTearDown(
        () => binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          null,
        ),
      );

      late CupertinoLocalizations cupertino;
      final controller = TextEditingController(text: 'hello world');
      addTearDown(controller.dispose);

      await tester.pumpWidget(
        MaterialApp(
          locale: zhCn,
          supportedLocales: const <Locale>[zhCn],
          localizationsDelegates: ZhLocalizations.delegates,
          home: Scaffold(
            body: Builder(
              builder: (context) {
                cupertino = CupertinoLocalizations.of(context);
                return Column(
                  children: [
                    CupertinoTextField(controller: controller),
                    SizedBox(
                      height: 200,
                      child: CupertinoDatePicker(
                        mode: CupertinoDatePickerMode.date,
                        initialDateTime: sampleDate,
                        onDateTimeChanged: (_) {},
                      ),
                    ),
                    SizedBox(
                      height: 150,
                      child: CupertinoTimerPicker(onTimerDurationChanged: (_) {}),
                    ),
                  ],
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      expect(cupertino, isA<CupertinoLocalizationZh>());
      expect(cupertino.datePickerYear(2026), '2026年');
      expect(cupertino.datePickerMonth(3), '三月');
      expect(cupertino.datePickerStandaloneMonth(3), '三月');
      expect(cupertino.datePickerDayOfMonth(5), '5日');
      expect(cupertino.datePickerDayOfMonth(5, DateTime.thursday), '周四 5日');
      expect(cupertino.datePickerMediumDate(sampleDate), '3月5日周四');
      expect(cupertino.datePickerHour(9), '09');
      expect(cupertino.datePickerMinute(5), '05');
      expect(cupertino.timerPickerHour(9), '09');
      expect(cupertino.timerPickerMinute(5), '5');
      expect(cupertino.timerPickerSecond(7), '7');
      expect(cupertino.datePickerDateOrder, DatePickerDateOrder.ymd);
      expect(cupertino.copyButtonLabel, '复制');
      expect(cupertino.pasteButtonLabel, '粘贴');
      expect(cupertino.cutButtonLabel, '剪切');
      expect(cupertino.selectAllButtonLabel, '全选');
      expect(cupertino.todayLabel, '今天');
      expect(cupertino.cancelButtonLabel, '取消');

      final officialCupertino = await GlobalCupertinoLocalizations.delegate
          .load(zhCn);
      expect(
        cupertino.datePickerYear(2026),
        officialCupertino.datePickerYear(2026),
      );
      expect(
        cupertino.datePickerMonth(3),
        officialCupertino.datePickerMonth(3),
      );
      expect(
        cupertino.datePickerStandaloneMonth(3),
        officialCupertino.datePickerStandaloneMonth(3),
      );
      expect(
        cupertino.datePickerDayOfMonth(5),
        officialCupertino.datePickerDayOfMonth(5),
      );
      expect(
        cupertino.datePickerDayOfMonth(5, DateTime.thursday),
        officialCupertino.datePickerDayOfMonth(5, DateTime.thursday),
      );
      expect(
        cupertino.datePickerMediumDate(sampleDate),
        officialCupertino.datePickerMediumDate(sampleDate),
      );
      expect(
        cupertino.datePickerHour(9),
        officialCupertino.datePickerHour(9),
      );
      expect(
        cupertino.datePickerMinute(5),
        officialCupertino.datePickerMinute(5),
      );
      expect(
        cupertino.timerPickerHour(9),
        officialCupertino.timerPickerHour(9),
      );
      expect(
        cupertino.timerPickerMinute(5),
        officialCupertino.timerPickerMinute(5),
      );
      expect(
        cupertino.timerPickerSecond(7),
        officialCupertino.timerPickerSecond(7),
      );
      expect(
        cupertino.datePickerDateOrder,
        officialCupertino.datePickerDateOrder,
      );
      expect(
        cupertino.datePickerDateTimeOrder,
        officialCupertino.datePickerDateTimeOrder,
      );

      expect(find.text('2026年'), findsOneWidget);
      expect(find.text('三月'), findsOneWidget);
      expect(find.text('5日'), findsOneWidget);

      // Verify CupertinoTextField Chinese copy/paste menu on iOS.
      final editable = tester.state<EditableTextState>(
        find.descendant(
          of: find.byType(CupertinoTextField),
          matching: find.byType(EditableText),
        ),
      );
      final render = editable.renderEditable;
      final firstWord = render.getLocalRectForCaret(
        const TextPosition(offset: 2),
      );
      await tester.longPressAt(render.localToGlobal(firstWord.center));
      await tester.pumpAndSettle();
      expect(find.text('复制'), findsOneWidget);
      expect(find.text('粘贴'), findsOneWidget);
      await tester.tap(find.text('复制'));
      await tester.pumpAndSettle();
      expect(clipboardText, 'hello');

      final endOfText = render.getLocalRectForCaret(
        TextPosition(offset: controller.text.length),
      );
      await tester.longPressAt(render.localToGlobal(endOfText.center));
      await tester.pumpAndSettle();
      await tester.tap(find.text('粘贴'));
      await tester.pumpAndSettle();
      expect(controller.text, 'hello worldhello');
      expect(tester.takeException(), isNull);
    },
    variant: const TargetPlatformVariant(<TargetPlatform>{TargetPlatform.iOS}),
  );

  testWidgets('rejects non-zh locales and lets MaterialApp fall back cleanly', (
    tester,
  ) async {
    for (final delegate in ZhLocalizations.delegates) {
      expect(delegate.isSupported(zhCn), isTrue);
      expect(delegate.isSupported(const Locale('zh')), isTrue);
      expect(delegate.isSupported(const Locale('en', 'US')), isFalse);
      expect(delegate.isSupported(const Locale('ja', 'JP')), isFalse);
    }

    late MaterialLocalizations material;
    late CupertinoLocalizations cupertino;
    late WidgetsLocalizations widgets;

    await tester.pumpWidget(
      MaterialApp(
        locale: const Locale('en', 'US'),
        supportedLocales: const <Locale>[Locale('en', 'US')],
        localizationsDelegates: ZhLocalizations.delegates,
        home: Builder(
          builder: (context) {
            material = MaterialLocalizations.of(context);
            cupertino = CupertinoLocalizations.of(context);
            widgets = WidgetsLocalizations.of(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(material, isA<DefaultMaterialLocalizations>());
    expect(cupertino, isA<DefaultCupertinoLocalizations>());
    expect(widgets, isA<DefaultWidgetsLocalizations>());
    expect(tester.takeException(), isNull);

    // When supportedLocales is zh_CN only, an en_US platform falls back to zh_CN.
    final binding = TestWidgetsFlutterBinding.ensureInitialized();
    binding.platformDispatcher.localesTestValue = const [Locale('en', 'US')];
    addTearDown(binding.platformDispatcher.clearLocalesTestValue);

    await tester.pumpWidget(
      MaterialApp(
        supportedLocales: const <Locale>[zhCn],
        localizationsDelegates: ZhLocalizations.delegates,
        home: Builder(
          builder: (context) {
            material = MaterialLocalizations.of(context);
            cupertino = CupertinoLocalizations.of(context);
            widgets = WidgetsLocalizations.of(context);
            return const SizedBox.shrink();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();

    expect(material, isA<MaterialLocalizationZh>());
    expect(cupertino, isA<CupertinoLocalizationZh>());
    expect(widgets, isA<WidgetsLocalizationZh>());
    expect(tester.takeException(), isNull);
  });
}
