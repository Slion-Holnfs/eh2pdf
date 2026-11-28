import 'dart:io';
import 'dart:typed_data';

Future<void> main() async {
  final data = Uint8List(1 << 20);
  for (var i = 0; i < data.length; i++) {
    data[i] = i & 0xff;
  }
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  stdout.writeln('http://127.0.0.1:${server.port}');
  server.listen((request) async {
    final path = request.uri.pathSegments;
    final size = path.length == 1 ? int.tryParse(path.single) : null;
    final response = request.response;
    if (size == null || size < 1 || size > data.length) {
      response.statusCode = HttpStatus.notFound;
      response.contentLength = 0;
    } else {
      response.headers.contentType = ContentType.binary;
      response.contentLength = size;
      response.add(Uint8List.sublistView(data, 0, size));
    }
    await response.close();
  });
}
