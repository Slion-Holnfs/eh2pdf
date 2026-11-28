import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/client/eh.dart';
import 'package:eh2pdf_core/client/source_redirects.dart';
import 'package:test/test.dart';

class _CustomRequestOptions extends RequestOptions {
  _CustomRequestOptions() : super(path: 'https://example.com/raw');

  @override
  Uri get uri => Uri.https('example.com', '/overridden');
}

void main() {
  late HttpServer server;
  late Dio client;
  late String origin;
  Options streamOptions({bool errorBody = true}) => Options(
    responseType: ResponseType.stream,
    receiveDataWhenStatusError: errorBody,
  );

  setUp(() async {
    server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    origin = 'http://127.0.0.1:${server.port}';
    client = EhClient.buildDio(proxy: 'direct');
  });
  tearDown(() async {
    client.close(force: true);
    await server.close(force: true);
  });

  test('source URL resolution matches Dio for complete and composed URLs', () {
    for (final request in [
      RequestOptions(path: 'https://[::1]:8080/a/../雪%2Fb?q=%2F%2B#part'),
      RequestOptions(path: 'http://example.com/a/./b/../?'),
      RequestOptions(
        baseUrl: 'https://example.com/catalog/',
        path: 'a/../entry?tag=A',
        queryParameters: {
          'tag': ['B C', '雪'],
        },
      ),
      _CustomRequestOptions(),
    ]) {
      expect(sourceRequestUri(request).toString(), request.uri.toString());
    }
  });

  test('redirects resolve against the URI sent on the preceding hop', () async {
    final tags = ['before'];
    final received = <Uri>[];
    server.listen((request) async {
      received.add(request.uri);
      if (received.length == 1) {
        tags[0] = 'after';
        await request.response.redirect(Uri.parse('#final'));
      } else {
        request.response
          ..contentLength = 2
          ..write('ok');
        await request.response.close();
      }
    });
    final response = await client.get<ResponseBody>(
      '$origin/dir/../image?part=A%2FB',
      queryParameters: {'tag': tags},
      options: streamOptions(),
    );
    expect(await utf8.decodeStream(response.data!.stream), 'ok');
    expect(received, hasLength(2));
    expect(received.first, Uri.parse('/image?part=A%2FB&tag=before'));
    expect(received.last, received.first);
    expect(response.realUri.fragment, 'final');
  });

  test(
    'stream downloads preserve redirect metadata and optional error bodies',
    () async {
      server.listen((request) async {
        if (request.uri.path == '/first') {
          await request.response.redirect(Uri.parse('$origin/last'));
          return;
        }
        request.response
          ..statusCode = request.uri.path == '/last' ? 200 : 400
          ..headers.set('X-Page', 'last')
          ..contentLength = 4
          ..write('page');
        await request.response.close();
      });
      final ok = await client.get<ResponseBody>(
        '$origin/first',
        options: streamOptions(),
      );
      expect(ok.realUri.path, '/last');
      expect(ok.isRedirect, isTrue);
      expect(ok.headers.value('x-page'), 'last');
      ok.headers.set('x-local', 'changed');
      expect(ok.data!.headers.containsKey('x-local'), isFalse);
      expect(ok.extra[HttpClientAdapter.extraKeyHttpVersion], '1.1');
      expect(await utf8.decodeStream(ok.data!.stream), 'page');
      for (final include in [false, true]) {
        try {
          await client.get<ResponseBody>(
            '$origin/error',
            options: streamOptions(errorBody: include),
          );
          fail('expected HTTP error');
        } on DioException catch (error) {
          expect(error.type, DioExceptionType.badResponse);
          expect(error.response!.statusCode, 400);
          final data = error.response!.data as ResponseBody?;
          if (include) {
            expect(await utf8.decodeStream(data!.stream), 'page');
          } else {
            expect(data, isNull);
          }
        }
      }
    },
  );

  test(
    'progress, cancellation and custom interceptors still reach the caller',
    () async {
      final release = Completer<void>();
      addTearDown(() => release.complete());
      server.listen((request) async {
        if (request.uri.path == '/live') {
          request.response
            ..bufferOutput = false
            ..contentLength = 20000
            ..add([1]);
          await request.response.flush();
          await release.future;
          await request.response.close().catchError((_) => request.response);
          return;
        }
        final mark = request.headers.value('x-interceptor') ?? 'none';
        request.response
          ..contentLength = mark.length
          ..write(mark);
        await request.response.close();
      });
      final token = CancelToken();
      final firstChunk = Completer<void>();
      final streamed = await client.get<ResponseBody>(
        '$origin/live',
        options: streamOptions(),
        cancelToken: token,
        onReceiveProgress: (received, total) {
          expect(total, 20000);
          if (received == 1 && !firstChunk.isCompleted) firstChunk.complete();
        },
      );
      final failure = expectLater(
        streamed.data!.stream.drain<void>(),
        throwsA(
          isA<DioException>().having(
            (e) => e.type,
            'type',
            DioExceptionType.cancel,
          ),
        ),
      );
      await firstChunk.future;
      token.cancel('user cancelled');
      await failure;
      client.interceptors.add(
        InterceptorsWrapper(
          onRequest: (options, handler) {
            options.headers['x-interceptor'] = 'custom';
            handler.next(options);
          },
        ),
      );
      final intercepted = await client.get<ResponseBody>(
        origin,
        options: streamOptions(),
      );
      expect(await utf8.decodeStream(intercepted.data!.stream), 'custom');
    },
  );

  test(
    'cancellation wins before dispatch and during status validation',
    () async {
      final paths = <String>[];
      server.listen((request) async {
        paths.add(request.uri.path);
        request.response
          ..contentLength = 2
          ..write('ok');
        await request.response.close();
      });
      final cancelled = throwsA(
        isA<DioException>().having(
          (e) => e.type,
          'type',
          DioExceptionType.cancel,
        ),
      );
      final early = CancelToken();
      final pending = client.get<ResponseBody>(
        '$origin/early',
        options: streamOptions(),
        cancelToken: early,
      );
      early.cancel();
      await expectLater(pending, cancelled);
      for (final accepted in [true, false]) {
        final token = CancelToken();
        final during = client.get<ResponseBody>(
          '$origin/validate',
          cancelToken: token,
          options: Options(
            responseType: ResponseType.stream,
            validateStatus: (_) {
              token.cancel();
              return accepted;
            },
          ),
        );
        await expectLater(during, cancelled);
      }
      expect(paths, ['/validate', '/validate']);
    },
  );
}
