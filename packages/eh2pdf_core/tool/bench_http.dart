import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/client/eh.dart';

int _peakRssBytes() {
  if (Platform.isLinux || Platform.isAndroid) {
    // getrusage can retain the launcher's peak across exec. VmHWM measures
    // this process image, including pages already released by the client.
    final status = File('/proc/self/status').readAsStringSync();
    final match = RegExp(
      r'^VmHWM:\s+(\d+) kB$',
      multiLine: true,
    ).firstMatch(status);
    if (match == null) throw StateError('VmHWM missing from /proc/self/status');
    return int.parse(match[1]!) * 1024;
  }
  return ProcessInfo.maxRss;
}

// Run dart tool/bench_http_server.dart and pass its URL to a fresh AOT process for
// each sample. Fresh processes make the peak RSS comparable between runs.
Future<void> main(List<String> args) async {
  const workloads = {
    'small': (count: 256, size: 2048),
    'large': (count: 64, size: 1024 * 1024),
  };
  final workload = args.length == 2 ? workloads[args.first] : null;
  if (workload == null) {
    stderr.writeln('Usage: bench_http <small|large> <server-url>');
    exitCode = 64;
    return;
  }

  const concurrency = 8;
  final url = Uri.parse(args[1]).resolve('/${workload.size}').toString();
  final client = EhClient.buildDio(proxy: 'direct');
  Future<void> download() async {
    final response = await client.get<ResponseBody>(
      url,
      options: Options(responseType: ResponseType.stream),
    );
    var received = 0;
    await for (final chunk in response.data!.stream) {
      received += chunk.length;
    }
    if (response.statusCode != 200 || received != workload.size) {
      throw StateError('Incomplete benchmark response ($received bytes)');
    }
  }

  final watch = Stopwatch();
  try {
    await Future.wait(List.generate(concurrency, (_) => download()));
    watch.start();
    await Future.wait(
      List.generate(concurrency, (_) async {
        for (var i = 0; i < workload.count ~/ concurrency; i++) {
          await download();
        }
      }),
    );
    watch.stop();
  } finally {
    client.close(force: true);
  }
  stdout.writeln(
    jsonEncode({
      'count': workload.count,
      'bytes': workload.count * workload.size,
      'ms': watch.elapsedMicroseconds / 1000,
      'peak_rss': _peakRssBytes(),
    }),
  );
}
