import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/client/native_http.dart';
import 'package:test/test.dart';

Future<({List<int> ports, DioExceptionType? error, String body, int streams})>
_request({
  String method = 'GET',
  bool upload = false,
  bool keyed = false,
  bool warm = true,
  String prefix = '',
  int failures = 1,
}) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  final adapter = NativeHttpClientAdapter(proxy: 'direct');
  final root = 'http://127.0.0.1:${server.port}';
  final ports = <int>[];
  int? warmPort;
  server.listen((r) async {
    if (r.uri.path == '/warm') {
      warmPort = r.connectionInfo!.remotePort;
      r.response.contentLength = 1;
      r.response.write('w');
      await r.response.close();
      return;
    }
    ports.add(r.connectionInfo!.remotePort);
    if (warm && ports.length == 1) expect(ports.first, warmPort);
    expect(r.uri.toString(), '/target?q=1');
    expect(r.headers.value('authorization'), 'Bearer fixture');
    expect(r.headers.value('range'), 'bytes=0-1');
    expect(await utf8.decodeStream(r), upload ? 'data' : '');
    if (ports.length <= failures) {
      final socket = await r.response.detachSocket(writeHeaders: false);
      socket.write(prefix);
      await socket.flush();
      await socket.close();
      socket.destroy();
      return;
    }
    r.response.contentLength = 2;
    r.response.write('ok');
    await r.response.close();
  });
  const timeout = Duration(seconds: 3);
  try {
    if (warm) {
      final first = await adapter.fetch(
        RequestOptions(path: '$root/warm'),
        null,
        null,
      );
      expect(await utf8.decodeStream(first.stream), 'w');
    }
    var streams = 0;
    final payload = upload
        ? Stream<Uint8List>.multi((out) {
            streams++;
            out.add(utf8.encode('data'));
            out.close();
          })
        : null;
    final bytes = BytesBuilder();
    DioExceptionType? error;
    try {
      final reply = await adapter.fetch(
        RequestOptions(
          path: '$root/target?q=1',
          method: method,
          connectTimeout: timeout,
          receiveTimeout: timeout,
          headers: {
            'Authorization': 'Bearer fixture',
            'Range': 'bytes=0-1',
            if (keyed) 'X-Idempotency-Key': <String>[],
            if (upload) 'Content-Length': 4,
          },
        ),
        payload,
        null,
      );
      await for (final chunk in reply.stream) {
        bytes.add(chunk);
      }
    } on DioException catch (e) {
      error = e.type;
    }
    return (
      ports: ports,
      error: error,
      body: utf8.decode(bytes.takeBytes()),
      streams: streams,
    );
  } finally {
    adapter.close(force: true);
    await server.close(force: true);
  }
}

void main() {
  test(
    'a reused HTTP/1 connection with no reply retries a replayable request once',
    () async {
      for (final method in ['GET', 'HEAD', 'OPTIONS', 'TRACE', 'POST']) {
        final result = await _request(method: method, keyed: method == 'POST');
        expect(result.error, isNull);
        expect(result.body, method == 'HEAD' ? '' : 'ok');
        expect(result.ports.toSet(), hasLength(2));
      }
      final twice = await _request(failures: 2);
      expect(twice.error, DioExceptionType.connectionError);
      expect(twice.ports.toSet(), hasLength(2));
    },
  );

  test(
    'fresh connections, non-idempotent methods and uploads preserve their failure',
    () async {
      final fresh = await _request(warm: false);
      final post = await _request(method: 'POST');
      final body = await _request(method: 'POST', upload: true, keyed: true);
      for (final r in [fresh, post, body]) {
        expect(r.error, DioExceptionType.connectionError);
        expect(r.ports, hasLength(1));
      }
      expect(body.streams, 1);
    },
  );

  test(
    'bytes from any HTTP/1 response prevent replay and a partial body remains visible',
    () async {
      for (final prefix in [
        'HTTP/1.',
        'HTTP/1.1 103 Early Hints\r\nX-Hint: a\r\n\r\n',
        'HTTP/1.1 200 OK\r\nContent-Length: 16000\r\n\r\nabc',
      ]) {
        final r = await _request(prefix: prefix);
        expect(r.ports, hasLength(1));
        expect(r.error, DioExceptionType.connectionError);
        expect(r.body, prefix.endsWith('abc') ? 'abc' : '');
      }
    },
  );
}
