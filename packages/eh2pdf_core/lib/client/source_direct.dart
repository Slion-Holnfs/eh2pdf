import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:ech_http/ech_http.dart';
import 'package:http/http.dart' as http;

import '../diagnostics.dart';
import '../models.dart';
import 'source_dns.dart';

/// One DNS decision per hop, including zero-TTL records and concurrent requests
/// to the same host. Both TLS implementations consume that exact decision.
final _hop = Object();
typedef _Hop = ({Uri origin, DirectRoute route});

class _EchForHop implements EchResolver {
  const _EchForHop();
  @override
  Future<EchRoute> resolve(Uri uri) async {
    final hop = Zone.current[_hop] as _Hop;
    if (uri.origin != hop.origin.origin || hop.route.ech == null) {
      throw StateError('Missing verified ECH route');
    }
    return EchRoute(
      configList: hop.route.ech!,
      addresses: [for (final ip in hop.route.addresses) ip.address],
    );
  }
}

class SourceDirectAdapter implements HttpClientAdapter {
  SourceDirectAdapter(
    DirectDnsProvider provider, {
    SourceDnsResolver? resolver,
    SecurityContext? context,
  }) : _ownedDns = resolver,
       _dns =
           resolver ??
           _sharedDns.putIfAbsent(provider, () => SourceDnsResolver(provider)) {
    _ordinary = IOHttpClientAdapter(
      createHttpClient: () => HttpClient(context: context)
        ..findProxy = ((_) => 'DIRECT')
        ..connectionFactory = (uri, proxyHost, proxyPort) {
          final hop = Zone.current[_hop] as _Hop?;
          if (hop != null && hop.origin.origin == uri.origin) {
            return directTls(uri, hop.route.addresses, context: context);
          }
          return uri.isScheme('https')
              ? SecureSocket.startConnect(uri.host, uri.port, context: context)
              : Socket.startConnect(uri.host, uri.port);
        },
    );
  }

  // Thumbnail clients are short lived. Reuse DNS answers and in-flight lookups
  // within this isolate; no account credentials or site connections are shared.
  static final _sharedDns = <DirectDnsProvider, SourceDnsResolver>{};
  final SourceDnsResolver _dns;
  final SourceDnsResolver? _ownedDns;
  final _lookups = <Completer<void>>{};

  late final IOHttpClientAdapter _ordinary;
  final _encrypted = <Duration, EchClient>{};
  bool _closed = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    var current = options.copyWith(followRedirects: false);
    var stream = requestStream;
    final redirects = <RedirectRecord>[];
    while (true) {
      if (_closed) throw const HttpException('Connection cancelled');
      final uri = current.uri;
      final route = isDirectSourceHost(uri)
          ? await _resolve(uri, cancelFuture, current.connectTimeout)
          : null;
      if (_closed) throw const HttpException('Connection cancelled');
      final ech = route?.ech != null;
      if (route != null) {
        Diagnostics.log(
          'debug',
          'network/direct',
          '${uri.host} · ${ech ? 'ECH' : 'DoH / TLS'}',
        );
      }
      final result = await runZoned(
        () => ech
            ? _sendEch(current, stream, cancelFuture)
            : _ordinary.fetch(current, stream, cancelFuture),
        zoneValues: {_hop: route == null ? null : (origin: uri, route: route)},
      );
      final location = result.headers['location']?.firstOrNull;
      final get = current.method == 'GET' || current.method == 'HEAD';
      final seeOther = result.statusCode == 303 && current.method == 'POST';
      if (!options.followRedirects ||
          location == null ||
          !(get || seeOther) ||
          !const {301, 302, 303, 307, 308}.contains(result.statusCode)) {
        if (redirects.isNotEmpty) result.redirects = redirects;
        return result;
      }
      await result.stream.listen(null).cancel();
      if (redirects.length >= options.maxRedirects)
        throw const HttpException('Too many redirects');
      final next = uri.resolve(location);
      if (!{'https', 'http'}.contains(next.scheme) ||
          next.userInfo.isNotEmpty ||
          (uri.isScheme('https') && !next.isScheme('https')))
        throw const HttpException('Invalid redirect');
      final headers = {...current.headers};
      headers.removeWhere((name, _) {
        final key = name.toLowerCase();
        return (uri.origin != next.origin &&
                const {
                  'cookie',
                  'authorization',
                  'proxy-authorization',
                  'host',
                }.contains(key)) ||
            (seeOther &&
                const {
                  'content-length',
                  'content-type',
                  'transfer-encoding',
                }.contains(key));
      });
      final method = seeOther ? 'GET' : current.method;
      redirects.add(RedirectRecord(result.statusCode, method, next));
      current = current.copyWith(
        path: next.toString(),
        baseUrl: '',
        queryParameters: {},
        headers: headers,
        method: method,
      );
      stream = null;
    }
  }

  Future<DirectRoute> _resolve(
    Uri uri,
    Future<void>? cancel,
    Duration? timeout,
  ) async {
    final stopped = Completer<void>();
    _lookups.add(stopped);
    // Cancel a waiter without stopping the query for other active clients.
    final weak = WeakReference(stopped);
    cancel?.then((_) {
      final target = weak.target;
      if (target != null && !target.isCompleted) target.complete();
    });
    try {
      final lookup = _dns.resolve(uri);
      final route = await Future.any<DirectRoute?>([
        timeout != null && timeout > Duration.zero
            ? lookup.timeout(timeout)
            : lookup,
        stopped.future.then((_) => null),
      ]);
      if (route == null) throw const HttpException('Connection cancelled');
      return route;
    } finally {
      _lookups.remove(stopped);
    }
  }

  Future<ResponseBody> _sendEch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancel,
  ) async {
    final requested = options.connectTimeout;
    final connectTimeout = requested != null && requested > Duration.zero
        ? requested
        : const Duration(seconds: 20);
    final client = _encrypted.putIfAbsent(
      connectTimeout,
      () => EchClient(
        resolver: const _EchForHop(),
        timeout: const Duration(hours: 12),
        connectTimeout: connectTimeout,
        maxResponseBytes: 8 << 30,
        maxConcurrentRequestsPerHost: 16,
      ),
    );
    final abort = Completer<void>();
    void stop() {
      if (!abort.isCompleted) abort.complete();
    }

    cancel?.then((_) => stop());
    final req = http.AbortableRequest(
      options.method,
      options.uri,
      abortTrigger: abort.future,
    )..followRedirects = false;
    for (final entry in options.headers.entries) {
      if (entry.value != null &&
          !const {
            'host',
            'content-length',
            'transfer-encoding',
          }.contains(entry.key.toLowerCase())) {
        req.headers[entry.key] = entry.value is Iterable
            ? (entry.value as Iterable).join(', ')
            : entry.value.toString();
      }
    }
    if (body != null) {
      final data = BytesBuilder(copy: false);
      await for (final chunk in body) {
        if (data.length + chunk.length > client.maxRequestBytes)
          throw const HttpException('Request body too large');
        data.add(chunk);
      }
      req.bodyBytes = data.takeBytes();
    }
    final timeout = options.receiveTimeout ?? const Duration(seconds: 40);
    late final EchResponse response;
    try {
      response = await client
          .send(req)
          .timeout(
            timeout,
            onTimeout: () {
              stop();
              throw TimeoutException('ECH response headers timed out');
            },
          );
    } on EchException catch (e) {
      // Keep private request paths out of errors crossing source/worker boundaries.
      if (e.nativeCode == 60) {
        throw HandshakeException(
          'Certificate verification failed for ${options.uri.host}',
        );
      }
      throw HttpException(
        'ECH connection failed for ${options.uri.host} (code ${e.nativeCode})',
      );
    }
    if (!response.echAccepted) {
      stop();
      throw const HandshakeException('ECH was not accepted');
    }
    final headers = {
      for (final e in response.headers.entries) e.key: [e.value],
    };
    if (headers.containsKey('set-cookie'))
      headers['set-cookie'] = response.headersSplitValues['set-cookie']!;
    return ResponseBody(
      response.stream
          .map(
            (bytes) => bytes is Uint8List ? bytes : Uint8List.fromList(bytes),
          )
          .timeout(
            timeout,
            onTimeout: (sink) {
              stop();
              sink.addError(TimeoutException('ECH response timed out'));
              sink.close();
            },
          ),
      response.statusCode,
      statusMessage: response.reasonPhrase,
      isRedirect: response.isRedirect,
      headers: headers,
      onClose: stop,
    );
  }

  @override
  void close({bool force = false}) {
    if (_closed) return;
    _closed = true;
    for (final pending in _lookups) {
      if (!pending.isCompleted) pending.complete();
    }
    _ownedDns?.close();
    _ordinary.close(force: force);
    for (final client in _encrypted.values) {
      client.close();
    }
    _encrypted.clear();
  }
}
