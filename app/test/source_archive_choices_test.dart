import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/state.dart';
import 'package:eh2pdf_app/ui/source_archive_choices.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('SourceArchiveChoices confirmation uses exportLabel rather than EH label', () {
    // SourceArchiveChoices displays AppState.instance.homeSettings.exportLabel.
    const settings = HomeSettings(
      mode: 'archive',
      archiveSource: 'aah',
      cbz: false,
      cover: true,
      confirm: true,
      reviewPages: true,
    );
    expect(settings.label, contains('AAH'));
    expect(settings.exportLabel, isNot(contains('AAH')));
    expect(settings.exportLabel, isNot(contains('归档')));
    expect(settings.exportLabel, contains('仅 PDF'));
  });

  testWidgets('SourceArchiveChoices builds cleanly for non-EH source', (
    tester,
  ) async {
    const source = VeneraSource(
      'custom',
      'Custom Source',
      '1.0',
      'https://source.invalid/custom.js',
    );
    AppState.instance.homeSettings = const HomeSettings(
      mode: 'archive',
      archiveSource: 'aah',
      cbz: false,
      cover: true,
      confirm: true,
      reviewPages: true,
    );

    await tester.pumpWidget(
      const MaterialApp(
        home: Scaffold(
          body: SourceArchiveChoices(
            source: source,
            comicId: 'book-1',
            comicTitle: 'Sample Book',
          ),
        ),
      ),
    );
    await tester.pump();

    expect(find.textContaining('AAH'), findsNothing);
    expect(find.textContaining('归档·AAH'), findsNothing);
    expect(find.text('加载归档列表'), findsOneWidget);
  });
}
