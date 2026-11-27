import 'dart:async';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import '../diagnostics.dart';
import 'ehviewer_socket.dart';
import 'fronting.dart';
import 'source_dns.dart';
import 'source_redirects.dart';

// Addresses in EhViewer_CN_SXJ's EhHosts, with the API pool also used by
// gallery downloads. Match authorities exactly, including the HTTPS port.
final _addresses = <String, List<InternetAddress>>{
  for (final entry in <String, List<String>>{
    ...ehHostIps,
    'e-hentai.org': [
      ...ehHostIps['e-hentai.org']!,
      '104.20.18.168',
      '104.20.19.168',
      '172.67.2.238',
    ],
    'repo.e-hentai.org': ['104.20.18.168', '104.20.19.168', '172.67.2.238'],
    's.exhentai.org': [
      '178.175.129.254',
      '178.175.128.254',
      '178.175.132.22',
      '178.175.129.253',
      '178.175.128.253',
      '178.175.132.21',
    ],
    'upld.exhentai.org': [
      '178.175.132.22',
      '178.175.129.254',
      '178.175.128.254',
    ],
    'ehgt.org': [
      '185.132.132.79',
      '62.112.8.152',
      '185.132.132.76',
      '2a00:7c80:0:123::3a85',
      '2a00:7c80:0:12d::38a1',
      '2a00:7c80:0:13b::37a4',
    ],
  }.entries)
    entry.key: entry.value.map(InternetAddress.new).toList(growable: false),
};

bool isEhViewerOrigin(Uri uri) =>
    uri.isScheme('https') &&
    uri.port == 443 &&
    uri.userInfo.isEmpty &&
    _addresses.containsKey(uri.host);

typedef ViewerDial = Future<ConnectionTask<Socket>> Function(
  Uri uri,
  List<InternetAddress> addresses,
  String? previous,
  Duration timeout,
  void Function(String) onConnected,
);

Future<ConnectionTask<Socket>> _connect(
  Uri uri,
  List<InternetAddress> addresses,
  String? previous,
  Duration timeout,
  void Function(String) connected,
) => directTls(
  uri,
  addresses,
  preferred: previous,
  onConnected: connected,
  upgrade: (socket, name) => ehViewerTls(socket, name),
  timeout: timeout,
);

/// Only a failed socket creation can trigger a fallback, before HttpClient
/// obtains a connection or subscribes to a possibly single-use request body.
class _OpeningFailed implements Exception {
  const _OpeningFailed(this.host, this.error);
  final String host;
  final Object error;
  @override
  String toString() => 'EhViewer TLS ($host): $error';
}

class EhViewerAdapter implements HttpClientAdapter {
  EhViewerAdapter(this.other, {this.doh, ViewerDial dial = _connect})
    : _dial = dial;
  final HttpClientAdapter other;
  final HttpClientAdapter? doh;
  final ViewerDial _dial;
  static final _last = <String, String>{};
  static final _request = Object();
  static final _reported = <String>{};
  final _opening = <ConnectionTask<Socket>>{};
  bool _closed = false;
  late final _io = IOHttpClientAdapter(
    createHttpClient: () => HttpClient()
      ..findProxy = ((_) => 'DIRECT')
      ..connectionFactory = _open,
  );

  Future<ConnectionTask<Socket>> _open(
    Uri uri,
    String? proxyHost,
    int? proxyPort,
  ) async {
    if (_closed || !isEhViewerOrigin(uri))
      throw const HttpException('Invalid gallery connection');
    final request =
        Zone.current[_request] as ({Duration timeout, Future<void>? cancel});
    final task = await _dial(
      uri,
      _addresses[uri.host]!,
      _last[uri.host],
      request.timeout,
      (ip) => _last[uri.host] = ip,
    );
    _opening.add(task);
    if (_closed) task.cancel();
    final weak = WeakReference(task);
    request.cancel?.then((_) => weak.target?.cancel());
    Future<Socket> connected() async {
      try {
        final socket = await task.socket;
        Diagnostics.log(
          _reported.add(uri.host) ? 'info' : 'debug',
          'network/ehviewer',
          '${uri.host} · TLS (no SNI)',
        );
        return socket;
      } catch (e) {
        _last.remove(uri.host);
        _reported.remove(uri.host);
        throw _OpeningFailed(uri.host, e);
      } finally {
        _opening.remove(task);
      }
    }

    return ConnectionTask.fromSocket(connected(), task.cancel);
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) => followSourceRedirects(options, stream, cancel, _send);

  Future<ResponseBody> _send(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    if (_closed) throw const HttpException('Connection cancelled');
    if (!isEhViewerOrigin(options.uri))
      return other.fetch(options, stream, cancel);
    var cancelled = false;
    cancel?.then((_) => cancelled = true);
    // Leave time for the caller-selected resolver on short connection budgets.
    final budget = options.connectTimeout;
    final limit = doh == null
        ? const Duration(seconds: 8)
        : const Duration(seconds: 4);
    final timeout = budget != null && budget > Duration.zero && budget <= limit
        ? Duration(microseconds: budget.inMicroseconds * 3 ~/ 4)
        : limit;
    try {
      return await runZoned(
        () => _io.fetch(options, stream, cancel),
        zoneValues: {_request: (timeout: timeout, cancel: cancel)},
      );
    } on _OpeningFailed catch (error) {
      if (_closed || cancelled)
        throw const HttpException('Connection cancelled');
      Diagnostics.log(
        'warning',
        'network/ehviewer',
        '${error.host} · TLS: ${error.error}${doh == null ? '' : ' → DoH'}',
      );
      if (doh == null) rethrow;
      return doh!.fetch(options, stream, cancel);
    }
  }

  @override
  void close({bool force = false}) {
    _closed = true;
    for (final task in _opening.toList()) {
      task.cancel();
    }
    _io.close(force: force);
    other.close(force: force);
    if (!identical(other, doh)) doh?.close(force: force);
  }
}
