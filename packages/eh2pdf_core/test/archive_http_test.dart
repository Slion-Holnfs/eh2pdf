import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' as ar;
import 'package:dio/dio.dart';
import 'package:eh2pdf_core/download/archive_http.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

/// 用真实 TCP 检查线上请求头；mock HttpClientAdapter 看不到 Dio 改写大小写。
class _CaseSensitiveArchiveServer {
  _CaseSensitiveArchiveServer(this.server, this.bytes) {
    server.listen((socket) {
      sockets.add(socket);
      var request = '';
      var replied = false;
      socket.listen((data) {
        request += latin1.decode(data);
        if (replied || !request.contains('\r\n\r\n')) return;
        replied = true;
        requests.add(request);
        String header;
        List<int> body;
        if (request.startsWith('HEAD ')) {
          // 复现真实节点：HEAD 200 不声明大小/Accept-Ranges。
          header = 'HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n';
          body = [];
        } else {
          final match =
              RegExp(r'^Range: bytes=(\d+)-(\d*)\r?$', multiLine: true)
                  .firstMatch(request);
          final start = match == null ? 0 : int.parse(match.group(1)!);
          final end = match == null || match.group(2)!.isEmpty
              ? bytes.length - 1
              : int.parse(match.group(2)!);
          body = bytes.sublist(start, end + 1);
          header =
              'HTTP/1.1 ${match == null ? '200 OK' : '206 Partial Content'}\r\n'
              'Content-Length: ${body.length}\r\n'
              '${match == null ? '' : 'Content-Range: bytes $start-$end/${bytes.length}\r\n'}'
              'Connection: close\r\n\r\n';
        }
        socket.add(latin1.encode(header));
        socket.add(body);
        unawaited(socket.close().then<void>((_) {}, onError: (_) {}));
      }, onError: (_) {}, onDone: () => sockets.remove(socket));
    });
  }

  final ServerSocket server;
  final Uint8List bytes;
  final requests = <String>[];
  final sockets = <Socket>{};
  Uri get uri => Uri.parse('http://127.0.0.1:${server.port}/archive.zip');
  Future<void> close() async {
    for (final socket in sockets.toList()) {
      socket.destroy();
    }
    await server.close();
  }
}

void main() {
  test('归档 GET 在线上保留 Range 大小写，不受 Dio 默认小写影响', () async {
    final server = _CaseSensitiveArchiveServer(
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0),
        Uint8List.fromList(List.generate(256, (i) => i)));
    addTearDown(server.close);
    final dio = EhClient.buildDio();
    addTearDown(() => dio.close(force: true));
    final response = await archiveGet(dio, server.uri.toString(),
        options: Options(
          responseType: ResponseType.stream,
          preserveHeaderCase: false,
          headers: {'Range': 'bytes=128-143'},
        ));
    expect(response.statusCode, 206);
    expect(response.headers.value('content-range'), 'bytes 128-143/256');
    final received =
        await response.data!.stream.expand((bytes) => bytes).toList();
    expect(received, List.generate(16, (i) => i + 128));
    expect(server.requests.single, contains('\r\nRange: bytes=128-143\r\n'));
    expect(server.requests.single, isNot(contains('\r\nrange:')));
  });

  test('HEAD 空头时用 1 字节 GET 探测，继续分段下载而非误降级', () async {
    final archive = ar.Archive()
      ..addFile(ar.ArchiveFile('sample.bin', 4096,
          Uint8List.fromList(List.generate(4096, (i) => i % 251))));
    final bytes = Uint8List.fromList(ar.ZipEncoder().encode(archive));
    final server = _CaseSensitiveArchiveServer(
        await ServerSocket.bind(InternetAddress.loopbackIPv4, 0), bytes);
    addTearDown(server.close);
    final dir = await Directory.systemTemp.createTemp('archive_wire_');
    addTearDown(() => dir.delete(recursive: true));
    final dio = EhClient.buildDio();
    addTearDown(() => dio.close(force: true));
    final result = await downloadParallelArchive(
        dio: dio,
        initial: server.uri,
        part: File('${dir.path}/archive.part'),
        concurrency: 8,
        maxBytes: 1 << 20,
        headersFor: (_) => const {},
        isAllowed: (u) => u.host == '127.0.0.1',
        segmentBytes: 128);
    expect(result, bytes);
    final gets = server.requests.where((r) => r.startsWith('GET ')).toList();
    expect(gets.first, contains('Range: bytes=0-0\r\n'));
    expect(gets.length, greaterThan(2));
    expect(gets.every((r) => r.contains('\r\nRange: bytes=')), isTrue);
  });
}
