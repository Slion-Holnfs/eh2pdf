import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  final aah = AahClient();

  test('归档 URL 拒绝非 https(SSRF 防御)', () {
    expect(
      aah.downloadArchive('http://attacker.com/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('file:///etc/passwd'),
      throwsA(isA<AahException>()),
    );
  });

  test('归档 URL 拒绝本机/私网地址', () {
    expect(
      aah.downloadArchive('https://localhost/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('https://127.0.0.1/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('https://192.168.1.1/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('https://10.0.0.1/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('https://172.20.0.1/x.zip'),
      throwsA(isA<AahException>()),
    );
  });

  test('合法 https 公网地址通过校验(不抛 AahException)', () async {
    // 只测校验分支:请求会因网络失败抛 DioException,但不是 AahException
    await expectLater(
      aah.downloadArchive('https://example-archive-at-home.org/x.zip'),
      throwsA(isNot(isA<AahException>())),
    );
  });
}
