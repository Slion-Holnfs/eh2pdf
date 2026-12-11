import 'package:eh2pdf_app/ui/choice_field.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const List<DropdownMenuItem<String>> standardItems =
      <DropdownMenuItem<String>>[
        DropdownMenuItem<String>(value: 'a', child: Text('Value A')),
        DropdownMenuItem<String>(value: 'b', child: Text('Value B')),
        DropdownMenuItem<String>(value: 'c', child: Text('Value C')),
      ];

  Widget buildHarness({
    required Alignment alignment,
    required List<DropdownMenuItem<String>> items,
    ValueChanged<String?>? onChanged,
    double textScale = 1.0,
    String? labelText,
  }) {
    String selected = 'a';
    return MaterialApp(
      builder: (BuildContext context, Widget? child) {
        if (textScale == 1.0) {
          return child!;
        }
        return MediaQuery(
          data: MediaQuery.of(context)
              .copyWith(textScaler: TextScaler.linear(textScale)),
          child: child!,
        );
      },
      home: Scaffold(
        body: StatefulBuilder(
          builder: (BuildContext context, StateSetter setState) {
            final Widget field = ChoiceField<String>(
              value: selected,
              items: items,
              onChanged: (String? value) {
                if (value != null) {
                  setState(() => selected = value);
                }
                onChanged?.call(value);
              },
              decoration: InputDecoration(
                labelText: labelText,
                border: const OutlineInputBorder(),
                helperText: 'Help 1\nHelp 2\nHelp 3',
                helperMaxLines: 3,
              ),
            );
            return Align(
              alignment: alignment,
              child: SizedBox(
                width: 220,
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: <Widget>[field],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Rect getOutlineRect(WidgetTester tester) {
    final RenderBox container = InputDecorator.containerOf(
      tester.element(
        find.descendant(
          of: find.byType(ChoiceField<String>),
          matching: find.text('Value A'),
        ),
      ),
    )!;
    return container.localToGlobal(Offset.zero) & container.size;
  }

  Finder findPopupMaterial() => find.ancestor(
    of: find.text('Value B'),
    matching: find.byWidgetPredicate(
      (Widget widget) => widget is Material && widget.type == MaterialType.card,
    ),
  );

  Rect getPopupRect(WidgetTester tester) {
    final Finder popup = findPopupMaterial();
    expect(popup, findsOneWidget);
    return tester.getRect(popup);
  }

  group('ChoiceField popup alignment', () {
    testWidgets('anchors below outline despite 3-line helper', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        buildHarness(alignment: Alignment.topCenter, items: standardItems),
      );

      final Rect outline = getOutlineRect(tester);
      final Rect fieldRect = tester.getRect(find.byType(ChoiceField<String>));
      expect(fieldRect.bottom, greaterThan(outline.bottom + 24));

      await tester.tap(find.text('Value A'));
      await tester.pumpAndSettle();

      final Rect popup = getPopupRect(tester);
      expect(popup.top, closeTo(outline.bottom, 1.0));
    });

    testWidgets('anchors above outline despite 3-line helper', (
      WidgetTester tester,
    ) async {
      await tester.pumpWidget(
        buildHarness(alignment: Alignment.bottomCenter, items: standardItems),
      );

      final Rect outline = getOutlineRect(tester);

      await tester.tap(find.text('Value A'));
      await tester.pumpAndSettle();

      final Rect popup = getPopupRect(tester);
      expect(popup.bottom, closeTo(outline.top, 1.0));
    });

    testWidgets(
      'anchors above protruding floating label with large text scale',
      (WidgetTester tester) async {
        await tester.pumpWidget(
          buildHarness(
            alignment: Alignment.bottomCenter,
            items: standardItems,
            labelText: '日志等级',
            textScale: 1.8,
          ),
        );

        final Rect outline = getOutlineRect(tester);

        await tester.tap(find.text('Value A'));
        await tester.pumpAndSettle();

        final Rect labelRect = tester.getRect(find.text('日志等级'));
        expect(labelRect.top, lessThan(outline.top));

        final Rect popup = getPopupRect(tester);
        expect(popup.bottom, lessThanOrEqualTo(labelRect.top + 0.5));
        expect(popup.bottom, closeTo(labelRect.top, 1.0));
      },
    );

    testWidgets(
      'keeps the open menu against the field when the keyboard resizes the page',
      (tester) async {
        tester.view.devicePixelRatio = 1;
        tester.view.physicalSize = const Size(360, 720);
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);
        addTearDown(tester.view.resetViewInsets);
        await tester.pumpWidget(
          buildHarness(alignment: Alignment.bottomCenter, items: standardItems),
        );
        await tester.tap(find.text('Value A'));
        await tester.pumpAndSettle();
        for (final bottom in [210.0, 0.0]) {
          tester.view.viewInsets = FakeViewPadding(bottom: bottom);
          await tester.pumpAndSettle();
          final popup = getPopupRect(tester);
          expect(popup.bottom, closeTo(getOutlineRect(tester).top, 1.0));
          expect(popup.bottom, lessThanOrEqualTo(720 - bottom));
        }
      },
    );

    testWidgets(
      'keeps trigger compact and avoids overlap under finite loose height',
      (tester) async {
        const windowSize = Size(360, 140);
        const tolerance = 1.0;
        tester.view.physicalSize = windowSize;
        tester.view.devicePixelRatio = 1.0;
        addTearDown(tester.view.resetPhysicalSize);
        addTearDown(tester.view.resetDevicePixelRatio);

        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Align(
                alignment: Alignment.center,
                child: ChoiceField<String>(
                  value: 'a',
                  items: standardItems,
                  onChanged: (_) {},
                  decoration: const InputDecoration(
                    labelText: '日志等级',
                    border: OutlineInputBorder(),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('Value A'));
        await tester.pumpAndSettle();

        final outlineRect = getOutlineRect(tester);
        final popupRect = getPopupRect(tester);
        final labelTop = tester.getRect(find.text('日志等级')).top;
        final visibleTriggerTop =
            labelTop < outlineRect.top ? labelTop : outlineRect.top;

        expect(outlineRect.height, greaterThan(0));
        expect(outlineRect.height, lessThan(windowSize.height - 50));
        expect(popupRect.height, greaterThan(0));
        expect(popupRect.top, greaterThanOrEqualTo(-tolerance));
        expect(
          popupRect.bottom,
          lessThanOrEqualTo(windowSize.height + tolerance),
        );
        expect(
          popupRect.bottom <= visibleTriggerTop + tolerance ||
              popupRect.top >= outlineRect.bottom - tolerance,
          isTrue,
        );
      },
    );

    testWidgets('measures tall custom item without approximating row heights', (
      WidgetTester tester,
    ) async {
      const Key tallChildKey = ValueKey<String>('tall-choice-child');
      const List<DropdownMenuItem<String>> items = <DropdownMenuItem<String>>[
        DropdownMenuItem<String>(value: 'a', child: Text('Value A')),
        DropdownMenuItem<String>(
          value: 'b',
          child: Center(
            child: SizedBox(
              key: tallChildKey,
              height: 90,
              child: Center(child: Text('Value B')),
            ),
          ),
        ),
        DropdownMenuItem<String>(value: 'c', child: Text('Value C')),
      ];

      await tester.pumpWidget(
        buildHarness(alignment: Alignment.bottomCenter, items: items),
      );

      final Rect outline = getOutlineRect(tester);

      await tester.tap(find.text('Value A'));
      await tester.pumpAndSettle();

      final Rect popup = getPopupRect(tester);
      expect(tester.getSize(find.byKey(tallChildKey)).height, 90.0);
      expect(popup.top, greaterThan(0));
      expect(popup.bottom, closeTo(outline.top, 1.0));
    });

    testWidgets('measures large text items without approximating row heights', (
      WidgetTester tester,
    ) async {
      const List<DropdownMenuItem<String>> items = <DropdownMenuItem<String>>[
        DropdownMenuItem<String>(value: 'a', child: Text('Value A')),
        DropdownMenuItem<String>(value: 'b', child: Text('Value B')),
        DropdownMenuItem<String>(
          value: 'c',
          child: Text('Value C long option'),
        ),
      ];

      await tester.pumpWidget(
        buildHarness(
          alignment: Alignment.bottomCenter,
          items: items,
          textScale: 1.8,
        ),
      );

      final Rect outline = getOutlineRect(tester);

      await tester.tap(find.text('Value A'));
      await tester.pumpAndSettle();

      final Rect popup = getPopupRect(tester);
      expect(popup.top, greaterThan(0));
      expect(popup.bottom, closeTo(outline.top, 1.0));
    });

    testWidgets('scrolls offscreen items while staying anchored and onscreen', (
      WidgetTester tester,
    ) async {
      String? selected;
      final List<DropdownMenuItem<String>> items = <DropdownMenuItem<String>>[
        const DropdownMenuItem<String>(value: 'a', child: Text('Value A')),
        const DropdownMenuItem<String>(value: 'b', child: Text('Value B')),
        for (int i = 3; i <= 24; i++)
          DropdownMenuItem<String>(value: 'v$i', child: Text('Value $i')),
      ];

      await tester.pumpWidget(
        buildHarness(
          alignment: Alignment.topCenter,
          items: items,
          onChanged: (String? value) => selected = value,
        ),
      );

      final Rect outline = getOutlineRect(tester);

      await tester.tap(find.text('Value A'));
      await tester.pumpAndSettle();

      final Rect popup = getPopupRect(tester);
      final double viewportHeight =
          tester.view.physicalSize.height / tester.view.devicePixelRatio;
      expect(popup.top, closeTo(outline.bottom, 1.0));
      expect(popup.bottom, lessThanOrEqualTo(viewportHeight));

      expect(
        find.descendant(
          of: findPopupMaterial(),
          matching: find.byType(Scrollable),
        ),
        findsOneWidget,
      );

      final Finder lastItem = find.text('Value 24');
      final Finder scrollable = find.byType(Scrollable);
      if (lastItem.evaluate().isEmpty) {
        await tester.scrollUntilVisible(lastItem, 120, scrollable: scrollable);
      }
      await tester.ensureVisible(lastItem);
      await tester.pumpAndSettle();

      await tester.tap(lastItem);
      await tester.pumpAndSettle();

      expect(selected, 'v24');
      expect(find.text('Value B'), findsNothing);
    });
  });
}
