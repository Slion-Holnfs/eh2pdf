part of 'source_panel.dart';

enum _BatchOrigin { directId, directLink, search, favorites }

enum _BatchItemStatus {
  pending,
  fetching,
  submitting,
  submitted,
  needsChapters,
  failed,
  skipped,
  stopped,
}

typedef _BatchSubmitter = Future<void> Function(
  String bookId,
  String? chapterId,
  String title, {
  BookMetadata? metadata,
  List<String> chapterIds,
});

class _ParsedDirectLine {
  const _ParsedDirectLine({required this.lineNumber, required this.value});

  final int lineNumber;
  final String value;
}

List<_ParsedDirectLine> _parseDirectLines(String raw) {
  final result = <_ParsedDirectLine>[];
  final split = raw.split(RegExp(r'\r\n|\r|\n'));
  for (var i = 0; i < split.length; i++) {
    final value = split[i].trim();
    if (value.isNotEmpty) {
      result.add(_ParsedDirectLine(lineNumber: i + 1, value: value));
    }
  }
  return result;
}

List<String> _normalizeSearchHistory(List<String> raw) {
  final seen = <String>{};
  final result = <String>[];
  for (final item in raw) {
    final trimmed = item.trim();
    if (trimmed.isNotEmpty && seen.add(trimmed)) {
      result.add(trimmed);
    }
  }
  return result;
}

String? _directListBatchGalleryId(_BatchRun run, _BatchEntry item) {
  if (item.details != null || item.byLink) return null;
  if (run.origin != _BatchOrigin.search &&
      run.origin != _BatchOrigin.favorites) {
    return null;
  }
  final book = item.fallbackBook;
  if (book == null) return null;
  return VeneraLibrary.instance.listGalleryUrl(run.source, book.id);
}

class _BatchEntry {
  _BatchEntry({
    required this.input,
    required this.byLink,
    this.lineNumber,
    this.titleHint,
    this.fallbackBook,
    this.status = _BatchItemStatus.pending,
    this.error,
  });

  final String input;
  final bool byLink;
  final int? lineNumber;
  final String? titleHint;
  final VeneraBook? fallbackBook;

  _BatchItemStatus status;
  String? error;
  VeneraDetails? details;
  bool submittedWholeBook = false;
  final Set<int> submittedChapterIndices = <int>{};

  String get displayTitle {
    final d = details;
    if (d != null && d.title.trim().isNotEmpty) return d.title.trim();
    final hint = titleHint?.trim();
    if (hint != null && hint.isNotEmpty) return hint;
    final fallbackTitle = fallbackBook?.title.trim();
    if (fallbackTitle != null && fallbackTitle.isNotEmpty) {
      return fallbackTitle;
    }
    return input;
  }

  bool get hasMultiChapters => details != null && details!.chapters.length > 1;

  bool get hasRemainingChapters {
    final d = details;
    if (d == null || d.chapters.length <= 1) return false;
    return submittedChapterIndices.length < d.chapters.length;
  }

  bool get canRetry =>
      status == _BatchItemStatus.failed ||
      status == _BatchItemStatus.stopped ||
      status == _BatchItemStatus.pending;
}

class _BatchRun {
  _BatchRun({
    required this.origin,
    required this.source,
    required this.submit,
    required this.optionsLabel,
    required this.accountLabel,
    required this.qualityLabel,
    required this.items,
  });

  final _BatchOrigin origin;
  final VeneraSource source;
  final _BatchSubmitter submit;
  final String optionsLabel;
  final String accountLabel;
  final String? qualityLabel;
  final List<_BatchEntry> items;

  bool running = false;
  bool stopRequested = false;
  bool stopped = false;

  _BatchRunStats computeStats() {
    var submittedCount = 0;
    var needsChaptersCount = 0;
    var failedCount = 0;
    var stoppedCount = 0;
    var skippedCount = 0;
    var retryableCount = 0;
    var chapterTargetCount = 0;
    for (final item in items) {
      switch (item.status) {
        case _BatchItemStatus.pending:
        case _BatchItemStatus.fetching:
        case _BatchItemStatus.submitting:
          break;
        case _BatchItemStatus.submitted:
          submittedCount++;
        case _BatchItemStatus.needsChapters:
          needsChaptersCount++;
          if (item.hasMultiChapters) {
            chapterTargetCount++;
          }
        case _BatchItemStatus.failed:
          failedCount++;
        case _BatchItemStatus.skipped:
          skippedCount++;
        case _BatchItemStatus.stopped:
          stoppedCount++;
      }
      if (item.canRetry) {
        retryableCount++;
      }
    }
    return (
      submittedCount: submittedCount,
      needsChaptersCount: needsChaptersCount,
      failedCount: failedCount,
      stoppedCount: stoppedCount,
      skippedCount: skippedCount,
      retryableCount: retryableCount,
      chapterTargetCount: chapterTargetCount,
      completedCount:
          submittedCount + needsChaptersCount + failedCount + skippedCount,
    );
  }

  List<int> collectRetryIndices() => [
    for (var i = 0; i < items.length; i++)
      if (items[i].canRetry) i,
  ];
}

typedef _BatchRunStats = ({
  int submittedCount,
  int needsChaptersCount,
  int failedCount,
  int stoppedCount,
  int skippedCount,
  int retryableCount,
  int chapterTargetCount,
  int completedCount,
});

enum _ChapterDialogAction { cancel, skip, openDetails, submit }

class _ChapterDialogResult {
  const _ChapterDialogResult(
    this.action, [
    this.indices = const [],
    this.mergeChapters = false,
  ]);

  final _ChapterDialogAction action;
  final List<int> indices;
  final bool mergeChapters;
}

String _sourceSettingsSummary(VeneraSource source, HomeSettings settings) =>
    source.isEhGallery ? settings.label : settings.exportLabel;

List<int> _deduplicateChapterIndices(
  List<int> indices,
  List<VeneraBook> chapters,
) {
  final seen = <String>{};
  return [
    for (final idx in indices)
      if (chapters[idx].id.trim().isNotEmpty && seen.add(chapters[idx].id)) idx,
  ];
}

class _ChapterExportPicker extends StatelessWidget {
  const _ChapterExportPicker({required this.merged, required this.onChanged});

  final bool merged;
  final ValueChanged<bool>? onChanged;

  @override
  Widget build(BuildContext context) => SegmentedButton<bool>(
    segments: const [
      ButtonSegment<bool>(value: false, label: Text('分章导出')),
      ButtonSegment<bool>(value: true, label: Text('合并导出')),
    ],
    selected: {merged},
    onSelectionChanged: onChanged == null
        ? null
        : (selection) => onChanged!(selection.single),
  );
}

extension _SourcePanelBatchExtension on _SourcePanelState {
  bool get _isBatchRunning => _batchRun?.running == true;

  void _clearSearchHistoryState() {
    _searchHistoryGen++;
    _searchHistory = const [];
    _searchHistoryLoading = false;
    _searchHistoryClearing = false;
  }

  void _clearBatchState() {
    _batchGen++;
    final run = _batchRun;
    if (run != null) {
      run.running = false;
      run.stopRequested = false;
    }
    _batchRun = null;
  }

  String? _qualityDisplayLabel(VeneraQuality? quality) {
    if (quality == null || quality.options.isEmpty) return null;
    final idx = _qualityIndex(quality);
    if (idx >= 0 && idx < quality.options.length) {
      final opt = quality.options[idx];
      final label = opt.label.trim();
      return label.isNotEmpty ? label : '${opt.value}';
    }
    final raw = '${quality.value ?? ''}'.trim();
    return raw.isEmpty ? null : raw;
  }

  Future<void> _loadSearchHistory() async {
    if (!_isSearch || _caps?.search != true) return;
    final sGen = _sessionGen;
    final hGen = ++_searchHistoryGen;
    final source = _activeSource;
    _searchHistoryLoading = true;
    try {
      final store = VeneraLibrary.instance.searchHistory(source);
      final raw = await store.load();
      if (!mounted || sGen != _sessionGen || hGen != _searchHistoryGen) return;
      _mutate(() {
        _searchHistory = _normalizeSearchHistory(raw);
        _searchHistoryLoading = false;
      });
    } catch (_) {
      if (!mounted || sGen != _sessionGen || hGen != _searchHistoryGen) return;
      _mutate(() {
        _searchHistoryLoading = false;
      });
    }
  }

  Future<void> _recordSearchHistory(
    VeneraSource source,
    String term,
    int sGen,
  ) async {
    final cleaned = term.trim();
    if (cleaned.isEmpty) return;
    final hGen = ++_searchHistoryGen;
    try {
      final store = VeneraLibrary.instance.searchHistory(source);
      await store.add(cleaned);
      final raw = await store.load();
      if (!mounted || sGen != _sessionGen || hGen != _searchHistoryGen) return;
      _mutate(() {
        _searchHistory = _normalizeSearchHistory(raw);
        _searchHistoryLoading = false;
      });
    } catch (_) {
      // Keep search resilient if history persistence fails.
    }
  }

  Future<void> _clearSearchHistory() async {
    if (_searchHistoryClearing) return;
    final sGen = _sessionGen;
    final hGen = ++_searchHistoryGen;
    final source = _activeSource;
    _mutate(() => _searchHistoryClearing = true);
    try {
      final store = VeneraLibrary.instance.searchHistory(source);
      await store.clear();
      if (!mounted || sGen != _sessionGen || hGen != _searchHistoryGen) return;
      _mutate(() {
        _searchHistory = const [];
        _searchHistoryClearing = false;
      });
      _showSnack('已清除最近搜索');
    } catch (e) {
      if (!mounted || sGen != _sessionGen || hGen != _searchHistoryGen) return;
      _mutate(() => _searchHistoryClearing = false);
      _showSnack('清除最近搜索失败：${_errorText(e)}');
    }
  }

  void _reuseSearchTerm(String term) {
    _searchCtrl.value = TextEditingValue(
      text: term,
      selection: TextSelection.collapsed(offset: term.length),
    );
    _runSearch(page: 1, query: term);
  }

  void _toggleBookSelection(VeneraBook book) {
    if (_isBatchRunning) return;
    _mutate(() {
      if (_selectedBooks.containsKey(book.id)) {
        _selectedBooks.remove(book.id);
      } else {
        _selectedBooks[book.id] = book;
      }
    });
  }

  void _toggleSelectPageBooks(List<VeneraBook> books) {
    if (_isBatchRunning || books.isEmpty) return;
    final allSelected = books.every((b) => _selectedBooks.containsKey(b.id));
    _mutate(() {
      if (allSelected) {
        for (final b in books) {
          _selectedBooks.remove(b.id);
        }
      } else {
        for (final b in books) {
          _selectedBooks[b.id] = b;
        }
      }
    });
  }

  void _invertPageBooks(List<VeneraBook> books) {
    if (_isBatchRunning || books.isEmpty) return;
    _mutate(() {
      for (final b in books) {
        if (_selectedBooks.containsKey(b.id)) {
          _selectedBooks.remove(b.id);
        } else {
          _selectedBooks[b.id] = b;
        }
      }
    });
  }

  void _clearSelectedBooks() {
    if (_isBatchRunning || _selectedBooks.isEmpty) return;
    _mutate(_selectedBooks.clear);
  }

  _BatchRun? _createBatchRun({
    required _BatchOrigin origin,
    required List<_BatchEntry> items,
  }) {
    if (_isBatchRunning || _submitting) return null;
    if (_qualityBusy || _capsLoading) {
      _showSnack(_qualityBusy ? '正在保存画质设置，请稍后再提交' : '正在刷新图源状态，请稍后再提交');
      return null;
    }
    final source = _activeSource;
    final quality = _caps?.quality;
    final options = AppState.instance.homeSettings.toOptions();
    final optionsLabel = _sourceSettingsSummary(
      source,
      AppState.instance.homeSettings,
    );
    final accountLabel = _showAccountsEntry ? _currentAccountLabel : '';
    final qualityLabel = _qualityDisplayLabel(quality);
    _batchGen++;

    return _BatchRun(
      origin: origin,
      source: source,
      optionsLabel: optionsLabel,
      accountLabel: accountLabel,
      qualityLabel: qualityLabel,
      items: items,
      submit: (bookId, chapterId, title, {metadata, chapterIds = const []}) =>
          AppState.instance.submitSource(
            source,
            bookId,
            chapterId,
            title,
            options,
            quality: quality,
            metadata: metadata,
            chapterIds: chapterIds,
          ),
    );
  }

  void _submitDirectInput(String rawText, {required bool isLink}) {
    if (_isBatchRunning) return;
    final lines = _parseDirectLines(rawText);
    if (lines.isEmpty) {
      _openDetails('', byLink: isLink);
      return;
    }
    if (lines.length == 1) {
      if (_batchRun != null && !_batchRun!.running) {
        _mutate(_clearBatchState);
      }
      _openDetails(lines.first.value, byLink: isLink);
      return;
    }

    final seen = <String, int>{};
    final entries = <_BatchEntry>[];
    for (final line in lines) {
      final firstLine = seen[line.value];
      if (firstLine != null) {
        entries.add(
          _BatchEntry(
            input: line.value,
            byLink: isLink,
            lineNumber: line.lineNumber,
            status: _BatchItemStatus.skipped,
            error: '与第 $firstLine 行重复，已跳过',
          ),
        );
      } else {
        seen[line.value] = line.lineNumber;
        entries.add(
          _BatchEntry(
            input: line.value,
            byLink: isLink,
            lineNumber: line.lineNumber,
          ),
        );
      }
    }

    final run = _createBatchRun(
      origin: isLink ? _BatchOrigin.directLink : _BatchOrigin.directId,
      items: entries,
    );
    if (run == null) return;

    _mutate(() {
      _clearDetailsState();
      _clearDetailsFallback();
      _batchRun = run;
    });
    _executeBatchIndices(run, [
      for (var i = 0; i < run.items.length; i++)
        if (run.items[i].status == _BatchItemStatus.pending) i,
    ]);
  }

  void _startBookBatch(_BatchOrigin origin) {
    if (_isBatchRunning || _selectedBooks.isEmpty) return;
    final entries = [
      for (final book in _selectedBooks.values)
        _BatchEntry(
          input: book.id,
          byLink: false,
          titleHint: book.title,
          fallbackBook: book,
        ),
    ];
    final run = _createBatchRun(origin: origin, items: entries);
    if (run == null) return;

    _mutate(() {
      _batchRun = run;
    });
    _executeBatchIndices(run, [for (var i = 0; i < run.items.length; i++) i]);
  }

  Future<void> _executeBatchIndices(_BatchRun run, List<int> indices) async {
    if (indices.isEmpty || run.running) return;
    final sGen = _sessionGen;
    final passGen = ++_batchGen;
    bool alive() =>
        mounted &&
        sGen == _sessionGen &&
        passGen == _batchGen &&
        identical(_batchRun, run);

    _mutate(() {
      run.running = true;
      run.stopRequested = false;
      run.stopped = false;
      for (final idx in indices) {
        final item = run.items[idx];
        if (item.status == _BatchItemStatus.failed) {
          item.details = null;
        }
        item.status = _BatchItemStatus.pending;
        item.error = null;
      }
    });

    var newlySubmitted = 0;
    var newlyNeedsChapters = 0;
    var newlyFailed = 0;

    for (var pos = 0; pos < indices.length; pos++) {
      if (!alive()) return;
      if (run.stopRequested) {
        _mutate(() {
          for (var j = pos; j < indices.length; j++) {
            final pending = run.items[indices[j]];
            if (pending.status == _BatchItemStatus.pending) {
              pending.status = _BatchItemStatus.stopped;
            }
          }
          run.running = false;
          run.stopped = true;
          run.stopRequested = false;
        });
        _showSnack('已停止后续批量操作');
        return;
      }

      final idx = indices[pos];
      final item = run.items[idx];

      final directGalleryId = _directListBatchGalleryId(run, item);
      if (directGalleryId != null) {
        final summaryBook = item.fallbackBook!;
        _mutate(() {
          item.status = _BatchItemStatus.submitting;
          item.error = null;
        });

        final bookTitle = summaryBook.title.trim().isNotEmpty
            ? summaryBook.title.trim()
            : (item.titleHint?.trim().isNotEmpty == true
                  ? item.titleHint!.trim()
                  : directGalleryId);

        try {
          await run.submit(
            directGalleryId,
            null,
            bookTitle,
            metadata: summaryBook,
          );
          if (!alive()) return;
          newlySubmitted++;
          _mutate(() {
            item.submittedWholeBook = true;
            item.status = _BatchItemStatus.submitted;
            item.error = null;
            _selectedBooks.remove(item.input);
          });
        } catch (e) {
          if (!alive()) return;
          newlyFailed++;
          _mutate(() {
            item.status = _BatchItemStatus.failed;
            item.error = '加入任务失败：${_errorText(e)}';
          });
        }
        continue;
      }

      _mutate(() {
        item.status = _BatchItemStatus.fetching;
        item.error = null;
      });

      VeneraDetails details;
      try {
        final cached = item.details;
        if (cached != null) {
          details = cached.withFallback(item.fallbackBook);
        } else {
          final fetched = item.byLink
              ? await VeneraLibrary.instance.detailsByLink(
                  run.source,
                  item.input,
                )
              : await VeneraLibrary.instance.detailsById(
                  run.source,
                  item.input,
                );
          details = fetched.withFallback(item.fallbackBook);
        }
      } catch (e) {
        if (!alive()) return;
        newlyFailed++;
        _mutate(() {
          item.status = _BatchItemStatus.failed;
          item.error = _errorText(e);
        });
        continue;
      }

      if (!alive()) return;
      if (run.stopRequested) {
        _mutate(() {
          item.details = details;
          item.status = _BatchItemStatus.stopped;
          for (var j = pos + 1; j < indices.length; j++) {
            final pending = run.items[indices[j]];
            if (pending.status == _BatchItemStatus.pending) {
              pending.status = _BatchItemStatus.stopped;
            }
          }
          run.running = false;
          run.stopped = true;
          run.stopRequested = false;
        });
        _showSnack('已停止后续批量操作');
        return;
      }

      item.details = details;

      if (details.chapters.length > 1) {
        newlyNeedsChapters++;
        _mutate(() {
          item.status = _BatchItemStatus.needsChapters;
          item.error = null;
        });
        continue;
      }

      _mutate(() {
        item.status = _BatchItemStatus.submitting;
        item.error = null;
      });

      final bookTitle = details.title.trim().isNotEmpty
          ? details.title.trim()
          : (item.titleHint?.trim().isNotEmpty == true
                ? item.titleHint!.trim()
                : details.id);

      try {
        if (details.chapters.isEmpty) {
          await run.submit(details.id, null, bookTitle, metadata: details);
          if (!alive()) return;
          newlySubmitted++;
          _mutate(() {
            item.submittedWholeBook = true;
            item.status = _BatchItemStatus.submitted;
            item.error = null;
            if (run.origin == _BatchOrigin.search ||
                run.origin == _BatchOrigin.favorites) {
              _selectedBooks.remove(item.input);
            }
          });
        } else {
          final ch = details.chapters.first;
          final chTitle = ch.title.trim().isNotEmpty ? ch.title.trim() : ch.id;
          await run.submit(
            details.id,
            ch.id,
            '$bookTitle - $chTitle',
            metadata: details,
          );
          if (!alive()) return;
          newlySubmitted++;
          _mutate(() {
            item.submittedChapterIndices.add(0);
            item.status = _BatchItemStatus.submitted;
            item.error = null;
            if (run.origin == _BatchOrigin.search ||
                run.origin == _BatchOrigin.favorites) {
              _selectedBooks.remove(item.input);
            }
          });
        }
      } catch (e) {
        if (!alive()) return;
        newlyFailed++;
        _mutate(() {
          item.status = _BatchItemStatus.failed;
          item.error = '加入任务失败：${_errorText(e)}';
        });
      }
    }

    if (!alive()) return;
    final wasStopRequested = run.stopRequested;
    _mutate(() {
      run.running = false;
      run.stopped = wasStopRequested;
      run.stopRequested = false;
    });

    final summaryParts = <String>[
      if (newlySubmitted > 0) '已加入 $newlySubmitted 项',
      if (newlyNeedsChapters > 0) '$newlyNeedsChapters 项含多章节待选择',
      if (newlyFailed > 0) '$newlyFailed 项失败',
    ];
    if (summaryParts.isNotEmpty) {
      _showSnack(summaryParts.join('，'));
    }
  }

  void _stopBatch(_BatchRun run) {
    if (!identical(_batchRun, run) || !run.running) return;
    final hasInFlightSubmit = run.items.any(
      (e) => e.status == _BatchItemStatus.submitting,
    );
    if (hasInFlightSubmit) {
      _mutate(() {
        run.stopRequested = true;
      });
      return;
    }
    _batchGen++;
    _mutate(() {
      for (final item in run.items) {
        if (item.status == _BatchItemStatus.pending ||
            item.status == _BatchItemStatus.fetching) {
          item.status = _BatchItemStatus.stopped;
        }
      }
      run.running = false;
      run.stopped = true;
      run.stopRequested = false;
    });
    _showSnack('已停止后续批量操作');
  }

  void _fillFailedLinesToInput(_BatchRun run) {
    if (run.running) return;
    final ctrl = run.origin == _BatchOrigin.directLink ? _linkCtrl : _idCtrl;
    final failedLines = [
      for (final item in run.items)
        if (item.status == _BatchItemStatus.failed) item.input,
    ];
    if (failedLines.isEmpty) return;
    final text = failedLines.join('\n');
    ctrl.value = TextEditingValue(
      text: text,
      selection: TextSelection.collapsed(offset: text.length),
    );
    _showSnack('已将 ${failedLines.length} 条失败记录填回输入框');
  }

  void _openBatchEntryDetails(_BatchEntry item) {
    if (_detailsInput == item.input &&
        _detailsByLink == item.byLink &&
        (_details != null || _detailsLoading)) {
      _scrollToDetails();
      return;
    }
    final d = item.details?.withFallback(item.fallbackBook);
    if (d != null) {
      _mutate(() {
        final gen = ++_detailsGen;
        _details = d;
        _detailsInput = item.input;
        _detailsByLink = item.byLink;
        _detailsTitleHint = item.titleHint ?? d.title;
        _detailsFallbackBook = item.fallbackBook;
        _detailsFallbackGen = gen;
        _detailsFallbackSessionGen = _sessionGen;
        _detailsLoading = false;
        _detailsError = null;
        _selectedChapters = d.chapters.length == 1 ? {0} : {};
        _mergeChapters = false;
        _submitting = false;
      });
      _scrollToDetails();
      return;
    }
    _openDetails(
      item.input,
      byLink: item.byLink,
      titleHint: item.titleHint,
      fallbackBook: item.fallbackBook,
    );
    _scrollToDetails();
  }

  Future<bool> _submitEntryChapters(
    _BatchRun run,
    _BatchEntry item,
    List<int> indices, {
    required bool mergeChapters,
  }) async {
    final details = item.details;
    if (details == null || indices.isEmpty || run.running) return false;
    final sGen = _sessionGen;
    final passGen = ++_batchGen;
    bool alive() =>
        mounted &&
        sGen == _sessionGen &&
        passGen == _batchGen &&
        identical(_batchRun, run);

    final sorted =
        indices
            .where(
              (i) =>
                  i >= 0 &&
                  i < details.chapters.length &&
                  !item.submittedChapterIndices.contains(i),
            )
            .toList()
          ..sort();
    if (sorted.isEmpty) return true;

    final bookTitle = details.title.trim().isNotEmpty
        ? details.title.trim()
        : (item.titleHint?.trim().isNotEmpty == true
              ? item.titleHint!.trim()
              : details.id);

    _mutate(() {
      run.running = true;
      run.stopRequested = false;
      item.status = _BatchItemStatus.submitting;
      item.error = null;
    });

    var added = 0;
    final merged = mergeChapters && sorted.length > 1;
    try {
      if (merged) {
        if (!alive()) return false;
        if (!run.stopRequested) {
          final unique = _deduplicateChapterIndices(sorted, details.chapters);
          if (unique.isEmpty) {
            throw const FormatException('所选章节缺少有效标识');
          }
          if (unique.length == 1) {
            final ch = details.chapters[unique.single];
            final chTitle = ch.title.trim().isNotEmpty ? ch.title.trim() : ch.id;
            await run.submit(
              details.id,
              ch.id,
              '$bookTitle - $chTitle',
              metadata: details,
            );
          } else {
            await run.submit(
              details.id,
              null,
              bookTitle,
              metadata: details,
              chapterIds: [for (final idx in unique) details.chapters[idx].id],
            );
          }
          if (!alive()) return false;
          added = sorted.length;
          _mutate(() => item.submittedChapterIndices.addAll(sorted));
        }
      } else {
        for (final chIdx in sorted) {
          if (!alive()) return false;
          if (run.stopRequested) break;
          final ch = details.chapters[chIdx];
          final chTitle = ch.title.trim().isNotEmpty ? ch.title.trim() : ch.id;
          await run.submit(
            details.id,
            ch.id,
            '$bookTitle - $chTitle',
            metadata: details,
          );
          if (!alive()) return false;
          added++;
          _mutate(() {
            item.submittedChapterIndices.add(chIdx);
          });
        }
      }
      if (!alive()) return false;
      final stoppedMidway = run.stopRequested && added < sorted.length;
      _mutate(() {
        run.running = false;
        run.stopRequested = false;
        if (stoppedMidway) {
          run.stopped = true;
          item.status = _BatchItemStatus.needsChapters;
          item.error = added > 0 ? '已加入 $added 章，其余已停止' : '已停止加入章节';
        } else {
          item.status = _BatchItemStatus.submitted;
          item.error = null;
          if (run.origin == _BatchOrigin.search ||
              run.origin == _BatchOrigin.favorites) {
            _selectedBooks.remove(item.input);
          }
        }
      });
      if (added > 0) {
        _showSnack(
          stoppedMidway
              ? '已加入 $added 个章节，其余已停止'
              : merged
              ? '已提交合并导出任务（共 $added 章）'
              : '已加入 $added 个章节任务：$bookTitle',
        );
      }
      return !stoppedMidway;
    } catch (e, stackTrace) {
      Diagnostics.handled('source_batch', '批量提交章节任务', e, stackTrace);
      if (!alive()) return false;
      _mutate(() {
        run.running = false;
        run.stopRequested = false;
        item.status = _BatchItemStatus.needsChapters;
        item.error = added > 0
            ? '已加入 $added 章，其余失败：${_errorText(e)}'
            : '加入章节失败：${_errorText(e)}';
      });
      _showSnack(item.error!);
      return false;
    }
  }

  Future<void> _selectChaptersForEntry(_BatchRun run, _BatchEntry item) async {
    final details = item.details;
    if (run.running || details == null || details.chapters.length <= 1) return;
    final sGen = _sessionGen;
    final result = await showDialog<_ChapterDialogResult>(
      context: context,
      builder: (_) => _BatchChapterPickerDialog(
        title: item.displayTitle,
        lineNumber: item.lineNumber,
        details: details,
        alreadySubmitted: Set<int>.of(item.submittedChapterIndices),
        optionsLabel: run.optionsLabel,
        allowSkip: false,
      ),
    );
    if (!mounted || sGen != _sessionGen || !identical(_batchRun, run)) return;
    if (result == null || result.action == _ChapterDialogAction.cancel) return;
    if (result.action == _ChapterDialogAction.openDetails) {
      _openBatchEntryDetails(item);
      return;
    }
    if (result.action == _ChapterDialogAction.submit &&
        result.indices.isNotEmpty) {
      await _submitEntryChapters(
        run,
        item,
        result.indices,
        mergeChapters: result.mergeChapters,
      );
    }
  }

  Future<void> _selectChaptersSequentially(_BatchRun run) async {
    if (run.running) return;
    final targets = [
      for (final item in run.items)
        if (item.status == _BatchItemStatus.needsChapters &&
            item.details != null &&
            item.details!.chapters.length > 1)
          item,
    ];
    if (targets.isEmpty) return;

    final sGen = _sessionGen;
    for (var i = 0; i < targets.length; i++) {
      if (!mounted || sGen != _sessionGen || !identical(_batchRun, run)) return;
      final item = targets[i];
      final details = item.details;
      if (details == null || details.chapters.length <= 1) continue;
      final result = await showDialog<_ChapterDialogResult>(
        context: context,
        builder: (_) => _BatchChapterPickerDialog(
          title: item.displayTitle,
          lineNumber: item.lineNumber,
          details: details,
          alreadySubmitted: Set<int>.of(item.submittedChapterIndices),
          optionsLabel: run.optionsLabel,
          queuePosition: '第 ${i + 1} / ${targets.length} 本',
          allowSkip: targets.length > 1,
        ),
      );
      if (!mounted || sGen != _sessionGen || !identical(_batchRun, run)) return;
      if (result == null || result.action == _ChapterDialogAction.cancel) {
        return;
      }
      if (result.action == _ChapterDialogAction.skip) {
        continue;
      }
      if (result.action == _ChapterDialogAction.openDetails) {
        _openBatchEntryDetails(item);
        return;
      }
      if (result.action == _ChapterDialogAction.submit &&
          result.indices.isNotEmpty) {
        final ok = await _submitEntryChapters(
          run,
          item,
          result.indices,
          mergeChapters: result.mergeChapters,
        );
        if (!ok) return;
      }
    }
  }

  Widget _buildDirectInputSection(ThemeData theme, {required bool isLink}) {
    final cs = theme.colorScheme;
    final ctrl = isLink ? _linkCtrl : _idCtrl;
    final origin = isLink ? _BatchOrigin.directLink : _BatchOrigin.directId;
    final run = _batchRun?.origin == origin ? _batchRun : null;
    final runningHere = run != null && run.running;
    final anyBatchRunning = _isBatchRunning;

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        ValueListenableBuilder<TextEditingValue>(
          valueListenable: ctrl,
          builder: (_, value, _) {
            final lines = _parseDirectLines(value.text);
            final isMulti = lines.length > 1;
            final busy = isMulti
                ? (anyBatchRunning ||
                      _submitting ||
                      _capsLoading ||
                      _qualityBusy)
                : (_detailsLoading || anyBatchRunning);
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Expanded(
                      child: TextField(
                        controller: ctrl,
                        readOnly: runningHere,
                        minLines: 1,
                        maxLines: 5,
                        keyboardType: TextInputType.multiline,
                        textInputAction: TextInputAction.newline,
                        decoration: InputDecoration(
                          hintText: isLink
                              ? '粘贴作品链接，支持多行每行一条'
                              : '输入作品 ID，支持多行每行一条',
                        ),
                      ),
                    ),
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: busy
                          ? null
                          : () => _submitDirectInput(ctrl.text, isLink: isLink),
                      child: Text(isMulti ? '批量加入' : '解析'),
                    ),
                  ],
                ),
                if (isMulti) ...[
                  const SizedBox(height: 6),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    alignment: WrapAlignment.spaceBetween,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      Text(
                        '已识别 ${lines.length} 行，按顺序逐条加入；含多章节时将提示选择章节',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                      TextButton(
                        onPressed: runningHere ? null : ctrl.clear,
                        child: const Text('清空输入'),
                      ),
                    ],
                  ),
                ],
              ],
            );
          },
        ),
        if (run != null) ...[
          const SizedBox(height: 10),
          _buildBatchPanel(theme, run),
        ],
      ],
    );
  }

  Widget _buildSearchHistorySection(ThemeData theme) {
    if (_searchHistory.isEmpty) return const SizedBox.shrink();
    final cs = theme.colorScheme;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Icon(Icons.history, size: 15, color: cs.onSurfaceVariant),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                '最近搜索',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ),
            TextButton(
              onPressed: _searchHistoryClearing ? null : _clearSearchHistory,
              style: TextButton.styleFrom(foregroundColor: cs.error),
              child: Text(_searchHistoryClearing ? '清除中...' : '清除记录'),
            ),
          ],
        ),
        const SizedBox(height: 4),
        Wrap(
          spacing: 8,
          runSpacing: 2,
          children: [
            for (final term in _searchHistory)
              ActionChip(
                tooltip: '搜索：$term',
                label: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 220),
                  child: Text(
                    term,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                onPressed: _searchLoading ? null : () => _reuseSearchTerm(term),
              ),
          ],
        ),
      ],
    );
  }

  Widget _buildSelectionToolbar(
    ThemeData theme,
    List<VeneraBook> books, {
    required _BatchOrigin origin,
  }) {
    final cs = theme.colorScheme;
    final totalSelected = _selectedBooks.length;
    final pageSelected = books
        .where((b) => _selectedBooks.containsKey(b.id))
        .length;
    final allPageSelected = books.isNotEmpty && pageSelected == books.length;
    final showInvertPage = pageSelected > 0 && !allPageSelected;
    final showClearAll =
        totalSelected > 0 &&
        !(allPageSelected && totalSelected == pageSelected);
    final running = _isBatchRunning;
    final canSubmit =
        totalSelected > 0 &&
        !running &&
        !_submitting &&
        !_capsLoading &&
        !_qualityBusy;

    final statusText = totalSelected == 0
        ? '可勾选多本批量加入，点击标题查看详情'
        : pageSelected == totalSelected
        ? '已选 $totalSelected 本'
        : '已选 $totalSelected 本（本页 $pageSelected）';

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Wrap(
        spacing: 8,
        runSpacing: 4,
        alignment: WrapAlignment.spaceBetween,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          Wrap(
            spacing: 4,
            runSpacing: 2,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              Text(
                statusText,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: totalSelected > 0 ? cs.onSurface : cs.onSurfaceVariant,
                  fontWeight: totalSelected > 0 ? FontWeight.w500 : null,
                ),
              ),
              if (books.isNotEmpty)
                TextButton(
                  onPressed: running
                      ? null
                      : () => _toggleSelectPageBooks(books),
                  child: Text(allPageSelected ? '取消本页' : '全选本页'),
                ),
              if (showInvertPage)
                TextButton(
                  onPressed: running ? null : () => _invertPageBooks(books),
                  child: const Text('反选本页'),
                ),
              if (showClearAll)
                TextButton(
                  onPressed: running ? null : _clearSelectedBooks,
                  child: const Text('清空'),
                ),
            ],
          ),
          if (totalSelected > 0)
            FilledButton.tonalIcon(
              onPressed: canSubmit ? () => _startBookBatch(origin) : null,
              icon: const Icon(Icons.playlist_add),
              label: Text('批量加入 ($totalSelected)'),
            ),
        ],
      ),
    );
  }

  Widget _buildSelectableBookTile(
    ThemeData theme,
    VeneraBook book, {
    required String profileId,
  }) {
    final cs = theme.colorScheme;
    final opened = _detailsInput == book.id;
    final checked = _selectedBooks.containsKey(book.id);
    final bookLabel = book.title.trim().isEmpty ? book.id : book.title.trim();
    final bgColor = opened
        ? cs.primaryContainer.withAlpha(90)
        : checked
        ? cs.secondaryContainer.withAlpha(70)
        : Colors.transparent;
    return Material(
      color: bgColor,
      child: Row(
        children: [
          Checkbox(
            value: checked,
            semanticLabel: checked ? '取消勾选 $bookLabel' : '勾选 $bookLabel',
            onChanged: _isBatchRunning
                ? null
                : (_) => _toggleBookSelection(book),
          ),
          Expanded(
            child: InkWell(
              onTap: () {
                _openDetails(
                  book.id,
                  byLink: false,
                  titleHint: book.title,
                  fallbackBook: book,
                );
                _scrollToDetails();
              },
              child: ConstrainedBox(
                constraints: const BoxConstraints(minHeight: 48),
                child: Padding(
                  padding: const EdgeInsets.fromLTRB(4, 10, 12, 10),
                  child: Row(
                    children: [
                      Expanded(
                        child: SourceBookLabel(
                          source: _activeSource,
                          book: book,
                          profileId: profileId,
                        ),
                      ),
                      const SizedBox(width: 6),
                      Tooltip(
                        message: '查看详情',
                        child: Icon(
                          Icons.chevron_right,
                          size: 18,
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBatchPanel(ThemeData theme, _BatchRun run) {
    final cs = theme.colorScheme;
    final isDirect =
        run.origin == _BatchOrigin.directId ||
        run.origin == _BatchOrigin.directLink;
    final stats = run.computeStats();
    final showSequentialChapters = stats.chapterTargetCount > 1;
    final showBatchRetry = stats.retryableCount > 1;
    final showFillFailed = isDirect && stats.failedCount > 0;
    final hasBatchActions =
        !run.running &&
        (showSequentialChapters || showBatchRetry || showFillFailed);
    final metaParts = <String>[
      if (run.accountLabel.isNotEmpty) '账号：${run.accountLabel}',
      if (run.qualityLabel != null) '画质：${run.qualityLabel}',
      '设置：${run.optionsLabel}',
    ];

    Widget badge(String text, Color bg, Color fg) {
      return Container(
        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
        decoration: BoxDecoration(
          color: bg,
          borderRadius: BorderRadius.circular(999),
        ),
        child: Text(
          text,
          style: theme.textTheme.labelSmall?.copyWith(color: fg),
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            children: [
              if (run.running)
                const Padding(
                  padding: EdgeInsets.only(right: 8),
                  child: SizedBox(
                    width: 14,
                    height: 14,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              else
                Padding(
                  padding: const EdgeInsets.only(right: 6),
                  child: Icon(
                    stats.failedCount > 0 || stats.needsChaptersCount > 0
                        ? Icons.playlist_play
                        : Icons.playlist_add_check,
                    size: 18,
                    color: cs.primary,
                  ),
                ),
              Expanded(
                child: Text(
                  run.running
                      ? (run.stopRequested
                            ? '正在停止批量任务...'
                            : '批量处理中 (${stats.completedCount}/${run.items.length})')
                      : (run.stopped ? '批量处理已停止' : '批量提交结果'),
                  style: theme.textTheme.titleSmall,
                ),
              ),
              if (run.running)
                OutlinedButton(
                  onPressed: run.stopRequested ? null : () => _stopBatch(run),
                  style: OutlinedButton.styleFrom(
                    foregroundColor: cs.error,
                    side: run.stopRequested
                        ? null
                        : BorderSide(color: cs.error.withAlpha(140)),
                  ),
                  child: const Text('停止'),
                )
              else
                IconButton(
                  tooltip: '关闭',
                  onPressed: () => _mutate(_clearBatchState),
                  icon: const Icon(Icons.close),
                ),
            ],
          ),
          if (metaParts.isNotEmpty) ...[
            const SizedBox(height: 2),
            Text(
              '固定参数 · ${metaParts.join(' · ')}',
              style: theme.textTheme.labelSmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 8),
          Wrap(
            spacing: 6,
            runSpacing: 6,
            children: [
              badge(
                '已加入 ${stats.submittedCount}',
                cs.primaryContainer,
                cs.onPrimaryContainer,
              ),
              if (stats.needsChaptersCount > 0)
                badge(
                  '待选章节 ${stats.needsChaptersCount}',
                  cs.tertiaryContainer,
                  cs.onTertiaryContainer,
                ),
              if (stats.failedCount > 0)
                badge(
                  '失败 ${stats.failedCount}',
                  cs.errorContainer,
                  cs.onErrorContainer,
                ),
              if (stats.stoppedCount > 0)
                badge(
                  '已停止 ${stats.stoppedCount}',
                  cs.surfaceContainerHigh,
                  cs.onSurfaceVariant,
                ),
              if (stats.skippedCount > 0)
                badge(
                  '重复跳过 ${stats.skippedCount}',
                  cs.surfaceContainerHigh,
                  cs.onSurfaceVariant,
                ),
            ],
          ),
          if (hasBatchActions) ...[
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 4,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                if (showSequentialChapters)
                  FilledButton.tonalIcon(
                    onPressed: () => _selectChaptersSequentially(run),
                    icon: const Icon(Icons.checklist),
                    label: Text('逐本选章节 (${stats.chapterTargetCount})'),
                  ),
                if (showBatchRetry)
                  OutlinedButton.icon(
                    onPressed: () {
                      if (run.running) return;
                      _executeBatchIndices(run, run.collectRetryIndices());
                    },
                    icon: const Icon(Icons.refresh),
                    label: Text(
                      stats.failedCount == 0 && stats.stoppedCount > 0
                          ? '继续未完成 (${stats.retryableCount})'
                          : '重试未完成 (${stats.retryableCount})',
                    ),
                  ),
                if (showFillFailed)
                  TextButton(
                    onPressed: () => _fillFailedLinesToInput(run),
                    child: const Text('失败行填回输入框'),
                  ),
              ],
            ),
          ],
          const SizedBox(height: 8),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 280),
            child: DecoratedBox(
              decoration: BoxDecoration(
                color: cs.surface,
                borderRadius: BorderRadius.circular(8),
                border: Border.all(color: cs.outlineVariant),
              ),
              child: ClipRRect(
                borderRadius: BorderRadius.circular(8),
                child: ListView.separated(
                  shrinkWrap: true,
                  itemCount: run.items.length,
                  separatorBuilder: (_, _) => const Divider(height: 1),
                  itemBuilder: (_, idx) =>
                      _buildBatchItemTile(theme, run, run.items[idx], idx),
                ),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildBatchItemTile(
    ThemeData theme,
    _BatchRun run,
    _BatchEntry item,
    int index,
  ) {
    final cs = theme.colorScheme;
    final isCurrentDetails =
        _detailsInput == item.input &&
        _detailsByLink == item.byLink &&
        (_details != null || _detailsLoading);

    final titleText = item.lineNumber != null
        ? '第 ${item.lineNumber} 行 · ${item.displayTitle}'
        : item.displayTitle;

    final String subtitleText;
    final Color subtitleColor;
    switch (item.status) {
      case _BatchItemStatus.pending:
        subtitleText = '等待处理';
        subtitleColor = cs.onSurfaceVariant;
      case _BatchItemStatus.fetching:
        subtitleText = '正在获取作品详情...';
        subtitleColor = cs.primary;
      case _BatchItemStatus.submitting:
        subtitleText = '正在加入转换任务...';
        subtitleColor = cs.primary;
      case _BatchItemStatus.submitted:
        if (item.submittedWholeBook) {
          subtitleText = '已整本加入任务';
        } else if (item.details != null && item.details!.chapters.length == 1) {
          subtitleText = '已加入任务（共 1 章）';
        } else if (item.details != null) {
          subtitleText =
              '已加入 ${item.submittedChapterIndices.length}/${item.details!.chapters.length} 章';
        } else {
          subtitleText = '已加入任务';
        }
        subtitleColor = cs.primary;
      case _BatchItemStatus.needsChapters:
        if (item.error != null) {
          subtitleText = item.error!;
          subtitleColor = cs.error;
        } else if (item.submittedChapterIndices.isNotEmpty &&
            item.details != null) {
          subtitleText =
              '已加入 ${item.submittedChapterIndices.length}/${item.details!.chapters.length} 章，仍有待选章节';
          subtitleColor = cs.tertiary;
        } else {
          subtitleText = '含 ${item.details?.chapters.length ?? 0} 章，请选择章节或进入详情';
          subtitleColor = cs.tertiary;
        }
      case _BatchItemStatus.failed:
        subtitleText = item.error ?? '处理失败';
        subtitleColor = cs.error;
      case _BatchItemStatus.skipped:
        subtitleText = item.error ?? '已跳过';
        subtitleColor = cs.onSurfaceVariant;
      case _BatchItemStatus.stopped:
        subtitleText = '已停止，未加入任务';
        subtitleColor = cs.onSurfaceVariant;
    }

    final Widget leading = switch (item.status) {
      _BatchItemStatus.pending => Icon(
        Icons.schedule,
        size: 16,
        color: cs.onSurfaceVariant,
      ),
      _BatchItemStatus.fetching ||
      _BatchItemStatus.submitting => const SizedBox(
        width: 14,
        height: 14,
        child: CircularProgressIndicator(strokeWidth: 2),
      ),
      _BatchItemStatus.submitted => Icon(
        Icons.check_circle_outline,
        size: 16,
        color: cs.primary,
      ),
      _BatchItemStatus.needsChapters => Icon(
        Icons.format_list_bulleted,
        size: 16,
        color: cs.tertiary,
      ),
      _BatchItemStatus.failed => Icon(
        Icons.error_outline,
        size: 16,
        color: cs.error,
      ),
      _BatchItemStatus.skipped => Icon(
        Icons.skip_next,
        size: 16,
        color: cs.onSurfaceVariant,
      ),
      _BatchItemStatus.stopped => Icon(
        Icons.pause_circle_outline,
        size: 16,
        color: cs.onSurfaceVariant,
      ),
    };

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Padding(
                padding: const EdgeInsets.only(top: 2, right: 8),
                child: leading,
              ),
              Expanded(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      titleText,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodyMedium?.copyWith(height: 1.3),
                    ),
                    const SizedBox(height: 2),
                    Text(
                      subtitleText,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: subtitleColor,
                        height: 1.35,
                      ),
                    ),
                  ],
                ),
              ),
            ],
          ),
          if (!run.running) ...[
            if (item.status == _BatchItemStatus.needsChapters &&
                item.hasMultiChapters) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  FilledButton.tonal(
                    onPressed: () => _selectChaptersForEntry(run, item),
                    child: const Text('选章节'),
                  ),
                  OutlinedButton(
                    onPressed: () => _openBatchEntryDetails(item),
                    child: Text(isCurrentDetails ? '当前详情' : '进详情'),
                  ),
                ],
              ),
            ] else if (item.status == _BatchItemStatus.submitted &&
                item.hasRemainingChapters) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  OutlinedButton(
                    onPressed: () => _selectChaptersForEntry(run, item),
                    child: const Text('补选章节'),
                  ),
                  TextButton(
                    onPressed: () => _openBatchEntryDetails(item),
                    child: Text(isCurrentDetails ? '当前详情' : '进详情'),
                  ),
                ],
              ),
            ] else if (item.canRetry) ...[
              const SizedBox(height: 6),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  OutlinedButton(
                    onPressed: () => _executeBatchIndices(run, [index]),
                    child: Text(
                      item.status == _BatchItemStatus.stopped ||
                              item.status == _BatchItemStatus.pending
                          ? '继续'
                          : '重试',
                    ),
                  ),
                  TextButton(
                    onPressed: () => _openBatchEntryDetails(item),
                    child: Text(isCurrentDetails ? '当前详情' : '进详情'),
                  ),
                ],
              ),
            ],
          ],
        ],
      ),
    );
  }
}

class _BatchChapterPickerDialog extends StatefulWidget {
  const _BatchChapterPickerDialog({
    required this.title,
    required this.details,
    required this.alreadySubmitted,
    required this.optionsLabel,
    required this.allowSkip,
    this.lineNumber,
    this.queuePosition,
  });

  final String title;
  final VeneraDetails details;
  final Set<int> alreadySubmitted;
  final String optionsLabel;
  final bool allowSkip;
  final int? lineNumber;
  final String? queuePosition;

  @override
  State<_BatchChapterPickerDialog> createState() =>
      _BatchChapterPickerDialogState();
}

class _BatchChapterPickerDialogState extends State<_BatchChapterPickerDialog> {
  Set<int> _selected = <int>{};
  bool _mergeChapters = false;

  void _toggleChapter(int idx) {
    setState(() {
      if (_selected.contains(idx)) {
        _selected.remove(idx);
      } else {
        _selected.add(idx);
      }
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final chapters = widget.details.chapters;
    final submitted = widget.alreadySubmitted;
    final remainingCount = chapters.length - submitted.length;
    final allRemainingSelected =
        remainingCount > 0 && _selected.length == remainingCount;
    final hasPartialSelection = _selected.isNotEmpty && !allRemainingSelected;
    final headerMeta = <String>[
      if (widget.queuePosition != null) widget.queuePosition!,
      if (widget.lineNumber != null) '第 ${widget.lineNumber} 行',
    ];

    return Dialog(
      insetPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 580),
        child: Padding(
          padding: const EdgeInsets.all(16),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Expanded(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        if (headerMeta.isNotEmpty) ...[
                          Text(
                            headerMeta.join(' · '),
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: cs.primary,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          const SizedBox(height: 2),
                        ],
                        Text(
                          widget.title,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.titleMedium,
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: () => Navigator.of(context).pop(
                      const _ChapterDialogResult(_ChapterDialogAction.cancel),
                    ),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 4),
              Text(
                '按批次固定设置入队：${widget.optionsLabel}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              Wrap(
                spacing: 4,
                runSpacing: 2,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    submitted.isEmpty
                        ? '共 ${chapters.length} 章 · 已选 ${_selected.length}'
                        : '共 ${chapters.length} 章 · 已选 ${_selected.length} · 已入队 ${submitted.length}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  if (remainingCount > 0)
                    TextButton(
                      onPressed: () => setState(() {
                        if (allRemainingSelected) {
                          _selected = <int>{};
                        } else {
                          _selected = {
                            for (var i = 0; i < chapters.length; i++)
                              if (!submitted.contains(i)) i,
                          };
                        }
                      }),
                      child: Text(allRemainingSelected ? '取消全选' : '全选'),
                    ),
                  if (hasPartialSelection) ...[
                    TextButton(
                      onPressed: () => setState(() {
                        _selected = {
                          for (var i = 0; i < chapters.length; i++)
                            if (!submitted.contains(i) &&
                                !_selected.contains(i))
                              i,
                        };
                      }),
                      child: const Text('反选'),
                    ),
                    TextButton(
                      onPressed: () => setState(() => _selected = <int>{}),
                      child: const Text('清空'),
                    ),
                  ],
                ],
              ),
              const SizedBox(height: 6),
              Flexible(
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: cs.surfaceContainerLow,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: cs.outlineVariant),
                  ),
                  child: ClipRRect(
                    borderRadius: BorderRadius.circular(8),
                    child: ListView.separated(
                      shrinkWrap: true,
                      itemCount: chapters.length,
                      separatorBuilder: (_, _) => const Divider(height: 1),
                      itemBuilder: (_, idx) {
                        final ch = chapters[idx];
                        final done = submitted.contains(idx);
                        final checked = done || _selected.contains(idx);
                        final title = ch.title.trim().isEmpty
                            ? ch.id
                            : ch.title.trim();
                        return InkWell(
                          onTap: done ? null : () => _toggleChapter(idx),
                          child: ConstrainedBox(
                            constraints: const BoxConstraints(minHeight: 48),
                            child: Padding(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 4,
                                vertical: 2,
                              ),
                              child: Row(
                                children: [
                                  Checkbox(
                                    value: checked,
                                    semanticLabel: done
                                        ? '$title，已入队'
                                        : checked
                                        ? '取消勾选 $title'
                                        : '勾选 $title',
                                    onChanged: done
                                        ? null
                                        : (_) => _toggleChapter(idx),
                                  ),
                                  const SizedBox(width: 4),
                                  Expanded(
                                    child: Text(
                                      title,
                                      maxLines: 2,
                                      overflow: TextOverflow.ellipsis,
                                      style: theme.textTheme.bodyMedium
                                          ?.copyWith(
                                            color: done
                                                ? cs.onSurfaceVariant
                                                : null,
                                          ),
                                    ),
                                  ),
                                  if (done) ...[
                                    const SizedBox(width: 6),
                                    Container(
                                      padding: const EdgeInsets.symmetric(
                                        horizontal: 6,
                                        vertical: 2,
                                      ),
                                      decoration: BoxDecoration(
                                        color: cs.primaryContainer,
                                        borderRadius: BorderRadius.circular(
                                          999,
                                        ),
                                      ),
                                      child: Text(
                                        '已入队',
                                        style: theme.textTheme.labelSmall
                                            ?.copyWith(
                                              color: cs.onPrimaryContainer,
                                            ),
                                      ),
                                    ),
                                  ],
                                  const SizedBox(width: 8),
                                ],
                              ),
                            ),
                          ),
                        );
                      },
                    ),
                  ),
                ),
              ),
              if (_selected.length > 1) ...[
                const SizedBox(height: 12),
                _ChapterExportPicker(
                  merged: _mergeChapters,
                  onChanged: (value) => setState(() => _mergeChapters = value),
                ),
              ],
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 4,
                alignment: WrapAlignment.end,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  TextButton(
                    onPressed: () => Navigator.of(context).pop(
                      const _ChapterDialogResult(
                        _ChapterDialogAction.openDetails,
                      ),
                    ),
                    child: const Text('进详情查看'),
                  ),
                  if (widget.allowSkip)
                    TextButton(
                      onPressed: () => Navigator.of(context).pop(
                        const _ChapterDialogResult(_ChapterDialogAction.skip),
                      ),
                      child: const Text('跳过此本'),
                    ),
                  OutlinedButton(
                    onPressed: () => Navigator.of(context).pop(
                      const _ChapterDialogResult(_ChapterDialogAction.cancel),
                    ),
                    child: const Text('取消'),
                  ),
                  FilledButton(
                    onPressed: _selected.isEmpty
                        ? null
                        : () {
                            final sorted = _selected.toList()..sort();
                            Navigator.of(context).pop(
                              _ChapterDialogResult(
                                _ChapterDialogAction.submit,
                                sorted,
                                _mergeChapters && sorted.length > 1,
                              ),
                            );
                          },
                    child: Text(
                      _mergeChapters && _selected.length > 1
                          ? '加入合并任务'
                          : '加入任务 (${_selected.length})',
                    ),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}
