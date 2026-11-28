import 'dart:io';
import 'dart:typed_data';

import 'package:dio/dio.dart';

Future<ResponseBody> followSourceRedirects(
  RequestOptions options,
  Stream<Uint8List>? requestStream,
  Future<void>? cancelFuture,
  Future<ResponseBody> Function(
    RequestOptions,
    Stream<Uint8List>?,
    Future<void>?,
  )
  send,
) async {
  var current = options.copyWith(followRedirects: false);
  var stream = requestStream;
  final redirects = <RedirectRecord>[];
  while (true) {
    final uri = current.uri;
    final result = await send(current, stream, cancelFuture);
    final location = result.headers['location']?.firstOrNull;
    final get = current.method == 'GET' || current.method == 'HEAD';
    final seeOther = result.statusCode == 303 && current.method == 'POST';
    if (!options.followRedirects ||
        location == null ||
        !(get || seeOther) ||
        !const {301, 302, 303, 307, 308}.contains(result.statusCode)) {
      if (redirects.isNotEmpty) result.redirects = redirects;
      return result;
    }
    await result.stream.listen(null).cancel();
    if (redirects.length >= options.maxRedirects)
      throw const HttpException('Too many redirects');
    final next = uri.resolve(location);
    if (!{'https', 'http'}.contains(next.scheme) ||
        next.userInfo.isNotEmpty ||
        (uri.isScheme('https') && !next.isScheme('https')))
      throw const HttpException('Invalid redirect');
    final headers = {...current.headers};
    headers.removeWhere((name, _) {
      final key = name.toLowerCase();
      return uri.origin != next.origin &&
          const {
            'cookie',
            'authorization',
            'proxy-authorization',
            'host',
          }.contains(key);
    });
    final method = seeOther ? 'GET' : current.method;
    redirects.add(RedirectRecord(result.statusCode, method, next));
    current = current.copyWith(
      path: next.toString(),
      baseUrl: '',
      queryParameters: {},
      headers: headers,
      method: method,
    );
    if (seeOther || stream != null) {
      // RequestOptions.copyWith inherits the original content type. Clear
      // body metadata on the new hop after Dio has finished copying it.
      current.contentType = null;
      current.headers.remove(Headers.contentLengthHeader);
      current.headers.remove(HttpHeaders.transferEncodingHeader);
    }
    stream = null;
  }
}
