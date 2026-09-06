/// 归档流式请求的独立生命周期：停止读响应必须同时终止底层传输。
library;

import 'package:dio/dio.dart';

final _bodyTokens = Expando<CancelToken>('archive request token');

Future<Response<ResponseBody>> archiveGet(
  Dio dio,
  String url, {
  required Options options,
  CancelToken? cancelToken,
}) async {
  final requestToken = CancelToken();
  if (cancelToken?.isCancelled ?? false) requestToken.cancel();
  cancelToken?.whenCancel.then((_) => requestToken.cancel());
  final response = await dio.get<ResponseBody>(url,
      options: options, cancelToken: requestToken);
  final body = response.data;
  if (body != null) _bodyTokens[body] = requestToken;
  return response;
}

Future<void> cancelArchiveBody(ResponseBody? body) async {
  if (body == null) return;
  // Dio 5 的包装流没有 onCancel 转发，仅 cancel subscription 会继续收全包。
  // 请求级令牌不会误取消调用方的整个任务，后续 Range 重试仍可进行。
  final subscription = body.stream.listen(null, onError: (Object _) {});
  _bodyTokens[body]?.cancel('discard archive response');
  await subscription.cancel();
}
