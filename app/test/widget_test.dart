import 'package:eh2pdf_app/main.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  testWidgets('smoke: 主页渲染', (tester) async {
    await tester.pumpWidget(const Eh2pdfApp());
    expect(find.text('EH To PDF'), findsOneWidget);
  });
}
