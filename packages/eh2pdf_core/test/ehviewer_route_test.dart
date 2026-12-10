import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:eh2pdf_core/client/ehviewer_route.dart';
import 'package:eh2pdf_core/client/ehviewer_socket.dart';
import 'package:eh2pdf_core/client/source_dns.dart';
import 'package:test/test.dart';

class _Capture implements HttpClientAdapter {
  final requests = <RequestOptions>[];
  final bodies = <String>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    requests.add(options);
    bodies.add(stream == null ? '' : await utf8.decoder.bind(stream).join());
    return ResponseBody.fromString('fallback', 200);
  }

  @override
  void close({bool force = false}) {}
}

// Keep official domain names while routing test TCP connections to loopback.
class _LocalOfficial extends HttpOverrides {
  _LocalOfficial(this.port, this.trust);
  final int port;
  final SecurityContext trust;
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(trust)
        ..connectionFactory = (uri, proxyHost, proxyPort) => proxyHost != null
            ? Socket.startConnect(proxyHost, proxyPort!)
            : directTls(uri.replace(port: port), [
                InternetAddress.loopbackIPv4,
              ], context: trust);
}

// Decode the actual ClientHello extension vector, including the empty case.
List<int> _extensionTypes(List<int> record) {
  int u16(int i) => record[i] * 256 + record[i + 1];
  expect(record[0], 22);
  expect(record[5], 1);
  var pos = 43;
  pos += 1 + record[pos];
  pos += 2 + u16(pos);
  pos += 1 + record[pos];
  final end = pos + 2 + u16(pos);
  pos += 2;
  final types = <int>[];
  while (pos < end) {
    types.add(u16(pos));
    pos += 4 + u16(pos + 2);
  }
  expect(pos, end);
  return types;
}

void main() {
  test('EhViewer preference and DoH source selection round trip independently', () {
    const alias =
        'https://raw.githubusercontent.com/venera-app/venera-configs/main/ehentai.js';
    for (final viewer in [false, true]) {
      for (final dns in [false, true]) {
        for (final auto in [false, true]) {
          final settings = AppSettings.fromJson(
            AppSettings(
              ehViewerDirect: viewer,
              sourceDirectEnabled: dns,
              autoRoute: auto,
              directSourceUrls: [alias],
              directDns: DirectDnsProvider.google,
            ).toJson(),
          );
          final route = settings.sourceNetwork(officialGalleryScript, null);
          expect(route.ehViewerDirect, viewer);
          expect(route.directDns, dns ? DirectDnsProvider.google : null);
          expect(settings.directSourceUrls.map(veneraStorageUrl), [
            veneraStorageUrl(officialGalleryScript),
          ]);
          expect(
            settings
                .sourceNetwork('https://example.org/ehentai.js', null)
                .ehViewerDirect,
            isFalse,
          );
          expect(
            settings
                .sourceNetwork(alias, 'socks5://127.0.0.1:1234')
                .ehViewerDirect,
            isFalse,
          );
        }
      }
    }
    final manual = AppSettings(
      ehViewerDirect: true,
      globalProxy: 'http://127.0.0.1:1234',
      sourceDirectEnabled: true,
      directSourceUrls: [alias],
    );
    expect(manual.sourceNetwork(alias, null).proxy, manual.globalProxy);
    expect(manual.sourceNetwork(alias, null).ehViewerDirect, isFalse);
    expect(manual.sourceNetwork(alias, 'direct').ehViewerDirect, isTrue);
    expect(
      AppSettings.fromJson({
        'http': {'domain_fronting': true},
      }).ehViewerDirect,
      isFalse,
    );
    final fixed = sourceRouteAdapter('direct', null, ehViewerDirect: true);
    expect(fixed, isA<EhViewerAdapter>());
    fixed.close();
    final auto = sourceRouteAdapter(
      automaticProxySetting,
      null,
      ehViewerDirect: true,
    );
    expect(auto, isA<AdaptiveSourceAdapter>());
    auto.close();
    for (final address in [
      'http://e-hentai.org',
      'https://exhentai.org:8443',
      'https://sub.exhentai.org',
      'https://exhentai.org.example',
      'https://accounts.example',
      'https://user@exhentai.org',
    ]) {
      expect(isEhViewerOrigin(Uri.parse(address)), isFalse);
    }
  });

  test(
    'cancelled gallery handshakes close the socket without starting DoH',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final hello = Completer<void>(), disconnected = Completer<void>();
      server.listen((socket) {
        socket.listen(
          (_) {
            if (!hello.isCompleted) hello.complete();
          },
          onDone: () {
            socket.destroy();
            disconnected.complete();
          },
        );
      });
      final backup = _Capture(), cancel = Completer<void>();
      final client = EhViewerAdapter(
        backup,
        doh: backup,
        dial: (uri, _, _, timeout, _) => directTls(
          uri.replace(port: server.port),
          [InternetAddress.loopbackIPv4],
          timeout: timeout,
          upgrade: (s, h) => ehViewerTls(s, h),
        ),
      );
      addTearDown(() => client.close(force: true));
      final response = expectLater(
        client.fetch(
          RequestOptions(path: 'https://exhentai.org/'),
          null,
          cancel.future,
        ),
        throwsA(isA<HttpException>()),
      );
      await hello.future.timeout(const Duration(seconds: 3));
      cancel.complete();
      await response;
      await disconnected.future.timeout(const Duration(seconds: 3));
      expect(backup.requests, isEmpty);
    },
  );

  test('verified address-only TLS streams the request once and preserves the origin', () async {
    final dir = await Directory.systemTemp.createTemp('eh2pdf-viewer-tls');
    addTearDown(() => dir.delete(recursive: true));
    final cert = File('${dir.path}/cert.pem'),
        key = File('${dir.path}/key.pem');
    final res = await Process.run('openssl', [
      'req',
      '-x509',
      '-nodes',
      '-newkey',
      'rsa:2048',
      '-days',
      '1',
      '-subj',
      '/CN=e-hentai.org',
      '-addext',
      'subjectAltName=DNS:e-hentai.org,DNS:exhentai.org',
      '-keyout',
      key.path,
      '-out',
      cert.path,
    ]);
    expect(res.exitCode, 0);
    final roots = await cert.readAsBytes();
    final server = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      SecurityContext()
        ..useCertificateChain(cert.path)
        ..usePrivateKey(key.path),
    );
    addTearDown(() => server.close(force: true));
    final hosts = <String?>[], cookies = <String?>[], bodies = <String>[];
    final payload = 'streamed response ' * 32000;
    server.listen((r) async {
      hosts.add(r.headers.host);
      cookies.add(r.headers.value('cookie'));
      bodies.add(await utf8.decoder.bind(r).join());
      if (r.uri.path == '/move') {
        await r.response.redirect(Uri.parse('https://third.example/end'));
      } else if (r.uri.path == '/disconnect') {
        (await r.response.detachSocket(writeHeaders: false)).destroy();
      } else if (r.uri.path == '/forbidden') {
        r.response.statusCode = 403;
        await r.response.close();
      } else {
        r.response.headers.add('set-cookie', 'a=1');
        r.response.headers.add('set-cookie', 'b=2');
        r.response.write(payload);
        await r.response.close();
      }
    }, onError: (_) {});

    final wire = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(wire.close);
    final hellos = <List<int>>[];
    wire.listen((down) async {
      final up = await Socket.connect(
        InternetAddress.loopbackIPv4,
        server.port,
      );
      final hello = <int>[];
      var captured = false;
      await Future.wait([
        down
            .map<List<int>>((chunk) {
              if (!captured) {
                hello.addAll(chunk);
                if (hello.length >= 5 &&
                    hello.length >= 5 + hello[3] * 256 + hello[4]) {
                  hellos.add(hello);
                  captured = true;
                }
              }
              return chunk;
            })
            .pipe(up),
        up.cast<List<int>>().pipe(down),
      ]).catchError((_) => <dynamic>[]);
    });
    final other = _Capture(), doh = _Capture();
    Dio make({bool trust = true, bool allowDoh = false}) =>
        Dio()
          ..httpClientAdapter = EhViewerAdapter(
            other,
            doh: allowDoh ? doh : null,
            dial: (uri, ips, previous, timeout, connected) => directTls(
              uri.replace(port: wire.port),
              [InternetAddress.loopbackIPv4],
              timeout: timeout,
              upgrade: (s, name) =>
                  ehViewerTls(s, name, trustedRoots: trust ? roots : null),
            ),
          );
    final client = make(allowDoh: true);
    addTearDown(() => client.close(force: true));
    final response = await client.post<String>(
      'https://e-hentai.org/submit',
      data: 'single-use',
      options: Options(
        headers: {'cookie': 'session=fixture', 'content-type': 'text/plain'},
      ),
    );
    expect(response.data?.length, payload.length);
    expect(response.data == payload, isTrue);
    expect(response.headers['set-cookie'], ['a=1', 'b=2']);
    expect(bodies, ['single-use']);
    expect(hosts, ['e-hentai.org']);
    expect(cookies, ['session=fixture']);
    expect(_extensionTypes(hellos.first), isNot(contains(0)));
    expect(latin1.decode(hellos.first), isNot(contains('e-hentai.org')));

    await client.get<String>(
      'https://e-hentai.org/move',
      options: Options(
        headers: {
          'authorization': 'Bearer fixture',
          'cookie': 'session=fixture',
        },
      ),
    );
    expect(other.requests.single.uri.host, 'third.example');
    expect(
      other.requests.single.headers.keys.map((k) => k.toLowerCase()),
      isNot(anyElement(isIn(['authorization', 'cookie', 'host']))),
    );
    expect(doh.requests, isEmpty);
    // The peer accepted the request before dropping its response. Never replay it.
    await expectLater(
      client.post('https://e-hentai.org/disconnect', data: 'once'),
      throwsA(isA<DioException>()),
    );
    expect(doh.requests, isEmpty);

    // Same trusted chain, wrong DNS name. Only the fallback receives this POST.
    final before = bodies.length;
    final fallback = await client.post<String>(
      'https://s.exhentai.org/selected',
      data: 'one body',
      options: Options(contentType: 'text/plain'),
    );
    expect(fallback.data, 'fallback');
    expect(doh.bodies, ['one body']);
    expect(bodies, hasLength(before));
    // A matching but untrusted certificate cannot receive any HTTP bytes.
    final untrusted = make(trust: false);
    addTearDown(() => untrusted.close(force: true));
    await expectLater(
      untrusted.get('https://e-hentai.org/private'),
      throwsA(isA<DioException>()),
    );
    expect(bodies, hasLength(before));

    final proxy = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => proxy.close(force: true));
    final tunnels = <String>[];
    var refuse = false;
    proxy.listen((request) async {
      tunnels.add('${request.method} ${request.uri}');
      if (refuse) {
        request.response.statusCode = 403;
        await request.response.close();
        return;
      }
      final local = await request.response.detachSocket(writeHeaders: false);
      final remote = await Socket.connect(
        InternetAddress.loopbackIPv4,
        wire.port,
      );
      local.write('HTTP/1.1 200 Connection Established\r\n\r\n');
      await local.flush();
      await Future.wait([
        local.cast<List<int>>().pipe(remote),
        remote.cast<List<int>>().pipe(local),
      ]).catchError((_) => <dynamic>[]);
    });
    final configured = 'http://127.0.0.1:${proxy.port}';
    SystemNetworkRoute system = (network: 'wifi', proxy: null, vpn: false);
    final resolved = <Uri>[];
    final extraDns = _Capture();
    final gallery = make().httpClientAdapter as EhViewerAdapter;
    final adaptive = Dio()
      ..httpClientAdapter = AdaptiveSourceAdapter(
        null,
        enhanced: extraDns,
        gallery: gallery,
        lookup: (u) async {
          resolved.add(u);
          return system;
        },
      );
    addTearDown(() => adaptive.close(force: true));
    await HttpOverrides.runWithHttpOverrides(
      () async {
        Future<void> checkHello(
          bool sni, {
          int handshakes = 1,
          String host = 'e-hentai.org',
        }) async {
          final n = hellos.length;
          final received = bodies.length;
          final r = await adaptive.get<String>(
            'https://$host/gallery?fixture',
            options: Options(persistentConnection: false),
          );
          expect(r.data == payload, isTrue);
          expect(hellos.skip(n), hasLength(handshakes));
          expect(
            hellos.skip(n).map((h) => _extensionTypes(h).contains(0)),
            everyElement(sni),
          );
          expect(bodies.length, received + 1); // a proxy probe never sends HTTP
        }

        await checkHello(false);
        await checkHello(false, host: 'exhentai.org');
        system = (network: 'wifi', proxy: configured, vpn: false);
        await checkHello(true, handshakes: 2); // probe, then official request
        expect(tunnels, List.filled(2, 'CONNECT e-hentai.org:443'));
        final beforeForbidden = bodies.length;
        final forbidden = await adaptive.get<String>(
          'https://e-hentai.org/forbidden',
          options: Options(
            persistentConnection: false,
            validateStatus: (_) => true,
          ),
        );
        expect(forbidden.statusCode, 403);
        expect(bodies.length, beforeForbidden + 1);
        expect(_extensionTypes(hellos.last), contains(0));
        final beforeDisconnect = bodies.length;
        await expectLater(
          adaptive.post<String>(
            'https://e-hentai.org/disconnect',
            data: 'received before disconnect',
            options: Options(
              contentType: 'text/plain',
              persistentConnection: false,
            ),
          ),
          throwsA(isA<DioException>()),
        );
        expect(bodies.skip(beforeDisconnect), ['received before disconnect']);
        expect(_extensionTypes(hellos.last), contains(0));
        refuse = true;
        final submitted = bodies.length;
        await adaptive.post<String>(
          'https://e-hentai.org/submit',
          data: 'once after CONNECT refusal',
          options: Options(
            contentType: 'text/plain',
            persistentConnection: false,
          ),
        );
        expect(bodies.skip(submitted), ['once after CONNECT refusal']);
        expect(_extensionTypes(hellos.last), isNot(contains(0)));
        final attempts = tunnels.length;
        await checkHello(false); // dead proxy cached for this network
        expect(tunnels, hasLength(attempts));
        expect(extraDns.requests, isEmpty);
        system = (network: 'wifi', proxy: configured, vpn: true);
        await checkHello(true); // dead proxy, but VPN covers this app
        expect(tunnels, hasLength(attempts + 1)); // fresh probe on VPN change
        system = (network: 'wifi', proxy: null, vpn: true);
        await checkHello(true);
        system = (network: 'wifi', proxy: null, vpn: false);
        await checkHello(false); // this app is excluded again on the same Wi-Fi
      },
      _LocalOfficial(
        wire.port,
        SecurityContext()..setTrustedCertificates(cert.path),
      ),
    );
    expect(resolved.map((u) => u.host).toSet(), {
      'e-hentai.org',
      'exhentai.org',
    });
    expect(resolved.every((u) => u.toString() == u.origin), isTrue);
  }, skip: Platform.isWindows ? 'requires openssl CLI' : false);
}
