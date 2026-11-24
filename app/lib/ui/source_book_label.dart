/// 图源搜索/列表结果行的轻量原生风格图文组件：
/// - 有封面时通过 [VeneraLibrary.thumbnail] 异步拉取缩略图，不独立发送用户 Cookies；
/// - 固定紧凑尺寸（不超过 40-48dp），WiFi/大屏一致，标题与有限标签/副标题控制在两行以内；
/// - 基于 source.key/identityUrl/profileId/book.id 键控状态、取消上一请求，并带内存 LRU 与
///   并发去重/快速滚屏延迟加载，避免滚屏触发多次重建下载。
library;

import 'dart:collection';
import 'dart:typed_data';

import 'package:flutter/material.dart';
import 'package:dio/dio.dart' show CancelToken;

import '../services/venera_library.dart';

class _InFlightThumb {
  _InFlightThumb(this.cancelToken);

  final CancelToken cancelToken;
  late final Future<Uint8List?> future;
  int listeners = 0;
  bool cancelled = false;

  void cancel() {
    if (cancelled) return;
    cancelled = true;
    cancelToken.cancel();
  }
}

class _ThumbCache {
  static const int maxEntries = 180;
  static const int maxBytes = 16 * 1024 * 1024;
  static const int maxFailedEntries = 64;
  static const Duration failedTtl = Duration(seconds: 30);

  final LinkedHashMap<String, Uint8List> _entries =
      LinkedHashMap<String, Uint8List>();
  final LinkedHashMap<String, DateTime> _failed =
      LinkedHashMap<String, DateTime>();
  final Map<String, _InFlightThumb> _inFlight = <String, _InFlightThumb>{};
  int _totalBytes = 0;

  Uint8List? get(String key) {
    final bytes = _entries.remove(key);
    if (bytes == null) return null;
    _entries[key] = bytes;
    return bytes;
  }

  bool isRecentlyFailed(String key) {
    final at = _failed[key];
    if (at == null) return false;
    if (DateTime.now().difference(at) > failedTtl) {
      _failed.remove(key);
      return false;
    }
    return true;
  }

  void put(String key, Uint8List bytes) {
    if (bytes.isEmpty) return;
    _failed.remove(key);
    final prev = _entries.remove(key);
    if (prev != null) {
      _totalBytes -= prev.lengthInBytes;
    }
    if (bytes.lengthInBytes > maxBytes) return;
    _entries[key] = bytes;
    _totalBytes += bytes.lengthInBytes;
    while (_entries.length > maxEntries || _totalBytes > maxBytes) {
      final oldestKey = _entries.keys.first;
      final removed = _entries.remove(oldestKey);
      if (removed != null) {
        _totalBytes -= removed.lengthInBytes;
      }
    }
  }

  void markFailed(String key) {
    _failed.remove(key);
    _failed[key] = DateTime.now();
    while (_failed.length > maxFailedEntries) {
      _failed.remove(_failed.keys.first);
    }
  }

  _InFlightThumb acquire(
    String key,
    VeneraLibrary library,
    VeneraSource source,
    VeneraBook book,
  ) {
    final existing = _inFlight[key];
    if (existing != null) {
      existing.listeners += 1;
      return existing;
    }
    final token = CancelToken();
    final entry = _InFlightThumb(token)..listeners = 1;
    _inFlight[key] = entry;
    entry.future =
        Future<Uint8List?>.sync(() => library.thumbnail(source, book, token))
            .then<Uint8List?>(
              (bytes) {
                if (identical(_inFlight[key], entry)) {
                  _inFlight.remove(key);
                }
                if (bytes != null && bytes.isNotEmpty) {
                  put(key, bytes);
                  return bytes;
                }
                if (!entry.cancelled) {
                  markFailed(key);
                }
                return null;
              },
              onError: (Object error, StackTrace stackTrace) {
                if (identical(_inFlight[key], entry)) {
                  _inFlight.remove(key);
                }
                if (!entry.cancelled) {
                  markFailed(key);
                }
                return null;
              },
            );
    return entry;
  }

  void release(String key, _InFlightThumb entry) {
    entry.listeners -= 1;
    if (entry.listeners <= 0) {
      if (identical(_inFlight[key], entry)) {
        _inFlight.remove(key);
      }
      entry.cancel();
    }
  }

  void clear() {
    for (final entry in _inFlight.values.toList()) {
      entry.cancel();
    }
    _inFlight.clear();
    _entries.clear();
    _failed.clear();
    _totalBytes = 0;
  }
}

class SourceBookLabel extends StatelessWidget {
  const SourceBookLabel({
    super.key,
    required this.source,
    required this.book,
    this.library,
    this.profileId,
  });

  final VeneraSource source;
  final VeneraBook book;
  final VeneraLibrary? library;
  final String? profileId;

  static final Expando<_ThumbCache> _caches = Expando<_ThumbCache>(
    'source_book_thumb_cache',
  );

  static _ThumbCache _cacheFor(VeneraLibrary library) {
    return _caches[library] ??= _ThumbCache();
  }

  static void clearCache([VeneraLibrary? library]) {
    _caches[library ?? VeneraLibrary.instance]?.clear();
  }

  static String identityKeyOf(
    VeneraSource source,
    VeneraBook book, {
    String? profileId,
  }) {
    final srcKey = _str(source.key);
    final identityUrl = _str(source.identityUrl);
    final resolvedProfileId = _str(profileId ?? source.profileId);
    final bookId = _str(book.id);
    return '$srcKey\u0000$identityUrl\u0000$resolvedProfileId\u0000$bookId';
  }

  static String _str(Object? value) => value == null ? '' : '$value';

  static String? _buildSecondaryText(VeneraBook book, String title) {
    final subtitle = book.subtitle?.trim();
    final hasSubtitle =
        subtitle != null && subtitle.isNotEmpty && subtitle != title;
    final tags = <String>[];
    final seen = <String>{};
    for (final raw in book.tags) {
      final tag = raw.trim();
      if (tag.isEmpty || !seen.add(tag)) continue;
      tags.add(tag);
      if (tags.length >= 3) break;
    }
    if (hasSubtitle && tags.isNotEmpty) {
      return '$subtitle · ${tags.take(2).join(' · ')}';
    }
    if (hasSubtitle) return subtitle;
    if (tags.isNotEmpty) return tags.join(' · ');
    return null;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final trimmedTitle = book.title.trim();
    final title = trimmedTitle.isEmpty ? book.id : trimmedTitle;
    final secondary = _buildSecondaryText(book, title);
    final cover = book.cover?.trim();
    final hasCover = cover != null && cover.isNotEmpty;

    final textColumn = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          title,
          maxLines: secondary == null ? 2 : 1,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.bodyMedium?.copyWith(
            height: secondary == null ? 1.35 : 1.3,
          ),
        ),
        if (secondary != null) ...[
          const SizedBox(height: 2),
          Text(
            secondary,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.25,
            ),
          ),
        ],
      ],
    );

    if (!hasCover) {
      return textColumn;
    }

    final identityKey = identityKeyOf(source, book, profileId: profileId);
    final cacheKey = '$identityKey\u0000$cover';
    final effectiveLibrary = library ?? VeneraLibrary.instance;

    return Row(
      crossAxisAlignment: CrossAxisAlignment.center,
      children: [
        _SourceBookThumb(
          key: ValueKey<String>(identityKey),
          cacheKey: cacheKey,
          source: source,
          book: book,
          library: effectiveLibrary,
        ),
        const SizedBox(width: 10),
        Expanded(child: textColumn),
      ],
    );
  }
}

class _SourceBookThumb extends StatefulWidget {
  const _SourceBookThumb({
    super.key,
    required this.cacheKey,
    required this.source,
    required this.book,
    required this.library,
  });

  final String cacheKey;
  final VeneraSource source;
  final VeneraBook book;
  final VeneraLibrary library;

  @override
  State<_SourceBookThumb> createState() => _SourceBookThumbState();
}

class _SourceBookThumbState extends State<_SourceBookThumb> {
  static const double _width = 34;
  static const double _height = 46;

  Uint8List? _bytes;
  bool _failed = false;
  int _loadSeq = 0;
  _InFlightThumb? _activeInFlight;
  String? _activeKey;
  ScrollPosition? _scrollPosition;
  bool _deferredPending = false;

  _ThumbCache get _cache => SourceBookLabel._cacheFor(widget.library);

  @override
  void initState() {
    super.initState();
    _syncFromCache();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _maybeStartLoad();
  }

  @override
  void didUpdateWidget(_SourceBookThumb oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.cacheKey != widget.cacheKey ||
        !identical(oldWidget.library, widget.library)) {
      _detachScrollListener();
      _releaseActive(oldWidget.library);
      _loadSeq += 1;
      _bytes = null;
      _failed = false;
      _syncFromCache();
      _maybeStartLoad();
    }
  }

  @override
  void dispose() {
    _detachScrollListener();
    _releaseActive(widget.library);
    _loadSeq += 1;
    super.dispose();
  }

  void _syncFromCache() {
    final cached = _cache.get(widget.cacheKey);
    if (cached != null) {
      _bytes = cached;
      _failed = false;
      return;
    }
    if (_cache.isRecentlyFailed(widget.cacheKey)) {
      _failed = true;
    }
  }

  void _maybeStartLoad() {
    if (_bytes != null || _failed || _activeInFlight != null) return;
    if (Scrollable.recommendDeferredLoadingForContext(context)) {
      _attachScrollListener();
      return;
    }
    _detachScrollListener();
    _startLoad();
  }

  void _attachScrollListener() {
    final pos = Scrollable.maybeOf(context)?.position;
    if (pos == null) {
      _startLoad();
      return;
    }
    if (!identical(_scrollPosition, pos)) {
      _detachScrollListener();
      _scrollPosition = pos;
      pos.isScrollingNotifier.addListener(_onScrollChanged);
    }
    _deferredPending = true;
  }

  void _detachScrollListener() {
    _scrollPosition?.isScrollingNotifier.removeListener(_onScrollChanged);
    _scrollPosition = null;
    _deferredPending = false;
  }

  void _onScrollChanged() {
    if (!mounted || !_deferredPending) return;
    final scrolling = _scrollPosition?.isScrollingNotifier.value ?? false;
    if (!scrolling || !Scrollable.recommendDeferredLoadingForContext(context)) {
      _detachScrollListener();
      _maybeStartLoad();
    }
  }

  void _releaseActive(VeneraLibrary library) {
    final active = _activeInFlight;
    final key = _activeKey;
    _activeInFlight = null;
    _activeKey = null;
    if (active != null && key != null) {
      SourceBookLabel._cacheFor(library).release(key, active);
    }
  }

  void _startLoad() {
    final seq = ++_loadSeq;
    final key = widget.cacheKey;
    final entry = _cache.acquire(
      key,
      widget.library,
      widget.source,
      widget.book,
    );
    _activeInFlight = entry;
    _activeKey = key;
    entry.future.then((bytes) {
      if (!mounted || seq != _loadSeq) return;
      if (identical(_activeInFlight, entry)) {
        _activeInFlight = null;
        _activeKey = null;
      }
      setState(() {
        _bytes = bytes;
        _failed = bytes == null;
      });
    });
  }

  Widget _placeholder(BuildContext context, {required bool failed}) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      width: _width,
      height: _height,
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(4),
      ),
      alignment: Alignment.center,
      child: Icon(
        failed ? Icons.broken_image_outlined : Icons.image_outlined,
        size: 16,
        color: cs.outline,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    if (bytes != null) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(4),
        child: Image.memory(
          bytes,
          width: _width,
          height: _height,
          fit: BoxFit.cover,
          gaplessPlayback: true,
          filterQuality: FilterQuality.low,
          errorBuilder: (context, error, stackTrace) =>
              _placeholder(context, failed: true),
        ),
      );
    }
    return _placeholder(context, failed: _failed);
  }
}
