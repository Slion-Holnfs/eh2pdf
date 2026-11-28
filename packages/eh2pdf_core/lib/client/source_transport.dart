import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:socks5_proxy/socks_client.dart';

import '../models.dart' show automaticProxySetting;
import 'native_http.dart';
import 'source_redirects.dart';

/// RequestOptions.extra key for a source session check immediately before a
/// credentialed connection is retried. Options copies retain the callback.
const sourceRetryGuard = 'eh2pdf.sourceRetryGuard';

Uri? _configuredProxy(String? setting, {bool systemProxy = false}) {
  final text = setting?.trim() ?? '';
  if (text.isEmpty || text == 'direct' || text == automaticProxySetting) {
    return null;
  }
  try {
    return normalizeHttpProxy(text, systemProxy: systemProxy);
  } on FormatException {
    return null;
  }
}

String _proxyAddress(Uri proxy) {
  final host = proxy.host.contains(':') ? '[${proxy.host}]' : proxy.host;
  return '$host:${proxy.port}';
}

String? sourceProxyDirective(String? setting, {bool systemProxy = false}) {
  if (setting == null || setting == automaticProxySetting) return null;
  if (setting.trim().isEmpty || setting.trim() == 'direct') return 'DIRECT';
  final uri = _configuredProxy(setting, systemProxy: systemProxy);
  if (uri == null) return null;
  if (uri.scheme == 'socks5' || uri.scheme == 'socks5h') return 'DIRECT';
  return 'PROXY ${_proxyAddress(uri)}';
}

bool isEarlyTlsDisconnect(Object error) {
  if (error is! HandshakeException) return false;
  final message = error.toString().toLowerCase();
  return message.contains('connection terminated during handshake') ||
      message.contains('unexpected eof') ||
      message.contains('connection reset');
}

/// Ordinary source requests use the pooled native transport. A Dart override
/// can supply its own connection factory and trust store.
HttpClientAdapter sourceHttpTransport(
  String? proxy, {
  bool systemProxy = false,
  bool picacg = false,
}) {
  final overrides = HttpOverrides.current;
  HttpClientAdapter dartTransport() => IOHttpClientAdapter(
    createHttpClient: () {
      final client = overrides?.createHttpClient(null) ?? HttpClient();
      _configureSourceTransport(
        client,
        proxy,
        systemProxy: systemProxy,
        picacg: picacg,
        retryAddressesOnly: overrides == null,
      );
      return client;
    },
  );
  if (overrides != null) return dartTransport();
  final primary = NativeHttpClientAdapter(proxy: proxy, systemProxy: systemProxy);
  return picacg ? _PicacgTlsRecovery(primary, proxy, dartTransport) : primary;
}

/// Keep the existing verified address/tunnel retry for a Picacg connection
/// terminated during its initial TLS handshake. The primary transport reports this cause
/// before giving the request a connection or subscribing to an upload.
class _PicacgTlsRecovery implements HttpClientAdapter {
  _PicacgTlsRecovery(this.primary, this.proxy, this.createRecovery);
  final HttpClientAdapter primary;
  final String? proxy;
  final HttpClientAdapter Function() createRecovery;
  HttpClientAdapter? _recovery;
  bool _closed = false;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancel,
  ) => followSourceRedirects(options, body, cancel, _send);

  Future<ResponseBody> _send(
    RequestOptions options,
    Stream<Uint8List>? body,
    Future<void>? cancel,
  ) async {
    final watch = Stopwatch()..start();
    var cancelled = false;
    cancel?.then((_) => cancelled = true);
    try {
      return await primary.fetch(options, body, cancel);
    } on DioException catch (error) {
      final cause = error.error;
      if (_closed ||
          cancelled ||
          error.type != DioExceptionType.connectionError ||
          cause == null ||
          !isEarlyTlsDisconnect(cause))
        rethrow;
      final uri = options.uri;
      final proxied = proxy == null
          ? HttpClient.findProxyFromEnvironment(uri) != 'DIRECT'
          : proxy!.isNotEmpty && proxy != 'direct';
      if (proxied &&
          !(options.method == 'POST' && uri.path.endsWith('/auth/sign-in'))) {
        rethrow;
      }
      final timeout = options.connectTimeout;
      if (timeout != null && timeout > Duration.zero) {
        final remaining = timeout - watch.elapsed;
        if (remaining <= Duration.zero) {
          throw DioException.connectionTimeout(
            requestOptions: options,
            timeout: timeout,
          );
        }
        options = options.copyWith(connectTimeout: remaining);
      }
      (options.extra[sourceRetryGuard] as void Function()?)?.call();
      return (_recovery ??= createRecovery()).fetch(options, body, cancel);
    }
  }

  @override
  void close({bool force = false}) {
    _closed = true;
    primary.close(force: force);
    _recovery?.close(force: force);
  }
}

/// Dart's HttpClient accepts HTTP proxy directives only. A SOCKS connection
/// must supply the socket itself, including TLS for the original hostname.
void configureSourceTransport(
  HttpClient client,
  String? setting, {
  bool picacg = false,
  bool systemProxy = false,
  SecurityContext? context,
}) => _configureSourceTransport(
  client,
  setting,
  picacg: picacg,
  systemProxy: systemProxy,
  context: context,
);

void _configureSourceTransport(
  HttpClient client,
  String? setting, {
  required bool picacg,
  required bool systemProxy,
  bool retryAddressesOnly = false,
  SecurityContext? context,
}) {
  final directive = sourceProxyDirective(setting, systemProxy: systemProxy);
  if (directive != null) client.findProxy = (_) => directive;
  final proxy = _configuredProxy(setting, systemProxy: systemProxy);
  final userInfo = proxy?.userInfo ?? '';
  final separator = userInfo.indexOf(':');
  final username = Uri.decodeComponent(
    separator < 0 ? userInfo : userInfo.substring(0, separator),
  );
  final password = separator < 0
      ? ''
      : Uri.decodeComponent(userInfo.substring(separator + 1));
  final socks =
      proxy != null && (proxy.scheme == 'socks5' || proxy.scheme == 'socks5h');
  if (socks) {
    client.connectionFactory = (uri, proxyHost, proxyPort) async {
      Socket? socket;
      ConnectionTask<Socket>? dial;
      var cancelled = false;
      void checkActive() {
        if (cancelled) throw const SocketException('Connection cancelled');
      }

      Future<InternetAddress> address(String host) async =>
          InternetAddress.tryParse(host) ??
          (await InternetAddress.lookup(host)).first;
      Future<Socket> connect() async {
        try {
          final server = await address(proxy.host);
          final dest = proxy.scheme == 'socks5h'
              ? InternetAddress.tryParse(uri.host) ??
                    InternetAddress(uri.host, type: InternetAddressType.unix)
              : await address(uri.host);
          checkActive();
          // Keep the socket cancellable while the SOCKS library waits for the
          // proxy greeting or authentication, before it returns the tunnel.
          final tunnel = await IOOverrides.runZoned(
            () => SocksTCPClient.connect(
              [
                ProxySettings(
                  server,
                  proxy.port,
                  username: username.isEmpty ? null : username,
                  password: username.isEmpty ? null : password,
                ),
              ],
              dest,
              uri.port,
            ),
            socketConnect:
                (host, port, {sourceAddress, sourcePort = 0, timeout}) async {
                  dial = await Socket.startConnect(
                    host,
                    port,
                    sourceAddress: sourceAddress,
                    sourcePort: sourcePort,
                  );
                  if (cancelled) dial!.cancel();
                  socket = await dial!.socket;
                  checkActive();
                  return socket!;
                },
          );
          socket = tunnel;
          checkActive();
          if (uri.isScheme('https')) {
            socket = await tunnel.secure(
              uri.host,
              context: context,
              supportedProtocols: ['http/1.1'],
            );
            checkActive();
          }
          return socket!;
        } catch (error, stack) {
          socket?.destroy();
          // SOCKS protocol errors happen before HttpClient receives a socket.
          // Surface this phase to automatic routing as an openUrl failure.
          if (systemProxy && !cancelled && error is! SocketException) {
            Error.throwWithStackTrace(
              SocketException('SOCKS proxy connection failed ($error)'),
              stack,
            );
          }
          rethrow;
        }
      }

      return ConnectionTask.fromSocket(connect(), () {
        cancelled = true;
        dial?.cancel();
        socket?.destroy();
      });
    };
    return;
  }
  if (proxy != null &&
      (proxy.scheme == 'https' || proxy.scheme == 'http') &&
      username.isNotEmpty) {
    client.addProxyCredentials(
      proxy.host,
      proxy.port,
      '',
      HttpClientBasicCredentials(username, password),
    );
  }
  if (!picacg && proxy?.scheme != 'https') return;
  client.connectionFactory = (uri, proxyHost, proxyPort) {
    if (proxyHost != null) {
      if (proxy?.scheme == 'https') {
        return SecureSocket.startConnect(
          proxyHost,
          proxyPort!,
          context: context,
          supportedProtocols: ['http/1.1'],
        );
      }
      return Socket.startConnect(proxyHost, proxyPort!);
    }
    if (!uri.isScheme('https')) return Socket.startConnect(uri.host, uri.port);
    return _verifiedTls(uri, context, retryAddressesOnly: retryAddressesOnly);
  };
}

/// Retry only while establishing TLS. No HTTP headers or body have been sent.
/// DNS can return several addresses whose TCP connections succeed but whose
/// TLS handshakes do not. Continue to verify each peer against the same name.
Future<ConnectionTask<Socket>> _verifiedTls(
  Uri uri,
  SecurityContext? context, {
  required bool retryAddressesOnly,
}) async {
  // The primary transport has already tried the hostname on the recovery path.
  final first = retryAddressesOnly
      ? null
      : await SecureSocket.startConnect(
          uri.host,
          uri.port,
          context: context,
          supportedProtocols: ['http/1.1'],
        );
  ConnectionTask<Socket>? pending = first;
  Socket? raw;
  var cancelled = false;
  void checkActive() {
    if (cancelled) throw const SocketException('Connection cancelled');
  }

  Future<Socket> connect() async {
    Object? lastError;
    if (first != null) {
      try {
        return await first.socket;
      } on HandshakeException catch (e) {
        if (!isEarlyTlsDisconnect(e)) rethrow;
        lastError = e;
      }
    }
    checkActive();
    final addresses = await InternetAddress.lookup(uri.host);
    for (final address in addresses.take(4)) {
      checkActive();
      try {
        final dial = await Socket.startConnect(address, uri.port);
        pending = dial;
        if (cancelled) dial.cancel();
        raw = await dial.socket;
        checkActive();
        return await SecureSocket.secure(
          raw!,
          host: uri.host,
          context: context,
          supportedProtocols: ['http/1.1'],
        );
      } catch (e) {
        raw?.destroy();
        raw = null;
        if (e is! SocketException && !isEarlyTlsDisconnect(e)) rethrow;
        lastError = e;
      }
    }
    throw lastError ?? const SocketException('No destination address');
  }

  return ConnectionTask.fromSocket(connect(), () {
    cancelled = true;
    pending?.cancel();
    raw?.destroy();
  });
}

String? baseProxyDirective(String? raw) {
  final text = raw?.trim() ?? '';
  if (text.isEmpty || text == 'direct') return 'DIRECT';
  final uri = _configuredProxy(text);
  if (uri == null) return null;
  if (uri.scheme == 'socks5') return 'SOCKS5 ${_proxyAddress(uri)}';
  if (uri.scheme == 'http' || uri.scheme == 'https') {
    return 'PROXY ${_proxyAddress(uri)}';
  }
  return null;
}
