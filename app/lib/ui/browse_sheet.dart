/// 收藏夹/搜索导入:解析列表页,勾选图廊批量入队。
///
/// - 列表项显示封面缩略图与标签(汉化 + My Tags 高亮颜色/投票标记);
/// - 搜索支持 tag 联想:300ms 防抖,中文/命名空间缩写均可输入,
///   点选后按 JHenTai 同款格式插入 `ns:"key$" `(EH 精确匹配语法)。
library;

import 'dart:async';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';

import '../services/search_history.dart';
import '../services/search_tags.dart';
import '../state.dart';
import 'choice_field.dart';
import 'cover_image.dart';
import 'workspace_page.dart';

List<GalleryEntry> appendUniqueGalleryEntries(
  Iterable<GalleryEntry> existing,
  Iterable<GalleryEntry> incoming,
) {
  final result = existing.toList();
  final known = result.map((e) => e.gid).toSet();
  result.addAll(incoming.where((e) => known.add(e.gid)));
  return result;
}

/// 无限滚动的统一触发条件。保留少量预取距离，避免用户必须精确触底；
/// [loading] 时禁止重复请求同一个游标。
bool shouldRequestNextBrowsePage({
  required double extentAfter,
  required bool hasMore,
  required bool loading,
  double threshold = 320,
}) => hasMore && !loading && extentAfter <= threshold;

class BrowseSheet extends StatefulWidget {
  const BrowseSheet({
    super.key,
    this.initialKind = 'favorites',
    this.initialAccount,
    this.asPage,
  });

  final String initialKind;
  final String? initialAccount;
  final bool? asPage;

  @override
  State<BrowseSheet> createState() => _BrowseSheetState();
}

class _BrowseSheetState extends State<BrowseSheet> {
  String _kind = 'favorites';
  int _nextPage = 0;
  String? _nextCursor;
  String? _account;
  final _termController = TextEditingController();
  final _selected = <int>{};
  final _entries = <GalleryEntry>[];
  final _scrollController = ScrollController();
  bool _hasMore = true;
  String? _loadError;
  int? _awaitingPage;
  String _awaitingKind = 'favorites';
  String _awaitingTerm = '';

  // tag 联想(镜像 JHenTai search_page_logic_mixin:300ms 防抖 + searchTags)
  TagDb? _tagDb;
  List<TagAutocomplete> _suggestions = const [];
  Timer? _debounce;
  final FocusNode _searchFocus = FocusNode();
  final SearchHistoryStore _historyStore = SearchHistoryStore();
  List<String> _searchHistory = const [];

  List<Account> get _accounts =>
      Config.load().accounts.where((a) => a.enabled).toList();

  String? _resolveAccount(List<Account> accounts) {
    if (accounts.isEmpty) return null;
    if (_account != null && accounts.any((a) => a.name == _account)) {
      return _account;
    }
    return accounts.first.name;
  }

  @override
  void initState() {
    super.initState();
    AppState.instance.addListener(_onState);
    _scrollController.addListener(_onScroll);
    _kind = widget.initialKind == 'search' ? 'search' : 'favorites';
    _awaitingKind = _kind;
    final accounts = _accounts;
    if (widget.initialAccount != null &&
        accounts.any((a) => a.name == widget.initialAccount)) {
      _account = widget.initialAccount;
    } else {
      _account = accounts.isEmpty ? null : accounts.first.name;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) {
        _fetch(reset: true);
      }
    });
    _loadTagDb();
    _loadSearchHistory();
  }

  @override
  void dispose() {
    AppState.instance.removeListener(_onState);
    _termController.dispose();
    _debounce?.cancel();
    _searchFocus.dispose();
    _scrollController.dispose();
    super.dispose();
  }

  void _onState() {
    if (!mounted) return;
    final state = AppState.instance;
    final requestedPage = _awaitingPage;
    var fetchCurrentView = false;
    var checkNextPage = false;
    if (requestedPage != null && !state.browseLoading) {
      _awaitingPage = null;
      final stillCurrent =
          _kind == _awaitingKind &&
          (_kind != 'search' || _termController.text.trim() == _awaitingTerm);
      final matches =
          state.browseError == null &&
          stillCurrent &&
          state.browseResultKind == _awaitingKind &&
          state.browseResultTerm == _awaitingTerm &&
          state.browseResultPage == requestedPage;
      if (matches) {
        _loadError = null;
        final incoming = state.browseEntries;
        if (requestedPage == 0) {
          _entries
            ..clear()
            ..addAll(incoming);
        } else {
          final merged = appendUniqueGalleryEntries(_entries, incoming);
          _entries
            ..clear()
            ..addAll(merged);
        }
        _nextPage = requestedPage + 1;
        _nextCursor = state.browseNextCursor;
        _hasMore = _nextCursor != null;
        checkNextPage = true;
      } else if (stillCurrent &&
          state.browseResultKind == _awaitingKind &&
          state.browseResultTerm == _awaitingTerm &&
          state.browseResultPage == requestedPage) {
        _loadError = state.browseError;
      } else if (!stillCurrent) {
        fetchCurrentView = true;
      }
    }
    setState(() {});
    if (fetchCurrentView) {
      WidgetsBinding.instance.addPostFrameCallback((_) => _fetch());
    } else if (checkNextPage) {
      // 首屏不足以形成可滚动区域时 ScrollController 不会产生滚动事件，
      // 主动补页直到填满视口或站点不再返回 next 游标。
      WidgetsBinding.instance.addPostFrameCallback((_) => _fetchNearEnd());
    }
  }

  void _onScroll() {
    _fetchNearEnd();
  }

  void _fetchNearEnd() {
    if (!mounted || !_scrollController.hasClients) return;
    if (shouldRequestNextBrowsePage(
      extentAfter: _scrollController.position.extentAfter,
      hasMore: _hasMore,
      loading: _awaitingPage != null || AppState.instance.browseLoading,
    )) {
      _fetch();
    }
  }

  /// 载入 EhTagTranslation 汉化库(标签翻译 + 联想);缺失时后台下载。
  Future<void> _loadTagDb() async {
    try {
      final db = await SearchTags.load();
      if (mounted) setState(() => _tagDb = db);
    } catch (_) {
      // 无网络时仅无汉化/联想,列表仍可用
    }
  }

  Future<void> _loadSearchHistory() async {
    final history = await _historyStore.load();
    if (mounted) setState(() => _searchHistory = history);
  }

  Future<void> _search() async {
    final term = _termController.text.trim();
    if (term.isNotEmpty) {
      final history = await _historyStore.add(term);
      if (mounted) setState(() => _searchHistory = history);
    }
    _fetch(reset: true);
  }

  Future<void> _clearSearchHistory() async {
    await _historyStore.clear();
    if (mounted) setState(() => _searchHistory = const []);
  }

  void _useHistory(String term) {
    _termController
      ..text = term
      ..selection = TextSelection.collapsed(offset: term.length);
    _suggestions = const [];
    _search();
  }

  void _fetch({bool reset = false}) {
    final state = AppState.instance;
    if (reset) {
      _entries.clear();
      _selected.clear();
      _nextPage = 0;
      _nextCursor = null;
      _hasMore = true;
      _loadError = null;
      state.clearBrowseResults();
    }
    if (state.browseLoading || _awaitingPage != null || !_hasMore) return;
    final term = _termController.text.trim();
    _loadError = null;
    final requestedPage = _nextPage;
    final requestedCursor = _nextCursor;
    _awaitingKind = _kind;
    _awaitingPage = requestedPage;
    if (_kind == 'search') {
      if (term.isEmpty) {
        _awaitingPage = null;
        _hasMore = false;
        state.clearBrowseResults();
        if (mounted) setState(() {});
        return;
      }
      _awaitingTerm = term;
      state.browseSearch(
        term,
        page: requestedPage,
        cursor: requestedCursor,
        accountName: _account,
      );
    } else {
      _awaitingTerm = '';
      state.browseFavorites(
        page: requestedPage,
        cursor: requestedCursor,
        accountName: _account,
      );
    }
  }

  // ------------------------------------------------------------ tag 联想

  void _onSearchChanged(String text) {
    _debounce?.cancel();
    if (text.trim().isEmpty) {
      setState(() => _suggestions = const []);
      return;
    }
    // 仅搜索未在防抖窗口内的输入(与 JHenTai waitAndSearchTags 一致)
    _debounce = Timer(const Duration(milliseconds: 300), () {
      final db = _tagDb;
      if (db == null || !mounted) return;
      setState(() => _suggestions = db.searchTags(text, limit: 50));
    });
  }

  void _applySuggestion(TagAutocomplete s) {
    final text = _termController.text;
    _termController.text = text.substring(0, s.matchStart) + s.insert;
    _termController.selection = TextSelection.collapsed(
      offset: _termController.text.length,
    );
    _searchFocus.requestFocus();
    setState(() => _suggestions = const []);
  }

  // ------------------------------------------------------------ 列表项

  Widget _tagChip(String raw, GalleryTagStyle? st) {
    final info = _tagDb == null ? null : translateTag(raw, _tagDb!);
    final text = info?.display ?? raw;
    final vote = st?.vote;
    final prefix = vote == 'up' ? '▲' : (vote == 'down' ? '▼' : '');
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2),
      decoration: BoxDecoration(
        color:
            _hexColor(st?.background) ??
            theme.colorScheme.surfaceContainerHighest,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Text(
        '$prefix$text',
        style: TextStyle(
          fontSize: 11,
          height: 1.3,
          leadingDistribution: TextLeadingDistribution.even,
          color: _hexColor(st?.color) ?? theme.textTheme.bodySmall?.color,
        ),
      ),
    );
  }

  Color? _hexColor(String? hex) {
    if (hex == null) return null;
    final h = hex.replaceFirst('#', '');
    final v = int.tryParse(h, radix: 16);
    if (v == null) return null;
    return Color(h.length == 6 ? 0xFF000000 | v : v);
  }

  Widget _entryTile(GalleryEntry e) {
    final cover = ehCoverParams(_account);
    final meta = '${e.category ?? ''} ${e.pages != null ? '${e.pages} 页' : ''}'
        .trim();
    final selected = _selected.contains(e.gid);
    void toggle() => setState(() {
      if (selected) {
        _selected.remove(e.gid);
      } else {
        _selected.add(e.gid);
      }
    });
    // 封面放在标题与标签的左端(自定义行布局;整行可点选)
    return InkWell(
      onTap: toggle,
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Checkbox(
              value: selected,
              visualDensity: VisualDensity.compact,
              materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              onChanged: (_) => toggle(),
            ),
            if (e.thumbUrl != null) ...[
              EhCoverImage(
                url: e.thumbUrl!,
                cookie: cover.cookie,
                proxy: cover.proxy,
                userAgent: cover.userAgent,
                domainFronting: cover.fronting,
                width: 56,
                height: 76,
              ),
              const SizedBox(width: 8),
            ],
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Text(
                    e.title,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontWeight: FontWeight.w500),
                  ),
                  if (meta.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 4),
                      child: Text(
                        meta,
                        style: Theme.of(context).textTheme.bodySmall,
                      ),
                    ),
                  if (e.tags.isNotEmpty)
                    Padding(
                      padding: const EdgeInsets.only(top: 6),
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 6,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          for (final t in e.tags.take(6))
                            _tagChip(t, e.tagStyles[t]),
                          if (e.tags.length > 6)
                            Text(
                              '+${e.tags.length - 6}',
                              style: Theme.of(context).textTheme.bodySmall,
                            ),
                        ],
                      ),
                    ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _enqueueSelected() {
    final state = AppState.instance;
    final urls = [
      for (final e in _entries)
        if (_selected.contains(e.gid)) e.galleryUrl,
    ];
    if (urls.isEmpty) return;
    _account = _resolveAccount(_accounts);
    // 遵循首页设置的规则(模式/尺寸/封面/CBZ/确认)并绑定选中的账号
    state.submitBatch(
      urls,
      state.homeSettings.toOptions(accountName: _account),
    );
    Navigator.of(context).pop();
    ScaffoldMessenger.of(context)
        .showSnackBar(SnackBar(content: Text('已加入 ${urls.length} 个任务')));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final state = AppState.instance;
    final accounts = _accounts;
    final selectedAccount = _resolveAccount(accounts);
    if (selectedAccount != _account) {
      _account = selectedAccount;
    }
    final media = MediaQuery.of(context);
    final screenHeight = media.size.height;
    final rawAvailable = screenHeight - media.viewInsets.bottom;
    final availableHeight = rawAvailable < 240.0
        ? (screenHeight < 240.0 ? screenHeight : 240.0)
        : rawAvailable;
    final shortWindow = availableHeight < 480;
    final route = ModalRoute.of(context);
    final hasScaffold = Scaffold.maybeOf(context) != null;
    final isModalSheet = route is PopupRoute;
    final asPage = widget.asPage ?? (!hasScaffold && !isModalSheet);

    final content = Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (!asPage)
          Padding(
            padding: EdgeInsets.fromLTRB(16, shortWindow ? 6 : 10, 8, 6),
            child: Row(
              children: [
                Expanded(
                  child: Text(
                    '从站点导入',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                IconButton(
                  tooltip: '刷新',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.refresh),
                  onPressed: state.browseLoading || accounts.isEmpty
                      ? null
                      : () => _fetch(reset: true),
                ),
                IconButton(
                  tooltip: '关闭',
                  visualDensity: VisualDensity.compact,
                  icon: const Icon(Icons.close),
                  onPressed: () => Navigator.of(context).pop(),
                ),
              ],
            ),
          ),
        Padding(
          padding: EdgeInsets.fromLTRB(
            16,
            asPage ? (shortWindow ? 8 : 12) : 4,
            16,
            shortWindow ? 4 : 6,
          ),
          child: _buildControlsBar(
            theme,
            state,
            accounts,
            selectedAccount,
            shortWindow: shortWindow,
          ),
        ),
        if (_suggestions.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 2, 16, 6),
            child: Container(
              constraints: BoxConstraints(maxHeight: shortWindow ? 120 : 200),
              decoration: BoxDecoration(
                color: cs.surfaceContainerLow,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: cs.outlineVariant),
              ),
              child: ListView.builder(
                shrinkWrap: true,
                padding: EdgeInsets.zero,
                itemCount: _suggestions.length,
                itemBuilder: (_, i) {
                  final s = _suggestions[i];
                  final nsText = s.nsZh == s.namespace ? s.namespace : s.nsZh;
                  return ListTile(
                    dense: true,
                    minVerticalPadding: 6,
                    leading: const Icon(Icons.sell_outlined, size: 18),
                    title: Padding(
                      padding: EdgeInsets.only(bottom: s.zh == s.key ? 0 : 2),
                      child: Text(
                        '$nsText · ${s.key}',
                        style: const TextStyle(fontSize: 13, height: 1.35),
                      ),
                    ),
                    subtitle: s.zh == s.key
                        ? null
                        : Text(s.zh, style: const TextStyle(fontSize: 12)),
                    onTap: () => _applySuggestion(s),
                  );
                },
              ),
            ),
          ),
        if (_kind == 'search' &&
            _suggestions.isEmpty &&
            _termController.text.trim().isEmpty &&
            _searchHistory.isNotEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
            child: Container(
              padding: const EdgeInsets.fromLTRB(12, 6, 8, 10),
              decoration: BoxDecoration(
                color: cs.surfaceContainerLow,
                borderRadius: BorderRadius.circular(12),
                border: Border.all(color: cs.outlineVariant),
              ),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Row(
                    children: [
                      Text('最近搜索', style: theme.textTheme.labelLarge),
                      const Spacer(),
                      TextButton.icon(
                        onPressed: _clearSearchHistory,
                        icon: const Icon(Icons.delete_sweep_outlined, size: 16),
                        label: const Text('清空'),
                      ),
                    ],
                  ),
                  ConstrainedBox(
                    constraints: BoxConstraints(
                      maxHeight: shortWindow ? 84 : 136,
                    ),
                    child: SingleChildScrollView(
                      child: Wrap(
                        spacing: 6,
                        runSpacing: 4,
                        children: [
                          for (final term in _searchHistory)
                            ActionChip(
                              avatar: const Icon(
                                Icons.history_rounded,
                                size: 15,
                              ),
                              label: Text(term),
                              onPressed: () => _useHistory(term),
                            ),
                        ],
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
        if (accounts.isEmpty)
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 4, 16, 6),
            child: Container(
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
              decoration: BoxDecoration(
                color: cs.errorContainer,
                borderRadius: BorderRadius.circular(12),
              ),
              child: Text(
                '请先添加并启用账号',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onErrorContainer,
                ),
              ),
            ),
          ),
        Expanded(
          child: state.browseLoading && _entries.isEmpty
              ? const Center(child: CircularProgressIndicator(strokeWidth: 2.5))
              : _loadError != null && _entries.isEmpty
              ? Center(child: _loadErrorView(context, compact: false))
              : _entries.isEmpty
              ? Center(
                  child: Text(
                    _kind == 'search' && _termController.text.trim().isEmpty
                        ? '输入关键词开始搜索'
                        : '没有结果',
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                )
              : NotificationListener<ScrollNotification>(
                  onNotification: (notification) {
                    if (notification is ScrollUpdateNotification ||
                        notification is OverscrollNotification) {
                      _fetchNearEnd();
                    }
                    return false;
                  },
                  child: ListView.builder(
                    controller: _scrollController,
                    padding: const EdgeInsets.only(bottom: 12),
                    itemCount:
                        _entries.length +
                        (_hasMore || state.browseLoading || _loadError != null
                            ? 1
                            : 0),
                    itemBuilder: (_, i) {
                      if (i < _entries.length) {
                        return _entryTile(_entries[i]);
                      }
                      if (_loadError != null) {
                        return _loadErrorView(context, compact: true);
                      }
                      return Padding(
                        padding: const EdgeInsets.all(14),
                        child: Center(
                          child: state.browseLoading || _awaitingPage != null
                              ? const CircularProgressIndicator(
                                  strokeWidth: 2.5,
                                )
                              : Text(
                                  '继续滑动加载',
                                  style: theme.textTheme.bodySmall?.copyWith(
                                    color: cs.onSurfaceVariant,
                                  ),
                                ),
                        ),
                      );
                    },
                  ),
                ),
        ),
        if (!asPage)
          _buildBottomBar(
            theme,
            selectedAccount,
            asPage: false,
            shortWindow: shortWindow,
          ),
      ],
    );

    if (asPage) {
      return WorkspacePage(
        title: _kind == 'search' ? '搜索 · E-Hentai' : '收藏夹 · E-Hentai',
        actions: [
          IconButton(
            tooltip: '刷新',
            onPressed: state.browseLoading || accounts.isEmpty
                ? null
                : () => _fetch(reset: true),
            icon: const Icon(Icons.refresh),
          ),
        ],
        bottomNavigationBar: _buildBottomBar(
          theme,
          selectedAccount,
          asPage: true,
          shortWindow: shortWindow,
        ),
        body: content,
      );
    }

    if (isModalSheet) {
      return Padding(
        padding: EdgeInsets.only(bottom: media.viewInsets.bottom),
        child: SafeArea(
          child: Center(
            heightFactor: 1,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 840),
              child: SizedBox(
                width: double.infinity,
                height: availableHeight * (shortWindow ? 0.92 : 0.86),
                child: content,
              ),
            ),
          ),
        ),
      );
    }

    return SafeArea(
      child: LayoutBuilder(
        builder: (context, constraints) {
          final boundedHeight = constraints.hasBoundedHeight
              ? constraints.maxHeight
              : availableHeight * (shortWindow ? 0.92 : 0.86);
          return Center(
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 840),
              child: SizedBox(
                width: double.infinity,
                height: boundedHeight,
                child: content,
              ),
            ),
          );
        },
      ),
    );
  }

  Widget _buildControlsBar(
    ThemeData theme,
    AppState state,
    List<Account> accounts,
    String? selectedAccount, {
    required bool shortWindow,
  }) {
    final cs = theme.colorScheme;
    final mode = SegmentedButton<String>(
      segments: const [
        ButtonSegment(value: 'favorites', label: Text('收藏夹')),
        ButtonSegment(value: 'search', label: Text('搜索')),
      ],
      selected: {_kind},
      showSelectedIcon: false,
      onSelectionChanged: (s) {
        setState(() {
          _kind = s.first;
          _suggestions = const [];
        });
        _fetch(reset: true);
      },
    );
    final accountPicker = accounts.isEmpty
        ? null
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Text(
                '账号',
                style: theme.textTheme.labelMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                ),
              ),
              const SizedBox(width: 6),
              ChoiceField<String>(
                compact: true,
                isExpanded: false,
                isDense: true,
                value: selectedAccount,
                items: [
                  for (final a in accounts)
                    DropdownMenuItem(
                      value: a.name,
                      child: ConstrainedBox(
                        constraints: const BoxConstraints(maxWidth: 150),
                        child: Text(
                          a.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                    ),
                ],
                onChanged: state.browseLoading
                    ? null
                    : (v) {
                        setState(() => _account = v);
                        _fetch(reset: true);
                      },
              ),
            ],
          );
    final search = TextField(
      controller: _termController,
      focusNode: _searchFocus,
      textInputAction: TextInputAction.search,
      decoration: InputDecoration(
        isDense: true,
        hintText: '搜索关键词或标签',
        suffixIcon: IconButton(
          tooltip: '搜索',
          visualDensity: VisualDensity.compact,
          icon: const Icon(Icons.search_rounded),
          onPressed: _search,
        ),
      ),
      onChanged: _onSearchChanged,
      onSubmitted: (_) => _search(),
    );

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: 14,
        vertical: shortWindow ? 8 : 10,
      ),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final wideSearch = _kind == 'search' && constraints.maxWidth >= 680;
          if (wideSearch) {
            return Row(
              children: [
                mode,
                const SizedBox(width: 10),
                Expanded(child: search),
                if (accountPicker != null) ...[
                  const SizedBox(width: 10),
                  accountPicker,
                ],
              ],
            );
          }
          return Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              Wrap(
                spacing: 10,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [mode, ?accountPicker],
              ),
              if (_kind == 'search') ...[
                SizedBox(height: shortWindow ? 6 : 10),
                search,
              ],
            ],
          );
        },
      ),
    );
  }

  Widget _buildBottomBar(
    ThemeData theme,
    String? selectedAccount, {
    required bool asPage,
    required bool shortWindow,
  }) {
    final cs = theme.colorScheme;
    final bar = Padding(
      padding: EdgeInsets.symmetric(
        horizontal: 16,
        vertical: shortWindow ? 6 : 10,
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final summary = Text(
            '使用首页配置：${AppState.instance.homeSettings.label}'
            '${selectedAccount != null ? ' · $selectedAccount' : ''}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          );
          final add = FilledButton.icon(
            onPressed: _selected.isEmpty ? null : _enqueueSelected,
            icon: const Icon(Icons.playlist_add, size: 18),
            label: Text('加入所选（${_selected.length}）'),
          );
          if (constraints.maxWidth < 320) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                summary,
                const SizedBox(height: 6),
                Align(alignment: Alignment.centerRight, child: add),
              ],
            );
          }
          return Row(
            children: [
              Expanded(child: summary),
              const SizedBox(width: 12),
              add,
            ],
          );
        },
      ),
    );
    return DecoratedBox(
      decoration: BoxDecoration(
        color: cs.surface,
        border: Border(top: BorderSide(color: cs.outlineVariant)),
      ),
      child: asPage
          ? SafeArea(
              top: false,
              child: Center(
                heightFactor: 1,
                child: ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 840),
                  child: SizedBox(width: double.infinity, child: bar),
                ),
              ),
            )
          : bar,
    );
  }

  Widget _loadErrorView(BuildContext context, {required bool compact}) {
    return Padding(
      padding: const EdgeInsets.all(16),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Text(
            _loadError ?? '加载失败',
            maxLines: compact ? 2 : 5,
            overflow: TextOverflow.ellipsis,
            textAlign: TextAlign.center,
            style: TextStyle(color: Theme.of(context).colorScheme.error),
          ),
          const SizedBox(height: 8),
          TextButton.icon(
            onPressed: _fetch,
            icon: const Icon(Icons.refresh_rounded),
            label: const Text('重试'),
          ),
        ],
      ),
    );
  }
}
