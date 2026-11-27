import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

const _asset = 'package:eh2pdf_core/ehviewer_tls';

final class _Session extends Opaque {}

typedef _Io = Int Function(Pointer<_Session>, Pointer<Uint8>, Int);
@Native<Pointer<_Session> Function(Pointer<Utf8>, Pointer<Uint8>, Size)>(
  symbol: 'ehv_new',
  assetId: _asset,
)
external Pointer<_Session> _create(
  Pointer<Utf8> origin,
  Pointer<Uint8> roots,
  int size,
);
@Native<Void Function(Pointer<_Session>)>(symbol: 'ehv_free', assetId: _asset)
external void _free(Pointer<_Session> ssl);
@Native<Int Function(Pointer<_Session>)>(
  symbol: 'ehv_handshake',
  assetId: _asset,
)
external int _handshake(Pointer<_Session> ssl);
@Native<_Io>(symbol: 'ehv_feed', assetId: _asset)
external int _feed(Pointer<_Session> ssl, Pointer<Uint8> data, int n);
@Native<_Io>(symbol: 'ehv_drain', assetId: _asset)
external int _drain(Pointer<_Session> ssl, Pointer<Uint8> data, int n);
@Native<_Io>(symbol: 'ehv_read', assetId: _asset)
external int _read(Pointer<_Session> ssl, Pointer<Uint8> data, int n);
@Native<_Io>(symbol: 'ehv_write', assetId: _asset)
external int _write(Pointer<_Session> ssl, Pointer<Uint8> data, int n);
@Native<Pointer<Utf8> Function(Pointer<_Session>)>(
  symbol: 'ehv_error',
  assetId: _asset,
)
external Pointer<Utf8> _error(Pointer<_Session> ssl);
@Native<Void Function(Pointer<_Session>)>(
  symbol: 'ehv_shutdown',
  assetId: _asset,
)
external void _shutdown(Pointer<_Session> ssl);

/// Upgrade an already connected address while verifying the original DNS name.
/// The future yields a plaintext socket only after chain and name validation.
Future<Socket> ehViewerTls(
  Socket tcp,
  String origin, {
  Uint8List? trustedRoots,
}) {
  final ssl = using((arena) {
    final pem = trustedRoots == null
        ? nullptr.cast<Uint8>()
        : arena<Uint8>(trustedRoots.length);
    if (trustedRoots != null)
      pem.asTypedList(trustedRoots.length).setAll(0, trustedRoots);
    return _create(
      origin.toNativeUtf8(allocator: arena),
      pem,
      trustedRoots?.length ?? 0,
    );
  });
  if (ssl == nullptr) {
    tcp.destroy();
    throw const TlsException('Could not initialize gallery TLS');
  }
  return _ViewerSocket(tcp, ssl, StreamController<Uint8List>()).open();
}

class _ViewerSocket extends StreamView<Uint8List> implements Socket {
  _ViewerSocket(this._tcp, this._ssl, this._input) : super(_input.stream);
  final Socket _tcp;
  final StreamController<Uint8List> _input;
  final Completer<Socket> _ready = Completer<Socket>();
  Pointer<_Session> _ssl;
  static const _size = 16384;
  final _buffer = malloc<Uint8>(_size);
  late final _bytes = _buffer.asTypedList(_size);
  late final StreamSubscription<Uint8List> _wire;
  bool _outputClosed = false;

  Future<Socket> open() {
    _wire = _tcp.listen(_receive, onError: _end, onDone: _end);
    _tcp.done.then<void>((_) {}, onError: _end);
    _input.onPause = _wire.pause;
    _input.onResume = _wire.resume;
    _input.onCancel = destroy;
    try {
      _advance();
    } catch (error, stack) {
      _end(error, stack);
    }
    return _ready.future;
  }

  void _receive(Uint8List chunk) {
    try {
      for (int offset = 0; offset < chunk.length && _ssl != nullptr;) {
        final count = math.min(chunk.length - offset, _size);
        _bytes.setRange(0, count, chunk, offset);
        if (_feed(_ssl, _buffer, count) != count) throw _failure();
        offset += count;
        _advance();
      }
    } catch (error, stack) {
      _end(error, stack);
    }
  }

  TlsException _failure() => HandshakeException(_error(_ssl).toDartString());

  void _advance() {
    if (!_ready.isCompleted) {
      final status = _handshake(_ssl);
      if (status < 0) throw _failure();
      _sendRecords();
      if (status == 0) return;
      _ready.complete(this);
    }
    while (_ssl != nullptr) {
      final count = _read(_ssl, _buffer, _size);
      if (count == -1) throw _failure();
      if (count > 0) _input.add(_bytes.sublist(0, count));
      _sendRecords();
      if (count == -2) _end();
      if (count <= 0) return;
    }
  }

  void _sendRecords() {
    int count;
    while ((count = _drain(_ssl, _buffer, _size)) > 0) {
      // Socket.add may retain its argument until a later event.
      _tcp.add(_bytes.sublist(0, count));
    }
    if (count < 0) throw _failure();
  }

  void _end([Object? error, StackTrace? stack]) {
    if (_ssl == nullptr) return;
    _free(_ssl);
    _ssl = nullptr;
    malloc.free(_buffer);
    _tcp.destroy();
    unawaited(_wire.cancel());
    if (!_ready.isCompleted) {
      _ready.completeError(
        error ??
            const HandshakeException(
              'Connection closed during gallery handshake',
            ),
        stack,
      );
    } else if (error != null) {
      _input.addError(error, stack);
    }
    unawaited(_input.close());
  }

  @override
  void add(List<int> data) {
    if (_ssl == nullptr || _outputClosed)
      throw const SocketException('Connection closed');
    try {
      for (int offset = 0; offset < data.length;) {
        final count = math.min(data.length - offset, _size);
        _bytes.setRange(0, count, data, offset);
        final written = _write(_ssl, _buffer, count);
        if (written <= 0) throw _failure();
        offset += written;
        _sendRecords();
      }
    } catch (error, stack) {
      _end(error, stack);
      rethrow;
    }
  }

  @override
  Future<void> addStream(Stream<List<int>> stream) async {
    await for (final bytes in stream) {
      add(bytes);
      await flush();
    }
  }

  @override
  Future<void> flush() => _tcp.flush();
  @override
  Future<void> close() async {
    if (_outputClosed || _ssl == nullptr) return;
    _outputClosed = true;
    try {
      _shutdown(_ssl);
      _sendRecords();
      await _tcp.close();
    } catch (error, stack) {
      _end(error, stack);
      rethrow;
    }
  }

  @override
  void destroy() => _end();
  @override
  Future<void> get done => _tcp.done.then<void>((_) {});
  @override
  void addError(Object error, [StackTrace? stackTrace]) =>
      _end(error, stackTrace);
  @override
  Encoding encoding = utf8;
  @override
  void write(Object? obj) => add(encoding.encode(obj.toString()));
  @override
  void writeAll(Iterable objects, [String separator = '']) =>
      write(objects.join(separator));
  @override
  void writeln([Object? obj = '']) => write('$obj\n');
  @override
  void writeCharCode(int code) => write(String.fromCharCode(code));
  @override
  InternetAddress get address => _tcp.address;
  @override
  InternetAddress get remoteAddress => _tcp.remoteAddress;
  @override
  int get port => _tcp.port;
  @override
  int get remotePort => _tcp.remotePort;
  @override
  bool setOption(SocketOption option, bool enabled) =>
      _tcp.setOption(option, enabled);
  @override
  Uint8List getRawOption(RawSocketOption option) => _tcp.getRawOption(option);
  @override
  void setRawOption(RawSocketOption option) => _tcp.setRawOption(option);
}
