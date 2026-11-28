import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/client/native_http.dart';
import 'package:eh2pdf_core/client/source_dio.dart';
import 'package:eh2pdf_core/diagnostics.dart';
import 'package:test/test.dart';

Future<HttpServer> _server(void Function(HttpRequest) handle) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen(handle);
  addTearDown(() => server.close(force: true));
  return server;
}

Uri _uri(HttpServer server, [String path = '/']) =>
    Uri.http('127.0.0.1:${server.port}', path);

Matcher _failure(DioExceptionType type) =>
    isA<DioException>().having((e) => e.type, 'type', type);

Future<void> _waitForHeaders(String url) async {
  final adapter = NativeHttpClientAdapter(proxy: 'direct');
  try {
    final response = await adapter.fetch(RequestOptions(path: url), null, null);
    await response.stream.drain<void>();
  } finally {
    adapter.close(force: true);
  }
}

void main() {
  test(
    'binary uploads and downloads preserve bytes across native chunks',
    () async {
      final server = await _server((request) async {
        final body = BytesBuilder();
        await for (final bytes in request) {
          body.add(bytes);
        }
        final bytes = body.takeBytes();
        request.response.contentLength = bytes.length;
        request.response.add(bytes);
        await request.response.close();
      });
      final adapter = NativeHttpClientAdapter(proxy: 'direct');
      addTearDown(() => adapter.close(force: true));
      final bytes = Uint8List(128 * 1024 + 9);
      for (var i = 0; i < bytes.length; i++) {
        bytes[i] = i & 0xff;
      }
      final reply = await adapter.fetch(
        RequestOptions(
          path: _uri(server).toString(),
          method: 'POST',
          headers: {'Content-Length': bytes.length},
        ),
        Stream.fromIterable([Uint8List(0), bytes, Uint8List(0)]),
        null,
      );
      final received = BytesBuilder();
      await for (final chunk in reply.stream) {
        received.add(chunk);
      }
      expect(received.takeBytes(), orderedEquals(bytes));
    },
  );

  test(
    'request fields and default user agents are isolated per adapter',
    () async {
      final received = <String>[];
      final server = await _server((r) async {
        received.add(r.headers.value('user-agent')!);
        expect(r.headers['x-empty'], ['']);
        r.response.write('ok');
        await r.response.close();
      });
      final one = NativeHttpClientAdapter(proxy: 'direct', userAgent: 'one');
      final two = NativeHttpClientAdapter(proxy: 'direct', userAgent: 'two');
      addTearDown(() {
        one.close(force: true);
        two.close(force: true);
      });
      Future<String> read(
        NativeHttpClientAdapter adapter,
        Map<String, dynamic> headers,
      ) async {
        final reply = await adapter.fetch(
          RequestOptions(
            path: _uri(server).toString(),
            headers: {'x-empty': '', ...headers},
          ),
          null,
          null,
        );
        return utf8.decodeStream(reply.stream);
      }

      for (final separator in ['\x00', '\x01']) {
        await expectLater(
          read(one, {'x-bad': 'secret${separator}x-injected'}),
          throwsA(
            isA<DioException>().having(
              (e) => '${e.error}',
              'message',
              isNot(contains('secret')),
            ),
          ),
        );
      }
      await Future.wait([
        read(one, {}),
        read(two, {}),
        read(one, {'uSeR-AGEnt': 'explicit'}),
      ]);
      expect(received, unorderedEquals(['one', 'two', 'explicit']));
    },
  );

  test(
    'killing an isolate closes a socket waiting for response headers',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final entered = Completer<void>();
      final peerClosed = Completer<void>();
      server.listen((socket) {
        addTearDown(socket.destroy);
        socket.listen(
          (_) {
            if (!entered.isCompleted) entered.complete();
          },
          onDone: () {
            socket.destroy();
            peerClosed.complete();
          },
        );
      });
      final worker = await Isolate.spawn(
        _waitForHeaders,
        'http://127.0.0.1:${server.port}/',
      );
      addTearDown(() => worker.kill(priority: Isolate.immediate));
      await entered.future.timeout(const Duration(seconds: 5));
      worker.kill(priority: Isolate.immediate);
      await peerClosed.future.timeout(const Duration(seconds: 5));
    },
  );

  test(
    'response preserves UTF-8 fields, empty values and repeated headers',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((socket) {
        socket.listen((_) {
          socket.add(
            utf8.encode(
              'HTTP/1.1 200 雪\r\n'
              'X-Test: \ufeffstart\r\nX-Test: 雪\r\nX-Empty:\r\nX-Invalid: ',
            ),
          );
          socket.add([0xe2, 0x82]);
          socket.add(ascii.encode('\r\nContent-Length: 2\r\n\r\nok'));
          socket.close();
        });
      });
      final a = NativeHttpClientAdapter(proxy: 'direct');
      addTearDown(() => a.close(force: true));
      final reply = await a.fetch(
        RequestOptions(path: 'http://127.0.0.1:${server.port}/'),
        null,
        null,
      );
      expect(reply.statusMessage, '雪');
      expect(reply.headers['x-test'], ['\ufeffstart', '雪']);
      expect(reply.headers['x-empty'], ['']);
      expect(reply.headers['x-invalid'], ['\ufffd\ufffd']);
      expect(await utf8.decodeStream(reply.stream), 'ok');
    },
  );

  test(
    'refused proxy connections retain their cause and redact credentials',
    () async {
      final unused = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      final port = unused.port;
      await unused.close();
      final a = NativeHttpClientAdapter(
        proxy: 'http://member:private-password@127.0.0.1:$port',
      );
      addTearDown(() => a.close(force: true));
      try {
        await a.fetch(
          RequestOptions(
            path: 'https://fixture.invalid/private?token=private-token',
          ),
          null,
          null,
        );
        fail('closed proxy unexpectedly accepted a connection');
      } on DioException catch (e) {
        expect(e.type, DioExceptionType.connectionError);
        expect(e.error, isA<SocketException>());
        expect(diagnosticError(e), contains('connection refused'));
        expect(
          '${e.error} $e ${diagnosticError(e)}',
          isNot(contains('private')),
        );
      }
    },
  );
  test('manual and detected proxies preserve explicit and default ports', () {
    expect(normalizeHttpProxy('http://proxy.example:80').port, 80);
    expect(normalizeHttpProxy('http://proxy.example').port, 8080);
    expect(normalizeHttpProxy('proxy.example', systemProxy: true).port, 80);
    expect(normalizeHttpProxy('socks5h://[::1]').port, 1080);
    final proxy = normalizeHttpProxy('https://user:p%40ss@[::1]:8443');
    expect(proxy.host, '::1');
    expect(proxy.userInfo, 'user:p%40ss');
    expect(proxy.port, 8443);
    expect(
      () => normalizeHttpProxy('http://proxy.example:90000'),
      throwsFormatException,
    );
  });

  test('explicit zero-length uploads stay zero on the wire', () async {
    final lengths = <int>[];
    final server = await _server((r) async {
      lengths.add(r.contentLength);
      await r.drain<void>();
      r.response.contentLength = 0;
      await r.response.close();
    });
    final a = NativeHttpClientAdapter(proxy: 'direct');
    addTearDown(() => a.close(force: true));
    final reply = await a.fetch(
      RequestOptions(
        path: _uri(server).toString(),
        method: 'POST',
        headers: {'Content-Length': '0'},
      ),
      Stream.value(Uint8List(0)),
      null,
    );
    await reply.stream.drain<void>();
    expect(lengths, [0]);
  });

  test(
    'preserveHeaderCase keeps signed source headers on the HTTP/1 wire',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final wire = Completer<List<String>>();
      server.listen((socket) {
        var head = '';
        socket.listen((chunk) {
          if (wire.isCompleted) return;
          head += String.fromCharCodes(chunk);
          if (!head.contains('\r\n\r\n')) return;
          wire.complete(head.split('\r\n'));
          socket.write('HTTP/1.1 200 OK\r\nContent-Length: 2\r\n\r\nok');
          socket.close();
        });
      });
      final a = NativeHttpClientAdapter(proxy: 'direct');
      addTearDown(() => a.close(force: true));
      final response = await a.fetch(
        RequestOptions(
          path: 'http://127.0.0.1:${server.port}/',
          preserveHeaderCase: true,
          headers: {
            'x-Fixture-Sig': ['first', 'second'],
          },
        ),
        null,
        null,
      );
      expect(NativeHttpClientAdapter.hasCompleteBody(response), isTrue);
      expect(await utf8.decodeStream(response.stream), 'ok');
      expect(
        await wire.future,
        containsAll(['x-Fixture-Sig: first', 'x-Fixture-Sig: second']),
      );
    },
  );
  test(
    'Dio reuses connections and preserves signed headers, gzip and cookies',
    () async {
      final ports = <int>{};
      final uploaded = <int>[];
      final headers = <String?>[];
      final data = Uint8List.fromList(List.generate(180000, (i) => i % 251));
      final digest = data.fold<int>(0, (a, b) => a + b);
      final compressed = gzip.encode(utf8.encode('decoded response'));
      final server = await _server((request) async {
        ports.add(request.connectionInfo!.remotePort);
        headers.add(request.headers.value('authorization'));
        expect(request.headers.value('accept-encoding'), 'gzip');
        expect(request.headers.value('user-agent'), 'source-client');
        final bytes = await request.fold<int>(
          0,
          (total, chunk) => total + chunk.fold<int>(0, (a, b) => a + b),
        );
        uploaded.add(bytes);
        request.response.headers
          ..add('set-cookie', 'first=a; Path=/')
          ..add('set-cookie', 'second=b; Path=/')
          ..set('content-encoding', 'gzip');
        request.response.contentLength = compressed.length;
        request.response.add(compressed);
        await request.response.close();
      });
      final dio = Dio()
        ..httpClientAdapter = NativeHttpClientAdapter(
          proxy: 'direct',
          userAgent: 'source-client',
        );
      addTearDown(() => dio.close(force: true));
      for (var i = 0; i < 6; i++) {
        final response = await dio.postUri<String>(
          _uri(server),
          data: Stream.fromIterable([Uint8List(0), data]),
          options: Options(
            responseType: ResponseType.plain,
            headers: {
              'Authorization': 'Bearer fixture',
              'Accept-Encoding': 'gzip',
              'Content-Length': data.length,
            },
          ),
        );
        expect(response.data, 'decoded response');
        expect(response.headers['set-cookie'], [
          'first=a; Path=/',
          'second=b; Path=/',
        ]);
        expect(
          response.headers.value('content-length'),
          '${compressed.length}',
        );
        expect(response.headers.value('content-encoding'), 'gzip');
        expect(response.extra[HttpClientAdapter.extraKeyHttpVersion], '1.1');
      }
      expect(ports, hasLength(1));
      expect(uploaded, everyElement(digest));
      expect(headers, everyElement('Bearer fixture'));
    },
  );

  test('streaming responses preserve Dio header map ownership', () async {
    final server = await _server((request) async {
      request.response.headers.add('x-source', 'one');
      request.response.write('ok');
      await request.response.close();
    });
    final dio = SourceDioClient(BaseOptions())
      ..httpClientAdapter = NativeHttpClientAdapter(proxy: 'direct');
    addTearDown(() => dio.close(force: true));
    final options = Options(responseType: ResponseType.stream);
    final typed = await dio.getUri<ResponseBody>(_uri(server), options: options);
    final body = typed.data!;
    expect(typed.headers['X-Source'], same(body.headers['x-SOURCE']));
    typed.headers.removeAll('X-Source');
    expect(body.headers['X-Source'], ['one']);
    await body.stream.drain<void>();

    final untyped = await dio.getUri<dynamic>(_uri(server), options: options);
    final raw = untyped.data as ResponseBody;
    expect(untyped.headers.map, same(raw.headers));
    await raw.stream.drain<void>();
  });

  test('a redirect to another origin strips credentials and records the destination', () async {
    final landed = <Map<String, String?>>[];
    final destination = await _server((r) async {
      landed.add({
        for (final name in ['cookie', 'authorization', 'proxy-authorization'])
          name: r.headers.value(name),
      });
      r.response.write(r.method);
      await r.response.close();
    });
    final origin = await _server((r) async {
      await r.drain<void>();
      r.response.statusCode = 303;
      r.response.headers.set('location', _uri(destination, '/land'));
      await r.response.close();
    });
    final a = NativeHttpClientAdapter(proxy: 'direct');
    addTearDown(() => a.close(force: true));
    final response = await a.fetch(
      RequestOptions(
        path: _uri(origin).toString(),
        method: 'POST',
        headers: {
          'cookie': 'private=true',
          'authorization': 'Bearer fixture',
          'proxy-authorization': 'fixture',
        },
      ),
      Stream.value(utf8.encode('payload')),
      null,
    );
    expect(await utf8.decodeStream(response.stream), 'GET');
    expect(landed.single.values, everyElement(isNull));
    expect(response.isRedirect, isTrue);
    expect(response.redirects!.single.location, _uri(destination, '/land'));
  });

  test('cancelling a streamed request leaves another request alive through graceful close', () async {
    final stalled = Completer<void>();
    final release = Completer<void>();
    final server = await _server((r) async {
      if (r.uri.path == '/slow') {
        r.response.bufferOutput = false;
        r.response.contentLength = 9;
        r.response.write('first');
        await r.response.flush();
        stalled.complete();
      }
      await release.future;
      r.response.write('last');
      await r.response.close();
    });
    final a = NativeHttpClientAdapter(proxy: 'direct');
    addTearDown(() => a.close(force: true));
    final token = Completer<void>();
    final slow = await a.fetch(
      RequestOptions(path: _uri(server, '/slow').toString()),
      null,
      token.future,
    );
    expect(NativeHttpClientAdapter.hasCompleteBody(slow), isFalse);
    final other = a.fetch(
      RequestOptions(path: _uri(server).toString()),
      null,
      null,
    );
    final seen = Completer<void>();
    final cancelled = expectLater(
      slow.stream.map((bytes) {
        if (!seen.isCompleted) seen.complete();
        return bytes;
      }),
      emitsInOrder([
        isA<Uint8List>(),
        emitsError(_failure(DioExceptionType.cancel)),
        emitsDone,
      ]),
    );
    await stalled.future;
    await seen.future;
    a.close();
    await expectLater(
      a.fetch(RequestOptions(path: _uri(server).toString()), null, null),
      throwsStateError,
    );
    token.complete();
    await cancelled;
    release.complete();
    expect(await utf8.decodeStream((await other).stream), 'last');
  });

  test('force close after graceful close interrupts a paused body', () async {
    final release = Completer<void>();
    final server = await _server((r) async {
      r.response.bufferOutput = false;
      r.response.contentLength = 100000;
      r.response.add([1]);
      await r.response.flush();
      await release.future;
      r.response.add(Uint8List(99999));
      await r.response.close();
    });
    final a = NativeHttpClientAdapter(proxy: 'direct');
    addTearDown(() {
      release.complete();
      a.close(force: true);
    });
    final response = await a.fetch(
      RequestOptions(path: _uri(server).toString()),
      null,
      null,
    );
    final seen = Completer<void>();
    final error = Completer<Object>();
    late StreamSubscription<Uint8List> sub;
    sub = response.stream.listen((_) {
      sub.pause();
      seen.complete();
    }, onError: error.complete);
    await seen.future;
    a.close();
    a.close(force: true);
    sub.resume();
    expect(await error.future, _failure(DioExceptionType.cancel));
    await sub.cancel();
  });

  test(
    'a stalled TLS handshake times out before subscribing to the upload',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final peerClosed = Completer<void>();
      server.listen((socket) {
        socket.listen(
          (_) {},
          onDone: () {
            socket.destroy();
            peerClosed.complete();
          },
        );
      });
      var listened = false;
      final input = StreamController<Uint8List>(
        onListen: () => listened = true,
      );
      final a = NativeHttpClientAdapter(proxy: 'direct');
      addTearDown(() => a.close(force: true));
      final request = a.fetch(
        RequestOptions(
          method: 'POST',
          path: 'https://127.0.0.1:${server.port}/login',
          connectTimeout: const Duration(milliseconds: 250),
        ),
        input.stream,
        null,
      );
      await expectLater(
        request,
        throwsA(_failure(DioExceptionType.connectionTimeout)),
      );
      expect(listened, isFalse);
      await peerClosed.future.timeout(const Duration(seconds: 3));
    },
  );

  test('send and receive timeouts preserve their phase', () async {
    final release = Completer<void>();
    final server = await _server((r) async {
      if (r.uri.path == '/body') {
        r.response.bufferOutput = false;
        r.response.contentLength = 8;
        r.response.write('part');
        await r.response.flush();
      }
      await release.future;
      if (r.uri.path == '/body') r.response.write('done');
      await r.response.close();
    });
    final a = NativeHttpClientAdapter(proxy: 'direct');
    addTearDown(() {
      release.complete();
      a.close(force: true);
    });
    const limit = Duration(milliseconds: 90);
    final upload = StreamController<Uint8List>();
    final sending = a.fetch(
      RequestOptions(
        path: _uri(server).toString(),
        method: 'POST',
        sendTimeout: limit,
      ),
      upload.stream,
      null,
    );
    await expectLater(sending, throwsA(_failure(DioExceptionType.sendTimeout)));
    await upload.close();
    final waiting = a.fetch(
      RequestOptions(path: _uri(server).toString(), receiveTimeout: limit),
      null,
      null,
    );
    await expectLater(
      waiting,
      throwsA(_failure(DioExceptionType.receiveTimeout)),
    );
    final streaming = await a.fetch(
      RequestOptions(
        path: _uri(server, '/body').toString(),
        receiveTimeout: limit,
      ),
      null,
      null,
    );
    await expectLater(
      streaming.stream,
      emitsInOrder([
        isA<Uint8List>(),
        emitsError(_failure(DioExceptionType.receiveTimeout)),
        emitsDone,
      ]),
    );
  });
}
