import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../models.dart';
import 'direct_dns_wire.dart';

typedef DirectRoute = ({List<InternetAddress> addresses, String? ech});
typedef DirectDnsQuery =
    Future<DirectDnsAnswer> Function(String host, int type);

bool isDirectSourceHost(Uri uri) {
  final host = uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), '');
  return uri.isScheme('https') &&
      host.contains('.') &&
      InternetAddress.tryParse(host) == null &&
      !const [
        '.local',
        '.localhost',
        '.internal',
        '.lan',
        '.home.arpa',
      ].any(host.endsWith);
}

({String host, List<String> ips}) _provider(DirectDnsProvider provider) =>
    switch (provider) {
      DirectDnsProvider.alidns => (
        host: 'dns.alidns.com',
        ips: ['223.5.5.5', '2400:3200::1', '223.6.6.6'],
      ),
      DirectDnsProvider.cloudflare => (
        host: 'cloudflare-dns.com',
        ips: ['1.1.1.1', '2606:4700:4700::1111', '1.0.0.1'],
      ),
      DirectDnsProvider.google => (
        host: 'dns.google',
        ips: ['8.8.8.8', '2001:4860:4860::8888', '8.8.4.4'],
      ),
    };

/// Connect to an address, but authenticate the original URI hostname on every
/// attempt. No application bytes are written until the TLS handshake succeeds.
Future<ConnectionTask<Socket>> directTls(
  Uri uri,
  Iterable<InternetAddress> addresses, {
  SecurityContext? context,
}) async {
  ConnectionTask<Socket>? dial;
  Socket? raw;
  bool cancelled = false;
  void check() {
    if (cancelled) throw const SocketException('Connection cancelled');
  }

  void cancelAttempt() {
    dial?.cancel();
    raw?.destroy();
  }

  Future<Socket> connect() async {
    check();
    Object last = const SocketException('No destination addresses');
    for (final ip in addresses) {
      check();
      try {
        dial = await Socket.startConnect(ip, uri.port);
        if (cancelled) dial!.cancel();
        raw = await dial!.socket.timeout(const Duration(seconds: 3));
        check();
        final secure = await SecureSocket.secure(
          raw!,
          host: uri.host,
          context: context,
          supportedProtocols: ['http/1.1'],
        ).timeout(const Duration(seconds: 4));
        if (cancelled) {
          secure.destroy();
          check();
        }
        return secure;
      } catch (error) {
        cancelAttempt();
        dial = null;
        raw = null;
        check();
        if (error is! SocketException &&
            error is! TlsException &&
            error is! TimeoutException)
          rethrow;
        last = error;
      }
    }
    throw last;
  }

  return ConnectionTask.fromSocket(connect(), () {
    cancelled = true;
    cancelAttempt();
  });
}

class SourceDnsResolver {
  SourceDnsResolver(
    DirectDnsProvider provider, {
    DirectDnsQuery? query,
    SecurityContext? bootstrapContext,
  }) : _queryOverride = query,
       _endpoint = _provider(provider) {
    _client = HttpClient(context: bootstrapContext)
      ..findProxy = ((_) => 'DIRECT')
      ..idleTimeout = const Duration(seconds: 5)
      ..connectionTimeout = const Duration(seconds: 8)
      ..connectionFactory = (uri, proxyHost, proxyPort) => directTls(
        uri,
        _endpoint.ips.map(InternetAddress.new),
        context: bootstrapContext,
      );
  }

  final DirectDnsQuery? _queryOverride;
  final ({String host, List<String> ips}) _endpoint;
  late final HttpClient _client;
  final _cache =
      LinkedHashMap<(String, bool), ({DirectRoute route, DateTime expires})>();
  final _pending = <(String, bool), Future<DirectRoute>>{};
  bool _closed = false;

  void close() {
    _closed = true;
    _client.close(force: true);
    _cache.clear();
  }

  Future<DirectDnsAnswer> _query(String host, int type) async {
    if (_closed) throw const HttpException('DNS client closed');
    if (_queryOverride != null) return _queryOverride(host, type);
    // RFC 8484 §4.1 uses the HTTP exchange to match responses. A stable ID
    // lets HTTPS caches share otherwise identical wire-format questions.
    const id = 0;
    final bytes = directDnsQuestion(host, type, id);
    final uri = Uri.https(_endpoint.host, '/dns-query', {
      'dns': base64Url.encode(bytes).replaceAll('=', ''),
    });
    final req = await _client.getUrl(uri);
    req.followRedirects = false;
    req.headers.set(HttpHeaders.acceptHeader, 'application/dns-message');
    late final HttpClientResponse res;
    try {
      res = await req.close().timeout(const Duration(seconds: 5));
      if (res.statusCode != 200 ||
          res.headers.contentType?.mimeType != 'application/dns-message') {
        throw HttpException('Unexpected DNS response (HTTP ${res.statusCode})');
      }
      final data = BytesBuilder(copy: false);
      await for (final chunk in res.timeout(const Duration(seconds: 5))) {
        if (data.length + chunk.length > 65535)
          throw const FormatException('Oversized DNS reply');
        data.add(chunk);
      }
      final answer = parseDirectDns(data.takeBytes(), host, type, id);
      final age = int.tryParse(res.headers.value('age') ?? '') ?? 0;
      if (age <= 0) return answer;
      return DirectDnsAnswer(
        answer.addresses,
        max(0, answer.ttl - age),
        alias: answer.alias,
        ech: answer.ech,
        target: answer.target,
      );
    } catch (_) {
      req.abort();
      rethrow;
    }
  }

  Future<DirectDnsAnswer> _lookup(String host, int type) async {
    final visited = <String>{};
    int ttl = 300;
    while (visited.add(host) && visited.length <= 8) {
      final answer = await _query(host, type);
      ttl = min(ttl, answer.ttl);
      final alias = answer.alias;
      if (alias == null)
        return DirectDnsAnswer(
          answer.addresses,
          ttl,
          ech: answer.ech,
          target: answer.target,
        );
      host = alias;
    }
    throw const FormatException('DNS alias loop');
  }

  Future<DirectRoute> resolve(Uri uri) {
    if (_closed) throw const HttpException('DNS client closed');
    final key = (
      uri.host.toLowerCase().replaceFirst(RegExp(r'\.$'), ''),
      uri.port == 443,
    );
    final cached = _cache[key];
    if (cached != null && DateTime.now().isBefore(cached.expires))
      return Future.value(cached.route);
    return _pending.putIfAbsent(
      key,
      () => _resolve(key).whenComplete(() {
        _pending.remove(key);
      }),
    );
  }

  Future<DirectRoute> _resolve((String, bool) key) async {
    final host = key.$1;
    final binding = key.$2 ? await _lookup(host, 65) : DirectDnsAnswer([], 300);
    final destination = binding.target ?? host;
    int ttl = binding.ttl;
    final addresses = [...binding.addresses];
    if (addresses.isEmpty) {
      // A single unavailable address family should not prevent the other one
      // from being used. If neither succeeds preserve the resolver error.
      Object? failure;
      Future<DirectDnsAnswer> family(int type) async {
        try {
          return await _lookup(destination, type);
        } catch (e) {
          failure = e;
          return DirectDnsAnswer([], 0);
        }
      }

      final results = await Future.wait([family(1), family(28)]);
      for (final answer in results.where((a) => a.addresses.isNotEmpty)) {
        addresses.addAll(answer.addresses);
        ttl = min(ttl, answer.ttl);
      }
      if (addresses.isEmpty && failure != null) throw failure!;
    }
    if (addresses.isEmpty) throw SocketException('No DNS addresses for $host');
    final v4 = addresses
        .where((a) => a.type == InternetAddressType.IPv4)
        .toSet()
        .toList();
    final v6 = addresses
        .where((a) => a.type == InternetAddressType.IPv6)
        .toSet()
        .toList();
    final ordered = <InternetAddress>[
      for (int i = 0; i < max(v4.length, v6.length) && i < 4; i++) ...[
        if (i < v4.length) v4[i],
        if (i < v6.length) v6[i],
      ],
    ];
    final route = (
      addresses: List<InternetAddress>.unmodifiable(ordered),
      ech: binding.ech,
    );
    if (ttl > 0 && !_closed) {
      _cache.remove(key);
      if (_cache.length >= 192) _cache.remove(_cache.keys.first);
      _cache[key] = (
        route: route,
        expires: DateTime.now().add(Duration(seconds: ttl)),
      );
    }
    return route;
  }
}
