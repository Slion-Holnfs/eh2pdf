import 'dart:io';
import 'dart:typed_data';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:dio/dio.dart';
import 'package:test/test.dart';

class _AahAdapter implements HttpClientAdapter {
  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    if (options.path.endsWith('/start')) {
      return ResponseBody.fromBytes(const [1], 302,
          headers: {
            'location': ['https://127.0.0.1/final.zip'],
          });
    }
    return ResponseBody.fromBytes(const [0x50, 0x4B, 0x03, 0x04], 200,
        headers: {
          'content-length': ['4'],
        });
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final aah = AahClient();

  test('归档 URL 拒绝非 https(SSRF 防御)', () {
    expect(
      aah.downloadArchive('http://attacker.com/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('file:///etc/passwd'),
      throwsA(isA<AahException>()),
    );
  });

  test('归档 URL 拒绝本机/私网地址', () {
    expect(
      aah.downloadArchive('https://localhost/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('https://127.0.0.1/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('https://192.168.1.1/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('https://10.0.0.1/x.zip'),
      throwsA(isA<AahException>()),
    );
    expect(
      aah.downloadArchive('https://172.20.0.1/x.zip'),
      throwsA(isA<AahException>()),
    );
    // RFC2544 基准段(假 DNS 环境常见):字面 IP 仍拒绝
    expect(
      aah.downloadArchive('https://198.18.0.136/x.zip'),
      throwsA(isA<AahException>()),
    );
  });

  test('合法 https 公网地址通过校验(不抛 AahException)', () async {
    final aah = AahClient(dio: Dio()..httpClientAdapter = _AahAdapter());
    // 域名不做 DNS 校验(参考 JHenTai;198.18/15 假 DNS 段误杀真实节点的
    // 事故回归):保留域名(mock 返回 ZIP)应直接通过并返回到字节
    await expectLater(
      aah.downloadArchive('https://example-archive-at-home.org/x.zip'),
      completion(isA<Uint8List>()),
    );
  });

  test('重定向再次校验公网地址,禁止跳入环回地址', () async {
    final aah = AahClient(dio: Dio()..httpClientAdapter = _AahAdapter());
    // 重定向目标为字面环回 IP → 仍拒绝(字面 IP 私网检查保留)
    await expectLater(
      aah.downloadArchive('https://archive.example/start'),
      throwsA(isA<AahException>()),
    );
  });

  test('取消令牌已取消 → DownloadInterrupt(立即中止,不重试)', () async {
    final aah = AahClient(dio: Dio()..httpClientAdapter = _AahAdapter());
    final token = CancelToken()..cancel('test');
    await expectLater(
      aah.downloadArchive('https://archive.example/x.zip',
          cancelToken: token),
      throwsA(isA<DownloadInterrupt>()),
    );
  });

  test('字节进度回调:收到总大小一致的完成上报', () async {
    final aah = AahClient(dio: Dio()..httpClientAdapter = _AahAdapter());
    final reports = <(int, int?)>[];
    await aah.downloadArchive('https://archive.example/x.zip',
        onBytes: (r, t) => reports.add((r, t)));
    expect(reports, isNotEmpty);
    expect(reports.last.$1, greaterThan(0));
    expect(reports.last.$2, reports.last.$1);
  });
}
