import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import '../diagnostics.dart';
import '../models.dart';
import 'ehviewer_route.dart';
import 'source_direct.dart';
import 'source_dns.dart';
import 'source_redirects.dart';
import 'source_transport.dart';

/// The network used by this application and the system proxy for one origin.
typedef SystemNetworkRoute = ({String network, String? proxy, bool vpn});
typedef SystemRouteLookup = Future<SystemNetworkRoute> Function(Uri origin);

class SystemRoutes {
  // Flutter installs its native per-origin resolver in the main and worker
  // isolates. Standalone Dart processes use their proxy environment.
  static SendPort? broker;

  static Future<SystemNetworkRoute> lookup(Uri origin) async {
    final root = broker;
    if (root == null) {
      return (
        network: 'environment',
        proxy: environmentProxy(origin),
        vpn: false,
      );
    }
    final reply = ReceivePort();
    try {
      root.send([reply.sendPort, origin.origin]);
      return await reply.first.timeout(const Duration(seconds: 5))
          as SystemNetworkRoute;
    } finally {
      reply.close();
    }
  }

  static String? environmentProxy(
    Uri origin, [
    Map<String, String>? environment,
  ]) {
    final env = environment ?? Platform.environment;
    String? get(String key) => env[key] ?? env[key.toUpperCase()];
    final value = get('${origin.scheme}_proxy') ?? get('all_proxy');
    if (value == null || value.trim().isEmpty) return null;
    final host = origin.host.toLowerCase();
    for (var token in (get('no_proxy') ?? '').toLowerCase().split(',')) {
      token = token.trim();
      if (token == '*') return null;
      if (token.isEmpty) continue;
      token = token.replaceFirst(RegExp(r'^\*?\.'), '');
      if (token == host) return null;
      final authority = Uri.tryParse('proxy://$token');
      if (authority == null || authority.host.isEmpty) continue;
      if (authority.hasPort && authority.port != origin.port) continue;
      if (host == authority.host || host.endsWith('.${authority.host}')) {
        return null;
      }
    }
    final input = value.trim();
    final proxy = Uri.tryParse(input.contains('://') ? input : 'http://$input');
    return proxy != null &&
            proxy.host.isNotEmpty &&
            const {'http', 'https', 'socks5', 'socks5h'}.contains(proxy.scheme)
        ? proxy.toString()
        : null;
  }
}

/// Optional route selection for callers which otherwise use their existing IO
/// client (including source-specific TLS and proxy configuration).
HttpClientAdapter? sourceRouteAdapter(
  String? proxy,
  DirectDnsProvider? dns, {
  bool picacg = false,
  bool ehViewerDirect = false,
}) {
  final automatic = proxy == automaticProxySetting;
  final direct = dns == null
      ? null
      : SourceDirectAdapter(dns, automatic: automatic);
  final viewer =
      ehViewerDirect &&
          (proxy == null || proxy.isEmpty || proxy == 'direct' || automatic)
      ? EhViewerAdapter(
          direct ??
              IOHttpClientAdapter(
                createHttpClient: () =>
                    HttpClient()..findProxy = (_) => 'DIRECT',
              ),
          doh: direct,
        )
      : null;
  if (automatic) {
    return AdaptiveSourceAdapter(
      dns,
      picacg: picacg,
      enhanced: direct,
      gallery: viewer,
    );
  }
  return viewer ?? direct;
}

class AdaptiveSourceAdapter implements HttpClientAdapter {
  AdaptiveSourceAdapter(
    DirectDnsProvider? dns, {
    this.picacg = false,
    this.gallery,
    SystemRouteLookup? lookup,
    HttpClientAdapter? enhanced,
    Future<bool> Function(Uri, String?)? probe,
  }) : _enhanced =
           enhanced ??
           (dns == null ? null : SourceDirectAdapter(dns, automatic: true)),
       _lookup = lookup ?? SystemRoutes.lookup,
       _probeOverride = probe;

  final bool picacg;
  final EhViewerAdapter? gallery;
  final HttpClientAdapter? _enhanced;
  final SystemRouteLookup _lookup;
  final Future<bool> Function(Uri, String?)? _probeOverride;
  final _io = <SystemNetworkRoute, IOHttpClientAdapter>{};
  final _checks =
      <
        (String, SystemNetworkRoute),
        ({Future<bool> usable, DateTime expires})
      >{};
  final _probing = <HttpClient>{};
  bool _closed = false;

  // Covers and page downloads can create short-lived adapters. Report a route
  // change once per origin, without recording proxy credentials or URL paths.
  static final _lastRoute = <String, (String, String)>{};
  static void _recordRoute(Uri origin, String network, String mode) {
    final key = origin.origin;
    final route = (network, mode);
    if (_lastRoute[key] == route) return;
    if (_lastRoute.length >= 96) _lastRoute.remove(_lastRoute.keys.first);
    _lastRoute[key] = route;
    Diagnostics.log('info', 'network/auto', '${origin.host} · $mode');
  }

  HttpClient _client(String? proxy) {
    final client = HttpClient();
    configureSourceTransport(
      client,
      proxy ?? 'direct',
      picacg: picacg,
      systemProxy: true,
    );
    return client;
  }

  Future<bool> _probe(Uri origin, String? proxy) async {
    final override = _probeOverride;
    if (override != null) return override(origin, proxy);
    final client = _client(proxy)
      ..connectionTimeout = const Duration(seconds: 4);
    _probing.add(client);
    try {
      // openUrl establishes the connection including CONNECT/TLS. Abort
      // before writing any HTTP headers, source cookies or request body.
      final request = await client
          .openUrl('HEAD', origin)
          .timeout(const Duration(seconds: 4));
      request.done.ignore();
      request.abort();
      return true;
    } catch (_) {
      return false;
    } finally {
      _probing.remove(client);
      client.close(force: true);
    }
  }

  Future<bool> _proxyReachable(Uri origin, SystemNetworkRoute route) {
    final key = (origin.origin, route);
    final now = DateTime.now();
    final hit = _checks[key];
    if (hit != null && now.isBefore(hit.expires)) return hit.usable;
    if (_checks.length >= 64) _checks.remove(_checks.keys.first);
    final probe = _probe(origin, route.proxy);
    _checks[key] = (
      usable: probe,
      expires: now.add(const Duration(seconds: 30)),
    );
    return probe;
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancelFuture,
  ) => followSourceRedirects(options, stream, cancelFuture, _send);

  Future<ResponseBody> _send(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    final uri = options.uri;
    final origin = Uri.parse(uri.origin);
    var cancelled = false;
    void check() {
      if (_closed || cancelled) {
        throw const HttpException('Connection cancelled');
      }
    }

    cancel?.then((_) {
      cancelled = true;
    });
    check();
    late SystemNetworkRoute route;
    try {
      route = await _lookup(origin);
    } on Exception {
      route = (
        network: 'environment',
        vpn: false,
        proxy: SystemRoutes.environmentProxy(origin),
      );
    }
    check();
    // The platform reports the network used by this app and the proxy for
    // this origin. A VPN that only covers another app is not a route here.
    final viewer = isEhViewerOrigin(uri) ? gallery : null;
    final special = viewer ?? (isDirectSourceHost(uri) ? _enhanced : null);
    if (special == null) return _official(route, options, stream, cancel);

    Future<ResponseBody> withoutProxy() {
      check();
      if (route.vpn) {
        return _official(
          (network: route.network, vpn: true, proxy: null),
          options,
          stream,
          cancel,
        );
      }
      _recordRoute(origin, route.network, viewer == null ? 'DoH' : 'EhViewer');
      return special.fetch(options, stream, cancel);
    }

    if (route.proxy == null || !await _proxyReachable(origin, route)) {
      return withoutProxy();
    }
    check();
    try {
      return await _official(route, options, stream, cancel);
    } catch (error) {
      // IOHttpClientAdapter reports SocketException from openUrl and its
      // connect timeout before setting headers or subscribing to the body.
      // An EOF while waiting for the response can also be a connectionError.
      final tunnelDenied =
          error is HttpException &&
          error.message.startsWith('Proxy failed to establish tunnel ');
      final failedBeforeRequest =
          tunnelDenied ||
          (error is DioException &&
              (error.type == DioExceptionType.connectionTimeout ||
                  (error.type == DioExceptionType.connectionError &&
                      error.error is SocketException)));
      final canRetryRead =
          stream == null &&
          const {'GET', 'HEAD'}.contains(options.method.toUpperCase()) &&
          (error is HandshakeException ||
              (error is DioException &&
                  error.type == DioExceptionType.connectionError));
      if (!failedBeforeRequest && !canRetryRead) rethrow;
      _checks[(origin.origin, route)] = (
        usable: Future.value(false),
        expires: DateTime.now().add(const Duration(seconds: 30)),
      );
      return withoutProxy();
    }
  }

  Future<ResponseBody> _official(
    SystemNetworkRoute route,
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) {
    if (!_io.containsKey(route) && _io.length >= 8) {
      _io.remove(_io.keys.first)?.close(force: false);
    }
    final adapter = _io.putIfAbsent(
      route,
      () => IOHttpClientAdapter(createHttpClient: () => _client(route.proxy)),
    );
    _recordRoute(
      options.uri,
      route.network,
      route.proxy != null
          ? 'system proxy'
          : (route.vpn ? 'system VPN' : 'system network'),
    );
    return adapter.fetch(options, stream, cancel);
  }

  @override
  void close({bool force = false}) {
    if (_closed) return;
    _closed = true;
    gallery?.close(force: force);
    if (!identical(gallery?.doh, _enhanced)) _enhanced?.close(force: force);
    for (final client in _probing) {
      client.close(force: true);
    }
    for (final adapter in _io.values) {
      adapter.close(force: force);
    }
    _checks.clear();
    _io.clear();
  }
}
