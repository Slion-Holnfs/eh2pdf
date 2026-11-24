import 'dart:async';

import 'package:flutter/material.dart';

import '../services/venera_library.dart';

const _nativeName = 'E-Hentai / ExHentai';
final Map<String, List<VeneraSource>> _memoryCache = {};

class WorkspaceChoice {
  const WorkspaceChoice.native() : source = null;
  const WorkspaceChoice.source(VeneraSource this.source);

  final VeneraSource? source;

  bool get native => source == null;

  String get name => source == null
      ? _nativeName
      : (source!.name.trim().isNotEmpty ? source!.name : source!.key);

  String get _id =>
      native ? 'native' : 'venera:${source!.key}\u0000${source!.scriptUrl}';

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
    required this.repoLabel,
    this.fromCache = false,
  });

  final WorkspaceChoice choice;
  final String repoLabel;
  final bool fromCache;

  String get id => choice._id;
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
  int _initSeq = 0;
  int _requestSeq = 0;
  int _verifySeq = 0;

  @override
  void initState() {
    super.initState();
    unawaited(_initRepositories());
  }

  @override
  void dispose() {
    _searchController.dispose();
    _urlController.dispose();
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
        if (_repoFilter != null && !_repoStates.containsKey(_repoFilter)) {
          _repoFilter = null;
        }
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
    if (_reposError != null) {
      unawaited(_initRepositories());
      return;
    }
    for (final repo in List<_RepoState>.of(_repos)) {
      unawaited(_loadRepo(repo.key));
    }
  }

  void _retryFailed() {
    if (_reposError != null) {
      unawaited(_initRepositories());
      return;
    }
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
      } catch (e) {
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
        _verifying = false;
        _verifyError = null;
        _failedRawUrl = null;
        _repos.add(state);
        _repoStates[key] = state;
        _urlController.clear();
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
      if (_repoFilter == key) _repoFilter = null;
      _syncSelection();
    });
    unawaited(_persistRepos());
  }

  void _syncSelection() {
    final selected = _selected;
    if (selected == null || selected.native) return;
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

  void _handleSourceTap(WorkspaceChoice choice) {
    final now = DateTime.now();
    if (_selected == choice &&
        _lastTapTime != null &&
        now.difference(_lastTapTime!) <= const Duration(milliseconds: 350)) {
      Navigator.of(context).pop(choice);
      return;
    }
    _lastTapTime = now;
    setState(() => _selected = choice);
  }

  List<_SourceEntry> _unifiedEntries() {
    final entries = <_SourceEntry>[
      const _SourceEntry(choice: WorkspaceChoice.native(), repoLabel: '原生内置'),
    ];
    final seen = <String>{};
    for (final repo in _repos) {
      for (final s in repo.sources) {
        final choice = WorkspaceChoice.source(s);
        if (seen.add(choice._id)) {
          entries.add(
            _SourceEntry(
              choice: choice,
              repoLabel: repo.label,
              fromCache: repo.fromCache,
            ),
          );
        }
      }
    }
    return entries;
  }

  List<_SourceEntry> _activeEntries(List<_SourceEntry> unified) {
    final filter = _repoFilter;
    if (filter == null) return unified;
    final repo = _repoStates[filter];
    if (repo == null) return const [];
    final seen = <String>{};
    return [
      for (final s in repo.sources)
        if (seen.add(WorkspaceChoice.source(s)._id))
          _SourceEntry(
            choice: WorkspaceChoice.source(s),
            repoLabel: repo.label,
            fromCache: repo.fromCache,
          ),
    ];
  }

  bool _matchesQuery(_SourceEntry entry, List<String> terms) {
    if (terms.isEmpty) return true;
    final c = entry.choice;
    final haystack = c.native
        ? 'e-hentai / exhentai ehentai exhentai eh ex 原生 内置'
        : '${c.source!.name} ${c.source!.key} ${c.source!.version} ${entry.repoLabel} ${c.source!.scriptUrl}'
              .toLowerCase();
    return terms.every(haystack.contains);
  }

  @override
  Widget build(BuildContext context) {
    final content = LayoutBuilder(
      builder: (context, constraints) =>
          _buildLayout(context, constraints.maxWidth >= 720),
    );
    if (widget.fullScreen) {
      return Scaffold(body: SafeArea(child: content));
    }
    final narrow = MediaQuery.sizeOf(context).width < 600;
    return Dialog(
      clipBehavior: Clip.antiAlias,
      insetPadding: narrow ? const EdgeInsets.all(8) : const EdgeInsets.all(24),
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 860, maxHeight: 680),
        child: Material(
          color: Theme.of(context).colorScheme.surface,
          child: content,
        ),
      ),
    );
  }

  Widget _buildLayout(BuildContext context, bool isWide) {
    final unified = _unifiedEntries();
    final loadingCount = _repos.where((r) => r.loading).length;
    final failedRepos = _repos.where((r) => r.error != null).toList();
    final showRepoOnly = !isWide && _managingRepos;

    return Column(
      children: [
        _buildHeader(
          context,
          isWide: isWide,
          showRepoOnly: showRepoOnly,
          totalCount: unified.length,
          loadingCount: loadingCount,
          errorCount: failedRepos.length,
        ),
        const Divider(height: 1),
        Expanded(
          child: isWide
              ? Row(
                  children: [
                    Expanded(
                      flex: 3,
                      child: _buildSourcePane(
                        context,
                        isWide: true,
                        unified: unified,
                        loadingCount: loadingCount,
                        failedRepos: failedRepos,
                      ),
                    ),
                    const VerticalDivider(width: 1),
                    Expanded(flex: 2, child: _buildRepoPane(context, true)),
                  ],
                )
              : showRepoOnly
              ? _buildRepoPane(context, false)
              : _buildSourcePane(
                  context,
                  isWide: false,
                  unified: unified,
                  loadingCount: loadingCount,
                  failedRepos: failedRepos,
                ),
        ),
        if (isWide || !showRepoOnly) ...[
          const Divider(height: 1),
          _buildFooter(context),
        ],
      ],
    );
  }

  Widget _buildHeader(
    BuildContext context, {
    required bool isWide,
    required bool showRepoOnly,
    required int totalCount,
    required int loadingCount,
    required int errorCount,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final subtitle = _loadingRepos
        ? '正在读取仓库配置…'
        : showRepoOnly
        ? '已配置 ${_repos.length} 个扩展仓库'
        : loadingCount > 0
        ? '共 $totalCount 个图源 · $loadingCount 个仓库加载中'
        : errorCount > 0
        ? '共 $totalCount 个图源 · $errorCount 个仓库异常'
        : '共 $totalCount 个图源';

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 8, 8),
      child: Row(
        children: [
          if (showRepoOnly)
            IconButton(
              icon: const Icon(Icons.arrow_back_rounded),
              tooltip: '返回图源列表',
              visualDensity: VisualDensity.compact,
              onPressed: () => setState(() => _managingRepos = false),
            )
          else
            const SizedBox(width: 4),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  showRepoOnly ? '管理图源仓库' : '选择图源',
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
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
          IconButton(
            icon: const Icon(Icons.refresh_rounded, size: 20),
            tooltip: '刷新全部仓库',
            visualDensity: VisualDensity.compact,
            onPressed: _loadingRepos || (_repos.isEmpty && _reposError == null)
                ? null
                : _refreshAll,
          ),
          if (!isWide && !showRepoOnly)
            TextButton.icon(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 10),
                foregroundColor: errorCount > 0 ? cs.error : cs.primary,
              ),
              onPressed: () => setState(() => _managingRepos = true),
              icon: Icon(
                errorCount > 0
                    ? Icons.error_outline_rounded
                    : Icons.dns_outlined,
                size: 18,
              ),
              label: Text('仓库 (${_repos.length})'),
            ),
          IconButton(
            icon: const Icon(Icons.close_rounded, size: 20),
            tooltip: '关闭',
            visualDensity: VisualDensity.compact,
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
    required int loadingCount,
    required List<_RepoState> failedRepos,
  }) {
    final cs = Theme.of(context).colorScheme;
    final terms = _query
        .trim()
        .toLowerCase()
        .split(RegExp(r'\s+'))
        .where((t) => t.isNotEmpty)
        .toList();
    final active = _activeEntries(unified);
    final visible = active.where((e) => _matchesQuery(e, terms)).toList();
    final keyCounts = <String, int>{};
    for (final e in active) {
      final k = e.choice.source?.key;
      if (k != null) keyCounts[k] = (keyCounts[k] ?? 0) + 1;
    }
    final filteredRepo = _repoFilter == null ? null : _repoStates[_repoFilter];
    final showBanner =
        _reposError != null ||
        (failedRepos.isNotEmpty &&
            !(filteredRepo != null &&
                filteredRepo.error != null &&
                filteredRepo.sources.isEmpty));

    return Column(
      children: [
        Padding(
          padding: const EdgeInsets.fromLTRB(12, 10, 12, 6),
          child: TextField(
            controller: _searchController,
            onChanged: (v) => setState(() => _query = v),
            decoration: InputDecoration(
              hintText: '搜索图源名称、标识或仓库…',
              isDense: true,
              filled: true,
              fillColor: cs.onSurface.withAlpha(12),
              prefixIcon: const Icon(Icons.search_rounded, size: 20),
              suffixIcon: _query.isEmpty
                  ? null
                  : IconButton(
                      icon: const Icon(Icons.clear_rounded, size: 18),
                      tooltip: '清除搜索',
                      onPressed: () {
                        _searchController.clear();
                        setState(() => _query = '');
                      },
                    ),
              border: OutlineInputBorder(
                borderRadius: BorderRadius.circular(12),
                borderSide: BorderSide.none,
              ),
              contentPadding: const EdgeInsets.symmetric(
                horizontal: 12,
                vertical: 10,
              ),
            ),
          ),
        ),
        if (_repos.isNotEmpty) _buildRepoStrip(context, unified.length),
        if (showBanner) _buildErrorBanner(context, isWide, failedRepos),
        Expanded(
          child: visible.isEmpty
              ? _buildEmptySourceState(
                  context,
                  filteredRepo: filteredRepo,
                  loadingCount: loadingCount,
                )
              : ListView.builder(
                  padding: const EdgeInsets.fromLTRB(12, 8, 12, 12),
                  itemCount: visible.length,
                  itemBuilder: (context, index) {
                    final entry = visible[index];
                    final source = entry.choice.source;
                    final duplicatedKey =
                        source != null && (keyCounts[source.key] ?? 0) > 1;
                    return Padding(
                      key: ValueKey<String>(entry.id),
                      padding: const EdgeInsets.only(bottom: 6),
                      child: _SourceTile(
                        entry: entry,
                        selected: _selected == entry.choice,
                        showScriptHint: duplicatedKey,
                        onTap: () => _handleSourceTap(entry.choice),
                      ),
                    );
                  },
                ),
        ),
      ],
    );
  }

  Widget _buildRepoStrip(BuildContext context, int totalCount) {
    final cs = Theme.of(context).colorScheme;
    return SizedBox(
      height: 40,
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 4),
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
              errorColor: cs.error,
              onTap: () => setState(() {
                _repoFilter = _repoFilter == repo.key ? null : repo.key;
              }),
            ),
          ],
        ],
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
    BuildContext context,
    bool isWide,
    List<_RepoState> failedRepos,
  ) {
    final cs = Theme.of(context).colorScheme;
    final text = _reposError != null
        ? '读取仓库列表失败：$_reposError'
        : failedRepos.length == 1
        ? '${failedRepos.first.label} 加载失败：${failedRepos.first.error}'
        : '${failedRepos.length} 个仓库加载失败';
    return Container(
      margin: const EdgeInsets.fromLTRB(12, 6, 12, 2),
      padding: const EdgeInsets.fromLTRB(10, 4, 6, 4),
      decoration: BoxDecoration(
        color: cs.errorContainer.withAlpha(180),
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(Icons.warning_amber_rounded, size: 16, color: cs.error),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              text,
              style: Theme.of(context).textTheme.bodySmall
                  ?.copyWith(color: cs.onErrorContainer),
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
            ),
          ),
          TextButton(
            style: TextButton.styleFrom(
              visualDensity: VisualDensity.compact,
              padding: const EdgeInsets.symmetric(horizontal: 8),
            ),
            onPressed: _retryFailed,
            child: const Text('重试'),
          ),
          if (!isWide && failedRepos.isNotEmpty)
            TextButton(
              style: TextButton.styleFrom(
                visualDensity: VisualDensity.compact,
                padding: const EdgeInsets.symmetric(horizontal: 8),
              ),
              onPressed: () => setState(() => _managingRepos = true),
              child: const Text('管理'),
            ),
        ],
      ),
    );
  }

  Widget _buildEmptySourceState(
    BuildContext context, {
    required _RepoState? filteredRepo,
    required int loadingCount,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;

    Widget child;
    if (filteredRepo != null && _query.trim().isEmpty) {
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
            Icon(Icons.cloud_off_rounded, size: 32, color: cs.error),
            const SizedBox(height: 8),
            Text('仓库加载失败', style: theme.textTheme.titleSmall),
            const SizedBox(height: 4),
            Text(
              filteredRepo.error!,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
            const SizedBox(height: 12),
            FilledButton.tonalIcon(
              onPressed: () => unawaited(_loadRepo(filteredRepo.key)),
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('重试'),
            ),
          ],
        );
      } else {
        child = Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(Icons.inbox_outlined, size: 32, color: cs.onSurfaceVariant),
            const SizedBox(height: 8),
            const Text('该仓库暂无可用图源'),
            const SizedBox(height: 10),
            OutlinedButton.icon(
              onPressed: () => unawaited(_loadRepo(filteredRepo.key)),
              icon: const Icon(Icons.refresh_rounded, size: 18),
              label: const Text('刷新'),
            ),
          ],
        );
      }
    } else {
      child = Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.search_off_rounded, size: 32, color: cs.onSurfaceVariant),
          const SizedBox(height: 8),
          Text(
            '未找到匹配「${_searchController.text.trim()}」的图源',
            textAlign: TextAlign.center,
          ),
          if (loadingCount > 0) ...[
            const SizedBox(height: 4),
            Text(
              '仍有 $loadingCount 个仓库加载中…',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 10),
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
        child: child,
      ),
    );
  }

  Widget _buildRepoPane(BuildContext context, bool showTitle) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final raw = _urlController.text.trim();
    final inspect = _inspectUrl(raw);
    final canSubmit =
        !_loadingRepos &&
        !_verifying &&
        raw.isNotEmpty &&
        inspect.error == null;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Padding(
          padding: const EdgeInsets.all(12),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (showTitle) ...[
                Text(
                  '扩展仓库 (${_repos.length})',
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 8),
              ],
              TextField(
                controller: _urlController,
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
                  fillColor: cs.onSurface.withAlpha(12),
                  suffixIcon: raw.isEmpty
                      ? null
                      : IconButton(
                          icon: const Icon(Icons.clear_rounded, size: 18),
                          tooltip: '清空',
                          onPressed: () {
                            _urlController.clear();
                            _cancelVerify();
                          },
                        ),
                  border: OutlineInputBorder(
                    borderRadius: BorderRadius.circular(12),
                    borderSide: BorderSide.none,
                  ),
                  contentPadding: const EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                ),
              ),
              if (inspect.error != null) ...[
                const SizedBox(height: 6),
                Text(
                  inspect.error!,
                  style: theme.textTheme.bodySmall?.copyWith(color: cs.error),
                ),
              ] else if (inspect.normalized != null &&
                  inspect.normalized != raw) ...[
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
                Container(
                  padding: const EdgeInsets.fromLTRB(10, 6, 6, 6),
                  decoration: BoxDecoration(
                    color: cs.errorContainer.withAlpha(180),
                    borderRadius: BorderRadius.circular(10),
                  ),
                  child: Row(
                    children: [
                      Expanded(
                        child: Text(
                          '验证失败：$_verifyError',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onErrorContainer,
                          ),
                          maxLines: 3,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                      if (_failedRawUrl != null)
                        TextButton(
                          style: TextButton.styleFrom(
                            visualDensity: VisualDensity.compact,
                            padding: const EdgeInsets.symmetric(horizontal: 8),
                          ),
                          onPressed: _forceAddFailedRepo,
                          child: const Text('仍要添加'),
                        ),
                    ],
                  ),
                ),
              ],
              if (_persistError != null) ...[
                const SizedBox(height: 6),
                Text(
                  _persistError!,
                  style: theme.textTheme.bodySmall?.copyWith(color: cs.error),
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
                                  width: 14,
                                  height: 14,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                  ),
                                ),
                                SizedBox(width: 8),
                                Text('验证中…'),
                              ],
                            )
                          : const Text('验证并添加'),
                    ),
                  ),
                  if (_verifying) ...[
                    const SizedBox(width: 8),
                    OutlinedButton(
                      onPressed: _cancelVerify,
                      child: const Text('取消'),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
        const Divider(height: 1),
        Expanded(child: _buildRepoList(context)),
      ],
    );
  }

  Widget _buildRepoList(BuildContext context) {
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
              Icon(Icons.error_outline_rounded, size: 28, color: cs.error),
              const SizedBox(height: 8),
              Text('读取仓库失败：$_reposError', textAlign: TextAlign.center),
              const SizedBox(height: 10),
              OutlinedButton(
                onPressed: () => unawaited(_initRepositories()),
                child: const Text('重试'),
              ),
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
              Icon(Icons.dns_outlined, size: 28, color: cs.onSurfaceVariant),
              const SizedBox(height: 8),
              const Text('暂未配置扩展仓库'),
              const SizedBox(height: 4),
              Text(
                '可在上方添加自定义链接，或直接使用原生图源',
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
      padding: const EdgeInsets.all(12),
      itemCount: _repos.length,
      separatorBuilder: (_, _) => const SizedBox(height: 8),
      itemBuilder: (context, index) {
        final repo = _repos[index];
        return _RepoCard(
          key: ValueKey<String>('repo:${repo.key}'),
          repo: repo,
          onRetry: () => unawaited(_loadRepo(repo.key)),
          onDelete: () => _deleteRepo(repo.key),
        );
      },
    );
  }

  Widget _buildFooter(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final selected = _selected;
    return Padding(
      padding: const EdgeInsets.fromLTRB(14, 10, 14, 10),
      child: Row(
        children: [
          Expanded(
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
          const SizedBox(width: 8),
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          const SizedBox(width: 6),
          FilledButton(
            onPressed: selected == null
                ? null
                : () => Navigator.of(context).pop(selected),
            child: const Text('确定'),
          ),
        ],
      ),
    );
  }
}

class _SourceTile extends StatelessWidget {
  const _SourceTile({
    required this.entry,
    required this.selected,
    required this.showScriptHint,
    required this.onTap,
  });

  final _SourceEntry entry;
  final bool selected;
  final bool showScriptHint;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final choice = entry.choice;
    final source = choice.source;
    final badge = choice.native
        ? '内置'
        : source!.version.isNotEmpty
        ? 'v${source.version}'
        : null;
    final subtitle = choice.native
        ? '原生图源 · 无需扩展脚本'
        : showScriptHint
        ? '${source!.key} · ${entry.repoLabel} · ${_scriptHint(source.scriptUrl)}'
        : '${source!.key} · ${entry.repoLabel}';

    return Material(
      color: selected
          ? cs.primaryContainer.withAlpha(110)
          : cs.onSurface.withAlpha(8),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: selected ? cs.primary : cs.outlineVariant.withAlpha(90),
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
              Container(
                width: 36,
                height: 36,
                alignment: Alignment.center,
                decoration: BoxDecoration(
                  color: choice.native
                      ? cs.primaryContainer
                      : cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: choice.native
                    ? Icon(
                        Icons.auto_stories_rounded,
                        size: 20,
                        color: cs.onPrimaryContainer,
                      )
                    : Text(
                        _initialGlyph(choice.name),
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w700,
                          color: cs.onSecondaryContainer,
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
                        if (badge != null) ...[
                          const SizedBox(width: 6),
                          _Tag(text: badge),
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
              Icon(
                selected
                    ? Icons.check_circle_rounded
                    : Icons.radio_button_unchecked_rounded,
                size: 20,
                color: selected ? cs.primary : cs.outline,
              ),
            ],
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
    required this.onRetry,
    required this.onDelete,
  });

  final _RepoState repo;
  final VoidCallback onRetry;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final (statusText, statusColor) = _statusInfo(cs);

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 6, 10),
      decoration: BoxDecoration(
        color: cs.onSurface.withAlpha(8),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: repo.error != null
              ? cs.error.withAlpha(140)
              : cs.outlineVariant.withAlpha(90),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              if (repo.loading)
                const SizedBox(
                  width: 14,
                  height: 14,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  repo.error != null
                      ? Icons.error_outline_rounded
                      : repo.sources.isEmpty
                      ? Icons.inbox_outlined
                      : Icons.check_circle_outline_rounded,
                  size: 16,
                  color: statusColor,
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
              IconButton(
                icon: const Icon(Icons.refresh_rounded, size: 18),
                tooltip: repo.error != null ? '重试' : '刷新',
                visualDensity: VisualDensity.compact,
                onPressed: repo.loading ? null : onRetry,
              ),
              IconButton(
                icon: Icon(
                  Icons.delete_outline_rounded,
                  size: 18,
                  color: cs.error,
                ),
                tooltip: '删除仓库',
                visualDensity: VisualDensity.compact,
                onPressed: onDelete,
              ),
            ],
          ),
          Text(
            repo.rawUrl,
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 4),
          Text(
            statusText,
            style: theme.textTheme.bodySmall?.copyWith(color: statusColor),
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
          ),
        ],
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
    this.errorColor,
  });

  final String label;
  final bool selected;
  final VoidCallback onTap;
  final bool loading;
  final bool isError;
  final bool isCache;
  final Color? errorColor;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final fg = selected
        ? cs.onPrimaryContainer
        : isError
        ? (errorColor ?? cs.error)
        : cs.onSurfaceVariant;
    final bg = selected
        ? cs.primaryContainer
        : isError
        ? cs.errorContainer.withAlpha(130)
        : cs.onSurface.withAlpha(12);

    return Material(
      color: bg,
      borderRadius: BorderRadius.circular(999),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 6),
          child: Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (loading) ...[
                SizedBox(
                  width: 11,
                  height: 11,
                  child: CircularProgressIndicator(strokeWidth: 1.8, color: fg),
                ),
                const SizedBox(width: 6),
              ] else if (isError) ...[
                Icon(Icons.error_outline_rounded, size: 13, color: fg),
                const SizedBox(width: 4),
              ] else if (isCache) ...[
                Icon(Icons.cached_rounded, size: 13, color: fg),
                const SizedBox(width: 4),
              ],
              ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 180),
                child: Text(
                  label,
                  style: Theme.of(context).textTheme.labelSmall?.copyWith(
                    color: fg,
                    fontWeight: selected ? FontWeight.w600 : FontWeight.w500,
                  ),
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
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
      padding: const EdgeInsets.symmetric(horizontal: 5, vertical: 1),
      decoration: BoxDecoration(
        color: cs.onSurface.withAlpha(16),
        borderRadius: BorderRadius.circular(5),
      ),
      child: Text(
        text,
        style: Theme.of(context).textTheme.labelSmall
            ?.copyWith(color: cs.onSurfaceVariant, fontSize: 10),
      ),
    );
  }
}

String _repoKey(String raw) {
  try {
    return repositoryIndex(raw).toString();
  } on FormatException {
    return raw.trim();
  }
}

String _repoLabel(String normalizedUrl) {
  final uri = Uri.tryParse(normalizedUrl);
  if (uri == null || uri.host.isEmpty) return normalizedUrl;
  final segs = uri.pathSegments.where((e) => e.isNotEmpty).toList();
  if (uri.host.toLowerCase() == 'raw.githubusercontent.com' &&
      segs.length >= 2) {
    final branch = segs.length >= 3 ? segs[2] : '';
    final suffix =
        branch.isNotEmpty &&
            branch != 'main' &&
            branch != 'master' &&
            branch != 'HEAD'
        ? '@$branch'
        : '';
    return '${segs[0]}/${segs[1]}$suffix';
  }
  if (segs.isNotEmpty && segs.last == 'index.json') segs.removeLast();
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
