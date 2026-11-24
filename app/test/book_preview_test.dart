import 'package:eh2pdf_app/services/venera_library.dart';
import 'package:eh2pdf_app/ui/preview_sheet.dart';
import 'package:eh2pdf_app/ui/source_book_label.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const s = VeneraSource(
    'flowers',
    'Flowers',
    '1',
    'https://example.invalid/flowers.js',
  );
  const book = VeneraBook(
    '42',
    'Botanical Atlas',
    subtitle: 'Field notes',
    authors: ['Ada'],
    uploader: 'Garden Library',
    rating: 4.5,
    tags: ['plant:fern', 'plant:rose', 'artist:Ada'],
    tagStyles: {
      'plant:fern': GalleryTagStyle(
        color: '#ddeeff',
        background: '#123456',
        vote: 'up',
      ),
    },
  );
  testWidgets(
    'results and queued preview share real metadata and highlighted tags on a narrow screen',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(360, 740));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      Widget app(Widget child) => MaterialApp(
        theme: ThemeData.dark(useMaterial3: true),
        home: Scaffold(body: child),
      );
      await tester.pumpWidget(
        app(SourceBookLabel(source: s, book: book, profileId: 'default')),
      );
      expect(find.text('Botanical Atlas'), findsOneWidget);
      expect(find.textContaining('Ada'), findsWidgets);
      expect(find.text('plant:fern'), findsOneWidget);
      final tag = tester.widget<Text>(find.text('plant:fern'));
      expect(tag.style?.color, const Color(0xffddeeff));
      expect(tester.takeException(), isNull);
      final ref = SourceRequest(
        key: s.key,
        version: s.version,
        scriptUrl: s.scriptUrl,
        comicId: book.id,
        title: book.title,
        metadata: book,
        sourceName: s.name,
      );
      final t =
          ConvertTask(
              id: 'b',
              url: ref.taskUri.toString(),
              options: const ConvertOptions(),
              sourceRequest: ref,
            )
            ..state = TaskState.awaitingConfirm
            ..stage = 'preview';
      await tester.pumpWidget(app(PreviewSheet(task: t)));
      await tester.pumpAndSettle();
      expect(find.byType(SourceBookLabel), findsOneWidget);
      expect(find.text('plant:fern'), findsOneWidget);
      expect(find.textContaining('Garden Library'), findsWidgets);
      expect(find.textContaining('4.5'), findsWidgets);
      expect(tester.takeException(), isNull);
    },
  );
}
