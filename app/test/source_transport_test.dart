import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';

import 'package:dio/dio.dart';
import 'package:eh2pdf_app/platform/windows_network_route.dart';
import 'package:eh2pdf_app/services/source_transport.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart' show sourceRouteAdapter;
import 'package:flutter_test/flutter_test.dart';
import 'package:socks5_proxy/socks_server.dart';

Future<String> _picacgPost(Uri uri, {String? recoveryCertificate}) =>
    Isolate.run(() async {
      if (recoveryCertificate != null) {
        // Only the Dart recovery connection in this isolate trusts the fixture.
        SecurityContext.defaultContext.setTrustedCertificates(
          recoveryCertificate,
        );
      }
      final adapter = sourceRouteAdapter('direct', null, picacg: true);
      try {
        final bytes = utf8.encode('fixture-password');
        final response = await adapter.fetch(
          RequestOptions(
            path: uri.toString(),
            method: 'POST',
            headers: {'content-length': bytes.length},
            connectTimeout: const Duration(seconds: 3),
          ),
          Stream.value(bytes),
          null,
        );
        return await utf8.decodeStream(response.stream);
      } finally {
        adapter.close(force: true);
      }
    });

void main() {
  test(
    'Windows proxy selection respects the requested scheme and bypass list',
    () {
      const servers = 'http=web:8080;https=secure:3128;socks=tunnel:1080';
      const bypass = '*.intranet.example;<local>;test.example:8443';
      String? route(String url) =>
          windowsProxyFor(Uri.parse(url), servers, bypass);
      expect(route('https://public.example'), 'http://secure:3128');
      expect(route('http://public.example'), 'http://web:8080');
      expect(route('https://intranet.example.invalid'), 'http://secure:3128');
      expect(route('https://abc.intranet.example'), isNull);
      expect(route('https://printer'), isNull);
      expect(route('https://test.example:8443'), isNull);
      expect(route('https://test.example'), 'http://secure:3128');
      expect(
        windowsProxyFor(
          Uri.parse('https://example.test'),
          'socks=tunnel:1080',
          '',
        ),
        'socks5h://tunnel:1080',
      );
    },
  );

  late Directory temp;
  late SecurityContext serverContext, clientContext;
  bool hasOpenSsl() {
    try {
      return Process.runSync('openssl', ['version']).exitCode == 0;
    } on ProcessException {
      return false;
    }
  }

  test(
    'a timeout closes a SOCKS connection still waiting for the greeting',
    () async {
      final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(proxy.close);
      final closed = Completer<void>();
      proxy.listen((socket) {
        socket.listen(
          (_) {},
          onDone: () {
            socket.destroy();
            closed.complete();
          },
        );
      });
      final client = HttpClient()
        ..connectionTimeout = const Duration(milliseconds: 300);
      addTearDown(() => client.close(force: true));
      configureSourceTransport(client, 'socks5h://127.0.0.1:${proxy.port}');
      await expectLater(
        client.getUrl(Uri.parse('https://test.invalid/')),
        throwsA(isA<SocketException>()),
      );
      await closed.future.timeout(const Duration(seconds: 3));
    },
  );

  group(
    'verified source TLS',
    () {
      setUpAll(() async {
        temp = await Directory.systemTemp.createTemp('source-tls-');
        final key = '${temp.path}/key.pem', cert = '${temp.path}/cert.pem';
        final result = await Process.run('openssl', [
          'req',
          '-x509',
          '-nodes',
          '-newkey',
          'rsa:2048',
          '-days',
          '1',
          '-subj',
          '/CN=fixture.invalid',
          '-addext',
          'subjectAltName=DNS:fixture.invalid,IP:127.0.0.1',
          '-keyout',
          key,
          '-out',
          cert,
        ]);
        expect(result.exitCode, 0, reason: '${result.stderr}');
        serverContext = SecurityContext()
          ..useCertificateChain(cert)
          ..usePrivateKey(key);
        clientContext = SecurityContext()..setTrustedCertificates(cert);
      });
      tearDownAll(() => temp.delete(recursive: true));

      test(
        'reconnects after an early disconnect and sends exactly one login POST',
        () async {
          final endpoint = await HttpServer.bindSecure(
            InternetAddress.loopbackIPv4,
            0,
            serverContext,
          );
          addTearDown(() => endpoint.close(force: true));
          final posts = <String>[];
          endpoint.listen((req) async {
            posts.add(await utf8.decoder.bind(req).join());
            req.response.write('ok');
            await req.response.close();
          });
          final relay = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          addTearDown(relay.close);
          var handshakes = 0;
          var disconnectAll = false;
          relay.listen((incoming) async {
            if (++handshakes == 1 || disconnectAll) {
              // Send EOF after the ClientHello starts. Closing the socket
              // during the client's first write can instead report EPIPE.
              var sentEof = false;
              try {
                await for (final _ in incoming) {
                  if (!sentEof) {
                    sentEof = true;
                    await incoming.close();
                  }
                }
              } finally {
                incoming.destroy();
              }
              return;
            }
            final backend = await Socket.connect(
              InternetAddress.loopbackIPv4,
              endpoint.port,
            );
            backend.addStream(incoming).whenComplete(backend.close).ignore();
            incoming.addStream(backend).whenComplete(incoming.close).ignore();
          });
          final uri = Uri.parse('https://127.0.0.1:${relay.port}/auth/sign-in');
          expect(
            await _picacgPost(
              uri,
              recoveryCertificate: '${temp.path}/cert.pem',
            ),
            'ok',
          );
          expect(handshakes, 2);
          expect(posts, ['fixture-password']);

          await expectLater(
            _picacgPost(uri),
            throwsA(
              isA<DioException>().having(
                (e) => e.type,
                'type',
                DioExceptionType.badCertificate,
              ),
            ),
          );
          expect(handshakes, 3);
          expect(posts, hasLength(1));

          disconnectAll = true;
          await expectLater(
            _picacgPost(uri),
            throwsA(isA<HandshakeException>()),
          );
          expect(handshakes, 5);
          expect(posts, hasLength(1));
        },
      );

      test(
        'uses authenticated SOCKS and verifies the origin name with proxy-side DNS',
        () async {
          final endpoint = await HttpServer.bindSecure(
            InternetAddress.loopbackIPv4,
            0,
            serverContext,
          );
          addTearDown(() => endpoint.close(force: true));
          final received = <String>[];
          endpoint.listen((req) async {
            received.add(req.headers.host!);
            req.response.write('ok');
            await req.response.close();
          });
          final credentials = <String>[];
          final proxyLookups = <String>[];
          final proxy = SocksServer(
            lookup: (host, {type = InternetAddressType.any}) async {
              proxyLookups.add(host);
              return [InternetAddress.loopbackIPv4];
            },
            authHandler: (user, password) {
              credentials.add('$user/$password');
              return user == 'test' && password == 'a:b';
            },
          );
          final listener = await ServerSocket.bind(
            InternetAddress.loopbackIPv4,
            0,
          );
          await proxy.addServerSocket(listener);
          addTearDown(proxy.stop);
          proxy.connections.listen((connection) async {
            await connection.accept();
            final origin = await Socket.connect(
              InternetAddress.loopbackIPv4,
              endpoint.port,
            );
            origin.addStream(connection).whenComplete(origin.close).ignore();
            connection
                .addStream(origin)
                .whenComplete(connection.close)
                .ignore();
          });
          for (final mode in ['socks5h', 'socks5']) {
            final host = mode == 'socks5h' ? 'fixture.invalid' : '127.0.0.1';
            final client = HttpClient(context: clientContext);
            try {
              configureSourceTransport(
                client,
                '$mode://test:a%3Ab@127.0.0.1:${listener.port}',
                picacg: true,
                context: clientContext,
              );
              final req = await client.getUrl(
                Uri.parse('https://$host:${endpoint.port}/'),
              );
              expect(await utf8.decoder.bind(await req.close()).join(), 'ok');
            } finally {
              client.close(force: true);
            }
          }
          expect(proxyLookups, ['fixture.invalid']);
          expect(received, ['fixture.invalid', '127.0.0.1']);
          expect(credentials, ['test/a:b', 'test/a:b']);
        },
      );

      test(
        'CONNECT authenticates to the configured HTTP or HTTPS proxy only',
        () async {
          final endpoint = await HttpServer.bindSecure(
            InternetAddress.loopbackIPv4,
            0,
            serverContext,
          );
          addTearDown(() => endpoint.close(force: true));
          final originHeaders = <String?>[], proxyHeaders = <String?>[];
          endpoint.listen((req) async {
            originHeaders.add(
              req.headers.value(HttpHeaders.proxyAuthorizationHeader),
            );
            req.response.write('ok');
            await req.response.close();
          });
          for (final scheme in ['http', 'https']) {
            final proxy = scheme == 'https'
                ? await HttpServer.bindSecure(
                    InternetAddress.loopbackIPv4,
                    0,
                    serverContext,
                  )
                : await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
            addTearDown(() => proxy.close(force: true));
            proxy.listen((req) async {
              proxyHeaders.add(
                req.headers.value(HttpHeaders.proxyAuthorizationHeader),
              );
              req.response.contentLength = 0;
              final tunnel = await req.response.detachSocket();
              final target = await Socket.connect(
                InternetAddress.loopbackIPv4,
                endpoint.port,
              );
              tunnel.addStream(target).whenComplete(tunnel.close).ignore();
              target.addStream(tunnel).whenComplete(target.close).ignore();
            });
            final client = HttpClient(context: clientContext)
              ..connectionTimeout = const Duration(seconds: 5);
            try {
              configureSourceTransport(
                client,
                '$scheme://p:secret@127.0.0.1:${proxy.port}',
                picacg: true,
                context: clientContext,
              );
              final req = await client.getUrl(
                Uri.parse('https://fixture.invalid:${endpoint.port}/'),
              );
              expect(await utf8.decoder.bind(await req.close()).join(), 'ok');
            } finally {
              client.close(force: true);
            }
          }
          expect(
            proxyHeaders,
            List.filled(2, 'Basic ${base64Encode(utf8.encode('p:secret'))}'),
          );
          expect(originHeaders, [null, null]);
        },
      );
    },
    skip: hasOpenSsl()
        ? false
        : 'OpenSSL is needed to create an ephemeral test certificate',
  );
}
