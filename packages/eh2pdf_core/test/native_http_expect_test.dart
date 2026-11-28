import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/client/native_http.dart';
import 'package:test/test.dart';

void main() {
  for (final accept in [true, false]) {
    test(
      'Expect waits for 100 and skips a rejected upload (accept=$accept)',
      () async {
        final listener = await ServerSocket.bind(
          InternetAddress.loopbackIPv4,
          0,
        );
        addTearDown(listener.close);
        final ready = Completer<Socket>();
        final payload = ascii.encode('sample-body');
        final seen = <int>[];
        listener.listen((socket) {
          addTearDown(socket.destroy);
          var head = '';
          var gotHead = false;
          socket.listen((data) {
            if (!gotHead) {
              head += ascii.decode(data);
              final split = head.indexOf('\r\n\r\n');
              if (split < 0) return;
              expect(head.toLowerCase(), contains('expect: 100-continue\r\n'));
              seen.addAll(ascii.encode(head.substring(split + 4)));
              gotHead = true;
              ready.complete(socket);
            } else {
              seen.addAll(data);
            }
            if (accept && seen.length == payload.length) {
              socket.write('HTTP/1.1 200 OK\r\nContent-Length: 0\r\n\r\n');
            }
          });
        });

        var subscriptions = 0;
        final body = Stream<Uint8List>.multi((out) {
          subscriptions++;
          out.add(payload);
          out.close();
        });
        final adapter = NativeHttpClientAdapter(proxy: 'direct');
        addTearDown(() => adapter.close(force: true));
        final result = adapter.fetch(
          RequestOptions(
            path: 'http://127.0.0.1:${listener.port}/upload',
            method: 'POST',
            headers: {
              'Content-Length': payload.length,
              'Expect': '100-continue',
            },
            receiveTimeout: const Duration(seconds: 5),
          ),
          body,
          null,
        );
        final socket = await ready.future.timeout(const Duration(seconds: 5));
        expect(seen, isEmpty);
        expect(subscriptions, 0);
        if (accept) {
          socket.write('HTTP/1.1 100 Continue\r\n\r\n');
        } else {
          socket.write(
            'HTTP/1.1 417 Expectation Failed\r\nConnection: close\r\nContent-Length: 0\r\n\r\n',
          );
        }
        final reply = await result;
        await reply.stream.drain<void>();
        expect(reply.statusCode, accept ? 200 : 417);
        expect(subscriptions, accept ? 1 : 0);
        expect(seen, accept ? orderedEquals(payload) : isEmpty);
      },
    );
  }
}
