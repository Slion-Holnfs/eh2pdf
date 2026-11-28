import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  test('login accepts HTTPS and an explicitly selected loopback origin', () {
    for (final url in [
      'https://example.test:8443/login',
      'http://localhost:8000/login',
      'http://127.0.0.1:9000',
      'http://[::1]:8080',
    ]) {
      expect(isAllowedLoginUri(Uri.parse(url)), isTrue, reason: url);
    }
    for (final url in [
      'http://example.test',
      'http://localhost.example.test',
      'http://192.168.1.10',
      'https://user:password@example.test',
      'http://user@127.0.0.1',
      'data:text/plain,foo',
      '/login',
    ]) {
      expect(isAllowedLoginUri(Uri.parse(url)), isFalse, reason: url);
    }
    expect(isAllowedLoginUri(null), isFalse);
  });

  test(
    'login navigation accepts HTTPS and limits local HTTP to its origin',
    () {
      final local = Uri.parse('http://localhost:8080/login');
      final secure = Uri.parse('https://idp.test/login');
      expect(
        isAllowedLoginUri(local.resolve('/member'), initial: local),
        isTrue,
      );
      expect(isAllowedLoginUri(secure, initial: local), isTrue);
      expect(
        isAllowedLoginUri(Uri.parse('https://sso.test'), initial: secure),
        isTrue,
      );
      expect(isAllowedLoginUri(local, initial: secure), isFalse);
      expect(
        isAllowedLoginUri(Uri.parse('http://idp.test'), initial: secure),
        isFalse,
      );
      expect(
        isAllowedLoginUri(Uri.parse('http://localhost:8081'), initial: local),
        isFalse,
      );
    },
  );
}
