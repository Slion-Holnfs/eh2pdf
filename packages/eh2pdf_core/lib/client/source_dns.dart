import 'dart:async';
import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import '../models.dart';
import '../diagnostics.dart';
import 'direct_dns_wire.dart';
import 'fronting.dart' show ehHostIps;
import 'url_policy.dart' show isPublicNetworkAddress;

part 'gallery_direct_routes.dart';

typedef DirectRoute = ({List<InternetAddress> addresses, String? ech});
typedef DirectDnsQuery = Future<DirectDnsAnswer> Function(
  String host,
  int type,
);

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

/// Stagger complete TLS handshakes. A slow IPv4 route must not hold up IPv6,
/// and a TCP connection alone is not evidence that a route is usable.
Future<ConnectionTask<Socket>> directTls(
  Uri uri,
  Iterable<InternetAddress> addresses, {
  SecurityContext? context,
  bool includeHostname = false,
  Future<Socket> Function(Socket, String)? upgrade,
  Duration timeout = const Duration(seconds: 8),
  String? preferred,
  void Function(String)? onConnected,
}) async {
  final available = <String>{
    if (includeHostname) uri.host,
    ...addresses.map((a) => a.address),
  };
  final candidates = <String>{
    if (preferred != null && available.contains(preferred)) preferred,
    ...available,
  }.iterator;
  final result = Completer<Socket>();
  final active = <void Function()>{};
  Timer? next, deadline;
  void finish() {
    next?.cancel();
    deadline?.cancel();
    for (final stop in active.toList()) {
      stop();
    }
    active.clear();
  }

  void fail(Object error) {
    if (result.isCompleted) return;
    result.completeError(error);
    finish();
  }

  Object last = const SocketException('No destination addresses');
  void start() {
    next?.cancel();
    if (result.isCompleted) return;
    if (!candidates.moveNext()) {
      if (active.isEmpty) fail(last);
      return;
    }
    final target = candidates.current;
    ConnectionTask<Socket>? task;
    Socket? raw;
    var stopped = false;
    void stop() {
      stopped = true;
      task?.cancel();
      raw?.destroy();
    }

    active.add(stop);
    next = Timer(const Duration(milliseconds: 250), start);
    Future<void> connect() async {
      try {
        task = await Socket.startConnect(
          InternetAddress.tryParse(target) ?? target,
          uri.port,
        );
        if (stopped) task!.cancel();
        raw = await task!.socket;
        if (stopped) {
          raw!.destroy();
          return;
        }
        final secure = upgrade == null
            ? await SecureSocket.secure(
                raw!,
                host: uri.host,
                context: context,
                supportedProtocols: ['http/1.1'],
              )
            : await upgrade(raw!, uri.host);
        if (stopped || result.isCompleted) {
          secure.destroy();
          return;
        }
        active.remove(stop);
        onConnected?.call(target);
        result.complete(secure);
        finish();
      } catch (error) {
        active.remove(stop);
        stop();
        if (result.isCompleted) return;
        last = error;
        start();
      }
    }

    unawaited(connect());
  }

  if (timeout > Duration.zero) {
    deadline = Timer(
      timeout,
      () => fail(TimeoutException('TLS connection to ${uri.host} timed out')),
    );
  }
  start();
  return ConnectionTask.fromSocket(
    result.future,
    () => fail(const SocketException('Connection cancelled')),
  );
}

class SourceDnsResolver {
  SourceDnsResolver(
    this._provider, {
    DirectDnsQuery? query,
    SecurityContext? bootstrapContext,
  }) : _queryOverride = query,
       _endpoint = Uri.parse(_provider.url) {
    final ips = _provider.bootstrapIps.map(InternetAddress.new).toList();
    final useHost = ips.isEmpty || !_provider.isCustom;
    _client = HttpClient(context: bootstrapContext)
      ..findProxy = ((_) => 'DIRECT')
      ..idleTimeout = const Duration(seconds: 15)
      ..connectionTimeout = const Duration(seconds: 9)
      ..connectionFactory = (uri, proxyHost, proxyPort) => directTls(
        uri,
        ips,
        context: bootstrapContext,
        includeHostname: useHost,
        preferred: _lastAddress,
        onConnected: (target) => _lastAddress = target,
      );
  }

  final DirectDnsQuery? _queryOverride;
  final DirectDnsProvider _provider;
  final _alternates = <DirectDnsProvider, SourceDnsResolver>{};
  GalleryDirectRoutes? _gallery;
  final Uri _endpoint;
  String get host => _endpoint.host;
  String? _lastAddress;
  late final HttpClient _client;
  final _cache =
      LinkedHashMap<(String, bool), ({DirectRoute route, DateTime expires})>();
  final _pending = <(String, bool), Future<DirectRoute>>{};
  bool _closed = false;

  void close() {
    _closed = true;
    _gallery?.close();
    for (final other in _alternates.values) {
      other.close();
    }
    _alternates.clear();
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
    // Preserve the configured path, port, and original query encoding (some
    // deployments require a signed query or repeated parameters).
    final encoded = base64Url.encode(bytes).replaceAll('=', '');
    final prefix = _endpoint.query.isEmpty ? '' : '${_endpoint.query}&';
    final uri = _endpoint.replace(query: '${prefix}dns=$encoded');
    HttpClientRequest? req;
    var stage = 'connect/TLS';
    try {
      req = await _client.getUrl(uri);
      req.followRedirects = false;
      req.headers.set(HttpHeaders.acceptHeader, 'application/dns-message');
      stage = 'response headers';
      final res = await req.close().timeout(const Duration(seconds: 7));
      if (res.statusCode != 200) {
        throw HttpException('HTTP ${res.statusCode}');
      }
      if (res.headers.contentType?.mimeType != 'application/dns-message') {
        throw const FormatException('Expected application/dns-message');
      }
      stage = 'DNS reply';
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
    } catch (error, stack) {
      req?.abort();
      // Native exceptions can contain the complete request URL. Keep any
      // custom resolver token out of the app log and source-script errors.
      final reason = switch (error) {
        TimeoutException() => 'timeout',
        TlsException() => 'TLS handshake or certificate failure',
        SocketException() => diagnosticSocketError(error),
        FormatException() => error.message,
        HttpException() =>
          error.message.startsWith('HTTP ') &&
                  RegExp(r'^HTTP [0-9]{3}$').hasMatch(error.message)
              ? error.message
              : 'invalid HTTP/DNS response',
        _ => error.runtimeType.toString(),
      };
      final failure = HttpException('DoH ${_endpoint.host} · $stage · $reason');
      Diagnostics.handled(
        'network/dns',
        'DoH RR$type',
        failure,
        stack,
        level: 'warning',
      );
      Error.throwWithStackTrace(failure, stack);
    }
  }

  Future<void> checkAvailability() async {
    final answer = await _lookup('example.com', 1);
    if (answer.addresses.isEmpty) {
      throw HttpException('DoH ${_endpoint.host} returned no A record');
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

  Future<DirectRoute> resolve(Uri uri, {bool automatic = false}) {
    if (_closed) throw const HttpException('DNS client closed');
    if (GalleryDirectRoutes.applies(_provider, uri, automatic: automatic)) {
      final selector = _gallery ??= GalleryDirectRoutes(_provider, (
        provider,
        origin,
      ) {
        final resolver = provider == _provider
            ? this
            : _alternates.putIfAbsent(
                provider,
                () => SourceDnsResolver(provider),
              );
        return resolver._fromProvider(origin);
      });
      return selector.resolve(uri, automatic: automatic);
    }
    return _fromProvider(uri);
  }

  Future<DirectRoute> _fromProvider(Uri uri) {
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

/// Test the selected resolver from the current network without querying a
/// source or reusing previous answers and connections.
Future<Duration> testDirectDns(DirectDnsProvider provider) async {
  final resolver = SourceDnsResolver(provider);
  final elapsed = Stopwatch()..start();
  try {
    await resolver.checkAvailability().timeout(
      const Duration(seconds: 15),
      onTimeout: () => throw TimeoutException(
        'DoH ${Uri.parse(provider.url).host} timed out',
      ),
    );
    return elapsed.elapsed;
  } finally {
    resolver.close();
  }
}
