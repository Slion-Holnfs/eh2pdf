part of 'venera_library.dart';

typedef _PageCountKey = (String, String, String);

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
  _PageCountKey _countKey(VeneraSource source, String id) =>
      (thumbnailSessionKey(source), source.version, id);

  int? cachedPageCount(VeneraSource source, String id) {
    final key = _countKey(source, id);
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
  }) async {
    if (cancel.isCancelled) throw cancel.cancelError!;
    final known = cachedPageCount(source, id);
    if (known != null) return known;
    final key = _countKey(source, id);
    final fullRead = (key, true);
    final readKey = _countReads.containsKey(fullRead)
        ? fullRead
        : (key, includeChapters);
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
            final count = await _runSource(_dir.path, source, 'pageCount', [
              comicId,
              includeChapters,
            ], cancel: read.cancel) as int?;
            if (read.cancel.isCancelled || key != _countKey(source, id)) {
              return null;
            }
            final expires = DateTime.now().add(const Duration(minutes: 10));
            if (count != null) {
              if (_counts.length >= 256) _counts.remove(_counts.keys.first);
              _counts[key] = (count, expires);
              _missingDetailCounts.remove(key);
            } else if (!includeChapters) {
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
    } finally {
      if (--read.readers == 0 && identical(_countReads[readKey], read)) {
        _countReads.remove(readKey);
        read.cancel.cancel();
      }
    }
  }
}
