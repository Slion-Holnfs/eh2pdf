/// 转前预览:元数据解析完成后、下载开始前的确认面板(含画廊封面)。
library;

import 'dart:async';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/foundation.dart' show ValueListenable;
import 'package:material_ui/material_ui.dart';

import '../services/search_tags.dart';
import '../services/venera_library.dart';
import '../state.dart';
import 'cover_image.dart';
import 'source_book_label.dart';

typedef _EhCoverConfig = ({
  String? cookie,
  String? proxy,
  String? userAgent,
  bool fronting,
  DirectDnsProvider? directDns,
  bool ehViewerDirect,
});

class PreviewSheet extends StatefulWidget {
  const PreviewSheet({super.key, required this.task});

  final ConvertTask task;

  @override
  State<PreviewSheet> createState() => _PreviewSheetState();
}

class _PreviewSheetState extends State<PreviewSheet> {
  final Map<Object, Future<VeneraBook>> _previewBookCache = {};

  late ValueListenable<Map<String, dynamic>?> _previewListenable;
  Map<String, dynamic> _preview = const {};
  VeneraSource? _boundSource;
  String? _thumbnailProfileId;
  VeneraBook? _syncBook;
  Object? _lastMetadata;
  String? _lastRequestTitle;
  Object? _activeCacheKey;
  Future<VeneraBook>? _activeBookFuture;
  int? _resolvedSourcePageCount;
  Object? _sizeEstimateKey;
  VeneraSizeEstimate? _sizeEstimate;
  bool _sizeEstimateLoading = false;
  bool _sizeEstimateUnavailable = false;
  bool _sizeEstimateFailed = false;
  CancelToken? _sizeEstimateCancel;
  int _sizeEstimateSeq = 0;
  _EhCoverConfig? _ehCoverConfig;
  bool? _ehPreferJapanese;
  Object? _ehConfigTaskRef;
  Map<dynamic, dynamic>? _cachedEhTagsSource;
  List<Map> _cachedEhTags = const [];
  Widget? _cachedSheetChild;
  ScrollController? _cachedSheetController;

  @override
  void initState() {
    super.initState();
    _bindPreviewListenable();
    _syncSourceBinding();
    _syncEhConfig(force: true);
  }

  @override
  void didUpdateWidget(covariant PreviewSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.task.id != widget.task.id) {
      _unbindPreviewListenable();
      _bindPreviewListenable();
      _cachedEhTagsSource = null;
      _cachedEhTags = const [];
    }
    _syncSourceBinding();
    _syncEhConfig(force: !identical(oldWidget.task, widget.task));
  }

  @override
  void dispose() {
    _cancelSourceSizeEstimate();
    _unbindPreviewListenable();
    super.dispose();
  }

  void _bindPreviewListenable() {
    _previewListenable = AppState.instance.previewListenable(widget.task.id);
    _preview = _previewListenable.value ?? const {};
    _previewListenable.addListener(_onPreviewChanged);
  }

  void _unbindPreviewListenable() {
    _previewListenable.removeListener(_onPreviewChanged);
  }

  void _onPreviewChanged() {
    if (!mounted) return;
    setState(() {
      _preview = _previewListenable.value ?? const {};
      _cachedEhTagsSource = null;
      _cachedEhTags = const [];
    });
  }

  void _syncEhConfig({bool force = false}) {
    if (widget.task.sourceRequest != null) {
      _ehCoverConfig = null;
      _ehPreferJapanese = null;
      _ehConfigTaskRef = null;
      return;
    }
    if (!force &&
        identical(_ehConfigTaskRef, widget.task) &&
        _ehCoverConfig != null &&
        _ehPreferJapanese != null) {
      return;
    }
    _ehConfigTaskRef = widget.task;
    _ehCoverConfig = ehCoverParams(
      widget.task.options.accountName,
      galleryProfileId: widget.task.options.galleryProfileId,
      site: widget.task.parsed?.site ?? EhSite.ehentai,
    );
    _ehPreferJapanese = _preferJapaneseTitle();
  }

  List<Map> _resolveEhTags(Map<dynamic, dynamic> preview) {
    if (identical(_cachedEhTagsSource, preview)) {
      return _cachedEhTags;
    }
    final rawTags = preview['tags'] is List
        ? (preview['tags'] as List).whereType<Map>()
        : const Iterable<Map>.empty();
    final tags = <Map>[];
    final seenTagKeys = <String>{};
    for (final t in rawTags) {
      final rawKey =
          _nonEmpty(t['raw']) ??
          _nonEmpty(t['name']) ??
          _nonEmpty(t['display']);
      if (rawKey == null) continue;
      if (!seenTagKeys.add(rawKey.toLowerCase())) continue;
      tags.add(t);
    }
    if (tags.isEmpty) {
      for (final raw in widget.task.meta?.tags ?? const <String>[]) {
        final trimmed = raw.trim();
        if (trimmed.isEmpty || !seenTagKeys.add(trimmed.toLowerCase())) continue;
        tags.add({'raw': trimmed, 'display': trimmed});
      }
    }
    _cachedEhTagsSource = preview;
    _cachedEhTags = List<Map>.unmodifiable(tags);
    return _cachedEhTags;
  }

  void _cancelSourceSizeEstimate() {
    _sizeEstimateSeq++;
    final token = _sizeEstimateCancel;
    _sizeEstimateCancel = null;
    if (token != null && !token.isCancelled) {
      token.cancel('preview-closed');
    }
    _sizeEstimateLoading = false;
  }

  Object _sourceSizeEstimateKey(
    SourceRequest request,
    VeneraSource source,
    String? profileId,
  ) => (
    source.key,
    source.identityUrl,
    source.version,
    profileId ?? '',
    _nonEmpty(request.comicId) ?? '',
    _nonEmpty(request.chapterId) ?? '',
    request.chapterIds.join('\u0000'),
    _nonEmpty(request.archiveId) ?? '',
    _nonEmpty(request.qualityKey) ?? '',
    '${request.qualityValue ?? ''}',
    widget.task.stage,
  );

  void _syncSourceSizeEstimate(
    SourceRequest request,
    VeneraSource source,
    String? profileId,
  ) {
    final key = _sourceSizeEstimateKey(request, source, profileId);
    if (_sizeEstimateKey == key) return;
    _cancelSourceSizeEstimate();
    _sizeEstimateKey = key;
    _sizeEstimate = null;
    _sizeEstimateUnavailable = false;
    _sizeEstimateFailed = false;

    final comicId = _nonEmpty(request.comicId);
    if (comicId == null ||
        request.archiveId != null ||
        widget.task.stage == 'review_pages') {
      return;
    }
    if (!request.hasChapterSelection &&
        (request.metadata?.fileSize ?? 0) > 0) {
      return;
    }
    final cached = VeneraLibrary.instance.cachedSizeEstimate(
      source,
      comicId,
      request: request,
    );
    if (cached != null) {
      _sizeEstimate = cached;
      return;
    }
    if (VeneraLibrary.instance.isSourceReadyForEstimate(source)) {
      _startSourceSizeEstimate(
        key: key,
        source: source,
        comicId: comicId,
        request: request,
      );
    }
  }

  void _startSourceSizeEstimate({
    required Object key,
    required VeneraSource source,
    required String comicId,
    required SourceRequest request,
  }) {
    _cancelSourceSizeEstimate();
    final seq = ++_sizeEstimateSeq;
    final token = CancelToken();
    _sizeEstimateCancel = token;
    _sizeEstimateLoading = true;
    _sizeEstimateUnavailable = false;
    _sizeEstimateFailed = false;
    unawaited(
      VeneraLibrary.instance
          .estimateSize(source, comicId, token, request: request)
          .then<void>(
            (estimate) {
              if (!mounted || seq != _sizeEstimateSeq || key != _sizeEstimateKey) {
                return;
              }
              setState(() {
                _sizeEstimateLoading = false;
                _sizeEstimateCancel = null;
                if (estimate != null && estimate.bytes > 0) {
                  _sizeEstimate = estimate;
                  _sizeEstimateUnavailable = false;
                  _sizeEstimateFailed = false;
                  if (!request.hasChapterSelection &&
                      _resolvedSourcePageCount == null &&
                      estimate.pageCount != null &&
                      estimate.pageCount! > 0) {
                    _resolvedSourcePageCount = estimate.pageCount;
                  }
                } else {
                  _sizeEstimateUnavailable = true;
                  _sizeEstimateFailed = false;
                }
              });
            },
            onError: (Object error, StackTrace _) {
              if (!mounted ||
                  seq != _sizeEstimateSeq ||
                  key != _sizeEstimateKey ||
                  token.isCancelled) {
                return;
              }
              setState(() {
                _sizeEstimateLoading = false;
                _sizeEstimateCancel = null;
                _sizeEstimateFailed = true;
                _sizeEstimateUnavailable = false;
              });
            },
          ),
    );
  }

  int? _localDownloadedSizeBytes() {
    if (widget.task.stage != 'review_pages') return null;
    final files = widget.task.reviewPages;
    if (files.isEmpty) return null;
    var total = 0;
    for (final path in files) {
      final file = File(path);
      if (!file.existsSync()) return null;
      total += file.lengthSync();
    }
    return total > 0 ? total : null;
  }

  void _syncSourceBinding() {
    final request = widget.task.sourceRequest;
    if (request == null) {
      _cancelSourceSizeEstimate();
      _sizeEstimateKey = null;
      _sizeEstimate = null;
      _sizeEstimateUnavailable = false;
      _sizeEstimateFailed = false;
      _boundSource = null;
      _thumbnailProfileId = null;
      _syncBook = null;
      _lastMetadata = null;
      _lastRequestTitle = null;
      _activeCacheKey = null;
      _activeBookFuture = null;
      _resolvedSourcePageCount = null;
      return;
    }

    final source = _reconstructSource(request);
    final thumbnailProfileId = VeneraLibrary.instance.thumbnailSessionKey(
      source,
    );
    final cacheKey = _sourceCacheKey(widget.task, request, thumbnailProfileId);
    if (_activeCacheKey != cacheKey || request.hasChapterSelection) {
      _resolvedSourcePageCount = null;
    }

    _boundSource = source;
    _thumbnailProfileId = thumbnailProfileId;
    _syncSourceSizeEstimate(request, source, thumbnailProfileId);

    final meta = request.metadata;
    if (meta != null) {
      final normalizedTitle = _nonEmpty(request.title);
      if (_activeCacheKey != cacheKey ||
          !identical(meta, _lastMetadata) ||
          _lastRequestTitle != normalizedTitle ||
          _syncBook == null) {
        _syncBook = VeneraBook.fromMetadata(
          request.comicId,
          request.title,
          meta,
        );
        _lastMetadata = meta;
        _lastRequestTitle = normalizedTitle;
      }
      _activeCacheKey = cacheKey;
      _activeBookFuture = null;
      return;
    }

    _syncBook = null;
    _lastMetadata = null;
    _lastRequestTitle = null;
    _activeCacheKey = cacheKey;
    _activeBookFuture = _previewBookCache.putIfAbsent(
      cacheKey,
      () => _fetchPreviewBook(request),
    );
  }

  VeneraSource _reconstructSource(SourceRequest request) {
    return VeneraSource(
      _nonEmpty(request.key) ?? '',
      _nonEmpty(request.sourceName) ?? _nonEmpty(request.key) ?? '',
      _nonEmpty(request.version) ?? '',
      _nonEmpty(request.scriptUrl) ?? '',
      profileId: _nonEmpty(request.profileId) ?? '',
    );
  }

  Object _sourceCacheKey(
    ConvertTask task,
    SourceRequest request,
    String? thumbnailProfileId,
  ) => (
    _nonEmpty(request.key) ?? '',
    _nonEmpty(request.scriptUrl) ?? '',
    _nonEmpty(request.version) ?? '',
    _nonEmpty(request.profileId) ?? '',
    _nonEmpty(thumbnailProfileId) ?? '',
    _nonEmpty(task.options.accountName) ?? '',
    _nonEmpty(task.options.galleryProfileId) ?? '',
    _nonEmpty(request.comicId) ?? '',
    _nonEmpty(request.archiveId) ?? '',
  );

  Future<VeneraBook> _fetchPreviewBook(SourceRequest request) {
    Future<VeneraBook> future;
    try {
      future = VeneraLibrary.instance.previewBook(request);
    } catch (error, stackTrace) {
      future = Future<VeneraBook>.error(error, stackTrace);
    }
    // 挂接空错误监听，避免面板提前关闭时缓存中的失败 Future 触发未捕获异常；
    // FutureBuilder 仍可正常接收 snapshot.hasError。
    future.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return future;
  }

  void _retryPreviewBook(SourceRequest request) {
    final key = _activeCacheKey;
    if (key == null) return;
    setState(() {
      final future = _fetchPreviewBook(request);
      _previewBookCache[key] = future;
      _activeBookFuture = future;
    });
  }

  void _handleSourcePageCountResolved(Object? cacheKey, int count) {
    if (!mounted ||
        cacheKey == null ||
        cacheKey != _activeCacheKey ||
        widget.task.sourceRequest?.hasChapterSelection == true) {
      return;
    }
    if (_resolvedSourcePageCount == count) return;
    setState(() {
      _resolvedSourcePageCount = count;
    });
  }

  String _fmtDate(Object? posted) {
    final int? seconds;
    if (posted is int) {
      seconds = posted;
    } else if (posted is num) {
      seconds = posted.toInt();
    } else if (posted is String) {
      seconds = int.tryParse(posted.trim());
    } else {
      seconds = null;
    }
    if (seconds == null || seconds <= 0) return '未知';
    final dt = DateTime.fromMillisecondsSinceEpoch(seconds * 1000);
    return '${dt.year}-${dt.month.toString().padLeft(2, '0')}-${dt.day.toString().padLeft(2, '0')}';
  }

  String? _formatRating(Object? raw) {
    if (raw == null) return null;
    final double? value;
    if (raw is num) {
      value = raw.toDouble();
    } else if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty || trimmed == 'null') return null;
      value = double.tryParse(trimmed);
      if (value == null) return trimmed;
    } else {
      return null;
    }
    if (!value.isFinite || value < 0) return null;
    return value.toStringAsFixed(2);
  }

  List<String> _stringList(Object? value) {
    if (value is! List) return const [];
    final out = <String>[];
    final seen = <String>{};
    for (final item in value) {
      final text = _nonEmpty(item);
      if (text != null && seen.add(text)) {
        out.add(text);
      }
    }
    return out;
  }

  @override
  Widget build(BuildContext context) {
    final isSourcePreview = widget.task.sourceRequest != null;
    _cachedSheetChild = null;
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: isSourcePreview ? 0.68 : 0.75,
      minChildSize: 0.4,
      maxChildSize: 0.95,
      builder: (_, controller) {
        if (_cachedSheetChild == null ||
            !identical(_cachedSheetController, controller)) {
          _cachedSheetController = controller;
          _cachedSheetChild = _PreviewSheetBody(
            controller: controller,
            buildContent: _buildSheetContent,
          );
        }
        return _cachedSheetChild!;
      },
    );
  }

  Widget _buildSheetContent(BuildContext context, ScrollController controller) {
    final theme = Theme.of(context);
    final preview = _preview;
    final isSourcePreview = widget.task.sourceRequest != null;
    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(16, 8, 16, 8),
          child: Text(
            '转前预览',
            textAlign: TextAlign.center,
            style: theme.textTheme.titleMedium?.copyWith(
              fontSize: 18,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        Expanded(
          child: isSourcePreview
              ? _buildSourcePreviewList(context, controller, preview)
              : _buildEhPreviewList(context, controller, preview),
        ),
        _buildActionBar(context),
      ],
    );
  }

  Widget _buildActionBar(BuildContext context) {
    final cancelButton = OutlinedButton(
      onPressed: () {
        AppState.instance.cancel(widget.task.id);
        Navigator.of(context).pop();
      },
      child: const Text('取消', textAlign: TextAlign.center),
    );
    final confirmButton = FilledButton(
      onPressed: () {
        AppState.instance.confirm(widget.task.id);
        Navigator.of(context).pop();
      },
      child: const Text('开始转换', textAlign: TextAlign.center),
    );

    final scaledFontSize = MediaQuery.textScalerOf(context).scale(14);
    final stackButtons = scaledFontSize >= 28;
    final minRowWidth = scaledFontSize * 8 + 108;
    return SafeArea(
      top: false,
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 8, 16, 16),
        child: LayoutBuilder(
          builder: (context, constraints) {
            if (stackButtons ||
                constraints.maxWidth < 240 ||
                constraints.maxWidth < minRowWidth) {
              return Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                mainAxisSize: MainAxisSize.min,
                children: [
                  confirmButton,
                  const SizedBox(height: 8),
                  cancelButton,
                ],
              );
            }
            return Row(
              children: [
                Expanded(child: cancelButton),
                const SizedBox(width: 12),
                Expanded(child: confirmButton),
              ],
            );
          },
        ),
      ),
    );
  }

  String _resolveTagDisplay(
    String? raw,
    String? serverDisplay,
    String? translated,
  ) {
    final trimmedTranslated = translated?.trim();
    if (trimmedTranslated != null &&
        trimmedTranslated.isNotEmpty &&
        trimmedTranslated != raw) {
      return trimmedTranslated;
    }
    return serverDisplay ?? trimmedTranslated ?? raw ?? '';
  }

  /// 标签 chip：应用 My Tags 高亮（颜色/背景/投票标记，
  /// 数据来自画廊页内联样式，与 JHenTai GalleryTag 语义一致）。
  Widget _tagChip(Map t, {String? translatedLabel}) {
    final bg = _hex(_nonEmpty(t['background']));
    final fg = _hex(_nonEmpty(t['color']));
    final vote = _nonEmpty(t['vote']);
    final prefix = vote == 'up' ? '▲' : (vote == 'down' ? '▼' : '');
    final raw = _nonEmpty(t['raw']) ?? _nonEmpty(t['name']);
    final display = _resolveTagDisplay(
      raw,
      _nonEmpty(t['display']),
      translatedLabel,
    );
    final voteHint = vote == 'up'
        ? '，已赞同'
        : vote == 'down'
        ? '，已反对'
        : '';
    final semanticLabel = raw == null || display == raw
        ? '$display$voteHint'
        : '$display（$raw）$voteHint';
    final chip = Semantics(
      label: semanticLabel,
      child: ExcludeSemantics(
        child: _block('$prefix$display', background: bg, foreground: fg),
      ),
    );
    if (raw == null) return chip;
    return Tooltip(message: raw, excludeFromSemantics: true, child: chip);
  }

  Widget _block(String text, {Color? background, Color? foreground}) {
    return Builder(
      builder: (context) {
        final theme = Theme.of(context);
        final colors = theme.colorScheme;
        final bg = background ?? colors.surfaceContainerHighest;
        final fg =
            foreground ??
            (background != null
                ? (ThemeData.estimateBrightnessForColor(background) ==
                          Brightness.dark
                      ? Colors.white
                      : Colors.black87)
                : colors.onSurface);
        return Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          decoration: BoxDecoration(
            color: bg,
            borderRadius: BorderRadius.circular(10),
            border: Border.all(color: colors.outlineVariant),
          ),
          child: Text(
            text,
            softWrap: true,
            style: theme.textTheme.labelMedium?.copyWith(color: fg),
          ),
        );
      },
    );
  }

  Color? _hex(String? hex) {
    if (hex == null) return null;
    final h = hex.trim().replaceFirst('#', '');
    if (h.length == 3) {
      final expanded = '${h[0]}${h[0]}${h[1]}${h[1]}${h[2]}${h[2]}';
      final v = int.tryParse(expanded, radix: 16);
      return v == null ? null : Color(0xFF000000 | v);
    }
    if (h.length != 6 && h.length != 8) return null;
    final v = int.tryParse(h, radix: 16);
    if (v == null) return null;
    return Color(h.length == 6 ? 0xFF000000 | v : v);
  }

  String _chapterPageCountKey(
    VeneraSource source,
    String? profileId,
    SourceRequest request,
  ) =>
      'previewChapterPageCount\u0000'
      '${source.key}\u0000'
      '${source.identityUrl}\u0000'
      '${source.version}\u0000'
      '${profileId ?? ''}\u0000'
      '${_nonEmpty(request.profileId) ?? ''}\u0000'
      '${_nonEmpty(widget.task.options.accountName) ?? ''}\u0000'
      '${_nonEmpty(widget.task.options.galleryProfileId) ?? ''}\u0000'
      '${_nonEmpty(request.comicId) ?? ''}\u0000'
      '${_nonEmpty(request.chapterId) ?? ''}\u0000'
      '${_nonEmpty(request.qualityValue) ?? ''}\u0000'
      '${_nonEmpty(request.taskUri) ?? ''}';

  Widget _buildSourcePreviewList(
    BuildContext context,
    ScrollController controller,
    Map<dynamic, dynamic> preview,
  ) {
    final request = widget.task.sourceRequest!;
    final source = _boundSource ?? _reconstructSource(request);
    final profileId =
        _thumbnailProfileId ??
        VeneraLibrary.instance.thumbnailSessionKey(source);
    final cacheKey = _activeCacheKey;
    final isChapterTask = request.hasChapterSelection;

    Widget buildLabel(VeneraBook book) => SourceBookLabel(
      source: source,
      book: book,
      profileId: profileId,
      expanded: true,
      showPageCount: !isChapterTask,
      showFileSize: false,
      onPageCountResolved: isChapterTask
          ? null
          : (count) => _handleSourcePageCountResolved(cacheKey, count),
    );

    if (_syncBook != null) {
      return _buildSourcePreviewContent(
        context: context,
        controller: controller,
        request: request,
        source: source,
        profileId: profileId,
        cacheKey: cacheKey,
        preview: preview,
        book: _syncBook,
        bookLabel: buildLabel(_syncBook!),
        isLoading: false,
        hasError: false,
      );
    }

    return FutureBuilder<VeneraBook>(
      future: _activeBookFuture,
      builder: (context, snapshot) {
        final book = snapshot.hasData ? snapshot.data : null;
        final isLoading =
            (snapshot.connectionState == ConnectionState.waiting ||
                snapshot.connectionState == ConnectionState.active) &&
            book == null;
        final hasError = snapshot.hasError && book == null;
        return _buildSourcePreviewContent(
          context: context,
          controller: controller,
          request: request,
          source: source,
          profileId: profileId,
          cacheKey: cacheKey,
          preview: preview,
          book: book,
          bookLabel: book == null ? null : buildLabel(book),
          isLoading: isLoading,
          hasError: hasError,
        );
      },
    );
  }

  Widget _buildSourcePreviewContent({
    required BuildContext context,
    required ScrollController controller,
    required SourceRequest request,
    required VeneraSource source,
    required String? profileId,
    required Object? cacheKey,
    required Map<dynamic, dynamic> preview,
    required VeneraBook? book,
    required Widget? bookLabel,
    required bool isLoading,
    required bool hasError,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final sourceName = _nonEmpty(request.sourceName);
    final title = _nonEmpty(request.title);
    final comicId = _nonEmpty(request.comicId);
    final chapterId = _nonEmpty(request.chapterId);
    final archiveId = _nonEmpty(request.archiveId);
    final qualityValue = _nonEmpty(request.qualityValue);

    final bookTitle = _nonEmpty(book?.title);
    final bookSubtitle = _nonEmpty(book?.subtitle);
    final bookJapaneseTitle = _nonEmpty(book?.japaneseTitle);

    final heading =
        bookTitle ??
        title ??
        _nonEmpty(preview['title']) ??
        _nonEmpty(widget.task.meta?.title) ??
        comicId ??
        archiveId ??
        sourceName ??
        _nonEmpty(widget.task.url) ??
        '下载任务';

    final showStandaloneHeading = bookLabel == null || bookTitle == null;
    final displayedTitle = bookTitle ?? heading;

    final isChapterTask = request.hasChapterSelection;
    final chapterKnownPageCount = isChapterTask
        ? _positiveInt(widget.task.chapterPageCount)
        : null;
    final sourcePageCount = isChapterTask
        ? null
        : _positiveInt(book?.pageCount) ??
              _resolvedSourcePageCount ??
              (comicId == null
                  ? null
                  : _positiveInt(
                      VeneraLibrary.instance.cachedPageCount(source, comicId),
                    ));
    final taskPageCount = isChapterTask
        ? null
        : _positiveInt(preview['filecount']) ??
              _positiveInt(widget.task.meta?.filecount);

    final items = <(String, String)>[
      if (sourceName != null) ('图源', sourceName),
      if ((isChapterTask || archiveId != null) &&
          title != null &&
          title != displayedTitle &&
          title != bookSubtitle &&
          title != bookJapaneseTitle)
        ('任务标题', title),
      if (comicId != null) ('作品 ID', comicId),
      if (chapterId != null) ('章节 ID', chapterId),
      if (request.chapterIds.isNotEmpty)
        ('已选章节', '${request.chapterIds.length} 章'),
      if (!isChapterTask &&
          taskPageCount != null &&
          (sourcePageCount == null || taskPageCount != sourcePageCount))
        ('任务页数', '共 $taskPageCount 页'),
      if (archiveId != null) ('归档 ID', archiveId),
      if (qualityValue != null) ('画质', qualityValue),
    ];

    final sizeRow = _buildSourceSizeRow(
      context,
      request: request,
      source: source,
      book: book,
      isChapterTask: isChapterTask,
    );

    final hasInfoCard = items.isNotEmpty || sizeRow != null;

    return ListView(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      children: [
        ?bookLabel,
        if (showStandaloneHeading) ...[
          if (bookLabel != null) const SizedBox(height: 8),
          Text(
            heading,
            style: theme.textTheme.titleLarge?.copyWith(
              fontSize: 20,
              fontWeight: FontWeight.w600,
              height: 1.35,
            ),
          ),
        ],
        if (isChapterTask &&
            (comicId != null || chapterKnownPageCount != null)) ...[
          const SizedBox(height: 6),
          SourceBookPageCount(
            key: ValueKey<String>(
              _chapterPageCountKey(source, profileId, request),
            ),
            source: source,
            comicId: comicId ?? '',
            profileId: profileId,
            chapter: request,
            knownPageCount: chapterKnownPageCount,
            expanded: true,
          ),
        ] else if (!isChapterTask &&
            bookLabel == null &&
            !isLoading &&
            comicId != null) ...[
          const SizedBox(height: 6),
          SourceBookPageCount(
            key: ValueKey<String>(
              'previewPageCount\u0000${source.key}\u0000${source.identityUrl}\u0000${profileId ?? ''}\u0000$comicId',
            ),
            source: source,
            comicId: comicId,
            profileId: profileId,
            expanded: true,
            onPageCountResolved: (count) =>
                _handleSourcePageCountResolved(cacheKey, count),
          ),
        ],
        if (isLoading) ...[
          const SizedBox(height: 10),
          _statusBanner(
            context,
            leading: SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: colors.primary,
              ),
            ),
            message: '正在加载作品详情…',
          ),
        ] else if (hasError) ...[
          const SizedBox(height: 10),
          _statusBanner(
            context,
            leading: Icon(
              Icons.info_outline,
              size: 18,
              color: colors.onSurfaceVariant,
            ),
            message: '未能加载作品详情，仍可直接开始转换',
            action: TextButton(
              onPressed: () => _retryPreviewBook(request),
              child: const Text('重试'),
            ),
          ),
        ],
        if (hasInfoCard) ...[
          const SizedBox(height: 12),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
            decoration: BoxDecoration(
              color: colors.surfaceContainerLow,
              borderRadius: BorderRadius.circular(12),
              border: Border.all(color: colors.outlineVariant),
            ),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                for (var i = 0; i < items.length; i++) ...[
                  if (i > 0)
                    Divider(
                      height: 12,
                      thickness: 0.5,
                      color: colors.outlineVariant,
                    ),
                  _infoRow(context, items[i].$1, items[i].$2),
                ],
                if (sizeRow != null) ...[
                  if (items.isNotEmpty)
                    Divider(
                      height: 12,
                      thickness: 0.5,
                      color: colors.outlineVariant,
                    ),
                  sizeRow,
                ],
              ],
            ),
          ),
        ],
      ],
    );
  }

  Widget? _buildSourceSizeRow(
    BuildContext context, {
    required SourceRequest request,
    required VeneraSource source,
    required VeneraBook? book,
    required bool isChapterTask,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final valueStyle = theme.textTheme.bodyMedium?.copyWith(height: 1.4);
    final mutedStyle = theme.textTheme.bodyMedium?.copyWith(
      color: colors.onSurfaceVariant,
      height: 1.4,
    );

    final localBytes = _localDownloadedSizeBytes();
    if (localBytes != null) {
      return _infoRow(context, '体积', humanReadableSize(localBytes));
    }
    final metadataSize = !isChapterTask
        ? (_positiveInt(book?.fileSize) ??
              _positiveInt(request.metadata?.fileSize) ??
              _positiveInt(widget.task.meta?.filesize))
        : null;
    if (metadataSize != null) {
      return _infoRow(context, '体积', humanReadableSize(metadataSize));
    }
    if (request.archiveId != null || widget.task.stage == 'review_pages') {
      return null;
    }
    final comicId = _nonEmpty(request.comicId);
    if (comicId == null) return null;

    if (_sizeEstimate case final estimate?) {
      final human = humanReadableSize(estimate.bytes);
      final label = estimate.exact ? '体积' : '预估体积';
      final text = estimate.exact ? human : '约 $human';
      return _infoRow(context, label, text);
    }

    if (_sizeEstimateLoading) {
      return _infoWidgetRow(
        context,
        '预估体积',
        Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(
                strokeWidth: 2,
                color: colors.primary,
              ),
            ),
            const SizedBox(width: 8),
            Flexible(child: Text('正在估算…', style: mutedStyle)),
          ],
        ),
      );
    }

    void triggerEstimate() {
      final key = _sizeEstimateKey;
      if (key == null) return;
      setState(() {
        _startSourceSizeEstimate(
          key: key,
          source: source,
          comicId: comicId,
          request: request,
        );
      });
    }

    if (_sizeEstimateFailed || _sizeEstimateUnavailable) {
      return _infoWidgetRow(
        context,
        '预估体积',
        Wrap(
          spacing: 8,
          runSpacing: 2,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              _sizeEstimateFailed ? '估算失败' : '暂无法估算',
              style: mutedStyle,
            ),
            TextButton(
              onPressed: triggerEstimate,
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                minimumSize: Size.zero,
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
              ),
              child: const Text('重试'),
            ),
          ],
        ),
      );
    }

    return _infoWidgetRow(
      context,
      '预估体积',
      Align(
        alignment: Alignment.centerLeft,
        child: TextButton(
          onPressed: triggerEstimate,
          style: TextButton.styleFrom(
            visualDensity: VisualDensity.compact,
            padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
            minimumSize: Size.zero,
            tapTargetSize: MaterialTapTargetSize.shrinkWrap,
            textStyle: valueStyle,
          ),
          child: const Text('估算体积'),
        ),
      ),
    );
  }

  Widget _statusBanner(
    BuildContext context, {
    required Widget leading,
    required String message,
    Widget? action,
  }) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final largeText = MediaQuery.textScalerOf(context).scale(14) >= 20;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: colors.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: colors.outlineVariant),
      ),
      child: largeText && action != null
          ? Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: const EdgeInsets.only(top: 2),
                      child: leading,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        message,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                          height: 1.4,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 4),
                Align(alignment: Alignment.centerRight, child: action),
              ],
            )
          : Row(
              crossAxisAlignment: CrossAxisAlignment.center,
              children: [
                leading,
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    message,
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: colors.onSurfaceVariant,
                      height: 1.4,
                    ),
                  ),
                ),
                if (action != null) ...[const SizedBox(width: 8), action],
              ],
            ),
    );
  }

  Widget _buildEhPreviewList(
    BuildContext context,
    ScrollController controller,
    Map<dynamic, dynamic> preview,
  ) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final meta = widget.task.meta;
    final tags = _resolveEhTags(preview);
    const maxTags = 80;
    final coverUrl =
        _nonEmpty(preview['cover_url']) ?? _nonEmpty(meta?.thumbUrl);
    final cover =
        _ehCoverConfig ??
        ehCoverParams(
          widget.task.options.accountName,
          galleryProfileId: widget.task.options.galleryProfileId,
          site: widget.task.parsed?.site ?? EhSite.ehentai,
        );

    final preferJapaneseTitle = _ehPreferJapanese ?? _preferJapaneseTitle();
    final primaryTitle =
        _nonEmpty(preview['title']) ?? _nonEmpty(meta?.title);
    final japaneseTitle =
        _nonEmpty(preview['title_jpn']) ??
        _nonEmpty(meta?.titleJpn);
    final fallbackTitle = _nonEmpty(widget.task.url) ?? '画廊预览';
    final mainTitle = preferJapaneseTitle
        ? (japaneseTitle ?? primaryTitle ?? fallbackTitle)
        : (primaryTitle ?? japaneseTitle ?? fallbackTitle);
    final rawSecondary = preferJapaneseTitle ? primaryTitle : japaneseTitle;
    final subtitle =
        (rawSecondary != null &&
            _normalizeCompare(rawSecondary) != _normalizeCompare(mainTitle))
        ? rawSecondary
        : null;
    final previewAuthors = _stringList(preview['authors']);
    final authors = previewAuthors.isNotEmpty
        ? previewAuthors
        : (meta?.authors.isNotEmpty == true
              ? meta!.authors
              : BookMetadata.authorsFromTags(
                  meta?.tags ?? const <String>[],
                ).toSet().toList());
    final previewUrl = _nonEmpty(preview['url']) ?? _nonEmpty(widget.task.url);

    final category = _nonEmpty(preview['category']) ?? _nonEmpty(meta?.category);
    final uploader = _nonEmpty(preview['uploader']) ?? _nonEmpty(meta?.uploader);
    final filecount =
        _positiveInt(preview['filecount']) ??
        _positiveInt(meta?.filecount);
    final origBytes =
        _positiveInt(preview['original_filesize']) ??
        _positiveInt(meta?.filesize);
    final previewSizeHuman = _nonEmpty(preview['size_human']);
    final fallbackEstBytes = previewSizeHuman != null || origBytes == null
        ? null
        : estimateDownloadedSize(
            origBytes,
            widget.task.options.effectivePreviewImageSize,
            filecount: filecount,
          );
    final sizeHuman =
        previewSizeHuman ??
        (fallbackEstBytes != null ? humanReadableSize(fallbackEstBytes) : null);
    final isSizeEstimated = previewSizeHuman != null
        ? preview['size_estimated'] == true
        : (fallbackEstBytes != null && fallbackEstBytes != origBytes);
    final originalSizeHuman =
        _nonEmpty(preview['original_size_human']) ??
        (origBytes != null ? humanReadableSize(origBytes) : null);
    final sizeText = sizeHuman == null
        ? null
        : isSizeEstimated
        ? (originalSizeHuman != null && originalSizeHuman != sizeHuman
              ? '约 $sizeHuman（原图 $originalSizeHuman）'
              : '约 $sizeHuman')
        : sizeHuman;
    final ratingText = _formatRating(preview['rating'] ?? meta?.rating);
    final posted = preview['posted'] ?? meta?.posted;

    final metaChips = <Widget>[
      if (category != null) _block('分类：$category'),
      if (uploader != null) _block('上传者：$uploader'),
      if (filecount != null) _block('页数：$filecount'),
      if (sizeText != null) _block('体积：$sizeText'),
      if (ratingText != null) _block('评分：$ratingText'),
      _block('发布：${_fmtDate(posted)}'),
    ];

    return ListView(
      controller: controller,
      padding: const EdgeInsets.fromLTRB(16, 4, 16, 12),
      children: [
        if (coverUrl != null)
          Padding(
            padding: const EdgeInsets.only(bottom: 10),
            child: LayoutBuilder(
              builder: (context, constraints) {
                final coverWidth = constraints.maxWidth < 180
                    ? constraints.maxWidth
                    : 180.0;
                final coverHeight = coverWidth * (250.0 / 180.0);
                return Center(
                  child: EhCoverImage(
                    url: coverUrl,
                    cookie: cover.cookie,
                    proxy: cover.proxy,
                    userAgent: cover.userAgent,
                    domainFronting: cover.fronting,
                    directDns: cover.directDns,
                    ehViewerDirect: cover.ehViewerDirect,
                    width: coverWidth,
                    height: coverHeight,
                    fit: BoxFit.contain,
                  ),
                );
              },
            ),
          ),
        Text(
          mainTitle,
          style: theme.textTheme.titleLarge?.copyWith(
            fontSize: 20,
            fontWeight: FontWeight.w600,
            height: 1.35,
          ),
        ),
        if (subtitle != null)
          Padding(
            padding: const EdgeInsets.only(top: 6),
            child: Text(
              subtitle,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
          ),
        if (authors.isNotEmpty)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Text.rich(
              TextSpan(
                children: [
                  TextSpan(
                    text: '作者：',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: colors.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  TextSpan(
                    text: authors.join('、'),
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: colors.onSurface,
                    ),
                  ),
                ],
              ),
            ),
          ),
        if (previewUrl != null) ...[
          const SizedBox(height: 8),
          SelectableText(
            previewUrl,
            style: theme.textTheme.bodySmall?.copyWith(
              color: colors.onSurfaceVariant,
            ),
          ),
        ],
        const SizedBox(height: 12),
        Wrap(spacing: 8, runSpacing: 8, children: metaChips),
        const SizedBox(height: 16),
        Text(
          '标签（${tags.length}${tags.length > maxTags ? '，显示前 $maxTags' : ''}）',
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w600,
            height: 1.35,
          ),
        ),
        if (tags.isNotEmpty) ...[
          const SizedBox(height: 8),
          ValueListenableBuilder(
            valueListenable: SearchTags.displayNames,
            builder: (context, names, _) {
              final chips = <Widget>[];
              for (final t in tags.take(maxTags)) {
                final raw = _nonEmpty(t['raw']) ?? _nonEmpty(t['name']);
                final String? translated = raw == null
                    ? null
                    : names?.label(raw);
                chips.add(_tagChip(t, translatedLabel: translated));
              }
              if (tags.length > maxTags) {
                final extra = tags.length - maxTags;
                chips.add(
                  Semantics(
                    label: '还有 $extra 个标签',
                    child: ExcludeSemantics(child: _block('+$extra')),
                  ),
                );
              }
              return Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: chips,
              );
            },
          ),
        ],
      ],
    );
  }

  Widget _infoRow(BuildContext context, String label, String value) {
    final valueStyle = Theme.of(context).textTheme.bodyMedium?.copyWith(
      height: 1.4,
    );
    return _infoWidgetRow(
      context,
      label,
      SelectableText(value, style: valueStyle),
    );
  }

  Widget _infoWidgetRow(BuildContext context, String label, Widget value) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final labelStyle = theme.textTheme.bodySmall?.copyWith(
      color: colors.onSurfaceVariant,
      height: 1.4,
    );
    final largeText = MediaQuery.textScalerOf(context).scale(14) >= 19;

    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: LayoutBuilder(
        builder: (context, constraints) {
          if (largeText || constraints.maxWidth < 280) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(label, style: labelStyle),
                const SizedBox(height: 2),
                value,
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(width: 72, child: Text(label, style: labelStyle)),
              const SizedBox(width: 8),
              Expanded(child: value),
            ],
          );
        },
      ),
    );
  }

  static final RegExp _whitespacePattern = RegExp(r'\s+');

  String _normalizeCompare(String value) =>
      value.trim().replaceAll(_whitespacePattern, ' ').toLowerCase();

  bool _preferJapaneseTitle() {
    try {
      return Config.load().settings.preferJapaneseTitle;
    } catch (_) {
      return false;
    }
  }

  int? _positiveInt(Object? raw) {
    final int? value;
    if (raw is int) {
      value = raw;
    } else if (raw is num) {
      value = raw.toInt();
    } else if (raw is String) {
      value = int.tryParse(raw.trim());
    } else {
      value = null;
    }
    if (value == null || value <= 0) return null;
    return value;
  }

  String? _nonEmpty(Object? value) {
    if (value == null) return null;
    final text = '$value'.trim();
    if (text.isEmpty || text == 'null') return null;
    return text;
  }
}

class _PreviewSheetBody extends StatelessWidget {
  const _PreviewSheetBody({
    required this.controller,
    required this.buildContent,
  });

  final ScrollController controller;
  final Widget Function(BuildContext context, ScrollController controller)
  buildContent;

  @override
  Widget build(BuildContext context) => buildContent(context, controller);
}
