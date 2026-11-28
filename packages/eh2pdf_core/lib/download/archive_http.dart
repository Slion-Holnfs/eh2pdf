/// 归档流式请求的独立生命周期：停止读响应必须同时终止底层传输。
library;

import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../client/request_cancellation.dart';

/// The byte-returning API also serves callers without a resume file. Keep
/// its temporary archive and any range segments together for cleanup.
Future<Uint8List> readDownloadedArchive(
  String? partPath,
  Future<File> Function(File part) download,
) async {
  if (partPath != null) return (await download(File(partPath))).readAsBytes();
  final dir = await Directory.systemTemp.createTemp('eh2pdf-archive-');
  try {
    final archive = await download(File.fromUri(dir.uri.resolve('archive.part')));
    return await archive.readAsBytes();
  } finally {
    await dir.delete(recursive: true);
  }
}

bool hasZipSignature(File part) {
  final header = archivePrefix(part, 4);
  return header.length == 4 && header[0] == 0x50 && header[1] == 0x4b;
}

Uint8List archivePrefix(File part, int length) {
  final input = part.openSync();
  try {
    return input.readSync(length);
  } finally {
    input.closeSync();
  }
}

final _bodyTokens = Expando<RequestCancellation>('archive request token');

Future<Response<ResponseBody>> archiveGet(
  Dio dio,
  String url, {
  required Options options,
  CancelToken? cancelToken,
}) async {
  final request = RequestCancellation(cancelToken, independent: true);
  try {
    // H@H 归档节点对请求头大小写敏感：Dio 默认把 Range 写成 range，
    // 实际节点会忽略并返回 200。必须在 HTTP/1.1 线上保留原始拼写。
    final response = await dio.get<ResponseBody>(url,
        options: options.copyWith(preserveHeaderCase: true),
        cancelToken: request.token);
    _bindRequest(response.data, request, cancelToken);
    return response;
  } on DioException catch (error) {
    final body = error.response?.data;
    _bindRequest(body is ResponseBody ? body : null, request, cancelToken);
    rethrow;
  } catch (_) {
    request.finish();
    rethrow;
  }
}

void _bindRequest(ResponseBody? body, RequestCancellation request, CancelToken? parent) {
  if (body == null) {
    request.finish();
    return;
  }
  _bodyTokens[body] = request;
  if (parent != null) {
    request.retainWeakly();
    body.stream = _releaseRequest(body.stream, request);
  }
}

Stream<Uint8List> _releaseRequest(
  Stream<Uint8List> source,
  RequestCancellation request,
) async* {
  request.reading();
  var done = false;
  try {
    yield* source;
    done = true;
  } finally {
    if (!done && !request.token.isCancelled) {
      request.token.cancel('discard archive response');
    }
    request.finish();
  }
}

Future<void> cancelArchiveBody(ResponseBody? body) async {
  if (body == null) return;
  // Dio 5 的包装流没有 onCancel 转发，仅 cancel subscription 会继续收全包。
  // 请求级令牌不会误取消调用方的整个任务，后续 Range 重试仍可进行。
  final subscription = body.stream.listen(null, onError: (Object _) {});
  final request = _bodyTokens[body];
  request?.token.cancel('discard archive response');
  request?.finish();
  await subscription.cancel();
}
