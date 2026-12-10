part of 'venera_library.dart';

class VeneraSizeEstimate {
  const VeneraSizeEstimate({
    required this.bytes,
    required this.exact,
    this.pageCount,
    this.sampledPages = 0,
  });

  final int bytes;
  final bool exact;
  final int? pageCount;
  final int sampledPages;
}

typedef _SizeEstimateKey = (String, String, String, String?);

class _SizeEstimateRead {
  final cancel = CancelToken();
  late final Future<VeneraSizeEstimate?> result;
  int readers = 0;
}

final _sizePool = Pool(2);
final _sizeReads = <_SizeEstimateKey, _SizeEstimateRead>{};
final _sizeEstimates = <_SizeEstimateKey, (VeneraSizeEstimate, DateTime)>{};

extension VeneraSizeEstimates on VeneraLibrary {
  _SizeEstimateKey _sizeKey(
    VeneraSource source,
    String id,
    SourceRequest? request,
  ) => (
    thumbnailSessionKey(source),
    source.version,
    id,
    request == null
        ? null
        : jsonEncode([
            request.chapterId,
            request.chapterIds,
            request.qualityKey,
            request.qualityValue,
          ]),
  );

  bool _hasCachedScript(String url, String version) {
    final aliases = url == _sdkUrl
        ? [_sdkRaw, _sdkUrl]
        : veneraStorageAliases(url);
    return aliases.any(
      (alias) =>
          _slot(_dir, 'scripts', jsonEncode([alias, version])).existsSync(),
    );
  }

  /// Whether both the pinned Venera SDK and this source script are already
  /// cached locally so automatic pre-conversion size preview can run without
  /// triggering background script downloads.
  bool isSourceReadyForEstimate(VeneraSource source) =>
      source.scriptUrl.trim().isNotEmpty &&
      _hasCachedScript(_sdkUrl, '2.8.1') &&
      _hasCachedScript(source.scriptUrl, source.version);

  VeneraSizeEstimate? cachedSizeEstimate(
    VeneraSource source,
    String id, {
    SourceRequest? request,
  }) {
    final key = _sizeKey(source, id, request);
    final entry = _sizeEstimates[key];
    if (entry == null) return null;
    if (DateTime.now().isBefore(entry.$2)) return entry.$1;
    _sizeEstimates.remove(key);
    return null;
  }

  Future<VeneraSizeEstimate?> estimateSize(
    VeneraSource source,
    String id,
    CancelToken cancel, {
    SourceRequest? request,
  }) async {
    if (cancel.isCancelled) throw cancel.cancelError!;
    // Archive downloads can spend account quota or trigger paid generation when
    // resolving URLs; never probe them during preview.
    if (request?.archiveId != null) return null;
    final known = cachedSizeEstimate(source, id, request: request);
    if (known != null) return known;
    final key = _sizeKey(source, id, request);
    final read = _sizeReads.putIfAbsent(key, () {
      final read = _SizeEstimateRead();
      read.result = _sizePool
          .withResource(() async {
            if (read.cancel.isCancelled) throw read.cancel.cancelError!;
            final comicId = source.isEhGallery
                ? await galleryDetailsUrl(source, id)
                : id;
            if (read.cancel.isCancelled) throw read.cancel.cancelError!;
            final raw =
                await _runSource(
                      _dir.path,
                      source,
                      'estimateSize',
                      [
                        comicId,
                        request?.chapterId,
                        request?.chapterIds ?? const <String>[],
                      ],
                      cancel: read.cancel,
                      taskSettings: {
                        if (request?.qualityKey != null)
                          request!.qualityKey!: request.qualityValue,
                      },
                    )
                    as Map?;
            if (read.cancel.isCancelled ||
                key != _sizeKey(source, id, request) ||
                raw == null) {
              return null;
            }
            final bytes = (raw['bytes'] as num?)?.toInt();
            if (bytes == null || bytes <= 0) return null;
            final pageCount = (raw['pageCount'] as num?)?.toInt();
            final estimate = VeneraSizeEstimate(
              bytes: bytes,
              exact: raw['exact'] == true,
              pageCount: pageCount != null && pageCount > 0 ? pageCount : null,
              sampledPages: (raw['sampledPages'] as num?)?.toInt() ?? 0,
            );
            final expires = DateTime.now().add(const Duration(minutes: 10));
            if (_sizeEstimates.length >= 256) {
              _sizeEstimates.remove(_sizeEstimates.keys.first);
            }
            _sizeEstimates[key] = (estimate, expires);
            if (raw['exactPageCount'] == true &&
                estimate.pageCount != null &&
                estimate.pageCount! > 0) {
              final countKey = _countKey(source, id, request);
              if (_counts.length >= 256) _counts.remove(_counts.keys.first);
              _counts[countKey] = (estimate.pageCount!, expires);
            }
            return estimate;
          })
          .whenComplete(() {
            if (identical(_sizeReads[key], read)) {
              _sizeReads.remove(key);
            }
          });
      return read;
    });
    read.readers++;
    try {
      return await Future.any<VeneraSizeEstimate?>([
        read.result,
        cancel.whenCancel.then<VeneraSizeEstimate?>((error) => throw error),
      ]);
    } catch (error) {
      if (cancel.isCancelled) throw cancel.cancelError!;
      throw VeneraPageCountException.from(error);
    } finally {
      if (--read.readers == 0 && identical(_sizeReads[key], read)) {
        _sizeReads.remove(key);
        read.cancel.cancel();
      }
    }
  }
}
