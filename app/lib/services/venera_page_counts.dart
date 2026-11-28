part of 'venera_library.dart';

typedef _PageCountKey = (String, String, String, String?);

enum VeneraPageCountFailure {
  loginRequired,
  forbidden,
  notFound,
  rateLimited,
  network,
  server,
  source,
}

class VeneraPageCountException implements Exception {
  const VeneraPageCountException(this.reason, [this.statusCode]);
  final VeneraPageCountFailure reason;
  final int? statusCode;

  factory VeneraPageCountException.from(Object error) {
    // Script errors can include URLs and credentials. Export only a known
    // category and a recognizable HTTP status, never the upstream text.
    final text = error.toString().split('\n').first;
    final match = RegExp(
      r'\b(?:HTTP(?:/\d(?:\.\d)?)?|status(?:\s*code)?)\s*[:=]?\s*([45]\d\d)\b',
      caseSensitive: false,
    ).firstMatch(text);
    final status = int.tryParse(match?[1] ?? '');
    final reason = switch (status ?? 0) {
      401 => VeneraPageCountFailure.loginRequired,
      403 => VeneraPageCountFailure.forbidden,
      404 || 410 => VeneraPageCountFailure.notFound,
      429 => VeneraPageCountFailure.rateLimited,
      >= 500 => VeneraPageCountFailure.server,
      _
          when RegExp(
            r'login (?:expired|required)|not logged in|请先登录|請先登[入錄]',
            caseSensitive: false,
          ).hasMatch(text) =>
        VeneraPageCountFailure.loginRequired,
      _
          when error is SocketException ||
              error is TimeoutException ||
              RegExp(
                r'SocketException|HandshakeException|TimeoutException|connection (?:closed|reset|refused)|failed host lookup|timed out|响应超时',
                caseSensitive: false,
              ).hasMatch(text) =>
        VeneraPageCountFailure.network,
      _ => VeneraPageCountFailure.source,
    };
    return VeneraPageCountException(reason, status);
  }
}

class _PageCountRead {
  final cancel = CancelToken();
  late final Future<int?> result;
  int readers = 0;
}

final _countPool = Pool(2);
final _countReads = <(_PageCountKey, bool), _PageCountRead>{};
final _counts = <_PageCountKey, (int, DateTime)>{};
final _missingDetailCounts = <_PageCountKey, DateTime>{};

extension VeneraPageCounts on VeneraLibrary {
  _PageCountKey _countKey(
    VeneraSource source,
    String id,
    SourceRequest? chapter,
  ) => (
    thumbnailSessionKey(source),
    source.version,
    id,
    chapter?.hasChapterSelection != true
        ? null
        : jsonEncode([
            chapter!.chapterId,
            chapter.chapterIds,
            chapter.qualityKey,
            chapter.qualityValue,
          ]),
  );

  int? cachedPageCount(
    VeneraSource source,
    String id, {
    SourceRequest? chapter,
  }) {
    final key = _countKey(source, id, chapter);
    final entry = _counts[key];
    if (entry == null) return null;
    if (DateTime.now().isBefore(entry.$2)) return entry.$1;
    _counts.remove(key);
    return null;
  }

  BookMetadata? metadataForQueue(
    VeneraSource source,
    String id,
    BookMetadata? metadata,
  ) {
    if (metadata == null || metadata.pageCount != null) return metadata;
    final count = cachedPageCount(source, id);
    return count == null ? metadata : metadata.withPageCount(count);
  }

  Future<int?> resolvePageCount(
    VeneraSource source,
    String id,
    CancelToken cancel, {
    bool includeChapters = true,
    SourceRequest? chapter,
  }) async {
    if (cancel.isCancelled) throw cancel.cancelError!;
    final known = cachedPageCount(source, id, chapter: chapter);
    if (known != null) return known;
    final key = _countKey(source, id, chapter);
    final scopedChapter = chapter?.hasChapterSelection == true;
    final fullRead = (key, true);
    final readKey = _countReads.containsKey(fullRead)
        ? fullRead
        : (key, includeChapters || scopedChapter);
    if (!readKey.$2) {
      final retry = _missingDetailCounts[key];
      if (retry != null && DateTime.now().isBefore(retry)) return null;
      _missingDetailCounts.remove(key);
    }
    final read = _countReads.putIfAbsent(readKey, () {
      final read = _PageCountRead();
      read.result = _countPool
          .withResource(() async {
            if (read.cancel.isCancelled) throw read.cancel.cancelError!;
            final comicId = source.isEhGallery
                ? await galleryDetailsUrl(source, id)
                : id;
            if (read.cancel.isCancelled) throw read.cancel.cancelError!;
            final count = await _runSource(
              _dir.path,
              source,
              'pageCount',
              [
                comicId,
                includeChapters,
                chapter?.chapterId,
                chapter?.chapterIds,
              ],
              cancel: read.cancel,
              taskSettings: {
                if (scopedChapter && chapter?.qualityKey != null)
                  chapter!.qualityKey!: chapter.qualityValue,
              },
            ) as int?;
            if (read.cancel.isCancelled ||
                key != _countKey(source, id, chapter)) {
              return null;
            }
            final expires = DateTime.now().add(const Duration(minutes: 10));
            if (count != null) {
              if (_counts.length >= 256) _counts.remove(_counts.keys.first);
              _counts[key] = (count, expires);
              _missingDetailCounts.remove(key);
            } else if (!readKey.$2) {
              if (_missingDetailCounts.length >= 256) {
                _missingDetailCounts.remove(_missingDetailCounts.keys.first);
              }
              _missingDetailCounts[key] = expires;
            }
            return count;
          })
          .whenComplete(() {
            if (identical(_countReads[readKey], read)) {
              _countReads.remove(readKey);
            }
          });
      return read;
    });
    read.readers++;
    try {
      return await Future.any<int?>([
        read.result,
        cancel.whenCancel.then<int?>((error) => throw error),
      ]);
    } catch (error) {
      if (cancel.isCancelled) throw cancel.cancelError!;
      throw VeneraPageCountException.from(error);
    } finally {
      if (--read.readers == 0 && identical(_countReads[readKey], read)) {
        _countReads.remove(readKey);
        read.cancel.cancel();
      }
    }
  }
}
