import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  group('EHImageExceptionMatcher(移植自 JHenTai)', () {
    test('高峰时段 GP 不足 → peakHours/pause', () {
      final e = EHImageExceptionMatcher.match(
          'Downloading original files of this gallery during peak hours requires GP, and you do not have enough.');
      expect(e.type, EHImageExceptionType.peakHours);
      expect(e.operation, EHImageExceptionAfterOperation.pause);
    });

    test('老图廊 GP 不足 → oldGallery/pause', () {
      final e = EHImageExceptionMatcher.match(
          'Downloading original files of this gallery requires GP, and you do not have enough.');
      expect(e.type, EHImageExceptionType.oldGallery);
      expect(e.operation, EHImageExceptionAfterOperation.pause);
    });

    test('配额耗尽 → exceedLimit/pauseAll', () {
      final e = EHImageExceptionMatcher.match(
          'You have reached the image limit, and do not have sufficient GP to buy a download quota.');
      expect(e.type, EHImageExceptionType.exceedLimit);
      expect(e.operation, EHImageExceptionAfterOperation.pauseAll);
    });

    test('Invalid token → invalidToken/reParse', () {
      final e = EHImageExceptionMatcher.match('Invalid token: xyz');
      expect(e.type, EHImageExceptionType.invalidToken);
      expect(e.operation, EHImageExceptionAfterOperation.reParse);
    });

    test('空内容 → blankImage/reParse', () {
      final e = EHImageExceptionMatcher.match('');
      expect(e.type, EHImageExceptionType.blankImage);
      expect(e.operation, EHImageExceptionAfterOperation.reParse);
    });

    test('未识别的非图片内容 → 兜底 serverError/pause', () {
      final e = EHImageExceptionMatcher.match('<html>some gateway error</html>');
      expect(e.type, EHImageExceptionType.serverError);
      expect(e.operation, EHImageExceptionAfterOperation.pause);
    });
  });
}
