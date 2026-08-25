import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

/// 模拟归档重定向链的 Dio adapter。
class _RedirectAdapter implements HttpClientAdapter {
  _RedirectAdapter(this.routes);

  /// path 前缀 → (status, body, location)
  final List<(String, int, String, Uint8List?)> routes;
  int getCalls = 0;
  final List<String> paths = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    getCalls++;
    paths.add(options.path);
    final path = options.path;
    for (final (prefix, status, loc, body) in routes) {
      if (path.startsWith(prefix) || path.contains(prefix)) {
        return ResponseBody.fromBytes(
          body ?? Uint8List(0),
          status,
          headers: {
            if (loc.isNotEmpty) 'location': [loc],
          },
        );
      }
    }
    return ResponseBody.fromString('not found', 404);
  }

  @override
  void close({bool force = false}) {}
}

void main() {
  final session = EhSession(account: null);
  final limiter = RateLimiter(minInterval: Duration.zero);

  OfficialArchiver makeArchiver(_RedirectAdapter ad) =>
      OfficialArchiver(dio: Dio()..httpClientAdapter = ad);

  test('单跳 302 → zip:只跟随一次,不重复下载', () async {
    final zip = Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 1, 2, 3, 4]);
    final ad = _RedirectAdapter([
      ('/archiver.php', 302,
          'https://taopjgvkhp.hath.network/archive/3917062/abc/token/dl.zip', null),
      ('/archive/3917062/abc/token/dl.zip', 200, '', zip),
    ]);
    final bytes = await makeArchiver(ad).download(
      session: session,
      limiter: limiter,
      gid: 1,
      token: 'aaaaaaaaaa',
      dltype: 'org',
    );
    expect(bytes, zip);
    expect(ad.getCalls, 2, reason: 'POST + 1 次 GET,修复前会对同一 zip GET 5 次');
  });

  test('多跳 302 → 302 → zip:修复前永远失败,现在成功', () async {
    final zip = Uint8List.fromList([0x50, 0x4B, 0x03, 0x04, 9, 9, 9, 9]);
    final ad = _RedirectAdapter([
      ('/archiver.php', 302,
          'https://taopjgvkhp.hath.network/archive/2/abc/signed', null),
      // 第二跳为 H@H 自定义端口直连(回归:端口不再被 HTTPS 政策误杀)
      ('/signed', 302,
          'https://osobeyt.oweynbpvqcek.hath.network:54538/archive/2/def/final.zip',
          null),
      ('/archive/2/def/final.zip', 200, '', zip),
    ]);
    final bytes = await makeArchiver(ad).download(
      session: session,
      limiter: limiter,
      gid: 2,
      token: 'bbbbbbbbbb',
      dltype: 'res',
    );
    expect(bytes, zip);
    expect(ad.getCalls, 3);
  });

  test('最终响应仍非 zip → 抛 OfficialArchiveException', () async {
    final ad = _RedirectAdapter([
      ('/archiver.php', 302, 'https://e-hentai.org/error', null),
      ('/error', 200, '', Uint8List.fromList('页面没有找到'.codeUnits)),
    ]);
    expect(
      makeArchiver(ad).download(
        session: session,
        limiter: limiter,
        gid: 3,
        token: 'cccccccccc',
        dltype: 'org',
      ),
      throwsA(isA<OfficialArchiveException>()),
    );
  });

  test('重定向到非 EH 域名 → 拒绝跟随(SSRF 防线)', () async {
    final ad = _RedirectAdapter([
      ('/archiver.php', 302, 'https://evil.example/dl.zip', null),
    ]);
    await expectLater(
      makeArchiver(ad).download(
        session: session,
        limiter: limiter,
        gid: 4,
        token: 'dddddddddd',
        dltype: 'org',
      ),
      throwsA(isA<OfficialArchiveException>()),
    );
    expect(ad.getCalls, 1, reason: '篡改目标不被跟随');
  });
}
