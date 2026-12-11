import 'package:eh2pdf_app/ui/choice_field.dart';
import 'package:eh2pdf_app/ui/field_body_hit_boundary.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

const _longError =
    'Long wrapping error message that spans multiple lines under width 230';
const _shortHelper = 'Hint';

Rect _bodyRect(BuildContext context) {
  final box = InputDecorator.containerOf(context);
  expect(box, isNotNull);
  return box!.localToGlobal(Offset.zero) & box.size;
}

InputDecoration _decoration(String label, String? error, {Widget? suffix}) =>
    InputDecoration(
      labelText: label,
      floatingLabelBehavior: FloatingLabelBehavior.always,
      border: const OutlineInputBorder(),
      helperText: _shortHelper,
      helperMaxLines: 3,
      errorText: error,
      errorMaxLines: 3,
      suffixIcon: suffix,
    );

Future<VoidCallback> _pumpNarrow(
  WidgetTester tester,
  Widget Function(String? error, StateSetter setState) build,
) async {
  String? error = _longError;
  late StateSetter update;
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Padding(
          padding: const EdgeInsets.all(24),
          child: SizedBox(
            width: 230,
            child: StatefulBuilder(
              builder: (_, setState) {
                update = setState;
                return Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: <Widget>[build(error, setState)],
                );
              },
            ),
          ),
        ),
      ),
    ),
  );
  return () => update(() => error = null);
}

Future<Rect> _checkHelperError(
  WidgetTester tester,
  Finder anchor,
  VoidCallback clearError,
  bool Function() triggered,
) async {
  Future<void> tapNoOp(Offset at) async {
    await tester.tapAt(at);
    await tester.pumpAndSettle();
    expect(triggered(), isFalse);
  }

  final errorBody = _bodyRect(tester.element(anchor));
  final errorRect = tester.getRect(find.text(_longError));
  expect(errorRect.top, greaterThanOrEqualTo(errorBody.bottom));
  await tapNoOp(errorRect.center);
  clearError();
  await tester.pumpAndSettle();
  final body = _bodyRect(tester.element(anchor));
  final helperRect = tester.getRect(find.text(_shortHelper));
  expect(helperRect.top, greaterThanOrEqualTo(body.bottom));
  expect(errorRect.height, greaterThan(helperRect.height));
  expect(helperRect.right, lessThan(body.right));
  await tapNoOp(helperRect.center);
  await tapNoOp(
    Offset((helperRect.right + body.right) / 2, helperRect.center.dy),
  );
  return body;
}

void main() {
  testWidgets('FieldBodyHitBoundary guards TextField helper/error only', (
    tester,
  ) async {
    final focusNode = FocusNode();
    addTearDown(focusNode.dispose);
    var suffixTaps = 0;
    final clearError = await _pumpNarrow(
      tester,
      (error, _) => FieldBodyHitBoundary(
        child: TextField(
          focusNode: focusNode,
          decoration: _decoration(
            'Title',
            error,
            suffix: IconButton(
              icon: const Icon(Icons.clear),
              onPressed: () => suffixTaps++,
            ),
          ),
        ),
      ),
    );
    final body = await _checkHelperError(
      tester,
      find.byType(EditableText),
      clearError,
      () => focusNode.hasFocus,
    );
    final labelRect = tester.getRect(find.text('Title'));
    await tester.tapAt(
      Offset(labelRect.center.dx, (body.top + labelRect.bottom) / 2),
    );
    await tester.pump();
    expect(focusNode.hasFocus, isTrue);
    focusNode.unfocus();
    await tester.pump(const Duration(milliseconds: 500));
    expect(focusNode.hasFocus, isFalse);
    await tester.tapAt(body.center);
    await tester.pump();
    expect(focusNode.hasFocus, isTrue);
    await tester.tap(find.byIcon(Icons.clear));
    await tester.pump();
    expect(suffixTaps, 1);
  });

  testWidgets(
    'ChoiceField guards decoration helper/error and stays selectable',
    (tester) async {
      var selected = 'alpha';
      final clearError = await _pumpNarrow(
        tester,
        (error, setState) => ChoiceField<String>(
          value: selected,
          decoration: _decoration('Mode', error),
          items: const <DropdownMenuItem<String>>[
            DropdownMenuItem<String>(value: 'alpha', child: Text('Alpha')),
            DropdownMenuItem<String>(value: 'beta', child: Text('Beta')),
          ],
          onChanged: (String? next) {
            if (next != null) setState(() => selected = next);
          },
        ),
      );
      await _checkHelperError(
        tester,
        find.text('Alpha'),
        clearError,
        () => find.text('Beta').evaluate().isNotEmpty,
      );
      await tester.tap(find.text('Alpha'));
      await tester.pumpAndSettle();
      expect(find.text('Beta'), findsOneWidget);
      await tester.tap(find.text('Beta'));
      await tester.pumpAndSettle();
      expect(selected, 'beta');
      expect(find.text('Beta'), findsOneWidget);
      expect(find.text('Alpha'), findsNothing);
    },
  );
}
