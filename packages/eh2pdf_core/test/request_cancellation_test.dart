import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/client/eh.dart';
import 'package:eh2pdf_core/client/request_cancellation.dart';
import 'package:eh2pdf_core/download/archive_http.dart';
import 'package:test/test.dart';

class _Job extends CancelToken {
  int listeners = 0;

  @override
  Future<DioException> get whenCancel {
    listeners++;
    return super.whenCancel;
  }
}

void main() {
  test(
    'a job registers once and cancellation reaches all running requests',
    () async {
      final job = _Job();
      for (var i = 0; i < 128; i++) {
        await withRequestCancellation(job, (_) async {});
      }
      late CancelToken one;
      final first = withRequestCancellation(job, (token) {
        one = token!;
        one.requestOptions = RequestOptions(path: '/first');
        return one.whenCancel;
      });
      final second = withRequestCancellation(job, (token) => token!.whenCancel);
      expect(job.listeners, 1);
      expect(job.requestOptions!.path, '/first');
      one.cancel('paused');
      expect(one.cancelError, same(job.cancelError));
      expect(await first, same(job.cancelError));
      expect(await second, same(job.cancelError));
      await withRequestCancellation(job, (token) async {
        expect(token!.isCancelled, isTrue);
        expect(await token.whenCancel, same(job.cancelError));
      });
    },
  );

  test(
    'an HTTP error with a live body still follows job cancellation',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final client = EhClient.buildDio(proxy: 'direct');
      final release = Completer<void>();
      addTearDown(() async {
        release.complete();
        client.close(force: true);
        await server.close(force: true);
      });
      server.listen((request) async {
        request.response
          ..statusCode = 503
          ..bufferOutput = false
          ..contentLength = 12000
          ..add([1]);
        await request.response.flush();
        await release.future;
        await request.response.close().catchError((_) => request.response);
      });
      final job = CancelToken();
      try {
        await withRequestCancellation(
          job,
          (token) => client.get<ResponseBody>(
            'http://127.0.0.1:${server.port}/',
            options: Options(responseType: ResponseType.stream),
            cancelToken: token,
          ),
        );
        fail('expected HTTP 503');
      } on DioException catch (error) {
        expect(error.response!.statusCode, 503);
        final body = error.response!.data as ResponseBody;
        final stopped = expectLater(
          body.stream.drain<void>(),
          throwsA(
            isA<DioException>().having(
              (e) => e.type,
              'type',
              DioExceptionType.cancel,
            ),
          ),
        );
        job.cancel();
        await stopped;
      }
    },
  );

  test(
    'an unread archive and a streaming archive retain independent cancellation',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final client = EhClient.buildDio(proxy: 'direct');
      final release = Completer<void>();
      addTearDown(() async {
        release.complete();
        client.close(force: true);
        await server.close(force: true);
      });
      server.listen((request) async {
        request.response
          ..bufferOutput = false
          ..contentLength = 90000
          ..add([1]);
        await request.response.flush();
        await release.future;
        await request.response.close().catchError((_) => request.response);
      });
      final parent = CancelToken();
      final url = 'http://127.0.0.1:${server.port}/';
      final bodies = await Future.wait(
        List.generate(3, (_) async {
          final response = await archiveGet(
            client,
            url,
            options: Options(responseType: ResponseType.stream),
            cancelToken: parent,
          );
          return response.data!;
        }),
      );
      await cancelArchiveBody(bodies.first);
      expect(parent.isCancelled, isFalse);
      final seen = Completer<void>();
      final cancelled = throwsA(
        isA<DioException>().having(
          (error) => error.type,
          'type',
          DioExceptionType.cancel,
        ),
      );
      final reading = expectLater(
        bodies[1].stream.map((chunk) {
          if (!seen.isCompleted) seen.complete();
          return chunk;
        }).drain<void>(),
        cancelled,
      );
      await seen.future;
      parent.cancel('paused');
      await reading;
      await expectLater(bodies.last.stream.drain<void>(), cancelled);
    },
  );
}
