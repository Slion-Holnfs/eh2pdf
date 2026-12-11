import 'dart:async';

import 'package:eh2pdf_core/eh2pdf_core.dart' show Diagnostics;
import 'package:material_ui/material_ui.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';

import '../services/venera_library.dart';

final Map<String, List<VeneraSource>> _memoryCache = {};

class WorkspaceChoice {
  const WorkspaceChoice(this.source);
  const WorkspaceChoice.source(this.source);

  final VeneraSource source;

  String get name =>
      source.name.trim().isNotEmpty ? source.name.trim() : source.key;

  String get _id => 'venera:${source.key}\u0000${source.identityUrl}';

  @override
  bool operator ==(Object other) =>
      other is WorkspaceChoice && _id == other._id;

  @override
  int get hashCode => _id.hashCode;
}

Future<WorkspaceChoice?> pickWorkspaceSource(BuildContext context) {
  final narrow = MediaQuery.sizeOf(context).width < 600;
  if (narrow) {
    return Navigator.of(context).push<WorkspaceChoice>(
      MaterialPageRoute<WorkspaceChoice>(
        fullscreenDialog: true,
        builder: (_) => const _WorkspacePicker(fullScreen: true),
      ),
    );
  }
  return showDialog<WorkspaceChoice>(
    context: context,
    builder: (_) => const _WorkspacePicker(fullScreen: false),
  );
}

class _RepoState {
  _RepoState({
    required this.rawUrl,
    required this.key,
    this.sources = const [],
    this.fromCache = false,
    this.loaded = false,
    this.error,
    this.token = 0,
  }) : label = _repoLabel(key);

  final String rawUrl;
  final String key;
  final String label;
  List<VeneraSource> sources;
  bool fromCache;
  bool loaded;
  bool loading = false;
  String? error;
  int token;
}

class _SourceEntry {
  const _SourceEntry({
    required this.choice,
    required this.repoKey,
    required this.repoLabel,
    this.fromCache = false,
  });

  final WorkspaceChoice choice;
  final String repoKey;
  final String repoLabel;
  final bool fromCache;

  String get id => choice._id;
}

sealed class _SourceListRow {
  const _SourceListRow();
}

final class _GroupHeaderRow extends _SourceListRow {
  const _GroupHeaderRow({
    required this.repoKey,
    required this.label,
    required this.count,
    required this.isFirst,
  });

  final String repoKey;
  final String label;
  final int count;
  final bool isFirst;
}

final class _SourceItemRow extends _SourceListRow {
  const _SourceItemRow({required this.entry, required this.duplicatedKey});

  final _SourceEntry entry;
  final bool duplicatedKey;
}

class _WorkspacePicker extends StatefulWidget {
  const _WorkspacePicker({required this.fullScreen});

  final bool fullScreen;

  @override
  State<_WorkspacePicker> createState() => _WorkspacePickerState();
}

class _WorkspacePickerState extends State<_WorkspacePicker> {
  final _searchController = TextEditingController();
  final _urlController = TextEditingController();
  final _sourceScrollController = ScrollController();
  final _pickerFocusNode = FocusNode(debugLabel: 'workspace_picker');
  final _searchFocusNode = FocusNode(debugLabel: 'workspace_picker_search');
  final _urlFocusNode = FocusNode(debugLabel: 'workspace_picker_repo_url');
  final _tileKeys = <String, GlobalKey>{};
  final _repos = <_RepoState>[];
  final _repoStates = <String, _RepoState>{};

  Future<void> _persistChain = Future<void>.value();
  WorkspaceChoice? _selected;
  DateTime? _lastTapTime;
  String? _repoFilter;
  String _query = '';
  bool _loadingRepos = true;
  String? _reposError;
  bool _managingRepos = false;
  bool _verifying = false;
  String? _verifyError;
  String? _failedRawUrl;
  String? _persistError;
  bool _isWideLayout = false;
  int _initSeq = 0;
  int _requestSeq = 0;
  int _verifySeq = 0;
  int _scrollSeq = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_initRepositories());
  }

  @override
  void dispose() {
    _searchController.dispose();
    _urlController.dispose();
    _sourceScrollController.dispose();
    _pickerFocusNode.dispose();
    _searchFocusNode.dispose();
    _urlFocusNode.dispose();
    super.dispose();
  }

  Future<void> _initRepositories() async {
    final token = ++_initSeq;
    setState(() {
      _loadingRepos = true;
      _reposError = null;
    });
    try {
      final saved = await VeneraLibrary.instance.repositories();
      if (!mounted || token != _initSeq) return;
      final seen = <String>{};
      final states = <_RepoState>[];
      for (final raw in saved) {
        final trimmed = raw.trim();
        if (trimmed.isEmpty) continue;
        final key = _repoKey(trimmed);
        if (!seen.add(key)) continue;
        var cached = _memoryCache[key];
        if (cached == null) {
          final disk = VeneraLibrary.instance.cachedCatalog(trimmed);
          if (disk.isNotEmpty) {
            cached = List<VeneraSource>.of(disk);
            _memoryCache[key] = cached;
          }
        }
        states.add(
          _RepoState(
            rawUrl: trimmed,
            key: key,
            sources: cached ?? const [],
            fromCache: cached != null && cached.isNotEmpty,
            loaded: cached != null,
          ),
        );
      }
      _memoryCache.removeWhere((k, _) => !seen.contains(k));
      setState(() {
        _loadingRepos = false;
        _reposError = null;
        _repos
          ..clear()
          ..addAll(states);
        _repoStates
          ..clear()
          ..addEntries(states.map((s) => MapEntry(s.key, s)));
        if (_repos.length <= 1 ||
            (_repoFilter != null && !_repoStates.containsKey(_repoFilter))) {
          _repoFilter = null;
        }
        _pruneTileKeys();
        _syncSelection();
      });
      for (final state in states) {
        unawaited(_loadRepo(state.key));
      }
    } catch (e) {
      if (!mounted || token != _initSeq) return;
      setState(() {
        _loadingRepos = false;
        _reposError = _formatError(e);
      });
    }
  }

  Future<void> _loadRepo(String key) async {
    final state = _repoStates[key];
    if (state == null) return;
    final token = ++_requestSeq;
    setState(() {
      state.token = token;
      state.loading = true;
      state.error = null;
      state.fromCache = state.sources.isNotEmpty;
    });
    try {
      final sources = await VeneraLibrary.instance.catalog(state.rawUrl);
      if (!mounted ||
          !identical(_repoStates[key], state) ||
          state.token != token) {
        return;
      }
      final list = List<VeneraSource>.unmodifiable(sources);
      _memoryCache[key] = list;
      setState(() {
        state.loading = false;
        state.loaded = true;
        state.fromCache = false;
        state.error = null;
        state.sources = list;
        _pruneTileKeys();
        _syncSelection();
      });
    } catch (e) {
      if (!mounted ||
          !identical(_repoStates[key], state) ||
          state.token != token) {
        return;
      }
      setState(() {
        state.loading = false;
        state.error = _formatError(e);
        state.fromCache = state.sources.isNotEmpty;
      });
    }
  }

  void _refreshAll() {
    for (final repo in List<_RepoState>.of(_repos)) {
      unawaited(_loadRepo(repo.key));
    }
  }

  void _retryFailed() {
    for (final repo in List<_RepoState>.of(_repos)) {
      if (repo.error != null) unawaited(_loadRepo(repo.key));
    }
  }

  Future<void> _persistRepos() {
    final snapshot = _repos.map((r) => r.rawUrl).where((u) {
      try {
        repositoryIndex(u);
        return true;
      } on FormatException {
        return false;
      }
    }).toList();
    return _persistChain = _persistChain.then((_) async {
      try {
        await VeneraLibrary.instance.setRepositories(snapshot);
        if (mounted && _persistError != null) {
          setState(() => _persistError = null);
        }
      } catch (e, stackTrace) {
        Diagnostics.handled('workspace', '保存仓库列表', e, stackTrace);
        if (mounted) {
          setState(() => _persistError = '保存仓库列表失败：${_formatError(e)}');
        }
      }
    });
  }

  ({String? normalized, String? error}) _inspectUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return (normalized: null, error: null);
    try {
      final normalized = repositoryIndex(trimmed).toString();
      if (_repoStates.containsKey(normalized)) {
        return (normalized: normalized, error: '该仓库已在列表中');
      }
      return (normalized: normalized, error: null);
    } on FormatException catch (e) {
      return (
        normalized: null,
        error: e.message.isNotEmpty ? e.message : '链接格式无效，需要 HTTP 或 HTTPS 地址',
      );
    }
  }

  Future<void> _verifyAndAddRepo() async {
    if (_loadingRepos || _verifying) return;
    final raw = _urlController.text.trim();
    if (raw.isEmpty) {
      setState(() => _verifyError = '请输入仓库链接');
      return;
    }
    final check = _inspectUrl(raw);
    if (check.error != null || check.normalized == null) {
      setState(() {
        _verifyError = check.error ?? '链接格式无效';
        _failedRawUrl = null;
      });
      return;
    }
    final key = check.normalized!;
    final token = ++_verifySeq;
    setState(() {
      _verifying = true;
      _verifyError = null;
      _failedRawUrl = null;
    });
    try {
      final sources = await VeneraLibrary.instance.catalog(raw);
      if (!mounted || token != _verifySeq) return;
      if (_repoStates.containsKey(key)) {
        setState(() {
          _verifying = false;
          _verifyError = '该仓库已在列表中';
        });
        return;
      }
      final list = List<VeneraSource>.unmodifiable(sources);
      _memoryCache[key] = list;
      final state = _RepoState(
        rawUrl: raw,
        key: key,
        sources: list,
        loaded: true,
        token: ++_requestSeq,
      );
      setState(() {
        _reposError = null;
        _verifying = false;
        _verifyError = null;
        _failedRawUrl = null;
        _repos.add(state);
        _repoStates[key] = state;
        _urlController.clear();
        _pruneTileKeys();
        _syncSelection();
      });
      unawaited(_persistRepos());
    } catch (e) {
      if (!mounted || token != _verifySeq) return;
      setState(() {
        _verifying = false;
        _verifyError = _formatError(e);
        _failedRawUrl = raw;
      });
    }
  }

  void _forceAddFailedRepo() {
    final raw = _failedRawUrl?.trim();
    if (raw == null || raw.isEmpty) return;
    final check = _inspectUrl(raw);
    if (check.error != null || check.normalized == null) return;
    final key = check.normalized!;
    final state = _RepoState(
      rawUrl: raw,
      key: key,
      error: _verifyError,
      token: ++_requestSeq,
    );
    setState(() {
      _reposError = null;
      _repos.add(state);
      _repoStates[key] = state;
      _verifyError = null;
      _failedRawUrl = null;
      _urlController.clear();
    });
    unawaited(_persistRepos());
  }

  void _cancelVerify() {
    ++_verifySeq;
    setState(() {
      _verifying = false;
      _verifyError = null;
      _failedRawUrl = null;
    });
  }

  void _deleteRepo(String key) {
    final removed = _repoStates.remove(key);
    if (removed == null) return;
    _memoryCache.remove(key);
    setState(() {
      _repos.removeWhere((r) => r.key == key);
      if (_repoFilter == key || _repos.length <= 1) _repoFilter = null;
      _pruneTileKeys();
      _syncSelection();
    });
    unawaited(_persistRepos());
  }

  void _pruneTileKeys() {
    final activeIds = <String>{
      for (final repo in _repos)
        for (final source in repo.sources) WorkspaceChoice.source(source)._id,
    };
    _tileKeys.removeWhere((id, _) => !activeIds.contains(id));
  }

  void _syncSelection() {
    final selected = _selected;
    if (selected == null) return;
    for (final repo in _repos) {
      for (final s in repo.sources) {
        final candidate = WorkspaceChoice.source(s);
        if (candidate == selected) {
          _selected = candidate;
          return;
        }
      }
    }
    _selected = null;
  }

  GlobalKey _tileKeyFor(String id) => _tileKeys.putIfAbsent(id, GlobalKey.new);

  void _handleSourceTap(WorkspaceChoice choice, List<_SourceListRow> rows) {
    final now = DateTime.now();
    if (_selected == choice &&
        _lastTapTime != null &&
        now.difference(_lastTapTime!) <= const Duration(milliseconds: 350)) {
      Navigator.of(context).pop(choice);
      return;
    }
    _lastTapTime = now;
    final rowIndex = rows.indexWhere(
      (r) => r is _SourceItemRow && r.entry.choice == choice,
    );
    setState(() => _selected = choice);
    _scheduleScrollIntoView(choice, rowIndex: rowIndex, totalRows: rows.length);
  }

  void _selectAndReveal(
    WorkspaceChoice choice,
    List<_SourceListRow> rows, {
    bool keepSearchFocus = false,
  }) {
    final rowIndex = rows.indexWhere(
      (r) => r is _SourceItemRow && r.entry.choice == choice,
    );
    setState(() => _selected = choice);
    if (!keepSearchFocus && !_searchFocusNode.hasFocus) {
      _pickerFocusNode.requestFocus();
    }
    _scheduleScrollIntoView(choice, rowIndex: rowIndex, totalRows: rows.length);
  }

  void _scheduleScrollIntoView(
    WorkspaceChoice choice, {
    int? rowIndex,
    int? totalRows,
  }) {
    final seq = ++_scrollSeq;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || seq != _scrollSeq || _selected != choice) return;
      if (_revealBuiltTile(choice._id)) return;
      if (rowIndex == null ||
          rowIndex < 0 ||
          !_sourceScrollController.hasClients) {
        return;
      }
      final position = _sourceScrollController.position;
      if (!position.hasViewportDimension) return;
      final estimated = totalRows != null && totalRows > 1
          ? (rowIndex / (totalRows - 1)) * position.maxScrollExtent
          : rowIndex * 66.0;
      final clamped = estimated.clamp(
        position.minScrollExtent,
        position.maxScrollExtent,
      );
      _sourceScrollController.jumpTo(clamped);
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || seq != _scrollSeq || _selected != choice) return;
        _revealBuiltTile(choice._id);
      });
    });
  }

  bool _revealBuiltTile(String id) {
    if (!_sourceScrollController.hasClients) return false;
    final tileContext = _tileKeys[id]?.currentContext;
    if (tileContext == null) return false;
    final renderObject = tileContext.findRenderObject();
    if (renderObject is! RenderBox || !renderObject.attached) return false;
    final viewport = RenderAbstractViewport.maybeOf(renderObject);
    if (viewport == null) return false;

    final position = _sourceScrollController.position;
    final currentOffset = position.pixels;
    final revealTop = viewport.getOffsetToReveal(renderObject, 0.0).offset;
    final revealBottom = viewport.getOffsetToReveal(renderObject, 1.0).offset;
    final edgePadding = revealTop - revealBottom >= 16.0 ? 8.0 : 0.0;

    double? target;
    if (revealBottom > revealTop) {
      target = revealTop;
    } else if (currentOffset > revealTop - edgePadding) {
      target = revealTop - edgePadding;
    } else if (currentOffset < revealBottom + edgePadding) {
      target = revealBottom + edgePadding;
    }
    if (target == null) return true;

    final clamped = target.clamp(
      position.minScrollExtent,
      position.maxScrollExtent,
    );
    if ((clamped - currentOffset).abs() < 0.5) return true;

    if (MediaQuery.disableAnimationsOf(context)) {
      _sourceScrollController.jumpTo(clamped);
    } else {
      unawaited(
        _sourceScrollController.animateTo(
          clamped,
          duration: const Duration(milliseconds: 160),
          curve: Curves.easeOutCubic,
        ),
      );
    }
    return true;
  }

  void _confirmSearchSubmit() {
    final unified = _unifiedEntries();
    final active = _activeEntries(unified);
    final visible = _filterEntries(active);
    if (visible.isEmpty) return;
    final selected = _selected;
    if (selected != null && visible.any((e) => e.choice == selected)) {
      Navigator.of(context).pop(selected);
      return;
    }
    if (visible.length == 1) {
      Navigator.of(context).pop(visible.first.choice);
      return;
    }
    final rows = _buildSourceRows(active, visible);
    _selectAndReveal(visible.first.choice, rows, keepSearchFocus: true);
  }

  KeyEventResult _handleKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent && event is! KeyRepeatEvent) {
      return KeyEventResult.ignored;
    }
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape) {
      if (event is KeyDownEvent && !_isWideLayout && _managingRepos) {
        setState(() => _managingRepos = false);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if ((!_isWideLayout && _managingRepos) || _urlFocusNode.hasFocus) {
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.arrowDown ||
        key == LogicalKeyboardKey.arrowUp) {
      final unified = _unifiedEntries();
      final active = _activeEntries(unified);
      final visible = _filterEntries(active);
      if (visible.isEmpty) return KeyEventResult.ignored;
      final currentIndex = _selected == null
          ? -1
          : visible.indexWhere((e) => e.choice == _selected);
      final int nextIndex;
      if (key == LogicalKeyboardKey.arrowDown) {
        nextIndex = currentIndex < 0
            ? 0
            : (currentIndex + 1).clamp(0, visible.length - 1);
      } else {
        nextIndex = currentIndex < 0
            ? visible.length - 1
            : (currentIndex - 1).clamp(0, visible.length - 1);
      }
      final rows = _buildSourceRows(active, visible);
      _selectAndReveal(
        visible[nextIndex].choice,
        rows,
        keepSearchFocus: _searchFocusNode.hasFocus,
      );
      return KeyEventResult.handled;
    }
    if (!_searchFocusNode.hasFocus &&
        (key == LogicalKeyboardKey.home || key == LogicalKeyboardKey.end)) {
      final unified = _unifiedEntries();
      final active = _activeEntries(unified);
      final visible = _filterEntries(active);
      if (visible.isEmpty) return KeyEventResult.ignored;
      final targetIndex = key == LogicalKeyboardKey.home
          ? 0
          : visible.length - 1;
      final rows = _buildSourceRows(active, visible);
      _selectAndReveal(visible[targetIndex].choice, rows);
      return KeyEventResult.handled;
    }
    if (event is KeyDownEvent &&
        (key == LogicalKeyboardKey.enter ||
            key == LogicalKeyboardKey.numpadEnter) &&
        FocusManager.instance.primaryFocus == _pickerFocusNode &&
        _selected != null) {
      Navigator.of(context).pop(_selected);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  List<_SourceEntry> _entriesFromRepos(Iterable<_RepoState> repos) {
    final entries = <_SourceEntry>[];
    final seen = <String>{};
    for (final repo in repos) {
      for (final s in repo.sources) {
        final choice = WorkspaceChoice.source(s);
        if (seen.add(choice._id)) {
          entries.add(
            _SourceEntry(
              choice: choice,
              repoKey: repo.key,
              repoLabel: repo.label,
              fromCache: repo.fromCache,
            ),
          );
        }
      }
    }
    return entries;
  }

  List<_SourceEntry> _unifiedEntries() => _entriesFromRepos(_repos);

  List<_SourceEntry> _activeEntries(List<_SourceEntry> unified) {
    final filter = _repoFilter;
    if (filter == null) return unified;
    final repo = _repoStates[filter];
    return repo == null ? const [] : _entriesFromRepos([repo]);
  }

  List<String> _queryTerms() => _query
      .trim()
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((t) => t.isNotEmpty)
      .toList();

  List<_SourceEntry> _filterEntries(List<_SourceEntry> entries) {
    final terms = _queryTerms();
    if (terms.isEmpty) return entries;
    return entries.where((e) => _matchesQuery(e, terms)).toList();
  }

  bool _matchesQuery(_SourceEntry entry, List<String> terms) {
    if (terms.isEmpty) return true;
    final source = entry.choice.source;
    final aliases = _searchAliases(source);
    final identityHint = _scriptHint(source.identityUrl);
    final scriptHint = source.scriptUrl == source.identityUrl
        ? ''
        : _scriptHint(source.scriptUrl);
    final haystack =
        '${source.name} ${source.key} ${source.version} ${entry.repoLabel} $identityHint $scriptHint $aliases'
            .toLowerCase();
    return terms.every(haystack.contains);
  }

  List<_SourceListRow> _buildSourceRows(
    List<_SourceEntry> active,
    List<_SourceEntry> visible,
  ) {
    final keyCounts = <String, int>{};
    for (final e in active) {
      final k = e.choice.source.key;
      keyCounts[k] = (keyCounts[k] ?? 0) + 1;
    }
    final distinctRepos = <String>{for (final e in visible) e.repoKey};
    final showGroupHeaders = _repoFilter == null && distinctRepos.length > 1;
    if (!showGroupHeaders) {
      return [
        for (final entry in visible)
          _SourceItemRow(
            entry: entry,
            duplicatedKey: (keyCounts[entry.choice.source.key] ?? 0) > 1,
          ),
      ];
    }

    final rows = <_SourceListRow>[];
    var i = 0;
    while (i < visible.length) {
      final repoKey = visible[i].repoKey;
      final repoLabel = visible[i].repoLabel;
      var end = i + 1;
      while (end < visible.length && visible[end].repoKey == repoKey) {
        end++;
      }
      rows.add(
        _GroupHeaderRow(
          repoKey: repoKey,
          label: repoLabel,
          count: end - i,
          isFirst: rows.isEmpty,
        ),
      );
      for (var j = i; j < end; j++) {
        final entry = visible[j];
        rows.add(
          _SourceItemRow(
            entry: entry,
            duplicatedKey: (keyCounts[entry.choice.source.key] ?? 0) > 1,
          ),
        );
      }
      i = end;
    }
    return rows;
  }

  @override
  Widget build(BuildContext context) {
    final content = LayoutBuilder(
      builder: (context, constraints) {
        final isWide = constraints.maxWidth >= 720;
        _isWideLayout = isWide;
        return PopScope(
          canPop: isWide || !_managingRepos,
          onPopInvokedWithResult: (didPop, _) {
            if (!didPop && !isWide && _managingRepos) {
              setState(() => _managingRepos = false);
            }
          },
          child: Focus(
            focusNode: _pickerFocusNode,
            autofocus: true,
            onKeyEvent: _handleKeyEvent,
            child: _buildLayout(context, isWide, constraints.maxWidth),
          ),
        );
      },
    );
    if (widget.fullScreen) {
      return Scaffold(body: SafeArea(child: content));
    }
    final narrow = MediaQuery.sizeOf(context).width < 600;
    return Dialog(
      clipBehavior: Clip.antiAlias,
      shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
      insetPadding: narrow ? const EdgeInsets.all(8) : const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 880, maxHeight: 680),
        child: Material(
          color: Theme.of(context).colorScheme.surface,
          child: content,
        ),
      ),
    );
  }

  Widget _buildLayout(BuildContext context, bool isWide, double maxWidth) {
    final cs = Theme.of(context).colorScheme;
    final unified = _unifiedEntries();
    final active = _activeEntries(unified);
    final visible = _filterEntries(active);
    final loadingCount = _repos.where((r) => r.loading).length;
    final failedRepos = _repos.where((r) => r.error != null).toList();
    final showRepoOnly = !isWide && _managingRepos;
    final filteredRepo = _repoFilter == null ? null : _repoStates[_repoFilter];
    final trimmedQuery = _query.trim();
    final allReposFailed =
        _repos.isNotEmpty && failedRepos.length == _repos.length;
    final allReposLoading = _repos.isNotEmpty && loadingCount == _repos.length;

    final emptyShowsFullError =
        !showRepoOnly &&
        ((_reposError != null && _repos.isEmpty) ||
            (visible.isEmpty &&
                trimmedQuery.isEmpty &&
                ((filteredRepo != null &&
                        filteredRepo.error != null &&
                        filteredRepo.sources.isEmpty) ||
                    (filteredRepo == null &&
                        loadingCount == 0 &&
                        allReposFailed))));
    final showBanner =
        !showRepoOnly &&
        !emptyShowsFullError &&
        _reposError == null &&
        failedRepos.isNotEmpty;
    final showBannerRetry =
        showBanner && (allReposFailed || !isWide || failedRepos.length > 1);
    final emptyStateCoversRefreshAll =
        !showRepoOnly &&
        visible.isEmpty &&
        !_loadingRepos &&
        _reposError == null &&
        _repos.isNotEmpty &&
        trimmedQuery.isEmpty &&
        filteredRepo == null &&
        loadingCount == 0;
    final sourcePaneCoversRefreshAll =
        emptyStateCoversRefreshAll || (showBannerRetry && allReposFailed);
    final showHeaderRefresh =
        !_loadingRepos &&
        _reposError == null &&
        _repos.isNotEmpty &&
        !sourcePaneCoversRefreshAll &&
        !(allReposLoading && !showRepoOnly && unified.isEmpty);
    final headerRefreshTooltip = _repos.length > 1
        ? (allReposFailed ? '重试全部仓库' : '刷新全部仓库')
        : (allReposFailed ? '重试仓库' : '刷新仓库');
    final showManageRepos = !isWide && !showRepoOnly && _repos.isNotEmpty;

    return Column(
      children: [
        _buildHeader(
          context,
          maxWidth: maxWidth,
          showRepoOnly: showRepoOnly,
          totalCount: unified.length,
          loadingCount: loadingCount,
          errorCount: failedRepos.length,
          showRefresh: showHeaderRefresh,
          refreshEnabled: !allReposLoading,
          refreshTooltip: headerRefreshTooltip,
          showManageRepos: showManageRepos,
        ),
        Expanded(
          child: isWide
              ? Padding(
                  padding: const EdgeInsets.fromLTRB(12, 2, 14, 10),
                  child: Row(
                    children: [
                      Expanded(
                        flex: 3,
                        child: _buildSourcePane(
                          context,
                          isWide: true,
                          unified: unified,
                          active: active,
                          visible: visible,
                          filteredRepo: filteredRepo,
                          loadingCount: loadingCount,
                          failedRepos: failedRepos,
                          allReposFailed: allReposFailed,
                          showBanner: showBanner,
                          showBannerRetry: showBannerRetry,
                        ),
                      ),
                      const SizedBox(width: 12),
                      Expanded(
                        flex: 2,
                        child: Container(
                          decoration: BoxDecoration(
                            color: cs.surfaceContainerLow,
                            borderRadius: BorderRadius.circular(16),
                          ),
                          clipBehavior: Clip.antiAlias,
                          child: _buildRepoPane(context, true),
                        ),
                      ),
                    ],
                  ),
                )
              : showRepoOnly
              ? _buildRepoPane(context, false)
              : _buildSourcePane(
                  context,
                  isWide: false,
                  unified: unified,
                  active: active,
                  visible: visible,
                  filteredRepo: filteredRepo,
                  loadingCount: loadingCount,
                  failedRepos: failedRepos,
                  allReposFailed: allReposFailed,
                  showBanner: showBanner,
                  showBannerRetry: showBannerRetry,
                ),
        ),
        if ((isWide || !showRepoOnly) && unified.isNotEmpty)
          _buildFooter(context),
      ],
    );
  }

  Widget _buildHeader(
    BuildContext context, {
    required double maxWidth,
    required bool showRepoOnly,
    required int totalCount,
    required int loadingCount,
    required int errorCount,
    required bool showRefresh,
    required bool refreshEnabled,
    required String refreshTooltip,
    required bool showManageRepos,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final textScale = MediaQuery.textScalerOf(context).scale(14) / 14;
    final useCompactRepoTrigger = maxWidth < 360 * textScale;
    final subtitle = _loadingRepos
        ? '正在读取仓库配置…'
        : _reposError != null
        ? '读取仓库配置失败'
        : showRepoOnly
        ? '已配置 ${_repos.length} 个图源仓库'
        : _repos.isEmpty
        ? '暂未配置图源仓库'
        : loadingCount > 0
        ? '共 $totalCount 个图源 · $loadingCount 个仓库加载中'
        : errorCount > 0
        ? '共 $totalCount 个图源 · $errorCount 个仓库异常'
        : '共 $totalCount 个图源';

    return Padding(
      padding: EdgeInsets.fromLTRB(showRepoOnly ? 4 : 16, 8, 4, 4),
      child: Row(
        children: [
          if (showRepoOnly)
            IconButton(
              icon: const Icon(Icons.arrow_back_rounded),
              tooltip: '返回图源列表',
              onPressed: () => setState(() => _managingRepos = false),
            ),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Semantics(
                  header: true,
                  child: Text(
                    showRepoOnly ? '管理图源仓库' : '选择图源',
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                Text(
                  subtitle,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ],
            ),
          ),
          if (showRefresh)
            IconButton(
              icon: const Icon(Icons.refresh_rounded),
              tooltip: refreshTooltip,
              onPressed: refreshEnabled ? _refreshAll : null,
            ),
          if (showManageRepos)
            useCompactRepoTrigger
                ? IconButton(
                    icon: ExcludeSemantics(
                      child: Badge.count(
                        count: _repos.length,
                        backgroundColor: errorCount > 0
                            ? cs.error
                            : cs.secondaryContainer,
                        textColor: errorCount > 0
                            ? cs.onError
                            : cs.onSecondaryContainer,
                        child: Icon(
                          errorCount > 0
                              ? Icons.error_outline_rounded
                              : Icons.dns_outlined,
                          color: errorCount > 0 ? cs.error : null,
                        ),
                      ),
                    ),
                    tooltip: errorCount > 0
                        ? '管理仓库（${_repos.length} 个，$errorCount 个异常）'
                        : '管理仓库（${_repos.length} 个）',
                    onPressed: () => setState(() => _managingRepos = true),
                  )
                : Tooltip(
                    message: errorCount > 0
                        ? '管理图源仓库（$errorCount 个异常）'
                        : '管理图源仓库',
                    child: TextButton.icon(
                      style: errorCount > 0
                          ? TextButton.styleFrom(foregroundColor: cs.error)
                          : null,
                      onPressed: () => setState(() => _managingRepos = true),
                      icon: Icon(
                        errorCount > 0
                            ? Icons.error_outline_rounded
                            : Icons.dns_outlined,
                      ),
                      label: Text('仓库 (${_repos.length})'),
                    ),
                  ),
          IconButton(
            icon: const Icon(Icons.close_rounded),
            tooltip: '关闭',
            onPressed: () => Navigator.of(context).pop(),
          ),
        ],
      ),
    );
  }

  Widget _buildSourcePane(
    BuildContext context, {
    required bool isWide,
    required List<_SourceEntry> unified,
    required List<_SourceEntry> active,
    required List<_SourceEntry> visible,
    required _RepoState? filteredRepo,
    required int loadingCount,
    required List<_RepoState> failedRepos,
    required bool allReposFailed,
    required bool showBanner,
    required bool showBannerRetry,
  }) {
    final cs = Theme.of(context).colorScheme;
    final rows = _buildSourceRows(active, visible);
    final horizontalPad = isWide ? 6.0 : 14.0;

    return Column(
      children: [
        Padding(
          padding: EdgeInsets.fromLTRB(horizontalPad, 4, horizontalPad, 6),
          child: TextField(
            controller: _searchController,
            focusNode: _searchFocusNode,
            textInputAction: TextInputAction.search,
            onChanged: (v) => setState(() => _query = v),
            onSubmitted: (_) => _confirmSearchSubmit(),
            decoration: InputDecoration(
              hintText: '搜索图源名称、标识、别名或仓库…',
              isDense: true,
              filled: true,
              fillColor: cs.surfaceContainerHigh,
              prefixIcon: const Icon(Icons.search_rounded),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.clear_rounded),
                      tooltip: '清除搜索',
                      onPressed: () {
                        _searchController.clear();
                        setState(() => _query = '');
                      },
                    ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(14),
                borderSide: BorderSide.none,
              ),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 10,
              ),
            ),
          ),
        ),
        if (_repos.length > 1)
          _buildRepoStrip(context, unified.length, horizontalPad),
        if (showBanner)
          _buildErrorBanner(
            context,
            failedRepos: failedRepos,
            showRetry: showBannerRetry,
            retryAll: allReposFailed,
            horizontalPad: horizontalPad,
          ),
        Expanded(
          child: visible.isEmpty
              ? _buildEmptySourceState(
                  context,
                  isWide: isWide,
                  filteredRepo: filteredRepo,
                  loadingCount: loadingCount,
                  failedRepos: failedRepos,
                  allReposFailed: allReposFailed,
                )
              : ListView.builder(
                  controller: _sourceScrollController,
                  keyboardDismissBehavior:
                      ScrollViewKeyboardDismissBehavior.onDrag,
                  padding: EdgeInsets.fromLTRB(
                    horizontalPad,
                    6,
                    horizontalPad,
                    12,
                  ),
                  itemCount: rows.length,
                  itemBuilder: (context, index) {
                    final row = rows[index];
                    return switch (row) {
                      _GroupHeaderRow() => _SourceGroupHeader(
                        key: ValueKey<String>('group:${row.repoKey}'),
                        label: row.label,
                        count: row.count,
                        isFirst: row.isFirst,
                      ),
                      _SourceItemRow() => Padding(
                        padding: const EdgeInsets.only(bottom: 6),
                        child: _SourceTile(
                          key: _tileKeyFor(row.entry.id),
                          entry: row.entry,
                          selected: _selected == row.entry.choice,
                          showScriptHint: row.duplicatedKey,
                          onTap: () => _handleSourceTap(row.entry.choice, rows),
                          onConfirmSelected: () =>
                              Navigator.of(context).pop(row.entry.choice),
                        ),
                      ),
                    };
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildRepoStrip(
    BuildContext context,
    int totalCount,
    double horizontalPad,
  ) {
    return Align(
      alignment: Alignment.centerLeft,
      child: SingleChildScrollView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.fromLTRB(horizontalPad, 2, horizontalPad, 6),
        child: Row(
          children: [
            _FilterPill(
              label: '全部 ($totalCount)',
              selected: _repoFilter == null,
              onTap: () => setState(() => _repoFilter = null),
            ),
            for (final repo in _repos) ...[
              const SizedBox(width: 6),
              _FilterPill(
                label: _repoPillLabel(repo),
                selected: _repoFilter == repo.key,
                loading: repo.loading,
                isError: repo.error != null,
                isCache: repo.fromCache,
                onTap: () => setState(() {
                  _repoFilter = _repoFilter == repo.key ? null : repo.key;
                }),
              ),
            ],
          ],
        ),
      ),
    );
  }

  String _repoPillLabel(_RepoState repo) {
    if (repo.loading) {
      return repo.sources.isNotEmpty
          ? '${repo.label} · ${repo.sources.length} 缓存'
          : '${repo.label} · 加载中';
    }
    if (repo.error != null) {
      return repo.sources.isNotEmpty
          ? '${repo.label} · 缓存/失败'
          : '${repo.label} · 失败';
    }
    if (repo.loaded && repo.sources.isEmpty) return '${repo.label} · 空';
    return '${repo.label} · ${repo.sources.length}';
  }

  Widget _buildErrorBanner(
    BuildContext context, {
    required List<_RepoState> failedRepos,
    required bool showRetry,
    required bool retryAll,
    required double horizontalPad,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final text = failedRepos.length == 1
        ? '${failedRepos.first.label} 加载失败：${failedRepos.first.error}'
        : '${failedRepos.length} 个仓库加载失败';
    final retryLabel = retryAll ? (_repos.length > 1 ? '重试全部' : '重试') : '重试失败';
    final retryTooltip = retryAll ? '重试加载全部仓库' : '仅重试加载失败的仓库';

    return Semantics(
      liveRegion: true,
      child: Container(
        margin: EdgeInsets.fromLTRB(horizontalPad, 2, horizontalPad, 6),
        padding: EdgeInsets.fromLTRB(12, 8, showRetry ? 8 : 12, 8),
        decoration: BoxDecoration(
          color: cs.errorContainer.withAlpha(180),
          borderRadius: BorderRadius.circular(12),
        ),
        child: Row(
          children: [
            ExcludeSemantics(
              child: Icon(
                Icons.warning_amber_rounded,
                size: 18,
                color: cs.error,
              ),
            ),
            const SizedBox(width: 8),
            Expanded(
              child: Text(
                text,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onErrorContainer,
                ),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            if (showRetry) ...[
              const SizedBox(width: 4),
              Tooltip(
                message: retryTooltip,
                child: TextButton(
                  onPressed: _retryFailed,
                  child: Text(retryLabel),
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildEmptySourceState(
    BuildContext context, {
    required bool isWide,
    required _RepoState? filteredRepo,
    required int loadingCount,
    required List<_RepoState> failedRepos,
    required bool allReposFailed,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final trimmedQuery = _query.trim();

    Widget child;
    if (_loadingRepos) {
      child = const Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          SizedBox(
            width: 24,
            height: 24,
            child: CircularProgressIndicator(strokeWidth: 2.5),
          ),
          SizedBox(height: 12),
          Text('正在读取仓库配置…'),
        ],
      );
    } else if (_reposError != null && _repos.isEmpty) {
      child = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ExcludeSemantics(
            child: Icon(Icons.cloud_off_rounded, size: 32, color: cs.error),
          ),
          const SizedBox(height: 8),
          Text('读取仓库配置失败', style: theme.textTheme.titleSmall),
          const SizedBox(height: 4),
          Text(
            _reposError!,
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            alignment: WrapAlignment.center,
            children: [
              FilledButton.tonalIcon(
                onPressed: () => unawaited(_initRepositories()),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('重试'),
              ),
              if (!isWide)
                OutlinedButton.icon(
                  onPressed: () => setState(() => _managingRepos = true),
                  icon: const Icon(Icons.dns_outlined),
                  label: const Text('管理仓库'),
                ),
            ],
          ),
        ],
      );
    } else if (_repos.isEmpty) {
      child = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ExcludeSemantics(
            child: Icon(
              Icons.dns_outlined,
              size: 34,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 10),
          Text('暂无可用图源', style: theme.textTheme.titleSmall),
          const SizedBox(height: 4),
          Text(
            isWide ? '尚未配置图源仓库，可在右侧添加自定义仓库链接' : '尚未配置图源仓库，请先添加仓库以加载图源',
            textAlign: TextAlign.center,
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
          if (!isWide) ...[
            const SizedBox(height: 14),
            FilledButton.tonalIcon(
              onPressed: () => setState(() => _managingRepos = true),
              icon: const Icon(Icons.dns_outlined),
              label: const Text('管理图源仓库'),
            ),
          ],
        ],
      );
    } else if (filteredRepo != null && trimmedQuery.isEmpty) {
      if (filteredRepo.loading) {
        child = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            const SizedBox(height: 12),
            Text('正在加载 ${filteredRepo.label}…'),
          ],
        );
      } else if (filteredRepo.error != null) {
        child = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ExcludeSemantics(
              child: Icon(Icons.cloud_off_rounded, size: 32, color: cs.error),
            ),
            const SizedBox(height: 8),
            Text(
              '${filteredRepo.label} 加载失败',
              textAlign: TextAlign.center,
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 4),
            Text(
              filteredRepo.error!,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            if (isWide) ...[
              const SizedBox(height: 6),
              Text(
                '可在右侧重试该仓库，或在上方切换其他仓库',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ] else ...[
              const SizedBox(height: 12),
              FilledButton.tonalIcon(
                onPressed: () => unawaited(_loadRepo(filteredRepo.key)),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('重试该仓库'),
              ),
            ],
          ],
        );
      } else {
        child = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ExcludeSemantics(
              child: Icon(
                Icons.inbox_outlined,
                size: 32,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            Text('该仓库暂无可用图源', style: theme.textTheme.titleSmall),
            if (isWide) ...[
              const SizedBox(height: 4),
              Text(
                '可在右侧刷新或管理该仓库，或在上方切换其他仓库',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ] else ...[
              const SizedBox(height: 12),
              OutlinedButton.icon(
                onPressed: () => unawaited(_loadRepo(filteredRepo.key)),
                icon: const Icon(Icons.refresh_rounded),
                label: const Text('刷新该仓库'),
              ),
            ],
          ],
        );
      }
    } else if (trimmedQuery.isEmpty) {
      if (loadingCount > 0) {
        child = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const SizedBox(
              width: 24,
              height: 24,
              child: CircularProgressIndicator(strokeWidth: 2.5),
            ),
            const SizedBox(height: 12),
            const Text('正在加载图源列表…'),
            const SizedBox(height: 4),
            Text(
              '正在从 $loadingCount 个仓库获取图源',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
        );
      } else if (allReposFailed) {
        final detail = failedRepos.length == 1
            ? failedRepos.first.error!
            : '全部 ${_repos.length} 个仓库均加载失败';
        child = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ExcludeSemantics(
              child: Icon(Icons.cloud_off_rounded, size: 32, color: cs.error),
            ),
            const SizedBox(height: 8),
            Text('图源加载失败', style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            Text(
              detail,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              onPressed: _retryFailed,
              icon: const Icon(Icons.refresh_rounded),
              label: Text(_repos.length > 1 ? '重试全部' : '重试'),
            ),
          ],
        );
      } else {
        child = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            ExcludeSemantics(
              child: Icon(
                Icons.inbox_outlined,
                size: 32,
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 8),
            Text('暂无可用图源', style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            Text(
              isWide
                  ? '当前已配置的仓库中没有可用图源，可刷新或在右侧添加其他仓库'
                  : '当前已配置的仓库中没有可用图源，可刷新或在顶部管理仓库',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            OutlinedButton.icon(
              onPressed: _refreshAll,
              icon: const Icon(Icons.refresh_rounded),
              label: Text(_repos.length > 1 ? '刷新全部' : '刷新'),
            ),
          ],
        );
      }
    } else {
      child = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          ExcludeSemantics(
            child: Icon(
              Icons.search_off_rounded,
              size: 32,
              color: cs.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 8),
          Text('未找到匹配「$trimmedQuery」的图源', textAlign: TextAlign.center),
          if (loadingCount > 0) ...[
            const SizedBox(height: 4),
            Text(
              '仍有 $loadingCount 个仓库加载中…',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ] else if (filteredRepo != null) ...[
            const SizedBox(height: 4),
            Text(
              '当前仅在 ${filteredRepo.label} 中搜索',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 12),
          OutlinedButton(
            onPressed: () {
              _searchController.clear();
              setState(() {
                _query = '';
                _repoFilter = null;
              });
            },
            child: const Text('清除筛选'),
          ),
        ],
      );
    }

    return Center(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(24),
        child: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 320),
          child: child,
        ),
      ),
    );
  }

  Widget _buildRepoPane(BuildContext context, bool embedded) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final raw = _urlController.text.trim();
    final inspect = _inspectUrl(raw);
    final canSubmit =
        !_loadingRepos &&
        !_verifying &&
        raw.isNotEmpty &&
        inspect.error == null;

    final addForm = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Semantics(
          header: true,
          child: Text(
            embedded ? '图源仓库 (${_repos.length})' : '添加自定义仓库',
            style: theme.textTheme.titleSmall?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        const SizedBox(height: 8),
        TextField(
          controller: _urlController,
          focusNode: _urlFocusNode,
          keyboardType: TextInputType.url,
          textInputAction: TextInputAction.done,
          onSubmitted: (_) {
            if (canSubmit) unawaited(_verifyAndAddRepo());
          },
          onChanged: (_) {
            if (_verifying) ++_verifySeq;
            setState(() {
              _verifying = false;
              _verifyError = null;
              _failedRawUrl = null;
            });
          },
          decoration: InputDecoration(
            hintText: '输入 GitHub 仓库或 index.json 链接',
            isDense: true,
            filled: true,
            fillColor: cs.surface,
            suffixIcon: raw.isEmpty
                ? null
                : IconButton(
                    icon: const Icon(Icons.clear_rounded),
                    tooltip: '清空',
                    onPressed: () {
                      _urlController.clear();
                      _cancelVerify();
                    },
                  ),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: cs.outlineVariant.withAlpha(80)),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: cs.outlineVariant.withAlpha(80)),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(12),
              borderSide: BorderSide(color: cs.primary, width: 1.5),
            ),
            contentPadding: const EdgeInsets.symmetric(
              horizontal: 12,
              vertical: 10,
            ),
          ),
        ),
        if (inspect.error != null) ...[
          const SizedBox(height: 6),
          Semantics(
            liveRegion: true,
            child: Text(
              inspect.error!,
              style: theme.textTheme.bodySmall?.copyWith(color: cs.error),
            ),
          ),
        ] else if (inspect.normalized != null && inspect.normalized != raw) ...[
          const SizedBox(height: 6),
          Text(
            '解析为：${inspect.normalized}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ],
        if (_verifyError != null) ...[
          const SizedBox(height: 8),
          Semantics(
            liveRegion: true,
            child: Container(
              padding: EdgeInsets.fromLTRB(
                12,
                8,
                12,
                _failedRawUrl != null ? 4 : 8,
              ),
              decoration: BoxDecoration(
                color: cs.errorContainer.withAlpha(180),
                borderRadius: BorderRadius.circular(12),
              ),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Text(
                    '验证失败：$_verifyError',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onErrorContainer,
                    ),
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                  ),
                  if (_failedRawUrl != null)
                    Align(
                      alignment: AlignmentDirectional.centerEnd,
                      child: TextButton(
                        onPressed: _forceAddFailedRepo,
                        child: const Text('仍要添加'),
                      ),
                    ),
                ],
              ),
            ),
          ),
        ],
        if (_persistError != null) ...[
          const SizedBox(height: 6),
          Semantics(
            liveRegion: true,
            child: Text(
              _persistError!,
              style: theme.textTheme.bodySmall?.copyWith(color: cs.error),
            ),
          ),
        ],
        const SizedBox(height: 8),
        Row(
          children: [
            Expanded(
              child: FilledButton.tonal(
                onPressed: canSubmit
                    ? () => unawaited(_verifyAndAddRepo())
                    : null,
                child: _verifying
                    ? const Row(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                          SizedBox(width: 8),
                          Flexible(
                            child: Text(
                              '验证中…',
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                            ),
                          ),
                        ],
                      )
                    : const Text('验证并添加'),
              ),
            ),
            if (_verifying) ...[
              const SizedBox(width: 8),
              OutlinedButton(
                onPressed: _cancelVerify,
                child: const Text('取消验证'),
              ),
            ],
          ],
        ),
      ],
    );

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (embedded)
          Padding(
            padding: const EdgeInsets.fromLTRB(14, 14, 14, 8),
            child: addForm,
          )
        else
          Container(
            margin: const EdgeInsets.fromLTRB(14, 4, 14, 8),
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: cs.surfaceContainerLow,
              borderRadius: BorderRadius.circular(16),
            ),
            child: addForm,
          ),
        if (_repos.isNotEmpty)
          Padding(
            padding: EdgeInsets.fromLTRB(
              embedded ? 14 : 18,
              6,
              embedded ? 14 : 18,
              4,
            ),
            child: Semantics(
              header: true,
              child: Text(
                embedded ? '已配置仓库' : '已配置仓库 (${_repos.length})',
                style: theme.textTheme.labelSmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
          ),
        Expanded(
          child: _buildRepoList(
            context,
            embedded: embedded,
            cardColor: embedded ? cs.surface : cs.surfaceContainerLow,
            horizontalPad: 14,
          ),
        ),
      ],
    );
  }

  Widget _buildRepoList(
    BuildContext context, {
    required bool embedded,
    required Color cardColor,
    required double horizontalPad,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    if (_loadingRepos) {
      return const Center(
        child: SizedBox(
          width: 24,
          height: 24,
          child: CircularProgressIndicator(strokeWidth: 2.5),
        ),
      );
    }
    if (_reposError != null) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ExcludeSemantics(
                child: Icon(
                  Icons.error_outline_rounded,
                  size: 28,
                  color: cs.error,
                ),
              ),
              const SizedBox(height: 8),
              Text('读取仓库配置失败', style: theme.textTheme.titleSmall),
              const SizedBox(height: 4),
              Text(
                _reposError!,
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              if (embedded) ...[
                const SizedBox(height: 6),
                Text(
                  '可在左侧重试读取，或在上方直接添加仓库',
                  textAlign: TextAlign.center,
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ] else ...[
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: () => unawaited(_initRepositories()),
                  icon: const Icon(Icons.refresh_rounded),
                  label: const Text('重试'),
                ),
              ],
            ],
          ),
        ),
      );
    }
    if (_repos.isEmpty) {
      return Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              ExcludeSemantics(
                child: Icon(
                  Icons.dns_outlined,
                  size: 28,
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(height: 8),
              const Text('暂未配置图源仓库'),
              const SizedBox(height: 4),
              Text(
                '在上方输入 GitHub 仓库或 index.json 链接，验证后即可加载图源',
                textAlign: TextAlign.center,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      );
    }

    return ListView.separated(
      keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
      padding: EdgeInsets.fromLTRB(horizontalPad, 4, horizontalPad, 14),
      itemCount: _repos.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final repo = _repos[index];
        return _RepoCard(
          key: ValueKey<String>('repo:${repo.key}'),
          repo: repo,
          cardColor: cardColor,
          onRetry: _repos.length > 1
              ? () => unawaited(_loadRepo(repo.key))
              : null,
          onDelete: () => _deleteRepo(repo.key),
        );
      },
    );
  }

  Widget _buildFooter(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final selected = _selected;
    return DecoratedBox(
      decoration: BoxDecoration(color: cs.surfaceContainerLow),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(18, 10, 14, 12),
        child: Row(
          children: [
            Expanded(
              child: Semantics(
                liveRegion: true,
                child: Text(
                  selected == null ? '请选择一个图源' : '已选：${selected.name}',
                  style: selected == null
                      ? theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                        )
                      : theme.textTheme.bodyMedium?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ),
            const SizedBox(width: 12),
            FilledButton(
              onPressed: selected == null
                  ? null
                  : () => Navigator.of(context).pop(selected),
              child: const Text('确定'),
            ),
          ],
        ),
      ),
    );
  }
}

class _SourceGroupHeader extends StatelessWidget {
  const _SourceGroupHeader({
    super.key,
    required this.label,
    required this.count,
    required this.isFirst,
  });

  final String label;
  final int count;
  final bool isFirst;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Semantics(
      header: true,
      child: Padding(
        padding: EdgeInsets.fromLTRB(4, isFirst ? 2 : 12, 4, 6),
        child: Row(
          children: [
            Flexible(
              child: Text(
                label,
                style: theme.textTheme.labelSmall?.copyWith(
                  color: cs.onSurfaceVariant,
                  fontWeight: FontWeight.w600,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 6),
            Text(
              '$count',
              style: theme.textTheme.labelSmall?.copyWith(
                color: cs.onSurfaceVariant.withAlpha(170),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SourceTile extends StatelessWidget {
  const _SourceTile({
    super.key,
    required this.entry,
    required this.selected,
    required this.showScriptHint,
    required this.onTap,
    required this.onConfirmSelected,
  });

  final _SourceEntry entry;
  final bool selected;
  final bool showScriptHint;
  final VoidCallback onTap;
  final VoidCallback onConfirmSelected;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final choice = entry.choice;
    final source = choice.source;
    final versionText = _formatVersion(source.version);
    final hintUrl = source.identityUrl.isNotEmpty
        ? source.identityUrl
        : source.scriptUrl;
    final subtitle = showScriptHint
        ? '${source.key} · ${entry.repoLabel} · ${_scriptHint(hintUrl)}'
        : '${source.key} · ${entry.repoLabel}';

    return Semantics(
      container: true,
      button: true,
      selected: selected,
      onTapHint: selected ? '再次点击确认选择该图源' : '选择该图源',
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: (_, event) {
          if (selected &&
              event is KeyDownEvent &&
              (event.logicalKey == LogicalKeyboardKey.enter ||
                  event.logicalKey == LogicalKeyboardKey.numpadEnter)) {
            onConfirmSelected();
            return KeyEventResult.handled;
          }
          return KeyEventResult.ignored;
        },
        child: Material(
          color: selected
              ? cs.primaryContainer.withAlpha(115)
              : cs.surfaceContainerLow,
          shape: RoundedRectangleBorder(
            borderRadius: BorderRadius.circular(14),
            side: BorderSide(
              color: selected ? cs.primary : cs.outlineVariant.withAlpha(70),
              width: selected ? 1.5 : 1,
            ),
          ),
          clipBehavior: Clip.antiAlias,
          child: InkWell(
            onTap: onTap,
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              child: Row(
                children: [
                  ExcludeSemantics(
                    child: Container(
                      width: 36,
                      height: 36,
                      alignment: Alignment.center,
                      decoration: BoxDecoration(
                        color: selected ? cs.primary : cs.secondaryContainer,
                        borderRadius: BorderRadius.circular(10),
                      ),
                      child: Text(
                        _initialGlyph(choice.name),
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: selected
                              ? cs.onPrimary
                              : cs.onSecondaryContainer,
                        ),
                      ),
                    ),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Row(
                          children: [
                            Flexible(
                              child: Text(
                                choice.name,
                                style: theme.textTheme.bodyMedium?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                                maxLines: 1,
                                overflow: TextOverflow.ellipsis,
                              ),
                            ),
                            if (versionText != null) ...[
                              const SizedBox(width: 6),
                              _Tag(text: versionText),
                            ],
                            if (entry.fromCache) ...[
                              const SizedBox(width: 4),
                              const _Tag(text: '缓存'),
                            ],
                          ],
                        ),
                        const SizedBox(height: 2),
                        Text(
                          subtitle,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onSurfaceVariant,
                          ),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ],
                    ),
                  ),
                  const SizedBox(width: 8),
                  ExcludeSemantics(
                    child: Icon(
                      selected
                          ? Icons.check_circle_rounded
                          : Icons.radio_button_unchecked_rounded,
                      size: 20,
                      color: selected ? cs.primary : cs.outline,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _RepoCard extends StatelessWidget {
  const _RepoCard({
    super.key,
    required this.repo,
    required this.cardColor,
    this.onRetry,
    required this.onDelete,
  });

  final _RepoState repo;
  final Color cardColor;
  final VoidCallback? onRetry;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final (statusText, statusColor) = _statusInfo(cs);

    return Semantics(
      container: true,
      child: Container(
        padding: const EdgeInsets.fromLTRB(12, 4, 4, 10),
        decoration: BoxDecoration(
          color: cardColor,
          borderRadius: BorderRadius.circular(14),
          border: Border.all(
            color: repo.error != null
                ? cs.error.withAlpha(140)
                : cs.outlineVariant.withAlpha(70),
          ),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                ExcludeSemantics(
                  child: repo.loading
                      ? const SizedBox(
                          width: 14,
                          height: 14,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : Icon(
                          repo.error != null
                              ? Icons.error_outline_rounded
                              : repo.sources.isEmpty
                              ? Icons.inbox_outlined
                              : Icons.check_circle_outline_rounded,
                          size: 16,
                          color: statusColor,
                        ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    repo.label,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                if (onRetry != null)
                  IconButton(
                    icon: const Icon(Icons.refresh_rounded),
                    tooltip: repo.error != null ? '重试仓库' : '刷新仓库',
                    onPressed: repo.loading ? null : onRetry,
                  ),
                IconButton(
                  icon: Icon(Icons.delete_outline_rounded, color: cs.error),
                  tooltip: '删除仓库',
                  onPressed: onDelete,
                ),
              ],
            ),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Text(
                repo.rawUrl,
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(height: 4),
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Text(
                statusText,
                style: theme.textTheme.bodySmall?.copyWith(color: statusColor),
                maxLines: 2,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ],
        ),
      ),
    );
  }

  (String, Color) _statusInfo(ColorScheme cs) {
    if (repo.loading) {
      return (
        repo.sources.isNotEmpty
            ? '正在刷新…（当前显示缓存 ${repo.sources.length} 个图源）'
            : '正在加载图源列表…',
        cs.primary,
      );
    }
    if (repo.error != null) {
      return (
        repo.sources.isNotEmpty
            ? '刷新失败（显示缓存 ${repo.sources.length} 个）：${repo.error}'
            : '加载失败：${repo.error}',
        cs.error,
      );
    }
    if (repo.loaded && repo.sources.isEmpty) {
      return ('仓库为空，暂无可用图源', cs.onSurfaceVariant);
    }
    if (repo.fromCache) {
      return ('已从缓存载入 ${repo.sources.length} 个图源', cs.onSurfaceVariant);
    }
    return ('已载入 ${repo.sources.length} 个图源', cs.primary);
  }
}

class _FilterPill extends StatelessWidget {
  const _FilterPill({
    required this.label,
    required this.selected,
    required this.onTap,
    this.loading = false,
    this.isError = false,
    this.isCache = false,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool loading;
  final bool isError;
  final bool isCache;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final fg = selected
        ? cs.onPrimaryContainer
        : isError
        ? cs.error
        : cs.onSurfaceVariant;
    final bg = selected
        ? cs.primaryContainer
        : isError
        ? cs.errorContainer.withAlpha(135)
        : cs.surfaceContainerHigh;

    return Semantics(
      button: true,
      selected: selected,
      child: Material(
        color: bg,
        borderRadius: BorderRadius.circular(999),
        clipBehavior: Clip.antiAlias,
        child: InkWell(
          onTap: onTap,
          child: ConstrainedBox(
            constraints: const BoxConstraints(minHeight: 36),
            child: Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
              child: Row(
                mainAxisSize: MainAxisSize.min,
                children: [
                  if (loading) ...[
                    ExcludeSemantics(
                      child: SizedBox(
                        width: 12,
                        height: 12,
                        child: CircularProgressIndicator(
                          strokeWidth: 1.8,
                          color: fg,
                        ),
                      ),
                    ),
                    const SizedBox(width: 6),
                  ] else if (isError) ...[
                    ExcludeSemantics(
                      child: Icon(
                        Icons.error_outline_rounded,
                        size: 14,
                        color: fg,
                      ),
                    ),
                    const SizedBox(width: 4),
                  ] else if (isCache) ...[
                    ExcludeSemantics(
                      child: Icon(Icons.cached_rounded, size: 14, color: fg),
                    ),
                    const SizedBox(width: 4),
                  ],
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 190),
                    child: Text(
                      label,
                      style: Theme.of(context).textTheme.labelMedium?.copyWith(
                        color: fg,
                        fontWeight: selected
                            ? FontWeight.w600
                            : FontWeight.w500,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class _Tag extends StatelessWidget {
  const _Tag({required this.text});

  final String text;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 6, vertical: 1),
      decoration: BoxDecoration(
        color: cs.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(6),
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: cs.onSurfaceVariant),
      ),
    );
  }
}

String _compactToken(String value) =>
    value.trim().toLowerCase().replaceAll(RegExp(r'[\s_\-/]+'), '');

bool _isOfficialEhentai(VeneraSource source) {
  final key = _compactToken(source.key);
  if (key == 'ehentai' || key == 'exhentai') return true;
  final name = _compactToken(source.name);
  return name == 'ehentai' || name == 'exhentai';
}

String _searchAliases(VeneraSource source) {
  if (_isOfficialEhentai(source)) {
    return 'e-hentai / exhentai ehentai exhentai ex-hentai eh ex e站';
  }
  return '';
}

String? _formatVersion(String version) {
  final trimmed = version.trim();
  if (trimmed.isEmpty) return null;
  if (trimmed.startsWith('v') || trimmed.startsWith('V')) return trimmed;
  return 'v$trimmed';
}

String _repoKey(String raw) {
  try {
    return repositoryIndex(raw).toString();
  } on FormatException {
    return raw.trim();
  }
}

bool _isJsDelivrHost(String host) {
  final lower = host.toLowerCase();
  return lower == 'jsdelivr.net' || lower.endsWith('.jsdelivr.net');
}

String _formatGitHubRepoLabel(
  String owner,
  String repo, {
  String ref = '',
  List<String> extraSegments = const [],
}) {
  final trimmedRef = ref.trim();
  final lowerRef = trimmedRef.toLowerCase();
  final refSuffix =
      trimmedRef.isNotEmpty &&
          lowerRef != 'main' &&
          lowerRef != 'master' &&
          lowerRef != 'head'
      ? '@$trimmedRef'
      : '';
  final tail = List<String>.of(extraSegments);
  if (tail.isNotEmpty && tail.last.toLowerCase() == 'index.json') {
    tail.removeLast();
  }
  final pathSuffix = tail.isEmpty ? '' : '/${tail.join('/')}';
  return '$owner/$repo$refSuffix$pathSuffix';
}

String _repoLabel(String normalizedUrl) {
  final uri = Uri.tryParse(normalizedUrl);
  if (uri == null || uri.host.isEmpty) return normalizedUrl;
  final host = uri.host.toLowerCase();
  final segs = uri.pathSegments.where((e) => e.isNotEmpty).toList();
  if (_isJsDelivrHost(host) &&
      segs.length >= 3 &&
      segs[0].toLowerCase() == 'gh') {
    final owner = segs[1];
    final repoSpec = segs[2];
    final at = repoSpec.indexOf('@');
    final repo = at >= 0 ? repoSpec.substring(0, at) : repoSpec;
    final ref = at >= 0 ? repoSpec.substring(at + 1) : '';
    if (owner.isNotEmpty && repo.isNotEmpty) {
      return _formatGitHubRepoLabel(
        owner,
        repo,
        ref: ref,
        extraSegments: segs.sublist(3),
      );
    }
  }
  if (host == 'raw.githubusercontent.com' && segs.length >= 2) {
    if (segs.length >= 5 &&
        segs[2] == 'refs' &&
        (segs[3] == 'heads' || segs[3] == 'tags')) {
      return _formatGitHubRepoLabel(
        segs[0],
        segs[1],
        ref: segs[4],
        extraSegments: segs.sublist(5),
      );
    }
    final ref = segs.length >= 3 ? segs[2] : '';
    final extra = segs.length > 3 ? segs.sublist(3) : const <String>[];
    return _formatGitHubRepoLabel(
      segs[0],
      segs[1],
      ref: ref,
      extraSegments: extra,
    );
  }
  if (host == 'github.com' && segs.length >= 2) {
    final repo = segs[1].endsWith('.git')
        ? segs[1].substring(0, segs[1].length - 4)
        : segs[1];
    if (repo.isNotEmpty) {
      if (segs.length >= 4 && (segs[2] == 'tree' || segs[2] == 'blob')) {
        return _formatGitHubRepoLabel(
          segs[0],
          repo,
          ref: segs[3],
          extraSegments: segs.sublist(4),
        );
      }
      return _formatGitHubRepoLabel(segs[0], repo);
    }
  }
  if (segs.isNotEmpty && segs.last.toLowerCase() == 'index.json') {
    segs.removeLast();
  }
  return segs.isEmpty ? uri.host : '${uri.host}/${segs.join('/')}';
}

String _scriptHint(String scriptUrl) {
  final uri = Uri.tryParse(scriptUrl);
  if (uri == null || uri.host.isEmpty) return scriptUrl;
  final segs = uri.pathSegments.where((e) => e.isNotEmpty).toList();
  return segs.isEmpty ? uri.host : '${uri.host}/${segs.join('/')}';
}

String _initialGlyph(String name) {
  final trimmed = name.trim();
  if (trimmed.isEmpty) return '?';
  return String.fromCharCode(trimmed.runes.first).toUpperCase();
}

String _formatError(Object error) {
  if (error is FormatException) {
    return error.message.isNotEmpty ? error.message : '数据或链接格式无效';
  }
  if (error is TimeoutException) {
    return error.message ?? '请求超时';
  }
  var text = error.toString().trim();
  for (final prefix in const [
    'Exception: ',
    'FormatException: ',
    'SocketException: ',
    'HttpException: ',
    'HandshakeException: ',
    'StateError: ',
    'Bad state: ',
  ]) {
    if (text.startsWith(prefix)) {
      text = text.substring(prefix.length).trim();
      break;
    }
  }
  return text.isEmpty ? '网络或解析异常' : text;
}
