import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/client/eh.dart';
import 'package:test/test.dart';

HttpClientAdapter _adapter() {
  final client = EhClient.buildDio(proxy: 'direct');
  addTearDown(() => client.close(force: true));
  return client.httpClientAdapter;
}

Future<HttpServer> _serve(void Function(HttpRequest) handle) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  server.listen(handle);
  addTearDown(() => server.close(force: true));
  return server;
}

void main() {
  test(
    'response headers are available while the first body byte is pending',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final releaseBody = Completer<void>();
      addTearDown(() {
        if (!releaseBody.isCompleted) releaseBody.complete();
      });
      server.listen((socket) async {
        try {
          var headers = '';
          await for (final part in socket) {
            headers += ascii.decode(part);
            if (!headers.contains('\r\n\r\n')) continue;
            socket.write('HTTP/1.1 200 OK\r\nContent-Length: 4\r\n\r\n');
            await socket.flush();
            await releaseBody.future;
            socket.write('done');
            await socket.flush();
            break;
          }
        } finally {
          socket.destroy();
        }
      });

      final response = await _adapter()
          .fetch(
            RequestOptions(path: 'http://127.0.0.1:${server.port}/'),
            null,
            null,
          )
          .timeout(const Duration(seconds: 5));
      expect(response.contentLength, 4);
      releaseBody.complete();
      expect(await ascii.decodeStream(response.stream), 'done');
    },
  );

  test(
    'HTTP/1.1 preserves large response header values and repeated fields',
    () async {
      final value = 'abcdef01' * (64 * 1024);
      final server = await _serve((request) async {
        request.response.headers
          ..set('x-long', value)
          ..add('set-cookie', 'first=a')
          ..add('set-cookie', 'second=b');
        request.response.write('ok');
        await request.response.close();
      });
      final response = await _adapter().fetch(
        RequestOptions(path: 'http://127.0.0.1:${server.port}/'),
        null,
        null,
      );
      expect(response.headers['x-long']?.single, value);
      expect(response.headers['set-cookie'], ['first=a', 'second=b']);
      expect(await ascii.decodeStream(response.stream), 'ok');
    },
  );

  test('HTTP/1.1 preserves more than one hundred response headers', () async {
    final server = await _serve((request) async {
      for (var i = 0; i < 160; ++i) {
        request.response.headers.set('x-field-$i', 'value-$i');
      }
      await request.response.close();
    });
    final response = await _adapter().fetch(
      RequestOptions(path: 'http://127.0.0.1:${server.port}/'),
      null,
      null,
    );
    for (var i = 0; i < 160; ++i) {
      expect(response.headers['x-field-$i'], ['value-$i']);
    }
    await response.stream.drain<void>();
  });

  test(
    'a direct origin receives its own authorization without proxy credentials',
    () async {
      final received = <List<String?>>[];
      final server = await _serve((request) async {
        received.add([
          request.headers.value('authorization'),
          request.headers.value('proxy-authorization'),
        ]);
        await request.response.close();
      });
      final adapter = _adapter();
      for (final explicit in [false, true]) {
        final response = await adapter.fetch(
          RequestOptions(
            path: 'http://reader%40test:p%3A0@127.0.0.1:${server.port}/',
            headers: {
              'Proxy-Authorization': 'Basic proxy-fixture',
              if (explicit) 'Authorization': 'Bearer origin-fixture',
            },
          ),
          null,
          null,
        );
        await response.stream.drain<void>();
      }
      expect(received, [
        ['Basic ${base64.encode(ascii.encode('reader@test:p:0'))}', null],
        ['Bearer origin-fixture', null],
      ]);
    },
  );

  test('authenticated clients reuse only their own connections', () async {
    final received = <int, List<(String?, String?)>>{};
    final server = await _serve((request) async {
      final port = request.connectionInfo!.remotePort;
      received.putIfAbsent(port, () => []).add((
        request.headers.value('authorization'),
        request.headers.value('cookie'),
      ));
      request.response.write(port);
      await request.response.close();
    });
    final url = 'http://127.0.0.1:${server.port}/account';
    final clients = List.generate(3, (i) {
      final client = EhClient.buildDio(proxy: 'direct');
      addTearDown(() => client.close(force: true));
      client.options.headers.addAll({
        'Authorization': 'Bearer fixture-$i',
        'Cookie': 'session=$i',
      });
      return client;
    });
    Future<int> getPort(Dio client) async {
      final reply = await client.get<String>(
        url,
        options: Options(responseType: ResponseType.plain),
      );
      return int.parse(reply.data!);
    }

    final first = [for (final client in clients) await getPort(client)];
    final second = await Future.wait(clients.reversed.map(getPort));
    expect(first.toSet(), hasLength(clients.length));
    expect(second, first.reversed.toList());
    for (var i = 0; i < clients.length; i++) {
      final identity = ('Bearer fixture-$i', 'session=$i');
      expect(received[first[i]], [identity, identity]);
    }
  });

  test(
    'a declared response length that exceeds the body is reported as an error',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      server.listen((socket) async {
        try {
          await socket.first;
          socket.write('HTTP/1.1 200 OK\r\nContent-Length: 8\r\n\r\nshort');
          await socket.flush();
        } finally {
          socket.destroy();
        }
      });
      final response = await _adapter().fetch(
        RequestOptions(path: 'http://127.0.0.1:${server.port}/'),
        null,
        null,
      );
      expect(response.statusCode, HttpStatus.ok);
      expect(response.contentLength, 8);
      final bytes = <int>[];
      await expectLater(
        response.stream.forEach(bytes.addAll),
        throwsA(
          isA<DioException>().having(
            (error) => error.type,
            'type',
            DioExceptionType.connectionError,
          ),
        ),
      );
      expect(ascii.decode(bytes), 'short');
    },
  );

  test(
    'HEAD preserves the declared representation length and ends with an empty body',
    () async {
      final server = await _serve((request) async {
        request.response.contentLength = 987654;
        await request.response.close();
      });
      final response = await _adapter().fetch(
        RequestOptions(
          method: 'HEAD',
          path: 'http://127.0.0.1:${server.port}/',
        ),
        null,
        null,
      );
      expect(response.statusCode, HttpStatus.ok);
      expect(response.contentLength, 987654);
      expect(await response.stream.expand((chunk) => chunk).isEmpty, isTrue);
    },
  );

  test(
    'chunked gzip verifies every member and reports a damaged final checksum',
    () async {
      final first = gzip.encode(ascii.encode('first'));
      final second = gzip.encode(ascii.encode('second'));
      final broken = second.toList();
      broken[broken.length - 8] ^= 1;
      final server = await _serve((request) async {
        final response = request.response;
        response.bufferOutput = false;
        response.headers
          ..chunkedTransferEncoding = true
          ..set('content-encoding', 'gzip');
        response.add(first);
        await response.flush();
        response.add(request.uri.path == '/corrupt' ? broken : second);
        await response.close();
      });
      final adapter = _adapter();
      Future<String> fetch(String path) async {
        final response = await adapter.fetch(
          RequestOptions(path: 'http://127.0.0.1:${server.port}/$path'),
          null,
          null,
        );
        expect(response.headers['content-encoding'], ['gzip']);
        return ascii.decodeStream(response.stream);
      }

      expect(await fetch('valid'), 'firstsecond');
      await expectLater(fetch('corrupt'), throwsA(isA<DioException>()));
      expect(await fetch('after-error'), 'firstsecond');
    },
  );
}
