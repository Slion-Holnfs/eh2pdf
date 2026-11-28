import 'dart:io';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  group('HostIpProvider(移植自 JHenTai RoundRobinIpProvider)', () {
    test('轮询取 IP', () {
      final p = HostIpProvider({
        'e-hentai.org': ['1.1.1.1', '2.2.2.2'],
      });
      expect(p.supports('e-hentai.org'), isTrue);
      expect(p.supports('other.org'), isFalse);
      expect(p.nextIp('e-hentai.org'), '1.1.1.1');
      expect(p.nextIp('e-hentai.org'), '2.2.2.2');
      expect(p.nextIp('e-hentai.org'), '1.1.1.1');
    });

    test('不可用 IP 5 分钟内跳过', () {
      final p = HostIpProvider({
        'e-hentai.org': ['1.1.1.1', '2.2.2.2'],
      });
      p.addUnavailableIp('e-hentai.org', '1.1.1.1');
      expect(p.nextIp('e-hentai.org'), '2.2.2.2');
      expect(p.nextIp('e-hentai.org'), '2.2.2.2');
      // 1.1.1.1 仍在黑名单 → 继续 2.2.2.2
      expect(p.nextIp('e-hentai.org'), '2.2.2.2');
    });

    test('不支持的 host 原样返回', () {
      final p = HostIpProvider(const {});
      expect(p.nextIp('e-hentai.org'), 'e-hentai.org');
      expect(p.allIps, isEmpty);
    });
  });
  test(
    'a fixed address verifies both origin name and certificate chain',
    () async {
      final temp = await Directory.systemTemp.createTemp(
        'eh2pdf-fixed-address',
      );
      addTearDown(() => temp.delete(recursive: true));
      final cert = File('${temp.path}/cert.pem');
      final key = File('${temp.path}/key.pem');
      final result = await Process.run('openssl', [
        'req',
        '-x509',
        '-newkey',
        'rsa:2048',
        '-nodes',
        '-days',
        '1',
        '-subj',
        '/CN=gallery.test',
        '-addext',
        'subjectAltName=DNS:gallery.test,DNS:other.test',
        '-keyout',
        key.path,
        '-out',
        cert.path,
      ]);
      expect(result.exitCode, 0, reason: result.stderr.toString());
      final server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain(cert.path)
          ..usePrivateKey(key.path),
      );
      addTearDown(() => server.close(force: true));
      final hosts = <String?>[], credentials = <String?>[];
      server.listen((request) async {
        hosts.add(request.headers.host);
        credentials.add(request.headers.value(HttpHeaders.cookieHeader));
        if (request.uri.path == '/redirect') {
          await request.response.redirect(
            Uri.parse('https://other.test:${server.port}/ok'),
          );
        } else {
          request.response.write('verified');
          await request.response.close();
        }
      }, onError: (_) {});
      final dio = EhClient(
        session: EhSession(proxy: 'direct'),
        limiter: RateLimiter(),
        connectTimeout: Duration.zero,
        domainFronting: true,
        ipProvider: HostIpProvider({
          for (final host in ['gallery.test', 'other.test', 'wrong.test'])
            host: ['127.0.0.1'],
        }),
      ).dio;
      addTearDown(() => dio.close(force: true));
      Future<Response<String>> get(String host, String path) => dio.get<String>(
        'https://$host:${server.port}$path',
        options: Options(
          headers: {'Cookie': 'session=fixture'},
          responseType: ResponseType.plain,
        ),
      );
      final rejected = throwsA(
        isA<DioException>().having(
          (e) => e.error,
          'TLS handshake',
          isA<HandshakeException>(),
        ),
      );
      await expectLater(get('gallery.test', '/untrusted'), rejected);
      expect(hosts, isEmpty);
      // This randomly generated anchor belongs only to this test isolate.
      SecurityContext.defaultContext.setTrustedCertificatesBytes(
        await cert.readAsBytes(),
      );
      final accepted = await get('gallery.test', '/redirect');
      expect(accepted.data, 'verified');
      expect(accepted.realUri.host, 'other.test');
      expect(hosts, ['gallery.test', 'other.test']);
      expect(credentials, ['session=fixture', null]);
      await expectLater(get('wrong.test', '/mismatched'), rejected);
      expect(hosts, hasLength(2));
    },
    skip: Platform.isWindows ? 'requires openssl CLI' : false,
  );
}
