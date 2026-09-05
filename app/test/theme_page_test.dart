import 'package:eh2pdf_app/ui/theme_page.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('主题 HEX 颜色可解析并规范化', () {
    expect(parseThemeHexColor('#123456'), 0xFF123456);
    expect(parseThemeHexColor('0xAAABCDEF'), 0xFFABCDEF);
    expect(parseThemeHexColor('xyz'), isNull);
    expect(formatThemeHexColor(0xFF12ABEF), '#12ABEF');
  });
}
