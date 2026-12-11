/// 图源搜索/收藏/详情/转前预览共用的原生风格图文组件：
/// - 有封面时通过 [VeneraLibrary.thumbnail] 异步拉取缩略图，不独立发送用户 Cookies；
/// - 支持紧凑版（[expanded] = false）与详情版（[expanded] = true），展示封面、最多两行标题与
///   副标题、评分、总页数（无已知页数时提供按需手动查询）、作者、上传者及汉化标签；
/// - 基于 source.key/identityUrl/profileId/book.id 键控状态、取消上一请求，并带内存 LRU 与
///   并发去重/快速滚屏延迟加载，避免滚屏触发多次重建下载或自动批量查页数。
library;

import 'dart:async';
import 'dart:collection';
import 'dart:typed_data';

import 'package:material_ui/material_ui.dart';
import 'package:dio/dio.dart' show CancelToken;
import 'package:eh2pdf_core/eh2pdf_core.dart'
    show SourceRequest, humanReadableSize;

import '../services/search_tags.dart';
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

class _TagDisplay {
  const _TagDisplay({
    required this.raw,
    required this.color,
    required this.background,
    required this.vote,
    this.sourceLabel,
  });

  final String raw;
  final Color? color;
  final Color? background;
  final String? vote;
  final String? sourceLabel;

  bool get hasRealStyle => color != null || background != null || vote != null;
}

class _TagColors {
  const _TagColors({
    required this.foreground,
    required this.background,
    required this.border,
  });

  final Color foreground;
  final Color background;
  final Color border;
}

class SourceBookLabel extends StatelessWidget {
  const SourceBookLabel({
    super.key,
    required this.source,
    required this.book,
    this.library,
    this.profileId,
    this.expanded = false,
    this.showPageCount = true,
    this.showFileSize = true,
    this.onPageCountResolved,
  });

  final VeneraSource source;
  final VeneraBook book;
  final VeneraLibrary? library;
  final String? profileId;
  final bool expanded;
  final bool showPageCount;
  final bool showFileSize;
  final ValueChanged<int>? onPageCountResolved;

  static const int _compactMaxTags = 4;
  static const int _expandedInitialMaxTags = 8;
  static const double _compactCoverWidth = 52;
  static const double _compactCoverHeight = 74;
  static const double _expandedCoverWidth = 76;
  static const double _expandedCoverHeight = 108;

  static final RegExp _whitespacePattern = RegExp(r'\s+');

  static final Expando<_ThumbCache> _caches = Expando<_ThumbCache>(
    'source_book_thumb_cache',
  );

  static _ThumbCache _cacheFor(VeneraLibrary library) {
    return _caches[library] ??= _ThumbCache();
  }

  static void clearCache([VeneraLibrary? library]) {
    _caches[library ?? VeneraLibrary.instance]?.clear();
  }

  static String _identityKeyForId(
    VeneraSource source,
    String comicId, {
    String? profileId,
  }) {
    final srcKey = _str(source.key);
    final identityUrl = _str(source.identityUrl);
    final resolvedProfileId = _str(profileId ?? source.profileId);
    return '$srcKey\u0000$identityUrl\u0000$resolvedProfileId\u0000$comicId';
  }

  static String identityKeyOf(
    VeneraSource source,
    VeneraBook book, {
    String? profileId,
  }) {
    return _identityKeyForId(source, _str(book.id), profileId: profileId);
  }

  static String _str(Object? value) => value == null ? '' : '$value';

  static String _normalizeCompare(String value) {
    return value.trim().replaceAll(_whitespacePattern, ' ').toLowerCase();
  }

  static int? _validPageCount(int? value) {
    if (value == null || value <= 0) return null;
    return value;
  }

  static String? _resolveSubtitle(VeneraBook book, String title) {
    final normalizedTitle = _normalizeCompare(title);
    for (final candidate in <String?>[book.subtitle, book.japaneseTitle]) {
      final text = candidate?.trim();
      if (text == null || text.isEmpty) continue;
      if (_normalizeCompare(text) == normalizedTitle) continue;
      return text;
    }
    return null;
  }

  static List<String> _resolveAuthors(VeneraBook book) {
    final result = <String>[];
    final seen = <String>{};
    for (final raw in book.authors) {
      final author = raw.trim();
      if (author.isEmpty) continue;
      if (seen.add(author.toLowerCase())) {
        result.add(author);
      }
    }
    return result;
  }

  static String? _resolveUploader(VeneraBook book) {
    final uploader = book.uploader?.trim();
    if (uploader == null || uploader.isEmpty) return null;
    return uploader;
  }

  static double? _resolveRating(VeneraBook book) {
    final rating = book.rating;
    if (rating == null || !rating.isFinite || rating < 0) return null;
    return rating.clamp(0.0, 5.0).toDouble();
  }

  static Color? _parseHexColor(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;

    final has0xPrefix = trimmed.startsWith('0x') || trimmed.startsWith('0X');
    final hex = trimmed.startsWith('#')
        ? trimmed.substring(1)
        : has0xPrefix
        ? trimmed.substring(2)
        : trimmed;

    final String argb;
    if (hex.length == 3) {
      argb = 'FF${hex[0]}${hex[0]}${hex[1]}${hex[1]}${hex[2]}${hex[2]}';
    } else if (hex.length == 4) {
      argb =
          '${hex[3]}${hex[3]}${hex[0]}${hex[0]}${hex[1]}${hex[1]}${hex[2]}${hex[2]}';
    } else if (hex.length == 6) {
      argb = 'FF$hex';
    } else if (hex.length == 8) {
      argb = has0xPrefix ? hex : '${hex.substring(6, 8)}${hex.substring(0, 6)}';
    } else {
      return null;
    }

    final value = int.tryParse(argb, radix: 16);
    if (value == null) return null;
    final alpha = (value >> 24) & 0xFF;
    if (alpha == 0) return null;
    return Color(value);
  }

  static String? _normalizeVote(String? raw) {
    final normalized = raw?.trim().toLowerCase();
    if (normalized == 'up' || normalized == 'down') {
      return normalized;
    }
    return null;
  }

  static List<_TagDisplay> _resolveTags(VeneraBook book) {
    if (book.tags.isEmpty) return const <_TagDisplay>[];

    final styles = book.tagStyles;
    Map<String, _TagDisplay>? normalizedStyleLookup;
    if (styles.isNotEmpty) {
      normalizedStyleLookup = <String, _TagDisplay>{};
      for (final entry in styles.entries) {
        final key = entry.key.trim().toLowerCase();
        if (key.isEmpty || normalizedStyleLookup.containsKey(key)) continue;
        final style = entry.value;
        final parsed = _TagDisplay(
          raw: entry.key.trim(),
          color: _parseHexColor(style.color),
          background: _parseHexColor(style.background),
          vote: _normalizeVote(style.vote),
          sourceLabel:
              book.tagNames[entry.key] ?? book.tagNames[entry.key.trim()],
        );
        if (parsed.hasRealStyle) {
          normalizedStyleLookup[key] = parsed;
        }
      }
    }

    final styled = <_TagDisplay>[];
    final plain = <_TagDisplay>[];
    final seen = <String>{};

    for (final raw in book.tags) {
      final tag = raw.trim();
      if (tag.isEmpty) continue;
      final normalizedKey = tag.toLowerCase();
      if (!seen.add(normalizedKey)) continue;

      final exact = styles[raw] ?? styles[tag];
      Color? color = exact != null ? _parseHexColor(exact.color) : null;
      Color? background = exact != null
          ? _parseHexColor(exact.background)
          : null;
      String? vote = exact != null ? _normalizeVote(exact.vote) : null;
      if (color == null &&
          background == null &&
          vote == null &&
          normalizedStyleLookup != null) {
        final fallback = normalizedStyleLookup[normalizedKey];
        if (fallback != null) {
          color = fallback.color;
          background = fallback.background;
          vote = fallback.vote;
        }
      }

      final display = _TagDisplay(
        raw: tag,
        color: color,
        background: background,
        vote: vote,
        sourceLabel: book.tagNames[raw] ?? book.tagNames[tag],
      );
      if (display.hasRealStyle) {
        styled.add(display);
      } else {
        plain.add(display);
      }
    }

    if (styled.isEmpty) return plain;
    if (plain.isEmpty) return styled;
    return <_TagDisplay>[...styled, ...plain];
  }

  static double _contrastRatio(Color a, Color b) {
    final l1 = a.computeLuminance();
    final l2 = b.computeLuminance();
    final lighter = l1 > l2 ? l1 : l2;
    final darker = l1 > l2 ? l2 : l1;
    return (lighter + 0.05) / (darker + 0.05);
  }

  static Color _bestOnColor(Color background) {
    const light = Color(0xFFFFFFFF);
    const dark = Color(0xFF111827);
    return _contrastRatio(light, background) >= _contrastRatio(dark, background)
        ? light
        : dark;
  }

  static Color _ensureContrast(
    Color foreground,
    Color background, {
    double minContrast = 4.5,
  }) {
    final opaqueFg = foreground.withAlpha(0xFF);
    if (_contrastRatio(opaqueFg, background) >= minContrast) {
      return opaqueFg;
    }

    const lightFallback = Color(0xFFFFFFFF);
    const darkFallback = Color(0xFF111827);
    final lightTargetRatio = _contrastRatio(lightFallback, background);
    final darkTargetRatio = _contrastRatio(darkFallback, background);
    final lighten = lightTargetRatio >= darkTargetRatio;

    final hsl = HSLColor.fromColor(opaqueFg);
    Color best = opaqueFg;
    double bestRatio = _contrastRatio(opaqueFg, background);
    final startL = hsl.lightness;
    final endL = lighten ? 0.96 : 0.08;

    const steps = 16;
    for (var i = 1; i <= steps; i++) {
      final t = i / steps;
      final nextL = (startL + (endL - startL) * t).clamp(0.0, 1.0);
      final candidate = hsl.withLightness(nextL).toColor();
      final ratio = _contrastRatio(candidate, background);
      if (ratio > bestRatio) {
        best = candidate;
        bestRatio = ratio;
      }
      if (ratio >= minContrast) {
        return candidate;
      }
    }

    final fallback = lighten ? lightFallback : darkFallback;
    final fallbackRatio = lighten ? lightTargetRatio : darkTargetRatio;
    return fallbackRatio > bestRatio ? fallback : best;
  }

  static _TagColors _resolveTagColors(_TagDisplay tag, ThemeData theme) {
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final surface = cs.surface;

    if (tag.background != null && tag.color != null) {
      final bg = Color.alphaBlend(tag.background!, surface);
      final rawFg = Color.alphaBlend(tag.color!, bg);
      final fg = _ensureContrast(rawFg, bg);
      final border = _contrastRatio(bg, surface) < 1.35
          ? fg.withAlpha(90)
          : bg.withAlpha(0xFF);
      return _TagColors(foreground: fg, background: bg, border: border);
    }

    if (tag.background != null) {
      final bg = Color.alphaBlend(tag.background!, surface);
      final fg = _bestOnColor(bg);
      final border = _contrastRatio(bg, surface) < 1.35
          ? fg.withAlpha(80)
          : bg.withAlpha(0xFF);
      return _TagColors(foreground: fg, background: bg, border: border);
    }

    if (tag.color != null) {
      final tint = tag.color!.withAlpha(isDark ? 48 : 28);
      final bg = Color.alphaBlend(tint, surface);
      final fg = _ensureContrast(tag.color!, bg);
      return _TagColors(
        foreground: fg,
        background: bg,
        border: fg.withAlpha(isDark ? 128 : 104),
      );
    }

    if (tag.vote == 'up') {
      final bg = cs.primaryContainer;
      final fg = _ensureContrast(cs.onPrimaryContainer, bg);
      return _TagColors(
        foreground: fg,
        background: bg,
        border: cs.primary.withAlpha(isDark ? 128 : 96),
      );
    }

    if (tag.vote == 'down') {
      final bg = cs.errorContainer;
      final fg = _ensureContrast(cs.onErrorContainer, bg);
      return _TagColors(
        foreground: fg,
        background: bg,
        border: cs.error.withAlpha(isDark ? 128 : 96),
      );
    }

    return _TagColors(
      foreground: cs.onSurfaceVariant,
      background: cs.surfaceContainerHighest,
      border: cs.outlineVariant.withAlpha(isDark ? 110 : 150),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final trimmedTitle = book.title.trim();
    final title = trimmedTitle.isEmpty ? book.id : trimmedTitle;
    final subtitle = _resolveSubtitle(book, title);
    final authors = _resolveAuthors(book);
    final uploader = _resolveUploader(book);
    final rating = _resolveRating(book);
    final tags = _resolveTags(book);
    final cover = book.cover?.trim();
    final hasCover = cover != null && cover.isNotEmpty;
    final identityKey = identityKeyOf(source, book, profileId: profileId);
    final effectiveLibrary = library ?? VeneraLibrary.instance;
    final trimmedComicId = book.id.trim();
    final knownPageCount = showPageCount
        ? _validPageCount(book.pageCount)
        : null;
    final showBookPageCount =
        showPageCount && (knownPageCount != null || trimmedComicId.isNotEmpty);

    final titleStyle =
        (expanded ? theme.textTheme.titleMedium : theme.textTheme.titleSmall)
            ?.copyWith(
              color: cs.onSurface,
              fontWeight: FontWeight.w600,
              height: 1.3,
            );
    final secondaryStyle = theme.textTheme.bodySmall?.copyWith(
      color: cs.onSurfaceVariant,
      height: 1.3,
    );

    final knownFileSize = showFileSize ? _validPageCount(book.fileSize) : null;

    final metaItems = <Widget>[
      if (rating != null) _SourceBookRating(rating: rating, expanded: expanded),
      if (showBookPageCount)
        SourceBookPageCount(
          key: ValueKey<String>('pageCount\u0000$identityKey'),
          source: source,
          comicId: trimmedComicId,
          library: effectiveLibrary,
          profileId: profileId,
          knownPageCount: knownPageCount,
          expanded: expanded,
          onPageCountResolved: onPageCountResolved,
        ),
      if (knownFileSize != null)
        Text(
          humanReadableSize(knownFileSize),
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          style: secondaryStyle,
        ),
      if (authors.isNotEmpty)
        Text(
          '作者：${authors.join('、')}',
          maxLines: expanded ? 2 : 1,
          overflow: TextOverflow.ellipsis,
          style: secondaryStyle,
        ),
      if (uploader != null)
        Text(
          '上传者：$uploader',
          maxLines: expanded ? 2 : 1,
          overflow: TextOverflow.ellipsis,
          style: secondaryStyle,
        ),
    ];

    final headerChildren = <Widget>[
      Text(
        title,
        maxLines: 2,
        overflow: TextOverflow.ellipsis,
        style: titleStyle,
      ),
      if (subtitle != null) ...[
        SizedBox(height: expanded ? 4 : 2),
        Text(
          subtitle,
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: secondaryStyle,
        ),
      ],
      if (metaItems.isNotEmpty) ...[
        SizedBox(height: expanded ? 6 : 4),
        Wrap(
          spacing: expanded ? 10 : 8,
          runSpacing: expanded ? 4 : 3,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: metaItems,
        ),
      ],
    ];

    final tagSection = tags.isEmpty
        ? null
        : _SourceBookTagSection(
            key: ValueKey<String>('tags\u0000$identityKey'),
            identityKey: identityKey,
            tags: tags,
            expandedMode: expanded,
          );

    if (!hasCover) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          ...headerChildren,
          if (tagSection != null) ...[
            SizedBox(height: expanded ? 10 : 6),
            tagSection,
          ],
        ],
      );
    }

    final cacheKey = '$identityKey\u0000$cover';
    final thumb = _SourceBookThumb(
      key: ValueKey<String>(identityKey),
      cacheKey: cacheKey,
      source: source,
      book: book,
      library: effectiveLibrary,
      width: expanded ? _expandedCoverWidth : _compactCoverWidth,
      height: expanded ? _expandedCoverHeight : _compactCoverHeight,
      borderRadius: expanded ? 8 : 6,
    );

    if (expanded) {
      return Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              thumb,
              const SizedBox(width: 12),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: headerChildren,
                ),
              ),
            ],
          ),
          if (tagSection != null) ...[const SizedBox(height: 10), tagSection],
        ],
      );
    }

    return Row(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        thumb,
        const SizedBox(width: 10),
        Expanded(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              ...headerChildren,
              if (tagSection != null) ...[
                const SizedBox(height: 6),
                tagSection,
              ],
            ],
          ),
        ),
      ],
    );
  }
}

class _SourceBookRating extends StatelessWidget {
  const _SourceBookRating({required this.rating, required this.expanded});

  final double rating;
  final bool expanded;

  static String _format(double value) {
    final clamped = value.clamp(0.0, 5.0).toDouble();
    final two = clamped.toStringAsFixed(2);
    if (two.endsWith('0')) {
      return clamped.toStringAsFixed(1);
    }
    return two;
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final starColor = isDark
        ? const Color(0xFFFBBF24)
        : const Color(0xFFB45309);
    final emptyStarColor = cs.onSurfaceVariant.withAlpha(isDark ? 120 : 110);
    final iconSize = expanded ? 15.0 : 13.0;
    final halfSteps = (rating * 2).round().clamp(0, 10);
    final label = _format(rating);

    return Semantics(
      label: '评分 $label 分（满分 5 分）',
      child: ExcludeSemantics(
        child: Wrap(
          crossAxisAlignment: WrapCrossAlignment.center,
          spacing: 4,
          runSpacing: 2,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: List<Widget>.generate(5, (index) {
                final threshold = (index + 1) * 2;
                final IconData icon;
                final Color color;
                if (halfSteps >= threshold) {
                  icon = Icons.star_rounded;
                  color = starColor;
                } else if (halfSteps == threshold - 1) {
                  icon = Icons.star_half_rounded;
                  color = starColor;
                } else {
                  icon = Icons.star_border_rounded;
                  color = emptyStarColor;
                }
                return Icon(icon, size: iconSize, color: color);
              }),
            ),
            Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                fontWeight: FontWeight.w600,
                height: 1.2,
              ),
            ),
          ],
        ),
      ),
    );
  }
}

enum _PageCountStatus { idle, loading, unavailable, failed }

class SourceBookPageCount extends StatefulWidget {
  const SourceBookPageCount({
    super.key,
    required this.source,
    required this.comicId,
    this.library,
    this.profileId,
    this.chapter,
    this.knownPageCount,
    this.expanded = false,
    this.onPageCountResolved,
  });

  final VeneraSource source;
  final String comicId;
  final VeneraLibrary? library;
  final String? profileId;
  final SourceRequest? chapter;
  final int? knownPageCount;
  final bool expanded;
  final ValueChanged<int>? onPageCountResolved;

  @override
  State<SourceBookPageCount> createState() => _SourceBookPageCountState();
}

class _SourceBookPageCountState extends State<SourceBookPageCount> {
  static const Duration _autoResolveDelay = Duration(milliseconds: 300);

  int? _resolvedCount;
  _PageCountStatus _status = _PageCountStatus.idle;
  VeneraPageCountFailure? _failureReason;
  int? _failureStatusCode;
  int _requestSeq = 0;
  CancelToken? _cancelToken;
  Timer? _autoTimer;
  ScrollPosition? _scrollPosition;
  ModalRoute<Object?>? _route;
  bool _autoAttempted = false;
  bool _autoInFlight = false;
  bool _postFrameCheckScheduled = false;

  VeneraLibrary get _library => widget.library ?? VeneraLibrary.instance;

  String get _comicId => widget.comicId.trim();

  static SourceRequest? _normalizeChapter(SourceRequest? chapter) {
    if (chapter == null) return null;
    return !chapter.hasChapterSelection ? null : chapter;
  }

  static String _chapterIdentityKey(SourceRequest? chapter) {
    final normalized = _normalizeChapter(chapter);
    if (normalized == null) return '';
    return '${SourceBookLabel._str(normalized.taskUri).trim()}\u0000'
        '${SourceBookLabel._str(normalized.key).trim()}\u0000'
        '${SourceBookLabel._str(normalized.scriptUrl).trim()}\u0000'
        '${SourceBookLabel._str(normalized.version).trim()}\u0000'
        '${SourceBookLabel._str(normalized.profileId).trim()}\u0000'
        '${SourceBookLabel._str(normalized.comicId).trim()}\u0000'
        '${SourceBookLabel._str(normalized.chapterId).trim()}\u0000'
        '${SourceBookLabel._str(normalized.archiveId).trim()}\u0000'
        '${SourceBookLabel._str(normalized.qualityValue).trim()}';
  }

  SourceRequest? get _chapter => _normalizeChapter(widget.chapter);

  bool get _isChapter => _chapter != null;

  String get _targetPageCountName => switch (_chapter) {
    final chapter? when chapter.chapterIds.isNotEmpty => '合计页数',
    _ when _isChapter => '本章页数',
    _ => '作品总页数',
  };

  String get _identityKey =>
      '${SourceBookLabel._identityKeyForId(widget.source, _comicId, profileId: widget.profileId)}\u0000'
      '${_chapterIdentityKey(widget.chapter)}';

  int? get _effectiveCount =>
      SourceBookLabel._validPageCount(widget.knownPageCount) ?? _resolvedCount;

  bool get _canAutoResolve =>
      _effectiveCount == null &&
      _comicId.isNotEmpty &&
      _status == _PageCountStatus.idle &&
      !_autoAttempted &&
      !_autoInFlight;

  bool get _isCurrentRoute => _route?.isCurrent ?? true;

  @override
  void initState() {
    super.initState();
    if (SourceBookLabel._validPageCount(widget.knownPageCount) == null) {
      _syncFromCache();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (_canAutoResolve) {
      _syncAutoResolve();
    } else {
      _stopAutoResolveTracking();
    }
  }

  @override
  void didUpdateWidget(covariant SourceBookPageCount oldWidget) {
    super.didUpdateWidget(oldWidget);
    final oldIdentity =
        '${SourceBookLabel._identityKeyForId(oldWidget.source, oldWidget.comicId.trim(), profileId: oldWidget.profileId)}\u0000'
        '${_chapterIdentityKey(oldWidget.chapter)}';
    final identityChanged =
        oldIdentity != _identityKey ||
        !identical(oldWidget.library ?? VeneraLibrary.instance, _library) ||
        oldWidget.source.profileId != widget.source.profileId ||
        oldWidget.source.version != widget.source.version;

    if (identityChanged) {
      _cancelInFlight();
      _stopAutoResolveTracking();
      _resolvedCount = null;
      _status = _PageCountStatus.idle;
      _clearFailure();
      _autoAttempted = false;
      if (SourceBookLabel._validPageCount(widget.knownPageCount) == null) {
        _syncFromCache();
      }
      if (_canAutoResolve) {
        _syncAutoResolve();
      }
      return;
    }

    final oldKnown = SourceBookLabel._validPageCount(oldWidget.knownPageCount);
    final newKnown = SourceBookLabel._validPageCount(widget.knownPageCount);
    if (newKnown != null) {
      _cancelInFlight();
      _stopAutoResolveTracking();
      _status = _PageCountStatus.idle;
      _clearFailure();
    } else if (_resolvedCount == null && _status == _PageCountStatus.idle) {
      _syncFromCache();
      if (_resolvedCount != null) {
        _cancelInFlight();
        _stopAutoResolveTracking();
      } else if (oldKnown != null && _canAutoResolve) {
        _syncAutoResolve();
      }
    }
  }

  @override
  void dispose() {
    _stopAutoResolveTracking();
    _cancelInFlight();
    super.dispose();
  }

  void _syncFromCache() {
    final comicId = _comicId;
    if (comicId.isEmpty) return;
    final cached = SourceBookLabel._validPageCount(
      _library.cachedPageCount(widget.source, comicId, chapter: _chapter),
    );
    if (cached != null) {
      _resolvedCount = cached;
      _status = _PageCountStatus.idle;
      _clearFailure();
    }
  }

  void _cancelAutoTimer() {
    _autoTimer?.cancel();
    _autoTimer = null;
  }

  void _attachScrollListener(ScrollPosition position) {
    if (identical(_scrollPosition, position)) return;
    _detachScrollListener();
    _scrollPosition = position;
    position.addListener(_onScrollChanged);
    position.isScrollingNotifier.addListener(_onScrollChanged);
  }

  void _detachScrollListener() {
    final position = _scrollPosition;
    if (position == null) return;
    position.removeListener(_onScrollChanged);
    position.isScrollingNotifier.removeListener(_onScrollChanged);
    _scrollPosition = null;
  }

  void _stopAutoResolveTracking() {
    _cancelAutoTimer();
    _detachScrollListener();
    _route = null;
  }

  void _syncAutoResolve() {
    if (!mounted || !_canAutoResolve) {
      _stopAutoResolveTracking();
      return;
    }
    _route = ModalRoute.of(context);
    if (!_isCurrentRoute) {
      _cancelAutoTimer();
      _detachScrollListener();
      return;
    }
    final position = Scrollable.maybeOf(context)?.position;
    if (position != null) {
      _attachScrollListener(position);
    } else {
      _detachScrollListener();
    }
    _schedulePostFrameCheck();
  }

  void _schedulePostFrameCheck() {
    if (_postFrameCheckScheduled || !_canAutoResolve) return;
    _postFrameCheckScheduled = true;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      _postFrameCheckScheduled = false;
      if (!mounted) return;
      _evaluateAutoResolve();
    });
  }

  bool _isScrolling() {
    final position = _scrollPosition ?? Scrollable.maybeOf(context)?.position;
    if (position != null && position.isScrollingNotifier.value) {
      return true;
    }
    return Scrollable.recommendDeferredLoadingForContext(context);
  }

  bool _isVisibleInViewport() {
    if (!mounted) return false;
    final renderObject = context.findRenderObject();
    if (renderObject is! RenderBox ||
        !renderObject.attached ||
        !renderObject.hasSize ||
        renderObject.size.isEmpty) {
      return false;
    }

    final scrollable = Scrollable.maybeOf(context);
    if (scrollable == null) {
      return true;
    }

    final position = scrollable.position;
    if (!position.hasViewportDimension || !position.hasPixels) {
      return false;
    }

    final viewportObject = scrollable.context.findRenderObject();
    if (viewportObject is! RenderBox ||
        !viewportObject.attached ||
        !viewportObject.hasSize ||
        viewportObject.size.isEmpty) {
      return false;
    }

    final topLeft = renderObject.localToGlobal(
      Offset.zero,
      ancestor: viewportObject,
    );
    final bottomRight = renderObject.localToGlobal(
      renderObject.size.bottomRight(Offset.zero),
      ancestor: viewportObject,
    );
    final itemRect = Rect.fromPoints(topLeft, bottomRight);
    final viewportRect = Offset.zero & viewportObject.size;
    final visibleRect = itemRect.intersect(viewportRect);
    return visibleRect.width > 0 && visibleRect.height > 0;
  }

  void _onScrollChanged() {
    if (!mounted || !_canAutoResolve) {
      _stopAutoResolveTracking();
      return;
    }
    _cancelAutoTimer();
    if (!_isCurrentRoute || _isScrolling()) {
      return;
    }
    _evaluateAutoResolve();
    if (_autoTimer == null) {
      _schedulePostFrameCheck();
    }
  }

  void _evaluateAutoResolve() {
    if (!mounted || !_canAutoResolve) {
      _stopAutoResolveTracking();
      return;
    }
    if (!_isCurrentRoute || _isScrolling() || !_isVisibleInViewport()) {
      _cancelAutoTimer();
      return;
    }
    if (_autoTimer != null) return;
    _autoTimer = Timer(_autoResolveDelay, _onAutoTimerFired);
  }

  void _onAutoTimerFired() {
    _autoTimer = null;
    if (!mounted || !_canAutoResolve) {
      _stopAutoResolveTracking();
      return;
    }
    if (!_isCurrentRoute || _isScrolling() || !_isVisibleInViewport()) {
      return;
    }
    unawaited(_autoResolvePageCount());
  }

  void _cancelInFlight() {
    _cancelAutoTimer();
    _requestSeq += 1;
    _autoInFlight = false;
    final token = _cancelToken;
    _cancelToken = null;
    if (token != null && !token.isCancelled) {
      token.cancel();
    }
  }

  Future<void> _autoResolvePageCount() async {
    if (!mounted || !_canAutoResolve) return;
    final comicId = _comicId;
    if (comicId.isEmpty) return;

    final library = _library;
    final source = widget.source;
    final chapter = _chapter;
    final requestIdentity = _identityKey;
    final cached = SourceBookLabel._validPageCount(
      library.cachedPageCount(source, comicId, chapter: chapter),
    );
    if (cached != null) {
      _autoAttempted = true;
      _stopAutoResolveTracking();
      setState(() {
        _resolvedCount = cached;
        _status = _PageCountStatus.idle;
      });
      widget.onPageCountResolved?.call(cached);
      return;
    }

    _autoAttempted = true;
    _stopAutoResolveTracking();
    _cancelInFlight();
    final seq = _requestSeq;
    final token = CancelToken();
    _cancelToken = token;
    _autoInFlight = true;

    try {
      final resolved = SourceBookLabel._validPageCount(
        await library.resolvePageCount(
          source,
          comicId,
          token,
          includeChapters: false,
          chapter: chapter,
        ),
      );
      if (!mounted ||
          seq != _requestSeq ||
          token.isCancelled ||
          requestIdentity != _identityKey) {
        return;
      }
      if (identical(_cancelToken, token)) {
        _cancelToken = null;
      }
      _autoInFlight = false;
      if (resolved != null) {
        setState(() {
          _resolvedCount = resolved;
          _status = _PageCountStatus.idle;
        });
        widget.onPageCountResolved?.call(resolved);
      }
    } catch (_) {
      if (!mounted ||
          seq != _requestSeq ||
          token.isCancelled ||
          requestIdentity != _identityKey) {
        return;
      }
      if (identical(_cancelToken, token)) {
        _cancelToken = null;
      }
      _autoInFlight = false;
    }
  }

  static int? _safeHttpStatusCode(int? statusCode) {
    if (statusCode == null || statusCode < 100 || statusCode > 599) {
      return null;
    }
    return statusCode;
  }

  void _clearFailure() {
    _failureReason = null;
    _failureStatusCode = null;
  }

  String _failureLabel() {
    return switch (_failureReason) {
      VeneraPageCountFailure.loginRequired => '需登录图源',
      VeneraPageCountFailure.forbidden => '无访问权限',
      VeneraPageCountFailure.notFound => '未找到该作品',
      VeneraPageCountFailure.rateLimited => '请求被限流',
      VeneraPageCountFailure.network => '网络连接失败',
      VeneraPageCountFailure.server => '图源服务异常',
      VeneraPageCountFailure.source => '图源读取失败',
      null => '获取页数失败',
    };
  }

  String _failureTooltip() {
    final base = switch (_failureReason) {
      VeneraPageCountFailure.loginRequired => '需登录或重新登录图源后再获取页数',
      VeneraPageCountFailure.forbidden => '图源拒绝访问或当前账号无权限获取页数',
      VeneraPageCountFailure.notFound => '图源未找到该作品，可能已下架或变更',
      VeneraPageCountFailure.rateLimited => '图源请求过于频繁，请稍后重试',
      VeneraPageCountFailure.network => '网络连接失败或超时，请检查网络后重试',
      VeneraPageCountFailure.server => '图源服务器异常，请稍后重试',
      VeneraPageCountFailure.source => '图源页面读取或解析失败，可稍后重试',
      null => _isChapter ? '获取本章页数失败，请重试' : '获取作品总页数失败，请重试',
    };
    final statusCode = _failureStatusCode;
    if (statusCode == null) {
      return base;
    }
    return '$base（HTTP $statusCode）';
  }

  String _failureSemanticLabel(String label) {
    final statusCode = _failureStatusCode;
    final prefix = _failureReason == null ? label : '获取页数失败：$label';
    if (statusCode == null) {
      return prefix;
    }
    return '$prefix，HTTP $statusCode';
  }

  Widget _buildFailedStatus(TextStyle? secondaryStyle, ColorScheme cs) {
    final label = _failureLabel();
    return Wrap(
      spacing: 4,
      runSpacing: 2,
      crossAxisAlignment: WrapCrossAlignment.center,
      children: [
        Semantics(
          liveRegion: true,
          child: Tooltip(
            message: _failureTooltip(),
            excludeFromSemantics: true,
            child: Text(
              label,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              semanticsLabel: _failureSemanticLabel(label),
              style: secondaryStyle?.copyWith(color: cs.error),
            ),
          ),
        ),
        _buildActionChip(
          icon: const Icon(Icons.refresh_rounded),
          label: '重试',
          tooltip: '重试获取$_targetPageCountName',
          semanticLabel: '重试获取$_targetPageCountName',
          onPressed: _fetchPageCount,
        ),
      ],
    );
  }

  Future<void> _fetchPageCount() async {
    if (_status == _PageCountStatus.loading) return;
    final comicId = _comicId;
    if (comicId.isEmpty) return;

    _autoAttempted = true;
    _stopAutoResolveTracking();

    final library = _library;
    final source = widget.source;
    final chapter = _chapter;
    final requestIdentity = _identityKey;
    final cached = SourceBookLabel._validPageCount(
      library.cachedPageCount(source, comicId, chapter: chapter),
    );
    if (cached != null) {
      _cancelInFlight();
      setState(() {
        _resolvedCount = cached;
        _status = _PageCountStatus.idle;
        _clearFailure();
      });
      widget.onPageCountResolved?.call(cached);
      return;
    }

    _cancelInFlight();
    final seq = _requestSeq;
    final token = CancelToken();
    _cancelToken = token;
    setState(() {
      _status = _PageCountStatus.loading;
      _clearFailure();
    });

    try {
      final resolved = SourceBookLabel._validPageCount(
        await library.resolvePageCount(
          source,
          comicId,
          token,
          chapter: chapter,
        ),
      );
      if (!mounted ||
          seq != _requestSeq ||
          token.isCancelled ||
          requestIdentity != _identityKey) {
        return;
      }
      if (identical(_cancelToken, token)) {
        _cancelToken = null;
      }
      setState(() {
        _clearFailure();
        if (resolved != null) {
          _resolvedCount = resolved;
          _status = _PageCountStatus.idle;
        } else {
          _status = _PageCountStatus.unavailable;
        }
      });
      if (resolved != null) {
        widget.onPageCountResolved?.call(resolved);
      }
    } catch (error) {
      if (!mounted ||
          seq != _requestSeq ||
          token.isCancelled ||
          requestIdentity != _identityKey) {
        return;
      }
      if (identical(_cancelToken, token)) {
        _cancelToken = null;
      }
      final failureReason = error is VeneraPageCountException
          ? error.reason
          : null;
      final failureStatusCode = error is VeneraPageCountException
          ? _safeHttpStatusCode(error.statusCode)
          : null;
      setState(() {
        _status = _PageCountStatus.failed;
        _failureReason = failureReason;
        _failureStatusCode = failureStatusCode;
      });
    }
  }

  Widget _buildActionChip({
    required Widget icon,
    required String label,
    required String tooltip,
    required String semanticLabel,
    required VoidCallback? onPressed,
  }) {
    return Tooltip(
      message: tooltip,
      excludeFromSemantics: true,
      child: TextButton.icon(
        onPressed: onPressed,
        icon: icon,
        label: Text(
          label,
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
          semanticsLabel: semanticLabel,
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final secondaryStyle = theme.textTheme.bodySmall?.copyWith(
      color: cs.onSurfaceVariant,
      height: 1.3,
    );

    final count = _effectiveCount;
    if (count != null) {
      return Text(
        _isChapter ? '本章 $count 页' : '共 $count 页',
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
        style: secondaryStyle,
      );
    }

    if (_comicId.isEmpty) {
      return const SizedBox.shrink();
    }

    return switch (_status) {
      _PageCountStatus.idle => Align(
        alignment: AlignmentDirectional.centerStart,
        widthFactor: 1,
        heightFactor: 1,
        child: _buildActionChip(
          icon: const Icon(Icons.auto_stories_outlined),
          label: '获取页数',
          tooltip: '获取$_targetPageCountName',
          semanticLabel: '获取$_targetPageCountName',
          onPressed: _fetchPageCount,
        ),
      ),
      _PageCountStatus.loading => Align(
        alignment: AlignmentDirectional.centerStart,
        widthFactor: 1,
        heightFactor: 1,
        child: Semantics(
          liveRegion: true,
          child: _buildActionChip(
            icon: const ExcludeSemantics(
              child: SizedBox(
                width: 16,
                height: 16,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
            label: '获取页数中…',
            tooltip: '正在获取$_targetPageCountName',
            semanticLabel: '正在获取$_targetPageCountName',
            onPressed: null,
          ),
        ),
      ),
      _PageCountStatus.unavailable => Wrap(
        spacing: 4,
        runSpacing: 2,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Semantics(
            liveRegion: true,
            child: Text(
              '未提供页数',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: secondaryStyle,
            ),
          ),
          _buildActionChip(
            icon: const Icon(Icons.refresh_rounded),
            label: '重试',
            tooltip: '重试获取$_targetPageCountName',
            semanticLabel: '重试获取$_targetPageCountName',
            onPressed: _fetchPageCount,
          ),
        ],
      ),
      _PageCountStatus.failed => _buildFailedStatus(secondaryStyle, cs),
    };
  }
}

class _SourceBookTagSection extends StatefulWidget {
  const _SourceBookTagSection({
    super.key,
    required this.identityKey,
    required this.tags,
    required this.expandedMode,
  });

  final String identityKey;
  final List<_TagDisplay> tags;
  final bool expandedMode;

  @override
  State<_SourceBookTagSection> createState() => _SourceBookTagSectionState();
}

class _SourceBookTagSectionState extends State<_SourceBookTagSection> {
  bool _showAll = false;

  static String _resolveTagLabel(String raw, String? translated) {
    final trimmed = translated?.trim();
    if (trimmed == null || trimmed.isEmpty) return raw;
    return trimmed;
  }

  @override
  void didUpdateWidget(_SourceBookTagSection oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.identityKey != widget.identityKey ||
        oldWidget.expandedMode != widget.expandedMode) {
      _showAll = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final total = widget.tags.length;
    if (total == 0) return const SizedBox.shrink();

    final maxVisible = widget.expandedMode
        ? (_showAll ? total : SourceBookLabel._expandedInitialMaxTags)
        : SourceBookLabel._compactMaxTags;
    final visibleCount = total > maxVisible ? maxVisible : total;
    final remaining = total - visibleCount;
    final canToggle =
        widget.expandedMode && total > SourceBookLabel._expandedInitialMaxTags;

    final wrap = ValueListenableBuilder(
      valueListenable: SearchTags.displayNames,
      builder: (context, names, _) {
        final chips = <Widget>[];
        for (var i = 0; i < visibleCount; i++) {
          final tag = widget.tags[i];
          final source = tag.sourceLabel?.trim();
          final displayLabel = source != null && source.isNotEmpty
              ? source
              : _resolveTagLabel(tag.raw, names?.label(tag.raw));
          chips.add(
            _SourceBookTagChip(
              tag: tag,
              displayLabel: displayLabel,
              expanded: widget.expandedMode,
            ),
          );
        }
        if (!widget.expandedMode && remaining > 0) {
          chips.add(
            Semantics(
              label: '还有 $remaining 个标签',
              child: ExcludeSemantics(
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 6,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.transparent,
                    borderRadius: BorderRadius.circular(6),
                    border: Border.all(color: cs.outlineVariant, width: 0.8),
                  ),
                  child: Text(
                    '+$remaining',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                      height: 1.2,
                    ),
                  ),
                ),
              ),
            ),
          );
        }
        return Wrap(
          spacing: widget.expandedMode ? 6 : 4,
          runSpacing: widget.expandedMode ? 6 : 4,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: chips,
        );
      },
    );

    if (!canToggle) {
      return wrap;
    }

    final toggleLabel = _showAll ? '收起标签' : '展开全部标签（+$remaining）';
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        wrap,
        const SizedBox(height: 6),
        GestureDetector(
          behavior: HitTestBehavior.opaque,
          excludeFromSemantics: true,
          onTap: () {},
          child: Material(
            type: MaterialType.transparency,
            child: Semantics(
              button: true,
              label: toggleLabel,
              child: InkWell(
                borderRadius: BorderRadius.circular(8),
                onTap: () {
                  setState(() {
                    _showAll = !_showAll;
                  });
                },
                child: ExcludeSemantics(
                  child: Padding(
                    padding: const EdgeInsets.symmetric(
                      horizontal: 4,
                      vertical: 4,
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        Icon(
                          _showAll ? Icons.expand_less : Icons.expand_more,
                          size: 16,
                          color: cs.primary,
                        ),
                        const SizedBox(width: 2),
                        Flexible(
                          child: Text(
                            toggleLabel,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: theme.textTheme.labelMedium?.copyWith(
                              color: cs.primary,
                              fontWeight: FontWeight.w600,
                              height: 1.2,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ),
            ),
          ),
        ),
      ],
    );
  }
}

class _SourceBookTagChip extends StatelessWidget {
  const _SourceBookTagChip({
    required this.tag,
    required this.displayLabel,
    required this.expanded,
  });

  final _TagDisplay tag;
  final String displayLabel;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = SourceBookLabel._resolveTagColors(tag, theme);
    final voteIcon = tag.vote == 'up'
        ? Icons.thumb_up_alt_outlined
        : tag.vote == 'down'
        ? Icons.thumb_down_alt_outlined
        : null;
    final voteHint = tag.vote == 'up'
        ? '，已赞同'
        : tag.vote == 'down'
        ? '，已反对'
        : '';
    final semanticLabel = displayLabel == tag.raw
        ? '${tag.raw}$voteHint'
        : '$displayLabel（${tag.raw}）$voteHint';

    return Tooltip(
      message: tag.raw,
      excludeFromSemantics: true,
      child: Semantics(
        label: semanticLabel,
        child: ExcludeSemantics(
          child: Container(
            padding: EdgeInsets.symmetric(
              horizontal: expanded ? 8 : 6,
              vertical: expanded ? 3 : 2,
            ),
            decoration: BoxDecoration(
              color: colors.background,
              borderRadius: BorderRadius.circular(6),
              border: Border.all(color: colors.border, width: 0.8),
            ),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                if (voteIcon != null) ...[
                  Icon(
                    voteIcon,
                    size: expanded ? 12 : 11,
                    color: colors.foreground,
                  ),
                  const SizedBox(width: 3),
                ],
                Flexible(
                  child: Text(
                    displayLabel,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: colors.foreground,
                      fontWeight: tag.hasRealStyle
                          ? FontWeight.w600
                          : FontWeight.w500,
                      height: 1.2,
                    ),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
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
    required this.width,
    required this.height,
    required this.borderRadius,
  });

  final String cacheKey;
  final VeneraSource source;
  final VeneraBook book;
  final VeneraLibrary library;
  final double width;
  final double height;
  final double borderRadius;

  @override
  State<_SourceBookThumb> createState() => _SourceBookThumbState();
}

class _SourceBookThumbState extends State<_SourceBookThumb> {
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
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isDark = theme.brightness == Brightness.dark;
    final iconSize = widget.width >= 70 ? 24.0 : 18.0;
    return Container(
      width: widget.width,
      height: widget.height,
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(widget.borderRadius),
        border: Border.all(
          color: cs.outlineVariant.withAlpha(isDark ? 96 : 130),
          width: 0.75,
        ),
      ),
      alignment: Alignment.center,
      child: Icon(
        failed ? Icons.broken_image_outlined : Icons.image_outlined,
        size: iconSize,
        color: cs.outline,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final bytes = _bytes;
    if (bytes != null) {
      final theme = Theme.of(context);
      final cs = theme.colorScheme;
      final isDark = theme.brightness == Brightness.dark;
      return Container(
        width: widget.width,
        height: widget.height,
        foregroundDecoration: BoxDecoration(
          borderRadius: BorderRadius.circular(widget.borderRadius),
          border: Border.all(
            color: cs.outlineVariant.withAlpha(isDark ? 96 : 130),
            width: 0.75,
          ),
        ),
        child: ClipRRect(
          borderRadius: BorderRadius.circular(widget.borderRadius),
          child: Image.memory(
            bytes,
            width: widget.width,
            height: widget.height,
            fit: BoxFit.cover,
            gaplessPlayback: true,
            filterQuality: FilterQuality.medium,
            errorBuilder: (context, error, stackTrace) =>
                _placeholder(context, failed: true),
          ),
        ),
      );
    }
    return _placeholder(context, failed: _failed);
  }
}
