/// 支持断点续传的归档并发 Range 下载器。
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:path/path.dart' as p;

import '../client/request_cancellation.dart';
import '../diagnostics.dart';
import 'interrupt.dart';
import 'archive_http.dart';
import 'unpack.dart';

class ParallelArchiveUnsupported implements Exception {
  const ParallelArchiveUnsupported([this.reason = '服务器不支持并发 Range 下载']);
  final String reason;
  @override
  String toString() => reason;
}

/// 归档地址返回 404/410 时快速失败，交由上层重新获取链接而非盲重试。
class ParallelArchiveGoneException implements Exception {
  const ParallelArchiveGoneException([this.statusCode = 404]);
  final int statusCode;
  @override
  String toString() => '归档下载链接已过期(HTTP $statusCode)';
}

typedef ArchiveHeaders = Map<String, String> Function(Uri uri);
typedef ArchiveUriValidator = bool Function(Uri uri);

const int _segmentBytes = 8 * 1024 * 1024;

Future<Uint8List> downloadParallelArchive({
  required Dio dio,
  required Uri initial,
  required File part,
  required int concurrency,
  required int maxBytes,
  required ArchiveHeaders headersFor,
  required ArchiveUriValidator isAllowed,
  CancelToken? cancelToken,
  void Function(int received, int? total)? onBytes,
  int segmentBytes = _segmentBytes,
}) async {
  final file = await downloadParallelArchiveToFile(
    dio: dio, initial: initial, part: part, concurrency: concurrency,
    maxBytes: maxBytes, headersFor: headersFor, isAllowed: isAllowed,
    cancelToken: cancelToken, onBytes: onBytes, segmentBytes: segmentBytes,
  );
  return file.readAsBytes();
}

Future<File> downloadParallelArchiveToFile({
  required Dio dio,
  required Uri initial,
  required File part,
  required int concurrency,
  required int maxBytes,
  required ArchiveHeaders headersFor,
  required ArchiveUriValidator isAllowed,
  CancelToken? cancelToken,
  void Function(int received, int? total)? onBytes,
  int segmentBytes = _segmentBytes,
}) async {
  if (concurrency <= 1) throw const ParallelArchiveUnsupported();
  if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
  late final ({Uri uri, int total}) probe;
  try {
    probe = await _probe(
      dio: dio,
      initial: initial,
      headersFor: headersFor,
      isAllowed: isAllowed,
      cancelToken: cancelToken,
    );
  } on DioException catch (error) {
    if (error.type == DioExceptionType.cancel) {
      throw const DownloadInterrupt();
    }
    rethrow;
  }
  final total = probe.total;
  if (total <= 0 || total > maxBytes) {
    throw StateError('归档大小异常：$total');
  }
  if (segmentBytes <= 0)
    throw ArgumentError.value(segmentBytes, 'segmentBytes');
  final segmentCount = (total / segmentBytes).ceil();
  if (segmentCount < 2) {
    throw const ParallelArchiveUnsupported('归档小于并发下载阈值');
  }

  await part.parent.create(recursive: true);
  final state = File('${part.path}.segments.json');
  final oldTotal = await _readStateTotal(state);
  if (oldTotal != null && oldTotal != total) {
    throw const ArchiveResumeException('归档大小与已有分段不一致，未覆盖缓存');
  }
  if (oldTotal != total) {
    await _clearSegments(part);
    await state.writeAsString(jsonEncode({'total': total}), flush: true);
  }

  await _seedSegmentsFromContiguousPart(
    part,
    total,
    segmentCount,
    segmentBytes,
  );
  final segments = List<File>.generate(
    segmentCount,
    (index) => File('${part.path}.segment.$index'),
  );
  var received = 0;
  for (var i = 0; i < segments.length; i++) {
    final expected = _segmentLength(i, total, segmentBytes);
    final length = await segments[i].exists() ? await segments[i].length() : 0;
    if (length > expected) {
      await segments[i].writeAsBytes(const [], flush: true);
    } else {
      received += length;
    }
  }
  onBytes?.call(received, total);

  final groupToken = CancelToken();
  var finished = false;
  cancelToken?.whenCancel.then((_) {
    if (!finished) groupToken.cancel();
  });
  ({Object error, StackTrace stack})? failure;
  var next = 0;
  Future<void> worker() async {
    while (true) {
      if (groupToken.isCancelled) throw const DownloadInterrupt();
      if (cancelToken?.isCancelled ?? false) throw const DownloadInterrupt();
      final index = next++;
      if (index >= segments.length) return;
      final segment = segments[index];
      final segmentStart = index * segmentBytes;
      final segmentEnd = mathMin(total - 1, segmentStart + segmentBytes - 1);
      final expected = segmentEnd - segmentStart + 1;
      var local = await segment.exists() ? await segment.length() : 0;
      if (local >= expected) continue;
      for (var attempt = 0; attempt < 4; attempt++) {
        try {
          final start = segmentStart + local;
          final response = await _getRange(
            dio: dio,
            initial: probe.uri,
            start: start,
            end: segmentEnd,
            headersFor: headersFor,
            isAllowed: isAllowed,
            cancelToken: groupToken,
          );
          final body = response.data;
          if (body == null) throw StateError('归档分段响应为空');
          final contentRange = response.headers.value('content-range') ?? '';
          final match =
              RegExp(r'^bytes\s+(\d+)-(\d+)/(\d+)$').firstMatch(contentRange);
          if (response.statusCode != 206 ||
              match == null ||
              int.parse(match.group(1)!) != start ||
              int.parse(match.group(2)!) != segmentEnd ||
              int.parse(match.group(3)!) != total) {
            await _drain(body);
            throw const ParallelArchiveUnsupported('服务器未返回有效 Range');
          }
          final sink = segment.openWrite(mode: FileMode.append);
          try {
            await for (final chunk in body.stream) {
              if (cancelToken?.isCancelled ?? false) {
                throw const DownloadInterrupt();
              }
              if (local + chunk.length > expected) {
                throw StateError('归档分段内容超过声明范围');
              }
              sink.add(chunk);
              local += chunk.length;
              received += chunk.length;
              onBytes?.call(received, total);
            }
          } finally {
            await sink.close();
          }
          if (local != expected) {
            throw StateError('归档分段下载不完整：$local/$expected');
          }
          break;
        } on DownloadInterrupt {
          rethrow;
        } on ParallelArchiveUnsupported {
          rethrow;
        } on ParallelArchiveGoneException {
          rethrow;
        } catch (error, st) {
          if (error is DioException && error.type == DioExceptionType.cancel) {
            throw const DownloadInterrupt();
          }
          if (attempt == 3) {
            Error.throwWithStackTrace(
                StateError('归档分段下载失败：${diagnosticError(error)}'), st);
          }
          Diagnostics.log('warning', 'download/archive',
              '分段 ${index + 1} 重试 ${attempt + 2}/4',
              error: error, stackTrace: st);
        }
        await _cancelableDelay(Duration(seconds: 1 << attempt), groupToken);
        local = await segment.exists() ? await segment.length() : 0;
      }
    }
  }

  try {
    await Future.wait(List.generate(concurrency.clamp(1, 16), (_) async {
      try {
        await worker();
      } catch (error, stack) {
        failure ??= (error: error, stack: stack);
        groupToken.cancel();
      }
    }));
    final first = failure;
    if (first != null) Error.throwWithStackTrace(first.error, first.stack);
  } finally {
    finished = true;
  }
  final sink = part.openWrite(mode: FileMode.write);
  try {
    for (final segment in segments) {
      await sink.addStream(segment.openRead());
    }
  } finally {
    await sink.close();
  }
  if (await part.length() != total) {
    throw StateError('归档合并大小不一致：${await part.length()}/$total');
  }
  try {
    await validateZipFile(part);
  } catch (_) {
    await _clearSegments(part);
    await part.writeAsBytes(const [], flush: true);
    rethrow;
  }
  await _clearSegments(part);
  onBytes?.call(total, total);
  return part;
}

Future<({Uri uri, int total})> _probe({
  required Dio dio,
  required Uri initial,
  required ArchiveHeaders headersFor,
  required ArchiveUriValidator isAllowed,
  CancelToken? cancelToken,
}) async {
  var current = initial;
  for (var hop = 0; hop < 8; hop++) {
    if (!isAllowed(current)) throw StateError('归档地址不在允许范围内：$current');
    final response = await dio.head<dynamic>(
      current.toString(),
      options: Options(
        headers: headersFor(current),
        followRedirects: false,
        validateStatus: (status) => status != null && status < 600,
      ),
      cancelToken: cancelToken,
    );
    final status = response.statusCode ?? 0;
    if (status >= 300 && status < 400) {
      final location = response.headers.value('location');
      if (location == null || location.isEmpty) {
        throw const ParallelArchiveUnsupported('HEAD 重定向缺少地址');
      }
      current = current.resolve(location);
      continue;
    }
    final accepts = response.headers.value('accept-ranges')?.toLowerCase();
    final total = int.tryParse(response.headers.value('content-length') ?? '');
    if (status != 200 || accepts?.contains('bytes') != true || total == null) {
      // 部分真实归档节点的 HEAD 只返回 200 空头，但 GET Range 完全可用。
      // 用 1 字节 GET 验证协议能力，不因 HEAD 不完整误降级为单线程。
      final rangeResponse = await _getRange(
        dio: dio,
        initial: current,
        start: 0,
        end: 0,
        headersFor: headersFor,
        isAllowed: isAllowed,
        cancelToken: cancelToken,
      );
      try {
        final match = RegExp(r'^bytes\s+0-0/(\d+)$')
            .firstMatch(rangeResponse.headers.value('content-range') ?? '');
        if (rangeResponse.statusCode != 206 || match == null) {
          throw const ParallelArchiveUnsupported('GET 探测未返回有效 Range');
        }
        return (
          uri: rangeResponse.requestOptions.uri,
          total: int.parse(match.group(1)!)
        );
      } finally {
        await cancelArchiveBody(rangeResponse.data);
      }
    }
    return (uri: current, total: total);
  }
  throw const ParallelArchiveUnsupported('HEAD 重定向次数过多');
}

Future<Response<ResponseBody>> _getRange({
  required Dio dio,
  required Uri initial,
  required int start,
  required int end,
  required ArchiveHeaders headersFor,
  required ArchiveUriValidator isAllowed,
  CancelToken? cancelToken,
}) async {
  var current = initial;
  for (var hop = 0; hop < 8; hop++) {
    if (!isAllowed(current)) throw StateError('归档地址不在允许范围内：$current');
    final response = await archiveGet(
      dio,
      current.toString(),
      options: Options(
        headers: {
          ...headersFor(current),
          'Range': 'bytes=$start-$end',
          'Accept-Encoding': 'identity',
          'Cache-Control': 'no-cache',
        },
        responseType: ResponseType.stream,
        followRedirects: false,
        validateStatus: (status) =>
            status != null && (status < 400 || status == 404 || status == 410),
      ),
      cancelToken: cancelToken,
    );
    final status = response.statusCode ?? 0;
    if (status == 404 || status == 410) {
      if (response.data != null) await _drain(response.data!);
      throw ParallelArchiveGoneException(status);
    }
    if (status < 300) return response;
    final location = response.headers.value('location');
    if (response.data != null) await _drain(response.data!);
    if (location == null || location.isEmpty) {
      throw StateError('归档重定向缺少地址');
    }
    current = current.resolve(location);
  }
  throw StateError('归档重定向次数过多');
}

Future<void> _seedSegmentsFromContiguousPart(
  File part,
  int total,
  int segmentCount,
  int segmentBytes,
) async {
  if (!await part.exists()) return;
  final length = await part.length();
  if (length <= 0 || length > total) return;
  final input = await part.open();
  try {
    for (var i = 0; i < segmentCount; i++) {
      final segment = File('${part.path}.segment.$i');
      final start = i * segmentBytes;
      if (start >= length) break;
      final count =
          mathMin(_segmentLength(i, total, segmentBytes), length - start);
      final existing = await segment.exists() ? await segment.length() : 0;
      // 降级单连接后 .part 可能比旧分段更新；必须补齐，而非跳过非空段。
      if (existing >= count) continue;
      await input.setPosition(start + existing);
      await segment.writeAsBytes(await input.read(count - existing),
          mode: FileMode.append, flush: true);
    }
  } finally {
    await input.close();
  }
}

int _segmentLength(int index, int total, int segmentBytes) =>
    mathMin(segmentBytes, total - index * segmentBytes);

int mathMin(int a, int b) => a < b ? a : b;

Future<int?> _readStateTotal(File state) async {
  try {
    if (!await state.exists()) return null;
    final json = jsonDecode(await state.readAsString()) as Map<String, dynamic>;
    return (json['total'] as num?)?.toInt();
  } catch (_) {
    return null;
  }
}

Future<void> _clearSegments(File part) async {
  final dir = part.parent;
  if (await dir.exists()) {
    final prefix = '${p.basename(part.path)}.segment.';
    await for (final entity in dir.list()) {
      if (entity is File && p.basename(entity.path).startsWith(prefix)) {
        try {
          await entity.delete();
        } catch (_) {}
      }
    }
  }
  final state = File('${part.path}.segments.json');
  if (await state.exists()) {
    try {
      await state.delete();
    } catch (_) {}
  }
}

Future<void> _drain(ResponseBody body) async {
  // Range 被忽略时响应可能是整个归档，绝不能读完才降级。
  await cancelArchiveBody(body);
}

Future<void> _cancelableDelay(Duration delay, CancelToken token) async {
  if (token.isCancelled) throw const DownloadInterrupt();
  if (delay <= Duration.zero) return;
  await withRequestCancellation(token, (request) async {
    final done = Completer<void>();
    final timer = Timer(delay, () {
      if (!done.isCompleted) done.complete();
    });
    try {
      await Future.any<void>([
        done.future,
        if (request != null)
          request.whenCancel.then<void>((_) => throw const DownloadInterrupt()),
      ]);
    } finally {
      timer.cancel();
    }
  });
}

/// 单连接模式只接续连续前缀；离散分段仍保留供再次并发下载使用。
Future<void> restoreArchivePrefix(File part) async {
  final total = await _readStateTotal(File('${part.path}.segments.json'));
  if (total == null) return;
  var offset = await part.exists() ? await part.length() : 0;
  final sink = part.openWrite(mode: FileMode.append);
  try {
    while (offset < total) {
      final index = offset ~/ _segmentBytes;
      final within = offset % _segmentBytes;
      final segment = File('${part.path}.segment.$index');
      if (!await segment.exists()) break;
      final length = await segment.length();
      if (length <= within) break;
      await sink.addStream(segment.openRead(within));
      offset += length - within;
      if (length < _segmentBytes) break;
    }
  } finally {
    await sink.close();
  }
}
