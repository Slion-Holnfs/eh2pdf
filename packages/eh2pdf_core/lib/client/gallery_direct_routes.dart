part of 'source_dns.dart';

/// Some public resolvers return unrelated addresses for these gallery hosts.
/// Check the selected resolver first. Only a DNS name crosses to a backup;
/// no HTTP request is made until the caller has a usable route.
class GalleryDirectRoutes {
  GalleryDirectRoutes(
    this.primary,
    this.lookup, {
    this.connect = directTls,
    this.hedge = const Duration(milliseconds: 700),
    this.primaryGrace = const Duration(seconds: 2),
  });

  static const _regional = [
    DirectDnsProvider.alidns,
    DirectDnsProvider.dnspod,
    DirectDnsProvider.dns360,
  ];

  // DNS-independent bootstrap for these exact public origins. Keep EX on
  // its published CDN endpoints, which differ from the legacy EX origin
  // pool. Every bootstrap goes through the same hostname-verified TLS probe.
  static final _bootstrapRoutes = <String, DirectRoute>{
    for (final entry in {
      for (final host in [
        'e-hentai.org',
        'forums.e-hentai.org',
        'api.e-hentai.org',
      ])
        host: ehHostIps[host]!,
      'exhentai.org': [
        '104.21.56.202',
        '2606:4700:3034::6815:38ca',
        '172.67.187.219',
        '2606:4700:3035::ac43:bbdb',
      ],
      's.exhentai.org': [
        '178.175.129.254',
        '178.175.128.254',
        '178.175.132.22',
      ],
      'ehgt.org': ['185.132.132.79', '62.112.8.152', '185.132.132.76'],
    }.entries)
      entry.key: (
        addresses: List<InternetAddress>.unmodifiable(
          entry.value.map(InternetAddress.new),
        ),
        ech: null,
      ),
  };

  static bool applies(
    DirectDnsProvider provider,
    Uri uri, {
    bool automatic = false,
  }) =>
      uri.isScheme('https') &&
      uri.port == 443 &&
      (automatic || _regional.contains(provider)) &&
      _bootstrapRoutes.containsKey(uri.host);

  final DirectDnsProvider primary;
  final Future<DirectRoute> Function(DirectDnsProvider, Uri) lookup;
  final Future<ConnectionTask<Socket>> Function(Uri, Iterable<InternetAddress>)
  connect;
  final Duration hedge, primaryGrace;
  final _pending = <String, Future<DirectRoute>>{};
  final _last =
      <
        String,
        ({DirectDnsProvider? provider, DirectRoute route, DateTime until})
      >{};
  final _cancel = <void Function()>{};
  bool _closed = false;

  Future<DirectRoute> resolve(Uri uri, {bool automatic = false}) {
    final origin = Uri.parse(uri.origin);
    if (_closed) throw const HttpException('DNS client closed');
    if (!applies(primary, origin, automatic: automatic))
      return lookup(primary, origin);
    return _pending.putIfAbsent(
      origin.origin,
      () => _choose(origin).whenComplete(() {
        _pending.remove(origin.origin);
      }),
    );
  }

  Future<DirectRoute> _choose(Uri origin) async {
    final previous = _last[origin.origin];
    final fresh = previous != null && DateTime.now().isBefore(previous.until);
    final candidates = <DirectDnsProvider?>{
      if (fresh) previous.provider,
      primary,
      DirectDnsProvider.cloudflare,
      DirectDnsProvider.controlD,
      null, // Built-in addresses, after the encrypted resolver candidates.
    }.iterator;
    final winner = Completer<DirectRoute>();
    final handshakes = <ConnectionTask<Socket>>{};
    Timer? next;
    var running = 0;
    Object lastError = const SocketException('No verified gallery address');

    void launch() {
      next?.cancel();
      if (winner.isCompleted) return;
      if (!candidates.moveNext()) {
        if (running == 0) winner.completeError(lastError);
        return;
      }
      final candidate = candidates.current;
      running++;
      // Give a user-selected endpoint the first opportunity to answer. A
      // connection error starts the next candidate immediately.
      next = Timer(
        candidate == primary && !_regional.contains(primary)
            ? primaryGrace
            : hedge,
        launch,
      );
      Future<void> attempt() async {
        try {
          final route = candidate == null
              ? _bootstrapRoutes[origin.host]!
              : await lookup(candidate, origin);
          if (winner.isCompleted) return;
          final addresses = route.addresses
              .where(isPublicNetworkAddress)
              .toList();
          if (addresses.isEmpty)
            throw const SocketException(
              'DNS returned no public gallery address',
            );
          final usable = (
            addresses: List<InternetAddress>.unmodifiable(addresses),
            ech: route.ech,
          );
          // ECH is authenticated by the ECH transport during the actual request.
          // For plain TLS, authenticate the origin before handing over cookies.
          if (route.ech == null &&
              !(fresh &&
                  previous.provider == candidate &&
                  previous.route == route)) {
            final task = await connect(origin, addresses);
            handshakes.add(task);
            if (winner.isCompleted) task.cancel();
            try {
              (await task.socket).destroy();
            } finally {
              handshakes.remove(task);
            }
          }
          if (winner.isCompleted) return;
          _last[origin.origin] = (
            provider: candidate,
            route: route,
            until: fresh && previous.provider == candidate
                ? previous.until
                : DateTime.now().add(
                    candidate == null
                        ? const Duration(seconds: 20)
                        : const Duration(minutes: 2),
                  ),
          );
          if (candidate != primary &&
              (!fresh || previous.provider != candidate)) {
            Diagnostics.log(
              'info',
              'network/direct',
              '${origin.host} · ${primary.name} → ${candidate?.name ?? 'built-in hosts'}',
            );
          }
          winner.complete(usable);
        } catch (error) {
          lastError = error;
        } finally {
          running--;
        }
        if (!winner.isCompleted) launch();
      }

      unawaited(attempt());
    }

    void cancel() {
      if (!winner.isCompleted)
        winner.completeError(const HttpException('DNS client closed'));
    }

    _cancel.add(cancel);
    try {
      launch();
      return await winner.future;
    } finally {
      next?.cancel();
      _cancel.remove(cancel);
      for (final task in handshakes) {
        task.cancel();
      }
    }
  }

  void close() {
    _closed = true;
    for (final cancel in _cancel) {
      cancel();
    }
    _last.clear();
  }
}
