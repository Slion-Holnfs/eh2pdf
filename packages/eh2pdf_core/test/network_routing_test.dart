import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/client/native_http.dart';
import 'package:eh2pdf_core/client/source_dns.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

class _Enhanced implements HttpClientAdapter {
  final requests = <(String, String)>[];
  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancel,
  ) async {
    requests.add((
      options.method,
      body == null ? '' : await utf8.decodeStream(body),
    ));
    return ResponseBody.fromString('enhanced', 200);
  }

  @override
  void close({bool force = false}) {}
}

class _LocalTls extends HttpOverrides {
  _LocalTls(this.port, this.trust);
  final int port;
  final SecurityContext trust;

  @override
  HttpClient createHttpClient(SecurityContext? _) =>
      super.createHttpClient(trust)
        ..connectionFactory = (_, _, _) =>
            SecureSocket.startConnect('localhost', port, context: trust);
}

void main() {
  test(
    'gallery, cover and source requests use the native transport for ordinary connections',
    () {
      final gallery = EhClient(session: EhSession(), limiter: RateLimiter());
      final cover = EhClient.buildDio(proxy: 'http://127.0.0.1:8080');
      final source = sourceRouteAdapter(null, null);
      addTearDown(() => gallery.dio.close(force: true));
      addTearDown(() => cover.close(force: true));
      addTearDown(() => source.close(force: true));
      for (final adapter in [
        gallery.dio.httpClientAdapter,
        cover.httpClientAdapter,
        source,
      ]) {
        expect(adapter, isA<NativeHttpClientAdapter>());
      }
    },
  );

  test(
    'a 303 to another origin drops upload metadata and account headers',
    () async {
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final landing = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      addTearDown(() => landing.close(force: true));
      final submitted = <String>[];
      origin.listen((request) async {
        submitted.add(await utf8.decodeStream(request));
        await request.response.redirect(
          Uri.parse('http://127.0.0.1:${landing.port}/page'),
          status: HttpStatus.seeOther,
        );
      });
      final requests = <(String, String?, String?, String?, int)>[];
      landing.listen((request) async {
        requests.add((
          request.method,
          request.headers.value('cookie'),
          request.headers.value('authorization'),
          request.headers.value('content-type'),
          (await request.expand((chunk) => chunk).toList()).length,
        ));
        request.response.write('ok');
        await request.response.close();
      });
      final dio = EhClient.buildDio();
      addTearDown(() => dio.close(force: true));
      final reply = await dio.post<String>(
        'http://127.0.0.1:${origin.port}/submit',
        data: 'upload',
        options: Options(
          contentType: 'text/plain',
          headers: {'Cookie': 'account=one', 'Authorization': 'Bearer example'},
        ),
      );
      expect(reply.data, 'ok');
      expect(reply.realUri.port, landing.port);
      expect(submitted, ['upload']);
      expect(requests, [('GET', null, null, null, 0)]);
    },
  );

  test('IPv6-only mobile networks can use public NAT64 addresses', () {
    expect(isPublicNetworkAddress(InternetAddress('64:ff9b::101:101')), isTrue);
    for (final ip in ['64:ff9b::', '64:ff9b::7f00:1', '::ffff:169.254.0.1']) {
      expect(isPublicNetworkAddress(InternetAddress(ip)), isFalse, reason: ip);
    }
  });

  test('gallery DNS retries a blocked IPv4/IPv6 answer and coalesces requests by origin', () async {
    final lookups = <String>[];
    final selector = GalleryDirectRoutes(DirectDnsProvider.alidns, (
      p,
      uri,
    ) async {
      expect(uri.toString(), 'https://exhentai.org');
      lookups.add(p.name);
      return p == DirectDnsProvider.alidns
          ? (
              addresses: [
                '0.0.0.0',
                '::ffff:0.0.0.0',
              ].map(InternetAddress.new).toList(),
              ech: null,
            )
          : (addresses: [InternetAddress('1.1.1.1')], ech: 'fixture-ECH');
    }, connect: (_, _) => fail('Should never connect to a sinkhole'));
    addTearDown(selector.close);
    final uri = Uri.https('exhentai.org', '/favorites.php', {
      'private': 'fixture',
    });
    final result = await Future.wait([
      selector.resolve(uri),
      selector.resolve(uri),
    ]);
    expect(lookups, ['alidns', 'cloudflare']);
    expect(result.every((r) => r.ech == 'fixture-ECH'), isTrue);
    await selector.resolve(uri);
    expect(lookups.last, 'cloudflare');
  });

  test('a stalled or unrelated TLS peer cannot prevent an authenticated gallery route', () async {
    final blocked = Completer<DirectRoute>();
    final checked = <String>[];
    final selector = GalleryDirectRoutes(
      DirectDnsProvider.dnspod,
      (provider, uri) async {
        if (provider == DirectDnsProvider.cloudflare) return blocked.future;
        return (
          addresses: [InternetAddress('9.9.9.9')],
          ech: provider == DirectDnsProvider.controlD ? 'fixture-ECH' : null,
        );
      },
      connect: (uri, _) async {
        checked.add(uri.host);
        throw const HandshakeException('Unrelated certificate');
      },
      hedge: const Duration(milliseconds: 10),
    );
    addTearDown(selector.close);
    final result = await selector.resolve(
      Uri.https('forums.e-hentai.org', '/remoteapi.php'),
    );
    expect(result.ech, 'fixture-ECH');
    expect(checked, ['forums.e-hentai.org']);
    blocked.complete((addresses: <InternetAddress>[], ech: null));
  });

  test('custom DNS and domains outside the gallery scope use only the chosen resolver', () async {
    final custom = DirectDnsProvider.custom('https://resolver.example');
    for (final (provider, host) in [
      (custom, 'exhentai.org'),
      (DirectDnsProvider.alidns, 'exhentai.org.example'),
    ]) {
      final used = <DirectDnsProvider>[];
      final selector = GalleryDirectRoutes(provider, (p, _) async {
        used.add(p);
        throw const SocketException('Offline');
      });
      addTearDown(selector.close);
      await expectLater(
        selector.resolve(Uri.https(host)),
        throwsA(isA<SocketException>()),
      );
      expect(used, [provider]);
    }
  });

  test(
    'automatic gallery routing recovers from a stalled custom resolver without changing fixed mode',
    () async {
      final custom = DirectDnsProvider.custom('https://resolver.example');
      final slow = Completer<DirectRoute>();
      final replacement = (
        addresses: [InternetAddress('1.1.1.1')],
        ech: 'fixture-ECH',
      );
      final seen = <(DirectDnsProvider, Uri)>[];
      final selector = GalleryDirectRoutes(custom, (provider, origin) async {
        seen.add((provider, origin));
        return provider == custom ? slow.future : replacement;
      }, primaryGrace: const Duration(milliseconds: 5));
      addTearDown(selector.close);
      for (final host in [
        'e-hentai.org',
        'exhentai.org',
        'forums.e-hentai.org',
      ]) {
        final uri = Uri.https(host, '/search', {'q': 'private-fixture'});
        final result = await selector.resolve(uri, automatic: true);
        expect(result.ech, 'fixture-ECH');
        expect(seen, [
          (custom, Uri.https(host)),
          (DirectDnsProvider.cloudflare, Uri.https(host)),
        ]);
        seen.clear();
      }
      final fixed = selector.resolve(Uri.https('exhentai.org'));
      final other = selector.resolve(
        Uri.https('gallery.example'),
        automatic: true,
      );
      expect(seen, [
        (custom, Uri.https('exhentai.org')),
        (custom, Uri.https('gallery.example')),
      ]);
      slow.complete((addresses: [InternetAddress('9.9.9.9')], ech: 'primary'));
      expect((await fixed).ech, 'primary');
      expect((await other).ech, 'primary');
      seen.clear();
      expect(
        (await selector.resolve(
          Uri.https('api.e-hentai.org'),
          automatic: true,
        )).ech,
        'primary',
      );
      expect(seen, [(custom, Uri.https('api.e-hentai.org'))]);
    },
  );

  test(
    'gallery bootstrap authenticates the exact origin when every resolver stalls',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((socket) => socket.destroy());
      final stalled = Completer<DirectRoute>();
      addTearDown(
        () => stalled.complete((addresses: <InternetAddress>[], ech: null)),
      );
      final origins = <Uri>[];
      final providers = <DirectDnsProvider>[];
      final custom = DirectDnsProvider.custom('https://resolver.invalid');
      final routes = GalleryDirectRoutes(
        custom,
        (provider, uri) {
          providers.add(provider);
          return stalled.future;
        },
        hedge: const Duration(milliseconds: 5),
        primaryGrace: const Duration(milliseconds: 5),
        connect: (origin, addresses) {
          origins.add(origin);
          expect(addresses.every(isPublicNetworkAddress), isTrue);
          return Socket.startConnect(InternetAddress.loopbackIPv4, server.port);
        },
      );
      addTearDown(routes.close);
      for (final host in [
        'e-hentai.org',
        'exhentai.org',
        'forums.e-hentai.org',
        'api.e-hentai.org',
        's.exhentai.org',
        'ehgt.org',
      ]) {
        final target = Uri.https(host, '/private', {'query': 'fixture'});
        final route = await routes.resolve(target, automatic: true);
        expect(route.addresses, isNotEmpty);
        expect(providers, [
          custom,
          DirectDnsProvider.cloudflare,
          DirectDnsProvider.controlD,
        ]);
        expect(origins, [Uri.parse(target.origin)]);
        providers.clear();
        origins.clear();
        await routes.resolve(target, automatic: true);
        expect(origins, isEmpty);
        expect(providers, isEmpty);
      }
    },
  );

  test(
    'a bootstrap address with an invalid origin certificate is unusable',
    () async {
      final routes = GalleryDirectRoutes(
        DirectDnsProvider.google,
        (_, _) async => throw const SocketException('Resolver offline'),
        connect: (_, _) async => throw const HandshakeException('Wrong origin'),
      );
      addTearDown(routes.close);
      await expectLater(
        routes.resolve(Uri.https('exhentai.org'), automatic: true),
        throwsA(isA<HandshakeException>()),
      );
    },
  );

  test('built-in DNS choices have distinct persisted IDs and valid bootstrap addresses', () {
    expect(
      DirectDnsProvider.values.map((p) => p.name).toSet().length,
      DirectDnsProvider.values.length,
    );
    for (final provider in DirectDnsProvider.values) {
      final settings = AppSettings(directDns: provider);
      expect(AppSettings.fromJson(settings.toJson()).directDns, provider);
      expect(Uri.parse(provider.url).scheme, 'https');
      expect(
        provider.bootstrapIps.map(InternetAddress.tryParse),
        everyElement(isNotNull),
      );
    }
  });

  test('environment proxies honor scheme, port and bypass rules', () {
    const env = {
      'HTTPS_PROXY': 'http://relay:80',
      'all_proxy': 'socks5h://fallback:1080',
      'no_proxy': '*.host.test,cdn.example:80,[::1]',
    };
    String? route(String url) =>
        SystemRoutes.environmentProxy(Uri.parse(url), env);
    expect(route('https://video.host.test'), isNull);
    expect(route('https://unrelatedhost.test'), 'http://relay');
    expect(route('https://cdn.example'), 'http://relay');
    expect(route('http://cdn.example'), isNull);
    expect(route('https://[::1]'), isNull);
    expect(route('http://other.example'), 'socks5h://fallback:1080');
    expect(
      sourceProxyDirective(route('https://cdn.example'), systemProxy: true),
      'PROXY relay:80',
    );
    expect(sourceProxyDirective(automaticProxySetting), isNull);
  });

  test('custom resolver round trips encrypted-settings payload, presets and proxy priority', () {
    final custom = DirectDnsProvider.custom(
      'https://resolver.example:8443/api?key=fixture',
      bootstrapIps: ['::1', '127.0.0.1', '::1'],
    );
    expect(custom.bootstrapIps, ['::1', '127.0.0.1']);
    expect(
      DirectDnsProvider.custom('https://dns.example').url,
      'https://dns.example/dns-query',
    );
    expect(
      DirectDnsProvider.values.map((p) => p.name),
      containsAll(['dnspod', 'dns360', 'adguard']),
    );
    for (final bad in [
      'http://dns.example/query',
      'https://user:secret@dns.example/query',
      'https://host:99999/query',
      'https://dns.example/dns-query?dns=x',
      'https://host/#secret',
    ]) {
      expect(() => DirectDnsProvider.custom(bad), throwsFormatException);
    }
    expect(
      () => DirectDnsProvider.custom(
        'https://dns.example',
        bootstrapIps: ['not-an-ip'],
      ),
      throwsFormatException,
    );
    final settings = AppSettings(
      autoRoute: true,
      sourceDirectEnabled: true,
      directSourceUrls: ['a'],
      directDns: custom,
    );
    final restored = AppSettings.fromJson(
      jsonDecode(jsonEncode(settings.toJson())),
    );
    expect(restored.savedCustomDns, custom);
    expect(restored.sourceNetwork('a', null), (
      proxy: automaticProxySetting,
      ehViewerDirect: false,
      directDns: custom,
    ));
    expect(restored.sourceNetwork('b', null), (
      proxy: automaticProxySetting,
      ehViewerDirect: false,
      directDns: null,
    ));
    expect(restored.sourceNetwork('a', 'http://account:9000'), (
      proxy: 'http://account:9000',
      ehViewerDirect: false,
      directDns: null,
    ));
    final inactive = AppSettings.fromJson(
      jsonDecode(
        jsonEncode(
          AppSettings(
            savedCustomDns: custom,
            directDns: DirectDnsProvider.google,
            autoRoute: true,
            sourceDirectEnabled: true,
            directSourceUrls: ['a'],
            globalProxy: 'http://manual:9000',
          ).toJson(),
        ),
      ),
    );
    expect(inactive.savedCustomDns, custom);
    expect(inactive.sourceNetwork('a', null), (
      proxy: 'http://manual:9000',
      ehViewerDirect: false,
      directDns: null,
    ));
    expect(
      AppSettings.fromJson({
        'http': {'source_direct_enabled': true, 'direct_dns': 'custom'},
      }).sourceDirectEnabled,
      isFalse,
    );
    expect(
      AppSettings.fromJson({
        'http': {'direct_dns': 'cloudflare'},
      }).directDns,
      DirectDnsProvider.cloudflare,
    );
  });

  test('a late TLS handshake cannot block another bootstrap address; the custom path and token are preserved', () async {
    final dir = await Directory.systemTemp.createTemp('eh2pdf-resolver-test');
    addTearDown(() => dir.delete(recursive: true));
    final cert = '${dir.path}/cert', key = '${dir.path}/key';
    final openssl = await Process.run('openssl', [
      'req',
      '-x509',
      '-nodes',
      '-newkey',
      'rsa:2048',
      '-days',
      '1',
      '-subj',
      '/CN=resolver.invalid',
      '-addext',
      'subjectAltName=DNS:resolver.invalid,DNS:localhost',
      '-keyout',
      key,
      '-out',
      cert,
    ]);
    expect(openssl.exitCode, 0);
    final context = SecurityContext()
      ..useCertificateChain(cert)
      ..usePrivateKey(key);
    final trust = SecurityContext()..setTrustedCertificates(cert);
    final good = await HttpServer.bindSecure(
      InternetAddress.loopbackIPv4,
      0,
      context,
    );
    addTearDown(() => good.close(force: true));
    final slow = await ServerSocket.bind('127.0.0.2', good.port);
    final stalled = <Socket>[];
    slow.listen((socket) {
      stalled.add(socket);
      socket.listen((_) {}, onError: (_) {});
    });
    addTearDown(() async {
      for (final socket in stalled) {
        socket.destroy();
      }
      await slow.close();
    });
    final seen = <(String, String, List<String>, int)>[];
    final originRequests = <(String, String?, String)>[];
    good.listen((request) async {
      final uri = request.uri;
      if (uri.path != '/private/lookup') {
        originRequests.add((
          request.method,
          request.headers.value('authorization'),
          await utf8.decodeStream(request),
        ));
        request.response.write('ok');
        await request.response.close();
        return;
      }
      final q = base64Url.decode(
        base64Url.normalize(uri.queryParameters['dns']!),
      );
      final type = q[q.length - 3];
      seen.add((
        uri.path,
        uri.queryParameters['key']!,
        uri.queryParametersAll['repeat']!,
        type,
      ));
      final packet = [...q]
        ..[2] = 0x81
        ..[3] = type == 65 ? 0x84 : 0x80;
      if (type == 1) {
        packet[7] = 1;
        packet.addAll([192, 12, 0, 1, 0, 1, 0, 0, 0, 30, 0, 4, 192, 0, 2, 8]);
      }
      request.response.headers.contentType = ContentType(
        'application',
        'dns-message',
      );
      request.response.add(packet);
      await request.response.close();
    });
    SourceDnsResolver make(
      String host,
      List<String> ips, {
      SecurityContext? ctx,
    }) => SourceDnsResolver(
      DirectDnsProvider.custom(
        'https://$host:${good.port}/private/lookup?key=secret-fixture&repeat=1&repeat=2',
        bootstrapIps: ips,
      ),
      bootstrapContext: ctx,
    );
    final resolver = make('resolver.invalid', [
      '127.0.0.2',
      '127.0.0.1',
    ], ctx: trust);
    addTearDown(resolver.close);
    final origin = Uri.https('example.com', '/');
    final watch = Stopwatch()..start();
    expect(
      (await resolver.resolve(origin)).addresses.single.address,
      '192.0.2.8',
    );
    expect(watch.elapsed, lessThan(const Duration(seconds: 3)));
    expect(stalled, isNotEmpty);
    expect(seen.map((e) => e.$4), containsAll([65, 1, 28]));
    expect(
      seen.every(
        (e) =>
            e.$1 == '/private/lookup' &&
            e.$2 == 'secret-fixture' &&
            e.$3.join(',') == '1,2',
      ),
      isTrue,
    );
    final byHost = make('localhost', [], ctx: trust);
    addTearDown(byHost.close);
    await byHost.checkAvailability();
    final wrong = make('wrong.invalid', ['127.0.0.1'], ctx: trust);
    addTearDown(wrong.close);
    await expectLater(
      wrong.checkAvailability(),
      throwsA(
        predicate(
          (e) =>
              e is HttpException &&
              e.message.contains('TLS') &&
              !e.toString().contains('secret-fixture'),
        ),
      ),
    );
    // A reachable origin does not override the selected source's route.
    // Toggling whether the VPN covers this UID takes effect on the same Wi-Fi.
    final enhanced = _Enhanced();
    SystemNetworkRoute route = (network: 'wifi', vpn: false, proxy: null);
    var probes = 0;
    final auto = AdaptiveSourceAdapter(
      null,
      enhanced: enhanced,
      lookup: (_) async => route,
      probe: (_, proxy) async {
        expect(proxy, isNotNull);
        probes++;
        return false;
      },
    );
    addTearDown(() => auto.close(force: true));
    await HttpOverrides.runWithHttpOverrides(() async {
      Future<String> submit() async {
        final response = await auto.fetch(
          RequestOptions(
            method: 'POST',
            path: 'https://resolver.invalid/login',
            headers: {'Authorization': 'Bearer fixture'},
          ),
          Stream.value(utf8.encode('once')),
          null,
        );
        return utf8.decodeStream(response.stream);
      }
      expect(await submit(), 'enhanced'); // VPN covers only other apps
      expect(probes, 0);
      route = (network: 'wifi', vpn: true, proxy: null);
      expect(await submit(), 'ok');
      route = (network: 'wifi', vpn: true, proxy: 'http://127.0.0.1:1');
      expect(await submit(), 'ok'); // proxy unusable, app still uses the VPN
      route = (network: 'wifi', vpn: false, proxy: 'http://127.0.0.1:1');
      expect(await submit(), 'enhanced');
      route = (network: 'wifi', vpn: false, proxy: null);
      expect(await submit(), 'enhanced');
    }, _LocalTls(good.port, trust));
    expect(probes, 2);
    expect(originRequests, List.filled(2, ('POST', 'Bearer fixture', 'once')));
    expect(enhanced.requests, List.filled(3, ('POST', 'once')));
  }, skip: Platform.isWindows ? 'requires OpenSSL and loopback aliases' : false);

  test(
    'automatic routing uses the current system proxy and honors its removal',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final proxied = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => proxied.close(force: true));
      for (final s in [server, proxied]) {
        s.listen((r) async {
          r.response.write(identical(s, server) ? 'local' : 'via proxy');
          await r.response.close();
        });
      }
      var useProxy = true;
      final adapter = AdaptiveSourceAdapter(
        null,
        lookup: (origin) async => (
          network: useProxy ? 'wifi' : 'cell',
          vpn: false,
          proxy: useProxy ? 'http://127.0.0.1:${proxied.port}' : null,
        ),
      );
      addTearDown(() => adapter.close(force: true));
      final options = RequestOptions(path: 'http://127.0.0.1:${server.port}/');
      expect(
        await utf8.decodeStream(
          (await adapter.fetch(options, null, null)).stream,
        ),
        'via proxy',
      );
      useProxy = false;
      expect(
        await utf8.decodeStream(
          (await adapter.fetch(options, null, null)).stream,
        ),
        'local',
      );
    },
  );

  test(
    'concurrent requests share the proxy check and a cancelled login never reaches the fallback',
    () async {
      final started = Completer<void>();
      final result = Completer<bool>();
      final cancelLogin = Completer<void>();
      final enhanced = _Enhanced();
      var probes = 0;
      final adapter = AdaptiveSourceAdapter(
        null,
        enhanced: enhanced,
        lookup: (_) async =>
            (network: 'wifi', vpn: false, proxy: 'http://proxy.test'),
        probe: (_, _) {
          probes++;
          if (!started.isCompleted) started.complete();
          return result.future;
        },
      );
      addTearDown(() => adapter.close(force: true));
      final login = expectLater(
        adapter.fetch(
          RequestOptions(method: 'POST', path: 'https://books.example/login'),
          Stream.value(utf8.encode('single-use')),
          cancelLogin.future,
        ),
        throwsA(isA<HttpException>()),
      );
      await started.future;
      final search = adapter.fetch(
        RequestOptions(path: 'https://books.example/search'),
        null,
        null,
      );
      cancelLogin.complete();
      result.complete(false);
      await login;
      expect(await utf8.decodeStream((await search).stream), 'enhanced');
      expect(probes, 1);
      expect(enhanced.requests, [('GET', '')]);
    },
  );

  test(
    'a proxy that vanishes before connecting delivers a login body only to the selected source route',
    () async {
      final closed = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = closed.port;
      await closed.close();
      final enhanced = _Enhanced();
      var checks = 0;
      final adapter = AdaptiveSourceAdapter(
        null,
        enhanced: enhanced,
        lookup: (_) async => (network: 'wifi', vpn: false, proxy: 'http://127.0.0.1:$port'),
        probe: (_, _) async {
          checks++;
          return true;
        },
      );
      addTearDown(() => adapter.close(force: true));
      RequestOptions request(String method) => RequestOptions(
        method: method,
        path: 'https://exhentai.org/',
        connectTimeout: const Duration(seconds: 1),
      );
      final login = await adapter.fetch(
        request('POST'),
        Stream.value(utf8.encode('once')),
        null,
      );
      expect(await utf8.decodeStream(login.stream), 'enhanced');
      for (final method in ['GET', 'HEAD']) {
        final reply = await adapter.fetch(request(method), null, null);
        expect(await utf8.decodeStream(reply.stream), 'enhanced');
      }
      expect(checks, 1);
      expect(enhanced.requests, [('POST', 'once'), ('GET', ''), ('HEAD', '')]);
    },
  );

  test(
    'a SOCKS proxy that stops accepting connections cannot consume a login body',
    () async {
      final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(proxy.close);
      proxy.listen((socket) async {
        await socket.first;
        socket.add([5, 255]); // no authentication method accepted
        await socket.close();
      });
      final enhanced = _Enhanced();
      final adapter = AdaptiveSourceAdapter(
        null,
        enhanced: enhanced,
        lookup: (_) async => (
          network: 'wifi',
          vpn: false,
          proxy: 'socks5h://127.0.0.1:${proxy.port}',
        ),
        probe: (_, _) async => true,
      );
      addTearDown(() => adapter.close(force: true));
      final r = await adapter.fetch(
        RequestOptions(method: 'POST', path: 'https://books.example/login'),
        Stream.value(utf8.encode('once')),
        null,
      );
      expect(await utf8.decodeStream(r.stream), 'enhanced');
      expect(enhanced.requests, [('POST', 'once')]);
    },
  );

  test(
    'route decisions are scoped to the network and never replay login data',
    () async {
      var network = 'wifi', reachable = false, checks = 0;
      final enhanced = _Enhanced();
      final adapter = AdaptiveSourceAdapter(
        null,
        enhanced: enhanced,
        lookup: (origin) async =>
            (network: network, vpn: false, proxy: 'http://127.0.0.1:1'),
        probe: (origin, proxy) async {
          checks++;
          return reachable;
        },
      );
      addTearDown(() => adapter.close(force: true));
      final post = RequestOptions(
        method: 'POST',
        path: 'https://example.com/login?private=1',
        connectTimeout: const Duration(seconds: 1),
      );
      for (var i = 0; i < 2; i++) {
        final r = await adapter.fetch(
          post,
          Stream.value(utf8.encode('private')),
          null,
        );
        expect(await utf8.decodeStream(r.stream), 'enhanced');
      }
      expect(checks, 1);
      network = 'cell';
      reachable = true;
      final r = await adapter.fetch(
        post,
        Stream.value(utf8.encode('private')),
        null,
      );
      expect(await utf8.decodeStream(r.stream), 'enhanced');
      expect(enhanced.requests, List.filled(3, ('POST', 'private')));
      expect(checks, 2);
    },
  );
}
