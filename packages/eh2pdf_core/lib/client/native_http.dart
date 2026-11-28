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

// Must match the port event numbers in the native transport and its C bridge.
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

// Match the SDK type of NativeApi.postCObject. Client and request tokens
// point to C-owned opaque handles understood only by this native library.
typedef _Post = Int8 Function(Int64, Pointer<Dart_CObject>);
typedef _Release = Void Function(Pointer<Void>);

@Native<
  Pointer<Void> Function(
    Pointer<Utf8>,
    Pointer<NativeFunction<_Post>>,
    Pointer<Uint8>,
    IntPtr,
  )
>(symbol: 'eh_http_open_v3', assetId: _asset)
external Pointer<Void> _open(
  Pointer<Utf8> setting,
  Pointer<NativeFunction<_Post>> post,
  Pointer<Uint8> userAgent,
  int length,
);

@Native<
  Pointer<Void> Function(
    Pointer<Void>,
    Int64,
    Pointer<Uint8>,
    IntPtr,
    Uint8,
    Int64,
    Int64,
    Int64,
  )
>(symbol: 'eh_http_start_v3', assetId: _asset)
external Pointer<Void> _start(
  Pointer<Void> client,
  int port,
  Pointer<Uint8> metadata,
  int length,
  int flags,
  int connectMicros,
  int sendMicros,
  int readMicros,
);

@Native<Void Function(Pointer<Void>)>(
  symbol: 'eh_http_read_v3',
  assetId: _asset,
)
external void _read(Pointer<Void> request);

@Native<Void Function(Pointer<Void>, Pointer<Uint8>, Int)>(
  symbol: 'eh_http_upload_v3',
  assetId: _asset,
)
external void _upload(Pointer<Void> request, Pointer<Uint8> data, int length);

@Native<Void Function(Pointer<Void>)>(
  symbol: 'eh_http_cancel_v3',
  assetId: _asset,
)
external void _cancel(Pointer<Void> request);

@Native<_Release>(symbol: 'eh_http_finalize_client_v3', assetId: _asset)
external void _releaseClient(Pointer<Void> client);

@Native<_Release>(symbol: 'eh_http_finalize_request_v3', assetId: _asset)
external void _releaseRequest(Pointer<Void> request);

@Native<_Release>(symbol: 'eh_http_finish_v3', assetId: _asset)
external void _finishRequest(Pointer<Void> request);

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

/// The pooled native HTTP transport. Each adapter owns its proxy configuration,
/// verified TLS sessions and idle connections. Pass 'direct' to bypass the
/// process proxy environment, or a URL to select one specific proxy.
final class NativeHttpClientAdapter implements HttpClientAdapter, Finalizable {
  NativeHttpClientAdapter({this.proxy, this.systemProxy = false, this.userAgent});

  final String? proxy;
  final bool systemProxy;
  final String? userAgent;

  /// Whether the native response delivered all body bytes with its headers.
  static bool hasCompleteBody(ResponseBody body) =>
      body is _NativeResponse && body.completeBody;

  final _requests = <_Exchange>{};
  static final _finalizer = NativeFinalizer(
    Native.addressOf<NativeFunction<_Release>>(_releaseClient),
  );
  Pointer<Void> _client = nullptr;
  int _pending = 0;
  bool _closed = false;
  bool _forceClosed = false;

  String get _setting {
    final raw = proxy?.trim();
    if (raw == null) return '@environment';
    if (raw.isEmpty || raw == 'direct') return '';
    return normalizeHttpProxy(raw, systemProxy: systemProxy).toString();
  }

  Pointer<Void> get _nativeClient {
    if (_client == nullptr) {
      final ua = utf8.encode(userAgent ?? _defaultAgent);
      _client = using((a) {
        final bytes = a<Uint8>(ua.length + 1);
        bytes.asTypedList(ua.length).setAll(0, ua);
        return _open(
          _setting.toNativeUtf8(allocator: a),
          NativeApi.postCObject,
          bytes,
          ua.length,
        );
      });
      if (_client == nullptr) {
        throw const FormatException('Invalid HTTP proxy configuration');
      }
      try {
        _finalizer.attach(this, _client, detach: this);
      } catch (_) {
        _releaseClient(_client);
        _client = nullptr;
        rethrow;
      }
    }
    return _client;
  }

  static final _defaultAgent =
      'Dart/${Platform.version.split(' ').first} (dart:io)';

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
        return await followResolvedSourceRedirects(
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
    Future<void>? cancel, [
    Uri? resolved,
  ]) {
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
    return request.start(client, cancel, resolved);
  }

  void _closeNative() {
    if (_client != nullptr) {
      _finalizer.detach(this);
      _releaseClient(_client);
      _client = nullptr;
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
class _NativeResponse extends ResponseBody {
  _NativeResponse(
    super.stream,
    super.statusCode, {
    required super.headers,
    required super.statusMessage,
    required super.isRedirect,
    required super.onClose,
    required this.completeBody,
  });

  final bool completeBody;

  @override
  bool get isRedirect => super.isRedirect || redirects?.isNotEmpty == true;
}

final class _Exchange implements Finalizable {
  _Exchange(this.options, this.source, this.onDone);

  final RequestOptions options;
  final Stream<Uint8List>? source;
  final void Function(_Exchange) onDone;
  final _headers = Completer<ResponseBody>();
  StreamController<Uint8List>? _body;
  StreamController<Uint8List> get _output =>
      _body ??= (StreamController<Uint8List>(sync: true)
        ..onListen = _requestRead
        ..onResume = _requestRead
        ..onCancel = _discard);
  static final _finalizer = NativeFinalizer(
    Native.addressOf<NativeFunction<_Release>>(_releaseRequest),
  );
  late final _port = RawReceivePort(
    Zone.current.bindUnaryCallbackGuarded(_event),
  );
  Pointer<Void> _handle = nullptr;
  bool _finished = false;
  bool _reading = false;
  StreamIterator<Uint8List>? _input;
  Uint8List? _chunk;
  int _offset = 0;

  Future<ResponseBody> start(
    Pointer<Void> client,
    Future<void>? cancelFuture,
    Uri? resolved,
  ) {
    try {
      final spec = _metadata(resolved);
      final bytes = malloc<Uint8>(spec.length);
      try {
        bytes.asTypedList(spec.length).setAll(0, spec);
        _handle = _start(
          client,
          _port.sendPort.nativePort,
          bytes,
          spec.length,
          (source == null ? 0 : 1) |
              (options.persistentConnection ? 2 : 0) |
              (options.preserveHeaderCase ? 4 : 0),
          options.connectTimeout?.inMicroseconds ?? 0,
          options.sendTimeout?.inMicroseconds ?? 0,
          options.receiveTimeout?.inMicroseconds ?? 0,
        );
      } finally {
        malloc.free(bytes);
      }
      if (_handle == nullptr)
        throw StateError('The HTTP adapter has been closed');
      _finalizer.attach(this, _handle, detach: this);
      if (cancelFuture != null) {
        final weak = WeakReference(this);
        cancelFuture.then((_) => weak.target?.cancel());
      }
    } catch (error, stack) {
      if (_handle != nullptr) _cancel(_handle);
      _fail(error, stack);
    }
    return _headers.future;
  }

  // HTTP fields cannot contain NUL or SOH. NUL terminates one text field,
  // SOH terminates a header and its values, including an empty value list.
  Uint8List _metadata(Uri? resolved) {
    final fields = StringBuffer();
    void field(String value) {
      if (value.contains('\x00') || value.contains('\x01')) {
        throw DioException(
          requestOptions: options,
          error: const HttpException('Invalid HTTP field'),
        );
      }
      fields
        ..write(value)
        ..write('\x00');
    }

    field(options.method);
    field((resolved ?? sourceRequestUri(options)).toString());
    for (final entry in options.headers.entries) {
      final value = entry.value;
      if (value == null) continue;
      field(entry.key);
      void add(dynamic v) =>
          field(v is DateTime ? HttpDate.format(v.toUtc()) : v.toString());
      if (value is Iterable) {
        for (final element in value) {
          add(element);
        }
      } else {
        add(value);
      }
      fields.write('\x01');
    }
    return utf8.encode(fields.toString());
  }

  void _event(dynamic message) {
    if (_finished) return;
    try {
      // Control events are integers. Headers and data carry a Uint8List
      // copied by Dart_PostCObject before the sender reuses its receive buffer.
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
          _receiveHeaders(
            Uint8List.sublistView(packet, 4, end),
            completeBody: Uint8List.sublistView(packet, end),
          );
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
      if (_handle != nullptr) _cancel(_handle);
      _fail(error, stack);
    }
  }

  void _receiveHeaders(Uint8List bytes, {Uint8List? completeBody}) {
    final wire = ByteData.sublistView(bytes);
    final status = wire.getUint16(0, Endian.little);
    final major = bytes[2];
    final minor = bytes[3];
    var offset = 4;
    int uint32() {
      final value = wire.getUint32(offset, Endian.little);
      offset += 4;
      return value;
    }

    String field({bool ascii = false}) {
      final size = uint32();
      final start = offset;
      offset += size;
      if (ascii) return String.fromCharCodes(bytes, start, offset);
      final value = utf8.decoder.convert(bytes, start, offset);
      // A UTF-8 BOM in an HTTP field is data. Dart's decoder strips it at
      // the start of an input slice.
      if (size >= 3 &&
          bytes[start] == 0xef &&
          bytes[start + 1] == 0xbb &&
          bytes[start + 2] == 0xbf) {
        return '\ufeff$value';
      }
      return value;
    }

    final reason = field();
    final headers = <String, List<String>>{};
    while (offset < bytes.length) {
      final name = field(ascii: true);
      headers[name] = List.generate(uint32(), (_) => field());
    }
    final method = options.method.toUpperCase();
    final response = _NativeResponse(
      completeBody == null ? _output.stream : Stream.value(completeBody),
      status,
      headers: headers,
      statusMessage: reason,
      isRedirect:
          (method == 'POST' && status == 303) ||
          ((method == 'GET' || method == 'HEAD') &&
              const {301, 302, 303, 307, 308}.contains(status)),
      onClose: completeBody == null ? _discard : null,
      completeBody: completeBody != null,
    );
    response.extra[HttpClientAdapter.extraKeyHttpVersion] = switch ((
      major,
      minor,
    )) {
      (1, 1) => '1.1',
      (2, 0) => '2.0',
      _ => '$major.$minor',
    };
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
    _read(_handle);
  }

  // net/http first asks for data after the connection (including proxy and
  // TLS) is ready. An unsuccessful dial leaves the caller's stream untouched.
  Future<void> _supply() async {
    try {
      final input = _input ??= StreamIterator(source!);
      while (_chunk == null) {
        if (!await input.moveNext()) {
          if (!_finished) _upload(_handle, nullptr, 0);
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
        _upload(_handle, buffer, length);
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
        _cancel(_handle);
        _fail(error, stack);
      }
    }
  }

  void cancel() {
    if (_finished) return;
    _cancel(_handle);
    _fail(_exception(_Event.cancelled));
  }

  void _discard() {
    if (_finished) return;
    _cancel(_handle);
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
    if (_handle != nullptr) {
      _finalizer.detach(this);
      _finishRequest(_handle);
      _handle = nullptr;
    }
    _input?.cancel().ignore();
    _chunk = null;
    unawaited(_body?.close());
    onDone(this);
  }
}
