import 'vault_fixture.dart';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart' as ar;
import 'package:dio/dio.dart';
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:image/image.dart' as img;
import 'package:test/test.dart';

/// 按 path 路由的 mock Dio adapter:返回预设 body/bytes 或抛错模拟失败。
class _RouterAdapter implements HttpClientAdapter {
  _RouterAdapter(this.route, {this.headersFor});
  final ({int status, String body, Uint8List? bytes}) Function(
      RequestOptions options) route;
  final Map<String, List<String>>? headersFor;
  final List<RequestOptions> calls = [];

  @override
  Future<ResponseBody> fetch(RequestOptions options,
      Stream<Uint8List>? requestStream, Future<void>? cancelFuture) async {
    calls.add(options);
    final r = route(options);
    if (r.status == -1) throw DioException(requestOptions: options);
    return ResponseBody.fromBytes(
      r.bytes ?? Uint8List.fromList(utf8.encode(r.body)),
      r.status,
      headers: headersFor ??
          {
            'content-type': ['application/json']
          },
    );
  }

  @override
  void close({bool force = false}) {}
}

/// 生成最小 JPEG + 其 sha1(图片字节与图页 /r/ 哈希一致才能通过校验)。
(Uint8List, String) _jpg() {
  final im = img.Image(width: 100, height: 100);
  img.fill(im, color: img.ColorRgb8(10, 80, 80));
  final bytes = Uint8List.fromList(img.encodeJpg(im, quality: 90));
  return (bytes, sha1Hex(bytes));
}

Uint8List _zipOf(String name, Uint8List bytes) {
  final a = ar.Archive();
  a.addFile(ar.ArchiveFile(name, bytes.length, bytes));
  return Uint8List.fromList(ar.ZipEncoder().encode(a));
}

void main() {
  useTestVault();
  final (jpgBytes, jpgSha1) = _jpg();
  final zip = _zipOf('01_cover.jpg', jpgBytes);

  final galleryHtml = '''
<html><body>
<div class="gdtm"><div><a href="https://e-hentai.org/s/aaaaaaaaaa/1-1"><img alt="01"></a></div></div>
</body></html>''';
  final pageHtml = '''
<html><body>
<img id="img" src="https://ehgt.org/g/1000/abcdef.jpg" style="height:100px;width:100px"/>
<div id="i6">
<div><img class="mr"/><a href="https://e-hentai.org/?f_shash=464449c71df205fac1423f1c7e67d25eba84abc7&amp;fs_fr=1"></a></div>
<div><img class="mr"/><a href="#" onclick="prompt('Copy the URL below.', 'https://e-hentai.org/r/$jpgSha1')"></a></div>
<div><img class="mr"/><a href="#" id="loadfail" onclick="return nl('26515-496555')"></a></div>
<div><img class="mr"/><a href="https://e-hentai.org/fullimg/4143087/1/aaaa/01.webp"></a></div>
</div>
</body></html>''';

  ({int status, String body, Uint8List? bytes}) galleryOk(RequestOptions o) {
    final path = o.path;
    if (path.startsWith('https://api.e-hentai.org/api.php')) {
      return (
        status: 200,
        body: jsonEncode({
          'gmetadata': [
            {
              'gid': 1,
              'token': 'aaaaaaaaaa',
              'title': 'T',
              'title_jpn': 'タイトル',
              'category': 'Manga',
              'filecount': '1',
              'filesize': '1000000',
              'tags': ['language:chinese'],
            }
          ]
        }),
        bytes: null
      );
    }
    if (path.contains('/g/1/aaaaaaaaaa/')) {
      return (status: 200, body: galleryHtml, bytes: null);
    }
    if (path.contains('/s/aaaaaaaaaa/1-1')) {
      return (status: 200, body: pageHtml, bytes: null);
    }
    if (path.contains('ehgt.org/g/1000/abcdef.jpg')) {
      return (status: 200, body: '', bytes: jpgBytes);
    }
    return (status: -1, body: '', bytes: null);
  }

  ({int status, String body, Uint8List? bytes}) aahOk(RequestOptions o) {
    final path = o.path;
    if (path.endsWith('/api/v1/parse')) {
      return (
        status: 200,
        body: jsonEncode({
          'cached': true,
          'archive_url': 'https://taopjgvkhp.hath.network/download.zip'
        }),
        bytes: null
      );
    }
    if (path.contains('/download.zip') ||
        path.contains('taopjgvkhp.hath.network')) {
      return (status: 200, body: '', bytes: zip);
    }
    return (status: -1, body: '', bytes: null);
  }

  ({int status, String body, Uint8List? bytes}) officialOk(RequestOptions o) {
    if (o.path.contains('/archiver.php')) {
      return (status: 302, body: '', bytes: null);
    }
    if (o.path.contains('/dl.zip')) {
      return (status: 200, body: '', bytes: zip);
    }
    return (status: -1, body: '', bytes: null);
  }

  DownloadManager manager({
    required _RouterAdapter direct,
    required _RouterAdapter aah,
    required _RouterAdapter official,
    bool withPool = true,
  }) {
    final session = EhSession(account: null);
    final limiter = RateLimiter(minInterval: Duration.zero);
    final client = EhClient(
      session: session,
      limiter: limiter,
      dio: Dio()..httpClientAdapter = direct,
    );
    return DownloadManager(
      client: client,
      direct: DirectDownloader(client: client, retries: 1),
      session: session,
      limiter: limiter,
      aahClient: AahClient(dio: Dio()..httpClientAdapter = aah),
      archiver: OfficialArchiver(dio: Dio()..httpClientAdapter = official),
      pool: withPool
          ? AahKeyPool(
              keys: const [AahKey(id: '1', label: 'k', key: 'sk-test')],
              balanceFetcher: (k) async => 10,
            )
          : null,
    );
  }

  final parsed = parseUrl('https://e-hentai.org/g/1/aaaaaaaaaa/')!;
  final meta = const GalleryMeta(
    gid: 1,
    token: 'aaaaaaaaaa',
    site: EhSite.ehentai,
    title: 'T',
    titleJpn: 'タイトル',
    filecount: 1,
  );

  test('直下模式成功时不触碰 AAH 或官方归档', () async {
    final d = _RouterAdapter(galleryOk);
    final a = _RouterAdapter(aahOk);
    final o = _RouterAdapter(officialOk, headersFor: {
      'location': ['https://osobeyt.oweynbpvqcek.hath.network:54538/dl.zip']
    });
    final dir = await Directory.systemTemp.createTemp('direct_ok_');
    addTearDown(() => dir.delete(recursive: true));
    final r = await manager(direct: d, aah: a, official: o).download(
      u: parsed,
      meta: meta,
      cacheRoot: dir.path,
      mode: DownloadMode.direct,
      source: 'aah',
      dltype: 'org',
    );
    expect(r.provenance, 'direct');
    expect(a.calls, isEmpty);
    expect(o.calls, isEmpty);
  });

  test('直下模式失败直接抛出，不静默回退到 AAH 或官方归档', () async {
    final d = _RouterAdapter((_) => (status: -1, body: '', bytes: null));
    final a = _RouterAdapter(aahOk);
    final o = _RouterAdapter(officialOk, headersFor: {
      'location': ['https://osobeyt.oweynbpvqcek.hath.network:54538/dl.zip']
    });
    final dir = await Directory.systemTemp.createTemp('direct_fail_');
    addTearDown(() => dir.delete(recursive: true));
    await expectLater(
      manager(direct: d, aah: a, official: o).download(
        u: parsed,
        meta: meta,
        cacheRoot: dir.path,
        mode: DownloadMode.direct,
        source: 'aah',
        dltype: 'org',
      ),
      throwsA(isA<DioException>()),
    );
    expect(a.calls, isEmpty);
    expect(o.calls, isEmpty);
  });

  test('AAH 归档无可用密钥时直接失败，不回退到官方或直下', () async {
    final d = _RouterAdapter(galleryOk);
    final a = _RouterAdapter(aahOk);
    final o = _RouterAdapter(officialOk, headersFor: {
      'location': ['https://osobeyt.oweynbpvqcek.hath.network:54538/dl.zip']
    });
    final dir = await Directory.systemTemp.createTemp('aah_nokey_');
    addTearDown(() => dir.delete(recursive: true));
    await expectLater(
      manager(direct: d, aah: a, official: o, withPool: false).download(
        u: parsed,
        meta: meta,
        cacheRoot: dir.path,
        mode: DownloadMode.archive,
        source: 'aah',
        dltype: 'org',
      ),
      throwsA(isA<StateError>()
          .having((e) => e.message, 'message', contains('AAH'))),
    );
    expect(d.calls, isEmpty);
    expect(o.calls, isEmpty);
  });

  test('AAH 重采样归档与原图断点独立保存', () async {
    final dir = await Directory.systemTemp.createTemp('aah_res_');
    addTearDown(() => dir.delete(recursive: true));
    final gallery = Directory('${dir.path}/1')..createSync();
    final old = File('${gallery.path}/.aah-task.part')
      ..writeAsStringSync('original');
    final saved = File('${gallery.path}/.aah-task.json')
      ..writeAsStringSync(jsonEncode({
        'gid': 1,
        'token': 'aaaaaaaaaa',
        'url': 'https://a.hath.network/old/2'
      }));
    final a = _RouterAdapter((r) {
      if (r.path.endsWith('/api/v1/parse')) {
        return (
          status: 200,
          body: jsonEncode({
            'archive_url':
                'https://a.hath.network/key%2Fpart/2?ticket=x&autostart=1'
          }),
          bytes: null
        );
      }
      expect(r.uri.pathSegments, ['key/part', '3']);
      expect(r.uri.queryParameters, {'ticket': 'x', 'start': '1'});
      return (status: 200, body: '', bytes: zip);
    });
    final unused =
        _RouterAdapter((_) => throw StateError('unexpected fallback'));
    final result = await manager(direct: unused, official: unused, aah: a)
        .download(
      u: parsed,
      meta: meta,
      cacheRoot: dir.path,
      mode: DownloadMode.archive,
      source: 'aah',
      dltype: 'res',
      resumeId: 'task',
    );
    expect(result.provenance, startsWith('aah(res,'));
    expect(result.imagePaths, hasLength(1));
    expect(old.readAsStringSync(), 'original');
    expect(saved.existsSync(), true);
    expect(unused.calls, isEmpty);
  });

  test('AAH cannot silently substitute original for unrecognized resample link',
      () {
    const result = AahParseResult(
        cached: true, archiveUrl: 'https://a.hath.network/12?ticket=2');
    expect(() => result.downloadUrl('res'), throwsA(isA<AahException>()));
    expect(result.downloadUrl('org'), result.archiveUrl);
  });

  test('AAH 链接过期(404) → 自动 force 重解析换新链接', () async {
    var parseCount = 0;
    ({int status, String body, Uint8List? bytes}) aahLifecycle(
        RequestOptions o) {
      final path = o.path;
      if (path.endsWith('/api/v1/parse')) {
        parseCount++;
        final data = (o.data as Map?) ?? const {};
        final force = data['force'] == true;
        if (parseCount == 1 && !force) {
          return (
            status: 200,
            body: jsonEncode({
              'cached': true,
              'archive_url': 'https://sunvxqrqcj.hath.network/a.zip'
            }),
            bytes: null
          );
        }
        return (
          status: 200,
          body: jsonEncode({
            'cached': false,
            'archive_url': 'https://taopjgvkhp.hath.network/b.zip',
            'gp_cost': 500,
          }),
          bytes: null
        );
      }
      if (path.contains('sunvxqrqcj.hath.network')) {
        return (status: 404, body: 'gone', bytes: null);
      }
      if (path.contains('taopjgvkhp.hath.network')) {
        return (status: 200, body: '', bytes: zip);
      }
      return (status: -1, body: '', bytes: null);
    }

    final d = _RouterAdapter((_) => throw StateError('unexpected direct'));
    final a = _RouterAdapter(aahLifecycle);
    final o = _RouterAdapter((_) => throw StateError('unexpected official'));
    final dir = await Directory.systemTemp.createTemp('aah_404_');
    addTearDown(() => dir.delete(recursive: true));
    final r = await manager(direct: d, aah: a, official: o).download(
      u: parsed,
      meta: meta,
      cacheRoot: dir.path,
      mode: DownloadMode.archive,
      source: 'aah',
      dltype: 'org',
    );
    expect(r.provenance, startsWith('aah'));
    expect(parseCount, 2, reason: '404 后必须 force=false 一次 + force=true 一次');
    expect(a.calls.where((c) => c.path.endsWith('/api/v1/parse')).length, 2);
  });

  test('官方归档仅请求所选规格且不触碰 AAH/直下', () async {
    final d = _RouterAdapter((_) => throw StateError('unexpected direct'));
    final a = _RouterAdapter((_) => throw StateError('unexpected aah'));
    var officialCalls = 0;
    final o = _RouterAdapter((req) {
      if (req.path.contains('/archiver.php')) {
        officialCalls++;
        return (status: 302, body: '', bytes: null);
      }
      if (req.path.contains('/dl.zip')) {
        return (status: 200, body: '', bytes: zip);
      }
      return (status: -1, body: '', bytes: null);
    }, headersFor: {
      'location': ['https://osobeyt.oweynbpvqcek.hath.network:54538/dl.zip']
    });
    final dir = await Directory.systemTemp.createTemp('official_only_');
    addTearDown(() => dir.delete(recursive: true));
    final r = await manager(direct: d, aah: a, official: o).download(
      u: parsed,
      meta: meta,
      cacheRoot: dir.path,
      mode: DownloadMode.archive,
      source: 'official',
      dltype: 'org',
    );
    expect(r.provenance, 'official(org)');
    expect(officialCalls, 1);
  });

  test('官方归档失败直接抛出，不静默回退到直下或 AAH', () async {
    final d = _RouterAdapter(galleryOk);
    final a = _RouterAdapter(aahOk);
    final o = _RouterAdapter((_) => (status: -1, body: '', bytes: null));
    final dir = await Directory.systemTemp.createTemp('official_fail_');
    addTearDown(() => dir.delete(recursive: true));
    await expectLater(
      manager(direct: d, aah: a, official: o).download(
        u: parsed,
        meta: meta,
        cacheRoot: dir.path,
        mode: DownloadMode.archive,
        source: 'official',
        dltype: 'res',
      ),
      throwsA(isA<DioException>()),
    );
    expect(d.calls, isEmpty);
    expect(a.calls, isEmpty);
  });

  test('AAH 续传被拒绝：保留分片和链接，不重新 parse 或切源重下', () async {
    final dir = await Directory.systemTemp.createTemp('resume_refused_');
    addTearDown(() => dir.delete(recursive: true));
    final gallery = Directory('${dir.path}/1')..createSync();
    final part = File('${gallery.path}/.aah-hold.part');
    await part.writeAsBytes(zip.sublist(0, 20));
    final state = File('${gallery.path}/.aah-hold.json');
    await state.writeAsString(jsonEncode({
      'gid': 1,
      'token': 'aaaaaaaaaa',
      'url': 'https://a.hath.network/resume.zip'
    }));
    final a =
        _RouterAdapter((_) => (status: 200, body: '', bytes: zip), headersFor: {
      'content-length': ['${zip.length}']
    });
    final d = _RouterAdapter((_) => (status: -1, body: '', bytes: null));
    final o = _RouterAdapter((_) => (status: -1, body: '', bytes: null));
    await expectLater(
      manager(direct: d, aah: a, official: o).download(
        u: parsed,
        meta: meta,
        cacheRoot: dir.path,
        mode: DownloadMode.archive,
        source: 'aah',
        dltype: 'org',
        resumeId: 'hold',
      ),
      throwsA(isA<ArchiveResumeException>()),
    );
    expect(await part.readAsBytes(), zip.sublist(0, 20));
    expect(await state.exists(), isTrue);
    expect(a.calls.map((c) => c.headers['Range']),
        ['bytes=20-', 'bytes=20-${zip.length - 1}']);
    expect(d.calls, isEmpty);
    expect(o.calls, isEmpty);
  });

  test('恢复任务复用旧 AAH 链接并发送 Range，不重复 parse', () async {
    const resumeId = 'task-42';
    final split = zip.length ~/ 2;
    final dir = await Directory.systemTemp.createTemp('arch_resume_');
    addTearDown(() => dir.delete(recursive: true));
    final galleryDir = Directory('${dir.path}/1')..createSync(recursive: true);
    File('${galleryDir.path}/.aah-$resumeId.part')
        .writeAsBytesSync(zip.sublist(0, split));
    File('${galleryDir.path}/.aah-$resumeId.json')
        .writeAsStringSync(jsonEncode({
      'gid': 1,
      'token': 'aaaaaaaaaa',
      'url': 'https://taopjgvkhp.hath.network/resume.zip',
    }));
    final a = _RouterAdapter(
      (request) => request.path.contains('/resume.zip')
          ? (status: 206, body: '', bytes: zip.sublist(split))
          : (status: -1, body: '', bytes: null),
      headersFor: {
        'content-range': ['bytes $split-${zip.length - 1}/${zip.length}']
      },
    );
    final r = await manager(
      direct: _RouterAdapter((_) => (status: -1, body: '', bytes: null)),
      aah: a,
      official: _RouterAdapter((_) => (status: -1, body: '', bytes: null)),
    ).download(
      u: parsed,
      meta: meta,
      cacheRoot: dir.path,
      mode: DownloadMode.archive,
      source: 'aah',
      dltype: 'org',
      resumeId: resumeId,
    );
    expect(r.provenance, contains('断点续传'));
    expect(a.calls.where((c) => c.path.endsWith('/api/v1/parse')), isEmpty);
    final request = a.calls.singleWhere((c) => c.path.contains('/resume.zip'));
    expect(request.headers['Range'], 'bytes=$split-');
    expect(
        File('${galleryDir.path}/.aah-$resumeId.part').existsSync(), isFalse);
    expect(
        File('${galleryDir.path}/.aah-$resumeId.json').existsSync(), isFalse);
  });

  test('AAH 下载中取消/暂停释放密钥租约并在恢复后断点续传', () async {
    final token = CancelToken();
    var cancelNextDownload = true;
    final a = _RouterAdapter((o) {
      if (cancelNextDownload && o.path.contains('/download.zip')) {
        cancelNextDownload = false;
        token.cancel('test');
        throw DioException.requestCancelled(requestOptions: o, reason: 'test');
      }
      return aahOk(o);
    });
    final d = _RouterAdapter((_) => throw StateError('unexpected direct'));
    final o = _RouterAdapter((_) => throw StateError('unexpected official'));
    final mgr = manager(direct: d, aah: a, official: o);
    final dir = Directory.systemTemp.createTempSync('eh2pdf_mgr_');
    addTearDown(() => dir.deleteSync(recursive: true));
    await expectLater(
      mgr.download(
        u: parsed,
        meta: meta,
        cacheRoot: dir.path,
        mode: DownloadMode.archive,
        source: 'aah',
        dltype: 'org',
        cancelToken: token,
        resumeId: 'lease-test',
      ),
      throwsA(isA<DownloadInterrupt>()),
    );
    final resumed = await mgr.download(
      u: parsed,
      meta: meta,
      cacheRoot: dir.path,
      mode: DownloadMode.archive,
      source: 'aah',
      dltype: 'org',
      resumeId: 'lease-test',
    );
    expect(resumed.provenance, contains('断点续传'),
        reason: '暂停必须释放密钥租约，继续后仍能取得密钥并复用链接');
  });

  test('直下阶段取消抛出 DownloadInterrupt 且不触碰归档通道', () async {
    final token = CancelToken();
    final d = _RouterAdapter((o) {
      token.cancel('cancelled in direct');
      throw DioException.requestCancelled(
          requestOptions: o, reason: 'cancelled in direct');
    });
    final a = _RouterAdapter(aahOk);
    final o = _RouterAdapter(officialOk);
    final dir = Directory.systemTemp.createTempSync('eh2pdf_mgr_cancel_');
    addTearDown(() => dir.deleteSync(recursive: true));
    await expectLater(
      manager(direct: d, aah: a, official: o).download(
        u: parsed,
        meta: meta,
        cacheRoot: dir.path,
        mode: DownloadMode.direct,
        source: 'aah',
        dltype: 'org',
        cancelToken: token,
      ),
      throwsA(isA<DownloadInterrupt>()),
    );
    expect(a.calls, isEmpty);
    expect(o.calls, isEmpty);
  });

  test('AAH 取消令牌已取消时 parse 直接抛 DownloadInterrupt 不发请求', () async {
    final a = _RouterAdapter(aahOk);
    final client = AahClient(dio: Dio()..httpClientAdapter = a);
    final token = CancelToken()..cancel('stopped');
    await expectLater(
      client.parse(
        key: 'sk-test',
        galleryId: 1,
        galleryKey: 'aaaaaaaaaa',
        cancelToken: token,
      ),
      throwsA(isA<DownloadInterrupt>()),
    );
    expect(a.calls, isEmpty);
  });
}
