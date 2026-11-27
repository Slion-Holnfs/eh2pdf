import 'dart:io';

import 'package:socks5_proxy/socks_client.dart';

import '../models.dart' show automaticProxySetting;

int _httpProxyPort(Uri proxy, bool systemProxy) =>
    systemProxy || proxy.hasPort || proxy.isScheme('https') ? proxy.port : 8080;

String? sourceProxyDirective(String? setting, {bool systemProxy = false}) {
  if (setting == null || setting == automaticProxySetting) return null;
  final uri = Uri.tryParse(setting.trim());
  if (uri != null && uri.host.isNotEmpty) {
    if (uri.scheme == 'socks5' || uri.scheme == 'socks5h') return 'DIRECT';
    if (uri.scheme == 'https' || uri.scheme == 'http') {
      final host = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
      final port = _httpProxyPort(uri, systemProxy);
      return 'PROXY $host:$port';
    }
  }
  return baseProxyDirective(setting);
}

bool isEarlyTlsDisconnect(Object error) {
  if (error is! HandshakeException) return false;
  final message = error.toString().toLowerCase();
  return message.contains('connection terminated during handshake') ||
      message.contains('unexpected eof') ||
      message.contains('connection reset');
}

/// Dart's HttpClient accepts HTTP proxy directives only. A SOCKS connection
/// must supply the socket itself, including TLS for the original hostname.
void configureSourceTransport(
  HttpClient client,
  String? setting, {
  bool picacg = false,
  bool systemProxy = false,
  SecurityContext? context,
}) {
  final directive = sourceProxyDirective(setting, systemProxy: systemProxy);
  if (directive != null) client.findProxy = (_) => directive;
  final proxy = setting == null ? null : Uri.tryParse(setting.trim());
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
                  proxy.hasPort ? proxy.port : 1080,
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
      _httpProxyPort(proxy, systemProxy),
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
    return _verifiedTls(uri, context);
  };
}

/// Retry only while establishing TLS. No HTTP headers or body have been sent.
/// DNS can return several addresses whose TCP connections succeed but whose
/// TLS handshakes do not. Continue to verify each peer against the same name.
Future<ConnectionTask<Socket>> _verifiedTls(
  Uri uri,
  SecurityContext? context,
) async {
  final first = await SecureSocket.startConnect(
    uri.host,
    uri.port,
    context: context,
    supportedProtocols: ['http/1.1'],
  );
  ConnectionTask<Socket> pending = first;
  Socket? raw;
  var cancelled = false;
  void checkActive() {
    if (cancelled) throw const SocketException('Connection cancelled');
  }

  Future<Socket> connect() async {
    late Object lastError;
    try {
      return await first.socket;
    } on HandshakeException catch (e) {
      if (!isEarlyTlsDisconnect(e)) rethrow;
      lastError = e;
    }
    checkActive();
    final addresses = await InternetAddress.lookup(uri.host);
    for (final address in addresses.take(4)) {
      checkActive();
      try {
        pending = await Socket.startConnect(address, uri.port);
        if (cancelled) pending.cancel();
        raw = await pending.socket;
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
    throw lastError;
  }

  return ConnectionTask.fromSocket(connect(), () {
    cancelled = true;
    pending.cancel();
    raw?.destroy();
  });
}

String? baseProxyDirective(String? raw) {
  final text = raw?.trim() ?? '';
  if (text.isEmpty || text == 'direct') return 'DIRECT';
  final uri = Uri.tryParse(text.contains('://') ? text : 'http://$text');
  if (uri == null || uri.host.isEmpty) return null;
  final port = uri.hasPort ? uri.port : (uri.scheme == 'socks5' ? 1080 : 8080);
  if (uri.scheme == 'socks5') return 'SOCKS5 ${uri.host}:$port';
  if (uri.scheme == 'http' || uri.scheme == 'https') {
    return 'PROXY ${uri.host}:$port';
  }
  return null;
}
