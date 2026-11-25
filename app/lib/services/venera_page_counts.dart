part of 'venera_library.dart';

typedef _PageCountKey = (String, String, String);

class _PageCountRead {
  final cancel = CancelToken();
  late final Future<int?> result;
  int readers = 0;
}

final _countPool = Pool(2);
final _countReads = <_PageCountKey, _PageCountRead>{};
final _counts = <_PageCountKey, (int, DateTime)>{};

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

  Future<int?> resolvePageCount(
    VeneraSource source,
    String id,
    CancelToken cancel,
  ) async {
    if (cancel.isCancelled) throw cancel.cancelError!;
    final known = cachedPageCount(source, id);
    if (known != null) return known;
    final key = _countKey(source, id);
    final read = _countReads.putIfAbsent(key, () {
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
            ], cancel: read.cancel) as int?;
            if (count != null &&
                !read.cancel.isCancelled &&
                key == _countKey(source, id)) {
              if (_counts.length >= 256) _counts.remove(_counts.keys.first);
              _counts[key] = (
                count,
                DateTime.now().add(const Duration(minutes: 10)),
              );
            }
            return count;
          })
          .whenComplete(() {
            if (identical(_countReads[key], read)) _countReads.remove(key);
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
      if (--read.readers == 0 && identical(_countReads[key], read)) {
        _countReads.remove(key);
        read.cancel.cancel();
      }
    }
  }
}
