import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:ffi/ffi.dart';

import 'source_redirects.dart';

const _asset = 'package:eh2pdf_core/go_http';
const _chunkSize = 64 * 1024;

// Must match the port event numbers in native/go_http/exchange.go.
enum _Event {
  unused,
  headers,
  data,
  upload,
  done,
  cancelled,
  connectTimeout,
  sendTimeout,
  receiveTimeout,
  badCertificate,
  earlyTls,
  tls,
  connectError,
  responseError,
  requestError,
  prefetchedHeaders,
  completeSmall,
  lastData,
  dnsError,
  refusedError,
  unreachableError,
  resetError,
}

@Native<UintPtr Function(Pointer<Utf8>)>(
  symbol: 'eh_http_open',
  assetId: _asset,
)
external int _open(Pointer<Utf8> setting);

@Native<Void Function(UintPtr)>(symbol: 'eh_http_close', assetId: _asset)
external void _close(int client);

@Native<UintPtr Function(UintPtr, UintPtr, Int64, Pointer<Utf8>)>(
  symbol: 'eh_http_start',
  assetId: _asset,
)
external int _start(int client, int post, int port, Pointer<Utf8> request);

@Native<Void Function(UintPtr)>(symbol: 'eh_http_read', assetId: _asset)
external void _read(int request);

@Native<Void Function(UintPtr, Pointer<Uint8>, Int)>(
  symbol: 'eh_http_upload',
  assetId: _asset,
)
external void _upload(int request, Pointer<Uint8> data, int length);

@Native<Void Function(UintPtr)>(symbol: 'eh_http_cancel', assetId: _asset)
external void _cancel(int request);

typedef _Release = Void Function(Pointer<Void>);
@Native<_Release>(symbol: 'eh_http_finalize_client', assetId: _asset)
external void _releaseClient(Pointer<Void> client);

@Native<_Release>(symbol: 'eh_http_finalize_request', assetId: _asset)
external void _releaseRequest(Pointer<Void> request);

/// Parse a configured proxy, including the distinct manual and system defaults.
Uri normalizeHttpProxy(String raw, {bool systemProxy = false}) {
  raw = raw.trim();
  if (raw.isEmpty || raw == 'direct' || raw.startsWith('@')) {
    throw const FormatException('Invalid HTTP proxy configuration');
  }
  final split = raw.indexOf('://');
  final scheme = split < 0 ? 'http' : raw.substring(0, split).toLowerCase();
  final authority = split < 0 ? raw : raw.substring(split + 3);
  // A neutral scheme retains an explicit :80 in Dart's URI parser.
  final uri = Uri.tryParse('proxy://$authority');
  if (uri == null ||
      uri.host.isEmpty ||
      !const {'http', 'https', 'socks5', 'socks5h'}.contains(scheme)) {
    throw const FormatException('Invalid HTTP proxy configuration');
  }
  final port = uri.hasPort
      ? uri.port
      : switch (scheme) {
          'http' => systemProxy ? 80 : 8080,
          'https' => 443,
          _ => 1080,
        };
  if (port < 1 || port > 65535) {
    throw const FormatException('Invalid HTTP proxy port');
  }
  return uri.replace(scheme: scheme, port: port);
}

/// A pooled Go net/http transport. Each adapter owns its proxy configuration,
/// verified TLS sessions and idle connections. Pass 'direct' to bypass the
/// process proxy environment, or a URL to select one specific proxy.
final class GoHttpClientAdapter implements HttpClientAdapter, Finalizable {
  GoHttpClientAdapter({this.proxy, this.systemProxy = false, this.userAgent});

  final String? proxy;
  final bool systemProxy;
  final String? userAgent;
  final _requests = <_Exchange>{};
  static final _finalizer = NativeFinalizer(
    Native.addressOf<NativeFunction<_Release>>(_releaseClient),
  );
  int _client = 0;
  int _pending = 0;
  bool _closed = false;
  bool _forceClosed = false;

  String get _setting {
    final raw = proxy?.trim();
    if (raw == null) return '@environment';
    if (raw.isEmpty || raw == 'direct') return '';
    return normalizeHttpProxy(raw, systemProxy: systemProxy).toString();
  }

  int get _nativeClient {
    if (_client == 0) {
      _client = using((a) => _open(_setting.toNativeUtf8(allocator: a)));
      if (_client == 0) {
        throw const FormatException('Invalid HTTP proxy configuration');
      }
      _finalizer.attach(this, Pointer.fromAddress(_client), detach: this);
    }
    return _client;
  }

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) async {
    if (_closed) throw StateError('The HTTP adapter has been closed');
    _pending++;
    try {
      if (options.followRedirects) {
        return await followSourceRedirects(
          options,
          requestStream,
          cancelFuture,
          _send,
        );
      }
      return await _send(options, requestStream, cancelFuture);
    } finally {
      if (--_pending == 0 && _closed) _closeNative();
    }
  }

  Future<ResponseBody> _send(
    RequestOptions options,
    Stream<Uint8List>? stream,
    Future<void>? cancel,
  ) async {
    final token = options.cancelToken;
    if (token != null && token.isCancelled) throw token.cancelError!;
    if (_forceClosed)
      throw DioException.requestCancelled(
        requestOptions: options,
        reason: null,
      );
    final client = _nativeClient;
    final request = _Exchange(options, stream, _requests.remove);
    _requests.add(request);
    return request.start(client, userAgent, cancel);
  }

  void _closeNative() {
    if (_client != 0) {
      _close(_client);
      _finalizer.detach(this);
      _client = 0;
    }
  }

  @override
  void close({bool force = false}) {
    _closed = true;
    if (_pending == 0 || force) _closeNative();
    if (force) {
      _forceClosed = true;
      for (final request in _requests.toList()) {
        request.cancel();
      }
    }
  }
}

// The existing redirect follower attaches the history to the last response.
class _GoResponse extends ResponseBody {
  _GoResponse(
    super.stream,
    super.statusCode, {
    required super.headers,
    required super.statusMessage,
    required super.isRedirect,
    required super.onClose,
  });

  @override
  bool get isRedirect => super.isRedirect || redirects?.isNotEmpty == true;
}

final class _Exchange implements Finalizable {
  _Exchange(this.options, this.source, this.onDone);

  final RequestOptions options;
  final Stream<Uint8List>? source;
  final void Function(_Exchange) onDone;
  final _headers = Completer<ResponseBody>();
  final _output = StreamController<Uint8List>(sync: true);
  static final _finalizer = NativeFinalizer(
    Native.addressOf<NativeFunction<_Release>>(_releaseRequest),
  );
  late final _port = RawReceivePort(
    Zone.current.bindUnaryCallbackGuarded(_event),
  );
  int _id = 0;
  bool _finished = false;
  bool _reading = false;
  StreamIterator<Uint8List>? _input;
  Uint8List? _chunk;
  int _offset = 0;

  Future<ResponseBody> start(
    int client,
    String? userAgent,
    Future<void>? cancelFuture,
  ) {
    try {
      final headers = <String, List<String>>{};
      for (final entry in options.headers.entries) {
        final value = entry.value;
        if (value == null) continue;
        final values = value is Iterable ? value : [value];
        headers[entry.key] = [
          for (final v in values)
            v is DateTime ? HttpDate.format(v.toUtc()) : v.toString(),
        ];
      }
      if (!headers.keys.any((key) => key.toLowerCase() == 'user-agent')) {
        headers['User-Agent'] = [
          userAgent ?? 'Dart/${Platform.version.split(' ').first} (dart:io)',
        ];
      }
      final spec = jsonEncode({
        'Method': options.method,
        'URL': options.uri.toString(),
        'Headers': headers,
        'HasBody': source != null,
        'Persistent': options.persistentConnection,
        'PreserveCase': options.preserveHeaderCase,
        'ConnectUS': options.connectTimeout?.inMicroseconds ?? 0,
        'SendUS': options.sendTimeout?.inMicroseconds ?? 0,
        'ReadUS': options.receiveTimeout?.inMicroseconds ?? 0,
      });
      _output
        ..onListen = _requestRead
        ..onResume = _requestRead
        ..onCancel = _discard;
      _id = using(
        (a) => _start(
          client,
          NativeApi.postCObject.address,
          _port.sendPort.nativePort,
          spec.toNativeUtf8(allocator: a),
        ),
      );
      if (_id == 0) throw StateError('The HTTP adapter has been closed');
      _finalizer.attach(this, Pointer.fromAddress(_id), detach: this);
      final weak = WeakReference(this);
      cancelFuture?.then((_) => weak.target?.cancel());
    } catch (error, stack) {
      _fail(error, stack);
    }
    return _headers.future;
  }

  void _event(dynamic message) {
    if (_finished) return;
    try {
      // Control events are integers. Headers and data carry a Uint8List
      // copied by Dart_PostCObject before Go reuses its receive buffer.
      final kind = _Event.values[message is int ? message : message[0] as int];
      switch (kind) {
        case _Event.headers:
        case _Event.prefetchedHeaders:
          _reading = kind == _Event.prefetchedHeaders;
          _receiveHeaders(message[1] as Uint8List);
        case _Event.completeSmall:
          final packet = message[1] as Uint8List;
          final end =
              4 +
              ByteData.sublistView(packet, 0, 4).getUint32(0, Endian.little);
          _receiveHeaders(Uint8List.sublistView(packet, 4, end));
          _output.add(Uint8List.sublistView(packet, end));
          _finish();
        case _Event.lastData:
          _output.add(message[1] as Uint8List);
          _finish();
        case _Event.data:
          _reading = false;
          _output.add(message[1] as Uint8List);
          _requestRead();
        case _Event.upload:
          unawaited(_supply());
        case _Event.done:
          _finish();
        default:
          _fail(_exception(kind));
      }
    } catch (error, stack) {
      if (_id != 0) _cancel(_id);
      _fail(error, stack);
    }
  }

  void _receiveHeaders(Uint8List bytes) {
    final meta = jsonDecode(utf8.decode(bytes)) as Map;
    final status = meta['Status'] as int;
    final method = options.method.toUpperCase();
    final response = _GoResponse(
      _output.stream,
      status,
      headers: {
        for (final e in (meta['Headers'] as Map).entries)
          e.key as String: List<String>.from(e.value as List),
      },
      statusMessage: meta['Reason'] as String,
      isRedirect:
          (method == 'POST' && status == 303) ||
          ((method == 'GET' || method == 'HEAD') &&
              const {301, 302, 303, 307, 308}.contains(status)),
      onClose: _discard,
    );
    response.extra[HttpClientAdapter.extraKeyHttpVersion] = meta['Version'];
    _headers.complete(response);
  }

  DioException _exception(_Event kind) {
    final o = options;
    return switch (kind) {
      _Event.cancelled =>
        o.cancelToken?.cancelError ??
            DioException.requestCancelled(requestOptions: o, reason: null),
      _Event.connectTimeout => DioException.connectionTimeout(
        requestOptions: o,
        timeout: o.connectTimeout!,
      ),
      _Event.sendTimeout => DioException.sendTimeout(
        requestOptions: o,
        timeout: o.sendTimeout!,
      ),
      _Event.receiveTimeout => DioException.receiveTimeout(
        requestOptions: o,
        timeout: o.receiveTimeout!,
      ),
      _Event.badCertificate => DioException.badCertificate(requestOptions: o),
      _Event.earlyTls || _Event.tls => DioException.connectionError(
        requestOptions: o,
        reason: 'TLS handshake failed',
        error: HandshakeException(
          kind == _Event.earlyTls
              ? 'unexpected EOF during TLS handshake'
              : 'TLS handshake failed',
        ),
      ),
      _Event.connectError ||
      _Event.dnsError ||
      _Event.refusedError ||
      _Event.unreachableError ||
      _Event.resetError => _connectionError(kind),
      _Event.responseError => DioException.connectionError(
        requestOptions: o,
        reason: 'HTTP exchange interrupted',
        error: const HttpException('HTTP exchange interrupted'),
      ),
      _ => DioException(
        requestOptions: o,
        error: const HttpException('Invalid HTTP request'),
      ),
    };
  }

  DioException _connectionError(_Event kind) {
    final reason = switch (kind) {
      _Event.dnsError => 'Host lookup failed',
      _Event.refusedError => 'Connection refused',
      _Event.unreachableError => 'Network unreachable',
      _Event.resetError => 'Connection reset',
      _ => 'Connection failed',
    };
    return DioException.connectionError(
      requestOptions: options,
      reason: reason,
      error: SocketException(reason),
    );
  }

  void _requestRead() {
    if (_finished || _reading || !_output.hasListener || _output.isPaused)
      return;
    _reading = true;
    _read(_id);
  }

  // net/http first asks for data after the connection (including proxy and
  // TLS) is ready. An unsuccessful dial leaves the caller's stream untouched.
  Future<void> _supply() async {
    try {
      final input = _input ??= StreamIterator(source!);
      while (_chunk == null) {
        if (!await input.moveNext()) {
          if (!_finished) _upload(_id, nullptr, 0);
          return;
        }
        if (_finished) return;
        if (input.current.isNotEmpty) _chunk = input.current;
      }
      final chunk = _chunk!;
      final length = math.min(chunk.length - _offset, _chunkSize);
      final buffer = malloc<Uint8>(length);
      try {
        buffer.asTypedList(length).setRange(0, length, chunk, _offset);
        _upload(_id, buffer, length);
      } finally {
        malloc.free(buffer);
      }
      _offset += length;
      if (_offset == chunk.length) {
        _chunk = null;
        _offset = 0;
      }
    } catch (error, stack) {
      if (!_finished) {
        _cancel(_id);
        _fail(error, stack);
      }
    }
  }

  void cancel() {
    if (_finished) return;
    _cancel(_id);
    _fail(_exception(_Event.cancelled));
  }

  void _discard() {
    if (_finished) return;
    _cancel(_id);
    _finish();
  }

  void _fail(Object error, [StackTrace? stack]) {
    if (_finished) return;
    if (_headers.isCompleted) {
      _output.addError(error, stack);
    } else {
      _headers.completeError(error, stack);
    }
    _finish();
  }

  void _finish() {
    if (_finished) return;
    _finished = true;
    _port.close();
    if (_id != 0) _finalizer.detach(this);
    _input?.cancel().ignore();
    _chunk = null;
    unawaited(_output.close());
    onDone(this);
  }
}
