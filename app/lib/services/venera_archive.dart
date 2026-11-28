part of 'venera_library.dart';

class VeneraArchive {
  const VeneraArchive(this.id, this.title, this.description);
  final String id, title, description;
}

extension SourceArchives on VeneraLibrary {
  Future<List<VeneraArchive>> archives(
    VeneraSource source,
    String comicId,
  ) async {
    final rows = await _call(source, 'archives', [comicId]) as List;
    return [for (final row in rows) VeneraArchive(row[0], row[1], row[2])];
  }
}

extension _RuntimeArchives on _Runtime {
  Future<List<String>> downloadArchive(
    String comicId,
    String archiveId,
    Directory dir,
    void Function(int, int) progress,
    void Function(int)? onChunk,
  ) async {
    dir.createSync(recursive: true);
    _atomic(File(p.join(dir.path, sourceCacheMarker)), [1]);
    final state = File(p.join(dir.path, '.venera-archive.json'));
    final zip = File(p.join(dir.path, '.venera-archive.zip'));
    final part = File(p.join(dir.path, '.venera-archive.part'));
    if (!zip.existsSync()) {
      final saved = _read(state) as Map?;
      final url =
          saved?['url'] ?? await call('archiveUrl', [comicId, archiveId]);
      if (url is! String) throw const FormatException('图源返回了无效的归档链接');
      // Some sources (notably H@H) dispatch to their own client and return ''.
      if (saved == null) _write(state, {'url': url});
      if (url.isEmpty) return [];
      final uri = _networkUri(url);
      final validator = saved?['validator'] as String?;
      final offset = validator != null && part.existsSync()
          ? part.lengthSync()
          : 0;
      await host.network(
        {
          'url': uri.toString(),
          'http_method': 'GET',
          'headers': {
            'Accept-Encoding': 'identity',
            if (offset > 0) 'Range': 'bytes=$offset-',
            if (offset > 0) 'If-Range': validator,
          },
        },
        streamTo: (res) async {
          final headers = Headers.fromMap(res.headers);
          final status = res.statusCode;
          if (status == 401 ||
              status == 403 ||
              status == 404 ||
              status == 410) {
            if (part.existsSync()) part.deleteSync();
            state.deleteSync();
            throw HttpException('归档地址已失效 ($status)，重试会向图源重新申请链接');
          }
          if (status != 200 && status != 206) {
            if (status == 416) _write(state, {'url': url});
            throw HttpException('下载归档失败 (HTTP $status)');
          }
          final append = status == 206;
          int total = res.contentLength;
          if (append) {
            final range = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$')
                .firstMatch(headers.value('content-range') ?? '');
            if (offset == 0 ||
                range == null ||
                int.parse(range[1]!) != offset ||
                int.parse(range[2]!) + 1 != int.parse(range[3]!)) {
              _write(state, {'url': url});
              throw const HttpException('归档响应中的续传范围不匹配');
            }
            total = int.parse(range[3]!);
          }
          const limit = 8 << 30;
          if (total > limit) throw StateError('归档超过大小限制');
          final etag = headers.value('etag');
          final nextValidator = etag != null && !etag.startsWith('W/')
              ? etag
              : headers.value('last-modified');
          final sink = await part.open(
            mode: append ? FileMode.append : FileMode.write,
          );
          var count = append ? offset : 0;
          final progressTimer = Stopwatch()..start();
          final knownTotal = total < 0 ? 0 : total;
          progress(count, knownTotal);
          try {
            _write(state, {
              'url': url,
              'validator': nextValidator ?? (append ? validator : null),
            });
            await for (final bytes in res.stream.timeout(
              const Duration(seconds: 45),
            )) {
              host.checkSession();
              count += bytes.length;
              if (count > limit) throw StateError('归档超过大小限制');
              onChunk?.call(bytes.length);
              await sink.writeFrom(bytes);
              if (progressTimer.elapsedMilliseconds >= 350) {
                progress(count, knownTotal);
                progressTimer.reset();
              }
            }
            if (total >= 0 && total != count) {
              throw const HttpException('归档下载不完整');
            }
            progress(count, knownTotal);
          } finally {
            await sink.close();
          }
        },
      );
      host.checkSession();
      await part.rename(zip.path);
    }
    try {
      return await Unpacker().unpackSourceFile(zip, dir, checkCancelled: host.checkSession);
    } catch (_) {
      host.checkSession();
      if (zip.existsSync()) zip.deleteSync();
      rethrow;
    }
  }
}
