import 'package:dio/dio.dart';
import 'package:dio/io.dart';
// Reuse Dio's stream, progress and cancellation semantics for live bodies.
// ignore: implementation_imports
import 'package:dio/src/response/response_stream_handler.dart'
    show handleResponseStream;

import 'native_http.dart';

class SourceDioClient extends DioForNative {
  SourceDioClient(super.baseOptions) {
    _originalTransformer = transformer;
  }

  late final Transformer _originalTransformer;
  static final _implyContentType = () {
    final defaults = Interceptors();
    final only = defaults.singleOrNull;
    defaults.removeImplyContentTypeInterceptor();
    return defaults.isEmpty ? only : null;
  }();

  @override
  Future<Response<T>> fetch<T>(RequestOptions options) {
    final transport = httpClientAdapter;
    // A streaming GET or HEAD has no payload to transform in either direction.
    // Dio schedules cancellable operations before dispatch, allowing same-turn
    // cancellation to prevent the request from reaching the server.
    if (transport is NativeHttpClientAdapter &&
        (options.method == 'GET' || options.method == 'HEAD') &&
        options.data == null &&
        options.cancelToken == null &&
        options.responseType == ResponseType.stream &&
        (T == ResponseBody || T == dynamic) &&
        identical(transformer, _originalTransformer) &&
        (interceptors.isEmpty ||
            (interceptors.length == 1 &&
                identical(interceptors.first, _implyContentType)))) {
      return _receive<T>(transport, options);
    }
    return super.fetch<T>(options);
  }

  Future<Response<T>> _receive<T>(
    NativeHttpClientAdapter transport,
    RequestOptions options,
  ) async {
    ResponseBody? body;
    try {
      body = await transport.fetch(options, null, null);
      final headers = Headers(preserveHeaderCase: options.preserveHeaderCase);
      body.headers.forEach((name, values) {
        headers.map[name.trim()] = values;
      });
      body.headers = headers.map;
      final accepted = options.validateStatus(body.statusCode);
      final response = Response<T>(
        requestOptions: options,
        // Dio exposes an independent Headers map on a typed success response.
        headers: accepted && T == ResponseBody
            ? (Headers(preserveHeaderCase: options.preserveHeaderCase)
                ..map.addAll(body.headers))
            : headers,
        statusCode: body.statusCode,
        statusMessage: body.statusMessage,
        redirects: body.redirects ?? [],
        isRedirect: body.isRedirect,
        extra: body.extra,
      );
      if (accepted || options.receiveDataWhenStatusError) {
        if (!NativeHttpClientAdapter.hasCompleteBody(body) ||
            options.onReceiveProgress != null) {
          body.stream = handleResponseStream(options, body);
        }
        response.data = body as T;
        body = null; // Ownership passes to the response, including HTTP errors.
      }
      if (!accepted) {
        throw DioException.badResponse(
          statusCode: response.statusCode!,
          requestOptions: options,
          response: response,
        );
      }
      return response;
    } on DioException {
      rethrow;
    } catch (error, stack) {
      throw DioException(
        requestOptions: options,
        error: error,
        stackTrace: stack,
      );
    } finally {
      // Abort rejected responses before subscribing to a potentially large body.
      // ignore: invalid_use_of_internal_member
      body?.close();
    }
  }
}
