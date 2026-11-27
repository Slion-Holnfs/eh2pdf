import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/client/direct_dns_wire.dart';
import 'package:eh2pdf_core/client/source_dns.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

class _FixtureEchResolver extends SourceDnsResolver {
  _FixtureEchResolver() : super(DirectDnsProvider.google);
  @override
  Future<DirectRoute> resolve(Uri uri, {bool automatic = false}) async {
    const publicName = 'outer.example';
    // RFC 9849 ECHConfig with an X25519 public key. This test needs no
    // server key: the endpoint deliberately closes after the ClientHello.
    final contents = [
      1,
      0,
      32,
      0,
      32,
      9,
      ...List.filled(31, 0),
      0,
      4,
      0,
      1,
      0,
      1,
      0,
      publicName.length,
      ...ascii.encode(publicName),
      0,
      0,
    ];
    final record = [0xfe, 0x0d, 0, contents.length, ...contents];
    return (
      addresses: [InternetAddress.loopbackIPv4],
      ech: base64.encode([0, record.length, ...record]),
    );
  }
}

void main() {
  test(
    'failed ECH sends only the public ClientHello and never replays login with plain SNI',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final hellos = <String>[];
      server.listen((socket) {
        socket.listen((data) {
          hellos.add(latin1.decode(data));
          socket.destroy();
        }, onError: (_) => socket.destroy());
      });
      final adapter = SourceDirectAdapter(
        DirectDnsProvider.google,
        resolver: _FixtureEchResolver(),
      );
      addTearDown(() => adapter.close(force: true));
      final options = RequestOptions(
        path: 'https://private.example:${server.port}/login',
        method: 'POST',
      );
      await expectLater(
        adapter.fetch(
          options,
          Stream.value(utf8.encode('fixture-password')),
          null,
        ),
        throwsException,
      );
      expect(hellos, hasLength(1));
      expect(hellos.single, contains('outer.example'));
      expect(hellos.single, isNot(contains('private.example')));
      expect(hellos.single, isNot(contains('fixture-password')));
    },
  );
  test(
    'source selection uses repository identity; account proxy takes precedence',
    () {
      const global = 'http://global.example:80',
          account = 'socks5h://account.example:1080';
      final canonical = veneraStorageUrl(officialGalleryScript);
      expect(AppSettings.fromJson({}).sourceDirectEnabled, isFalse);
      const selected = AppSettings(
        globalProxy: global,
        sourceDirectEnabled: true,
        directSourceUrls: [officialGalleryScript],
        directDns: DirectDnsProvider.google,
      );
      final saved = AppSettings.fromJson(selected.toJson());
      expect(saved.directSourceUrls, [canonical]);
      expect(saved.sourceNetwork(canonical, null), (
        proxy: 'direct',
        ehViewerDirect: false,
        directDns: DirectDnsProvider.google,
      ));
      expect(saved.sourceNetwork(officialGalleryScript, account), (
        proxy: account,
        ehViewerDirect: false,
        directDns: null,
      ));
      expect(saved.sourceNetwork('https://other.example/ehentai.js', null), (
        proxy: global,
        ehViewerDirect: false,
        directDns: null,
      ));
      final disabled = AppSettings.fromJson({
        ...saved.toJson(),
        'http': {
          'proxy': global,
          'direct_sources': [canonical],
        },
      });
      expect(disabled.directSourceUrls, [canonical]);
      expect(disabled.sourceNetwork(canonical, null), (
        proxy: global,
        ehViewerDirect: false,
        directDns: null,
      ));
    },
  );

  test(
    'DoH decodes HTTPS records with compressed owners, IP hints and ECH',
    () {
      const host = 'fixture.example';
      final query = directDnsQuestion(host, 65, 42);
      final ech = [0, 4, 0xfe, 0x0d, 0, 0];
      final data = [0, 1, 0, 0, 4, 0, 4, 192, 0, 2, 45, 0, 5, 0, 6, ...ech];
      final packet = Uint8List.fromList([
        ...query,
        0xc0,
        12,
        0,
        65,
        0,
        1,
        0,
        0,
        0,
        31,
        0,
        data.length,
        ...data,
      ]);
      packet[2] = 0x81;
      packet[3] = 0x80;
      packet[7] = 1;
      final result = parseDirectDns(packet, host, 65, 42);
      expect(result.ech, base64.encode(ech));
      expect(result.addresses.single.address, '192.0.2.45');
      expect(result.ttl, 31);
      expect(
        () => parseDirectDns(packet, 'other.example', 65, 42),
        throwsFormatException,
      );
      expect(() => parseDirectDns(packet, host, 1, 42), throwsFormatException);
      expect(() => parseDirectDns(packet, host, 65, 43), throwsFormatException);
      packet[query.length + 1] = query.length;
      expect(() => parseDirectDns(packet, host, 65, 42), throwsFormatException);
    },
  );

  test(
    'resolver shares concurrent queries, follows aliases and honours TTL zero',
    () async {
      final seen = <(String, int)>[];
      final resolver = SourceDnsResolver(
        DirectDnsProvider.alidns,
        query: (host, type) async {
          seen.add((host, type));
          await Future<void>.delayed(Duration.zero);
          if (host == 'source.example' && type == 65)
            return DirectDnsAnswer([], 0, alias: 'binding.example');
          if (type == 65)
            return DirectDnsAnswer([], 60, target: 'images.example');
          if (type == 28) throw const SocketException('no IPv6');
          return DirectDnsAnswer([InternetAddress.loopbackIPv4], 180);
        },
      );
      addTearDown(resolver.close);
      final uri = Uri.https('source.example', '/image');
      final routes = await Future.wait([
        resolver.resolve(uri),
        resolver.resolve(uri),
      ]);
      expect(routes.every((r) => r.addresses.single.isLoopback), isTrue);
      expect(seen, [
        ('source.example', 65),
        ('binding.example', 65),
        ('images.example', 1),
        ('images.example', 28),
      ]);
      await resolver.resolve(uri);
      expect(seen.length, 8);
      expect(isDirectSourceHost(Uri.parse('https://localhost')), isFalse);
      expect(isDirectSourceHost(Uri.parse('https://[::1]')), isFalse);
      expect(isDirectSourceHost(Uri.parse('https://nas.home.arpa')), isFalse);
    },
  );

  test(
    'cancelling while DNS is pending never dispatches an HTTP request',
    () async {
      final answer = Completer<DirectDnsAnswer>();
      final resolver = SourceDnsResolver(
        DirectDnsProvider.alidns,
        query: (_, _) => answer.future,
      );
      final adapter = SourceDirectAdapter(
        DirectDnsProvider.alidns,
        resolver: resolver,
      );
      addTearDown(() => adapter.close(force: true));
      final cancel = Completer<void>();
      final sent = adapter.fetch(
        RequestOptions(path: 'https://source.example/login', method: 'POST'),
        null,
        cancel.future,
      );
      cancel.complete();
      await expectLater(
        sent.timeout(const Duration(seconds: 1)),
        throwsA(isA<HttpException>()),
      );
      answer.complete(DirectDnsAnswer([], 0));
    },
  );

  test(
    'DoH socket verifies the origin and reselects the route at cross-origin redirects',
    () async {
      final dir = await Directory.systemTemp.createTemp('eh2pdf-origin-test');
      addTearDown(() => dir.delete(recursive: true));
      final cert = '${dir.path}/cert', key = '${dir.path}/key';
      final proc = await Process.run('openssl', [
        'req',
        '-x509',
        '-nodes',
        '-newkey',
        'rsa:2048',
        '-days',
        '1',
        '-subj',
        '/CN=origin.example',
        '-addext',
        'subjectAltName=DNS:origin.example,DNS:cdn.example',
        '-keyout',
        key,
        '-out',
        cert,
      ]);
      expect(proc.exitCode, 0);
      final server = await HttpServer.bindSecure(
        InternetAddress.loopbackIPv4,
        0,
        SecurityContext()
          ..useCertificateChain(cert)
          ..usePrivateKey(key),
      );
      addTearDown(() => server.close(force: true));
      final requests = <(String, String?, String?)>[];
      server.listen((r) async {
        requests.add((
          r.headers.host!,
          r.headers.value('cookie'),
          r.headers.value('authorization'),
        ));
        if (r.uri.path == '/redirect') {
          await r.response.redirect(
            Uri.parse('https://cdn.example:${server.port}/end'),
          );
        } else {
          r.response.write('ok');
          await r.response.close();
        }
      });
      final lookups = <(String, int)>[];
      SourceDirectAdapter adapter(SecurityContext? context) =>
          SourceDirectAdapter(
            DirectDnsProvider.google,
            context: context,
            resolver: SourceDnsResolver(
              DirectDnsProvider.google,
              query: (host, type) async {
                lookups.add((host, type));
                return DirectDnsAnswer(
                  type == 1 ? [InternetAddress.loopbackIPv4] : [],
                  300,
                );
              },
            ),
          );
      final dio = Dio()
        ..httpClientAdapter = adapter(
          SecurityContext()..setTrustedCertificates(cert),
        );
      addTearDown(() => dio.close(force: true));
      final origin = 'https://origin.example:${server.port}';
      final data = await dio.get<String>(
        '$origin/redirect',
        options: Options(
          headers: {'Cookie': 'fixture=true', 'Authorization': 'test'},
        ),
      );
      expect(data.data, 'ok');
      expect(requests, [
        ('origin.example', 'fixture=true', 'test'),
        ('cdn.example', null, null),
      ]);
      expect(lookups.where((e) => e.$2 == 1).map((e) => e.$1), [
        'origin.example',
        'cdn.example',
      ]);
      await dio.get<String>('$origin/end');
      expect(lookups.where((e) => e.$2 == 1), hasLength(2));
      final wrong = Dio()
        ..httpClientAdapter = adapter(
          SecurityContext()..setTrustedCertificates(cert),
        );
      addTearDown(() => wrong.close(force: true));
      await expectLater(
        wrong.post(
          'https://wrong.example:${server.port}/login',
          data: 'private',
        ),
        throwsA(isA<DioException>()),
      );
      expect(requests, hasLength(3));
    },
    skip: () {
      try {
        return Process.runSync('openssl', ['version']).exitCode == 0
            ? false
            : 'OpenSSL unavailable';
      } on ProcessException {
        return 'OpenSSL unavailable';
      }
    }(),
  );
}
