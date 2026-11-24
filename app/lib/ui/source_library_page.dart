import 'package:flutter/material.dart';

import '../services/venera_library.dart';
import '../state.dart';

enum _SourceStep { catalog, work, chapters }

enum _WorkInputMode { search, direct }

class SourceLibraryPage extends StatefulWidget {
  const SourceLibraryPage({super.key});

  @override
  State<SourceLibraryPage> createState() => _SourceLibraryPageState();
}

class _SourceLibraryPageState extends State<SourceLibraryPage> {
  final TextEditingController _catalogFilterController =
      TextEditingController();
  final TextEditingController _searchController = TextEditingController();
  final TextEditingController _directInputController = TextEditingController();
  final TextEditingController _chapterFilterController =
      TextEditingController();

  _SourceStep _step = _SourceStep.catalog;

  // Step 1: 仓库与源目录
  List<String> _repositories = <String>[];
  String? _selectedRepository;
  bool _loadingRepositories = false;
  String? _repositoriesError;
  int _repoToken = 0;

  final Map<String, List<VeneraSource>> _catalogCache =
      <String, List<VeneraSource>>{};
  bool _loadingCatalog = false;
  String? _catalogError;
  int _catalogToken = 0;

  VeneraSource? _selectedSource;

  // Step 2: 搜索或直接输入
  _WorkInputMode _workInputMode = _WorkInputMode.search;
  String _activeSearchQuery = '';
  int _searchPage = 0;
  bool _hasSearched = false;
  bool _hasMoreSearchResults = false;
  List<VeneraBook> _searchResults = <VeneraBook>[];
  bool _searching = false;
  bool _loadingMoreSearch = false;
  String? _searchError;
  bool _searchErrorWasLoadMore = false;
  String? _directInputValidationError;
  int _searchToken = 0;

  // Step 3: 作品详情与章节提交
  String? _lastDetailsInput;
  String? _loadingDetailsBookId;
  bool _loadingDetails = false;
  String? _detailsError;
  int _detailsToken = 0;

  VeneraDetails? _details;
  bool _reverseChapters = false;
  final Set<int> _selectedChapterIndices = <int>{};
  final Set<int> _submittedChapterIndices = <int>{};
  bool _submittedWholeBook = false;

  bool _submitting = false;
  int _submitCompleted = 0;
  int _submitTotal = 0;
  String? _submitError;
  int _submitToken = 0;

  bool get _hasAnyBlockingBusy =>
      _loadingCatalog || _loadingDetails || _submitting;

  @override
  void initState() {
    super.initState();
    _loadRepositories();
  }

  @override
  void dispose() {
    _catalogFilterController.dispose();
    _searchController.dispose();
    _directInputController.dispose();
    _chapterFilterController.dispose();
    super.dispose();
  }

  Future<void> _loadRepositories() async {
    final token = ++_repoToken;
    setState(() {
      _loadingRepositories = true;
      _repositoriesError = null;
    });

    try {
      final list = await VeneraLibrary.instance.repositories();
      if (!mounted || token != _repoToken) return;
      final normalized = List<String>.from(list);
      setState(() {
        _repositories = normalized;
        if (_selectedRepository == null ||
            !normalized.contains(_selectedRepository)) {
          _selectedRepository = normalized.isNotEmpty ? normalized.first : null;
        }
        _loadingRepositories = false;
      });
    } catch (error) {
      if (!mounted || token != _repoToken) return;
      setState(() {
        _loadingRepositories = false;
        _repositoriesError = _formatError(error);
      });
    }
  }

  void _applyUpdatedRepositories(List<String> updated) {
    if (!mounted) return;
    final next = List<String>.from(updated);
    final selectedRemoved =
        _selectedRepository != null && !next.contains(_selectedRepository);
    if (selectedRemoved) {
      _catalogToken++;
    }
    setState(() {
      _repositories = next;
      _repositoriesError = null;
      _catalogCache.removeWhere((repo, _) => !next.contains(repo));
      if (selectedRemoved || _selectedRepository == null) {
        _selectedRepository = next.isNotEmpty ? next.first : null;
        _loadingCatalog = false;
        _catalogError = null;
        _catalogFilterController.clear();
      }
    });
  }

  Future<void> _openRepositoryManager() async {
    if (_submitting) return;
    await showDialog<void>(
      context: context,
      builder: (context) => _RepositoryManagerDialog(
        initialRepositories: _repositories,
        activeRepository: _selectedRepository,
        onRepositoriesChanged: _applyUpdatedRepositories,
      ),
    );
  }

  Future<void> _loadCatalog({String? repository}) async {
    final repo = repository ?? _selectedRepository;
    if (repo == null || repo.trim().isEmpty || _loadingCatalog) return;

    final token = ++_catalogToken;
    setState(() {
      _loadingCatalog = true;
      _catalogError = null;
    });

    try {
      final sources = await VeneraLibrary.instance.catalog(repo);
      if (!mounted || token != _catalogToken) return;
      setState(() {
        _catalogCache[repo] = List<VeneraSource>.from(sources);
        _loadingCatalog = false;
      });
    } catch (error) {
      if (!mounted || token != _catalogToken) return;
      setState(() {
        _loadingCatalog = false;
        _catalogError = _formatError(error);
      });
    }
  }

  void _onRepositoryChanged(String? value) {
    if (value == null || value == _selectedRepository) return;
    _catalogToken++;
    setState(() {
      _selectedRepository = value;
      _loadingCatalog = false;
      _catalogError = null;
      _catalogFilterController.clear();
    });
  }

  bool _isSameSource(VeneraSource a, VeneraSource b) {
    return a.key == b.key &&
        a.scriptUrl == b.scriptUrl &&
        a.version == b.version;
  }

  void _selectSource(VeneraSource source) {
    if (_submitting) return;
    final sameSource =
        _selectedSource != null && _isSameSource(_selectedSource!, source);
    if (!sameSource) {
      _searchToken++;
      _detailsToken++;
      _submitToken++;
      _searchController.clear();
      _directInputController.clear();
      _chapterFilterController.clear();
    }

    setState(() {
      _selectedSource = source;
      if (!sameSource) {
        _workInputMode = _WorkInputMode.search;
        _activeSearchQuery = '';
        _searchPage = 0;
        _hasSearched = false;
        _hasMoreSearchResults = false;
        _searchResults = <VeneraBook>[];
        _searching = false;
        _loadingMoreSearch = false;
        _searchError = null;
        _searchErrorWasLoadMore = false;
        _directInputValidationError = null;

        _lastDetailsInput = null;
        _loadingDetailsBookId = null;
        _loadingDetails = false;
        _detailsError = null;
        _details = null;
        _reverseChapters = false;
        _selectedChapterIndices.clear();
        _submittedChapterIndices.clear();
        _submittedWholeBook = false;
        _submitting = false;
        _submitCompleted = 0;
        _submitTotal = 0;
        _submitError = null;
      }
      _step = _SourceStep.work;
    });
  }

  Future<void> _runSearch({required bool reset}) async {
    final source = _selectedSource;
    if (source == null || _searching || _loadingMoreSearch || _loadingDetails) {
      return;
    }

    final query = reset ? _searchController.text.trim() : _activeSearchQuery;
    if (query.isEmpty) {
      setState(() {
        _searchError = '请输入搜索关键词，或切换到「ID / 链接」直接输入作品标识。';
        _searchErrorWasLoadMore = false;
      });
      return;
    }

    final nextPage = reset ? 1 : _searchPage + 1;
    final token = ++_searchToken;
    setState(() {
      if (reset) {
        _searching = true;
        _activeSearchQuery = query;
      } else {
        _loadingMoreSearch = true;
      }
      _searchError = null;
      _searchErrorWasLoadMore = !reset;
      _detailsError = null;
    });

    try {
      final results = await VeneraLibrary.instance.search(
        source,
        query,
        nextPage,
      );
      if (!mounted || token != _searchToken) return;

      if (reset) {
        setState(() {
          _searchResults = List<VeneraBook>.from(results);
          _searchPage = 1;
          _hasSearched = true;
          _hasMoreSearchResults = results.isNotEmpty;
          _searching = false;
        });
      } else {
        final existingIds = _searchResults.map((b) => b.id).toSet();
        final fresh = results
            .where((book) => !existingIds.contains(book.id))
            .toList();
        setState(() {
          _searchResults = <VeneraBook>[..._searchResults, ...fresh];
          _searchPage = nextPage;
          _hasMoreSearchResults = fresh.isNotEmpty;
          _loadingMoreSearch = false;
        });
        if (fresh.isEmpty) {
          _showSnackBar('没有更多搜索结果');
        }
      }
    } catch (error) {
      if (!mounted || token != _searchToken) return;
      setState(() {
        _searching = false;
        _loadingMoreSearch = false;
        _searchError = _formatError(error);
        _searchErrorWasLoadMore = !reset;
      });
    }
  }

  Future<void> _submitDirectInput() async {
    final value = _directInputController.text.trim();
    if (value.isEmpty) {
      setState(() {
        _directInputValidationError = '请输入作品 ID 或链接';
      });
      return;
    }
    setState(() {
      _directInputValidationError = null;
    });
    await _loadDetails(value);
  }

  Future<void> _loadDetails(
    String idOrUrl, {
    String? loadingBookId,
    bool stayOnCurrentStepOnSuccess = false,
  }) async {
    final source = _selectedSource;
    final trimmed = idOrUrl.trim();
    if (source == null || trimmed.isEmpty || _loadingDetails || _submitting) {
      return;
    }

    final token = ++_detailsToken;
    setState(() {
      _lastDetailsInput = trimmed;
      _loadingDetailsBookId = loadingBookId;
      _loadingDetails = true;
      _detailsError = null;
    });

    try {
      final result = await VeneraLibrary.instance.details(source, trimmed);
      if (!mounted || token != _detailsToken) return;

      _chapterFilterController.clear();
      setState(() {
        _details = result;
        _loadingDetails = false;
        _loadingDetailsBookId = null;
        _detailsError = null;
        _reverseChapters = false;
        _selectedChapterIndices.clear();
        if (result.chapters.length == 1) {
          _selectedChapterIndices.add(0);
        }
        _submittedChapterIndices.clear();
        _submittedWholeBook = false;
        _submitError = null;
        if (!stayOnCurrentStepOnSuccess) {
          _step = _SourceStep.chapters;
        }
      });
    } catch (error) {
      if (!mounted || token != _detailsToken) return;
      setState(() {
        _loadingDetails = false;
        _loadingDetailsBookId = null;
        _detailsError = _formatError(error);
      });
    }
  }

  Future<void> _openSourceSettings() async {
    final source = _selectedSource;
    if (source == null || _submitting) return;
    final saved = await showDialog<bool>(
      context: context,
      builder: (context) => _SourceSettingsDialog(source: source),
    );
    if (!mounted) return;
    if (saved == true) {
      _showSnackBar('源设置已保存');
    }
  }

  Future<void> _openSourceLogin() async {
    final source = _selectedSource;
    if (source == null || _submitting) return;
    final loggedIn = await showDialog<bool>(
      context: context,
      builder: (context) => _SourceLoginDialog(source: source),
    );
    if (!mounted) return;
    if (loggedIn == true) {
      _showSnackBar('源登录成功');
    }
  }

  String _buildSubmitTitle(VeneraDetails details, VeneraBook? chapter) {
    final bookTitle = details.title.trim().isNotEmpty
        ? details.title.trim()
        : details.id;
    if (chapter == null) {
      return bookTitle;
    }
    final chapterTitle = chapter.title.trim().isNotEmpty
        ? chapter.title.trim()
        : chapter.id;
    return '$bookTitle - $chapterTitle';
  }

  List<int> _visibleChapterIndices(List<VeneraBook> chapters) {
    final filter = _chapterFilterController.text.trim().toLowerCase();
    final indices = <int>[];
    for (var i = 0; i < chapters.length; i++) {
      final chapter = chapters[i];
      if (filter.isEmpty ||
          chapter.title.toLowerCase().contains(filter) ||
          chapter.id.toLowerCase().contains(filter)) {
        indices.add(i);
      }
    }
    if (_reverseChapters) {
      return indices.reversed.toList();
    }
    return indices;
  }

  List<int> _orderedSelectedChapterIndices(List<VeneraBook> chapters) {
    final ordered = _selectedChapterIndices
        .where((i) => i >= 0 && i < chapters.length)
        .toList()
      ..sort();
    return _reverseChapters ? ordered.reversed.toList() : ordered;
  }

  Future<void> _submitToQueue() async {
    final source = _selectedSource;
    final details = _details;
    if (source == null || details == null || _submitting || _loadingDetails) {
      return;
    }

    final hasChapters = details.chapters.isNotEmpty;
    final indices = hasChapters
        ? _orderedSelectedChapterIndices(details.chapters)
        : <int>[];
    if (hasChapters && indices.isEmpty) {
      _showSnackBar('请至少选择一个章节');
      return;
    }

    final token = ++_submitToken;
    setState(() {
      _submitting = true;
      _submitError = null;
      _submitCompleted = 0;
      _submitTotal = hasChapters ? indices.length : 1;
    });

    var succeededCount = 0;
    try {
      if (!hasChapters) {
        final title = _buildSubmitTitle(details, null);
        await AppState.instance.submitSource(
          source,
          details.id,
          null,
          title,
          AppState.instance.homeSettings.toOptions(),
        );
        if (!mounted || token != _submitToken) return;
        setState(() {
          _submitCompleted = 1;
          _submittedWholeBook = true;
          _submitting = false;
        });
        _showSnackBar('已提交「$title」到队列');
        return;
      }

      for (final index in indices) {
        final chapter = details.chapters[index];
        final title = _buildSubmitTitle(details, chapter);
        await AppState.instance.submitSource(
          source,
          details.id,
          chapter.id,
          title,
          AppState.instance.homeSettings.toOptions(),
        );
        if (!mounted || token != _submitToken) return;
        succeededCount++;
        setState(() {
          _submitCompleted = succeededCount;
          _submittedChapterIndices.add(index);
          _selectedChapterIndices.remove(index);
        });
      }

      if (!mounted || token != _submitToken) return;
      setState(() {
        _submitting = false;
      });
      _showSnackBar('已提交 $succeededCount 个章节到队列');
    } catch (error) {
      if (!mounted || token != _submitToken) return;
      final detailMsg = _formatError(error);
      final prefix = succeededCount > 0
          ? '已提交 $succeededCount 项，剩余项提交失败：'
          : '提交到队列失败：';
      setState(() {
        _submitting = false;
        _submitError = '$prefix$detailMsg';
      });
    }
  }

  void _goToStep(_SourceStep target) {
    if (_submitting || _loadingDetails) return;
    if (target == _SourceStep.work && _selectedSource == null) return;
    if (target == _SourceStep.chapters &&
        (_selectedSource == null || _details == null)) {
      return;
    }
    setState(() {
      _step = target;
    });
  }

  void _goPreviousStep() {
    if (_step == _SourceStep.chapters) {
      _goToStep(_SourceStep.work);
    } else if (_step == _SourceStep.work) {
      _goToStep(_SourceStep.catalog);
    }
  }

  void _showSnackBar(String message) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.of(context);
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(message),
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text(
          'Venera 源库',
          maxLines: 1,
          overflow: TextOverflow.ellipsis,
        ),
        actions: <Widget>[
          IconButton(
            tooltip: '管理仓库',
            onPressed: _submitting ? null : _openRepositoryManager,
            icon: const Icon(Icons.storage_outlined),
          ),
        ],
      ),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            const maxContentWidth = 820.0;
            final horizontalPadding = constraints.maxWidth > maxContentWidth + 32
                ? (constraints.maxWidth - maxContentWidth) / 2
                : 16.0;

            return Column(
              children: <Widget>[
                Padding(
                  padding: EdgeInsets.fromLTRB(
                    horizontalPadding,
                    8,
                    horizontalPadding,
                    8,
                  ),
                  child: _StepIndicatorBar(
                    currentStep: _step,
                    canOpenWork: _selectedSource != null,
                    canOpenChapters:
                        _selectedSource != null && _details != null,
                    disabled: _submitting || _loadingDetails,
                    onStepTap: _goToStep,
                  ),
                ),
                if (_loadingRepositories ||
                    _loadingCatalog ||
                    _searching ||
                    _loadingMoreSearch ||
                    _loadingDetails ||
                    _submitting)
                  const LinearProgressIndicator(minHeight: 2)
                else
                  const SizedBox(height: 2),
                Expanded(
                  child: CustomScrollView(
                    slivers: _buildStepSlivers(horizontalPadding),
                  ),
                ),
                _buildBottomBar(horizontalPadding),
              ],
            );
          },
        ),
      ),
    );
  }

  List<Widget> _buildStepSlivers(double horizontalPadding) {
    switch (_step) {
      case _SourceStep.catalog:
        return _buildCatalogStepSlivers(horizontalPadding);
      case _SourceStep.work:
        return _buildWorkStepSlivers(horizontalPadding);
      case _SourceStep.chapters:
        return _buildChaptersStepSlivers(horizontalPadding);
    }
  }

  List<Widget> _buildCatalogStepSlivers(double horizontalPadding) {
    final repo = _selectedRepository;
    final hasLoadedCatalog = repo != null && _catalogCache.containsKey(repo);
    final rawSources = hasLoadedCatalog
        ? _catalogCache[repo]!
        : const <VeneraSource>[];
    final filter = _catalogFilterController.text.trim().toLowerCase();
    final filteredSources = filter.isEmpty
        ? rawSources
        : rawSources.where((source) {
            return source.name.toLowerCase().contains(filter) ||
                source.key.toLowerCase().contains(filter) ||
                source.version.toLowerCase().contains(filter);
          }).toList();

    final slivers = <Widget>[
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          12,
          horizontalPadding,
          12,
        ),
        sliver: SliverToBoxAdapter(
          child: _buildRepositoryCard(hasLoadedCatalog),
        ),
      ),
    ];

    if (_repositoriesError != null) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            0,
            horizontalPadding,
            12,
          ),
          sliver: SliverToBoxAdapter(
            child: _ErrorBanner(
              title: '读取本地仓库配置失败',
              message: _repositoriesError!,
              onRetry: _loadingRepositories ? null : _loadRepositories,
            ),
          ),
        ),
      );
    }

    if (_catalogError != null) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            0,
            horizontalPadding,
            12,
          ),
          sliver: SliverToBoxAdapter(
            child: _ErrorBanner(
              title: '加载源目录失败',
              message: _catalogError!,
              onRetry: _loadingCatalog ? null : () => _loadCatalog(),
            ),
          ),
        ),
      );
    }

    if (_loadingRepositories && _repositories.isEmpty) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPadding,
            vertical: 24,
          ),
          sliver: const SliverToBoxAdapter(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  CircularProgressIndicator(),
                  SizedBox(height: 12),
                  Text('正在读取仓库配置...'),
                ],
              ),
            ),
          ),
        ),
      );
      return slivers;
    }

    if (_repositories.isEmpty) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPadding,
            vertical: 8,
          ),
          sliver: SliverToBoxAdapter(
            child: _EmptyStateCard(
              icon: Icons.folder_off_outlined,
              title: '尚未配置 Venera 仓库',
              description: '请点击「管理仓库」添加您信任的仓库配置后再加载源目录。',
              actionLabel: '管理仓库',
              onAction: _openRepositoryManager,
            ),
          ),
        ),
      );
      return slivers;
    }

    if (_loadingCatalog && !hasLoadedCatalog) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPadding,
            vertical: 28,
          ),
          sliver: const SliverToBoxAdapter(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  CircularProgressIndicator(),
                  SizedBox(height: 12),
                  Text('正在获取源目录...'),
                ],
              ),
            ),
          ),
        ),
      );
      return slivers;
    }

    if (!hasLoadedCatalog) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPadding,
            vertical: 8,
          ),
          sliver: SliverToBoxAdapter(
            child: _EmptyStateCard(
              icon: Icons.cloud_download_outlined,
              title: '点击加载当前仓库目录',
              description: '为避免无意网络访问，仅在您手动点击「加载目录」时获取远程源列表。',
              actionLabel: '加载目录',
              onAction: _loadingCatalog ? null : () => _loadCatalog(),
            ),
          ),
        ),
      );
      return slivers;
    }

    if (rawSources.isEmpty) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPadding,
            vertical: 8,
          ),
          sliver: SliverToBoxAdapter(
            child: _EmptyStateCard(
              icon: Icons.inbox_outlined,
              title: '当前仓库暂无可用源',
              description: '可以刷新目录或切换到其他已信任的仓库。',
              actionLabel: '重新加载',
              onAction: _loadingCatalog ? null : () => _loadCatalog(),
            ),
          ),
        ),
      );
      return slivers;
    }

    slivers.add(
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          0,
          horizontalPadding,
          12,
        ),
        sliver: SliverToBoxAdapter(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              TextField(
                controller: _catalogFilterController,
                decoration: InputDecoration(
                  labelText: '筛选源',
                  hintText: '按名称、标识或版本过滤',
                  prefixIcon: const Icon(Icons.filter_list),
                  border: const OutlineInputBorder(),
                  isDense: true,
                  suffixIcon: _catalogFilterController.text.isEmpty
                      ? null
                      : IconButton(
                          tooltip: '清空筛选',
                          onPressed: () {
                            _catalogFilterController.clear();
                            setState(() {});
                          },
                          icon: const Icon(Icons.clear),
                        ),
                ),
                onChanged: (_) => setState(() {}),
              ),
              const SizedBox(height: 8),
              Text(
                filter.isEmpty
                    ? '共 ${rawSources.length} 个源，点击进入作品查找'
                    : '筛选结果：${filteredSources.length} / ${rawSources.length} 个源',
                style: Theme.of(context).textTheme.bodySmall?.copyWith(
                  color: Theme.of(context).colorScheme.onSurfaceVariant,
                ),
              ),
            ],
          ),
        ),
      ),
    );

    if (filteredSources.isEmpty) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPadding,
            vertical: 8,
          ),
          sliver: SliverToBoxAdapter(
            child: _EmptyStateCard(
              icon: Icons.search_off_outlined,
              title: '没有匹配的源',
              description: '尝试修改筛选关键词或清空筛选条件。',
              actionLabel: '清空筛选',
              onAction: () {
                _catalogFilterController.clear();
                setState(() {});
              },
            ),
          ),
        ),
      );
      return slivers;
    }

    slivers.add(
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          0,
          horizontalPadding,
          20,
        ),
        sliver: SliverList(
          delegate: SliverChildBuilderDelegate(
            (context, index) {
              final source = filteredSources[index];
              final selected =
                  _selectedSource != null &&
                  _isSameSource(_selectedSource!, source);
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: _SourceTile(
                  source: source,
                  selected: selected,
                  onTap: () => _selectSource(source),
                ),
              );
            },
            childCount: filteredSources.length,
          ),
        ),
      ),
    );

    return slivers;
  }

  Widget _buildRepositoryCard(bool hasLoadedCatalog) {
    final theme = Theme.of(context);
    final selectedRepo =
        _repositories.contains(_selectedRepository) ? _selectedRepository : null;

    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.bookmarks_outlined,
                size: 20,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '源仓库配置',
                  style: theme.textTheme.titleMedium,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
          ),
          const SizedBox(height: 8),
          Text(
            '仅在主动操作时访问网络；请仅使用您信任的仓库配置。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),
          if (_repositories.isNotEmpty)
            InputDecorator(
              decoration: const InputDecoration(
                labelText: '当前仓库',
                border: OutlineInputBorder(),
                isDense: true,
                contentPadding: EdgeInsets.symmetric(
                  horizontal: 12,
                  vertical: 4,
                ),
              ),
              child: DropdownButtonHideUnderline(
                child: DropdownButton<String>(
                  isExpanded: true,
                  value: selectedRepo,
                  items: _repositories.map((repo) {
                    return DropdownMenuItem<String>(
                      value: repo,
                      child: Text(
                        repo,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    );
                  }).toList(),
                  onChanged: _loadingCatalog ? null : _onRepositoryChanged,
                ),
              ),
            ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              FilledButton.icon(
                onPressed: selectedRepo == null || _loadingCatalog
                    ? null
                    : () => _loadCatalog(),
                icon: _loadingCatalog
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : Icon(
                        hasLoadedCatalog
                            ? Icons.refresh
                            : Icons.cloud_download_outlined,
                      ),
                label: Text(hasLoadedCatalog ? '刷新目录' : '加载目录'),
              ),
              OutlinedButton.icon(
                onPressed: _submitting ? null : _openRepositoryManager,
                icon: const Icon(Icons.edit_outlined),
                label: const Text('管理仓库'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  List<Widget> _buildWorkStepSlivers(double horizontalPadding) {
    final source = _selectedSource;
    if (source == null) {
      return <Widget>[
        SliverPadding(
          padding: EdgeInsets.all(horizontalPadding),
          sliver: SliverToBoxAdapter(
            child: _EmptyStateCard(
              icon: Icons.extension_off_outlined,
              title: '尚未选择源',
              description: '请先返回上一步选择一个 Venera 源。',
              actionLabel: '返回选择源',
              onAction: () => _goToStep(_SourceStep.catalog),
            ),
          ),
        ),
      ];
    }

    final slivers = <Widget>[
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          12,
          horizontalPadding,
          12,
        ),
        sliver: SliverToBoxAdapter(
          child: _buildSelectedSourceHeader(source),
        ),
      ),
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          0,
          horizontalPadding,
          12,
        ),
        sliver: SliverToBoxAdapter(
          child: SegmentedButton<_WorkInputMode>(
            segments: const <ButtonSegment<_WorkInputMode>>[
              ButtonSegment<_WorkInputMode>(
                value: _WorkInputMode.search,
                icon: Icon(Icons.search),
                label: Text(
                  '搜索作品',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              ButtonSegment<_WorkInputMode>(
                value: _WorkInputMode.direct,
                icon: Icon(Icons.link),
                label: Text(
                  'ID / 链接',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
            ],
            selected: <_WorkInputMode>{_workInputMode},
            onSelectionChanged: (selection) {
              if (selection.isEmpty) return;
              setState(() {
                _workInputMode = selection.first;
                _directInputValidationError = null;
              });
            },
          ),
        ),
      ),
    ];

    if (_detailsError != null) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            0,
            horizontalPadding,
            12,
          ),
          sliver: SliverToBoxAdapter(
            child: _ErrorBanner(
              title: '获取作品详情失败',
              message: _detailsError!,
              onRetry: _loadingDetails || _lastDetailsInput == null
                  ? null
                  : () => _loadDetails(_lastDetailsInput!),
            ),
          ),
        ),
      );
    }

    if (_workInputMode == _WorkInputMode.direct) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            0,
            horizontalPadding,
            20,
          ),
          sliver: SliverToBoxAdapter(
            child: _buildDirectInputCard(),
          ),
        ),
      );
      return slivers;
    }

    slivers.add(
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          0,
          horizontalPadding,
          12,
        ),
        sliver: SliverToBoxAdapter(
          child: _buildSearchInputCard(),
        ),
      ),
    );

    if (_searchError != null) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            0,
            horizontalPadding,
            12,
          ),
          sliver: SliverToBoxAdapter(
            child: _ErrorBanner(
              title: _searchErrorWasLoadMore ? '加载更多结果失败' : '搜索失败',
              message: _searchError!,
              onRetry: _searching || _loadingMoreSearch
                  ? null
                  : () => _runSearch(reset: !_searchErrorWasLoadMore),
              secondaryLabel: '改用 ID / 链接',
              onSecondary: () {
                setState(() {
                  _workInputMode = _WorkInputMode.direct;
                });
              },
            ),
          ),
        ),
      );
    }

    if (_searching) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPadding,
            vertical: 28,
          ),
          sliver: const SliverToBoxAdapter(
            child: Center(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  CircularProgressIndicator(),
                  SizedBox(height: 12),
                  Text('正在搜索作品...'),
                ],
              ),
            ),
          ),
        ),
      );
      return slivers;
    }

    if (!_hasSearched) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPadding,
            vertical: 8,
          ),
          sliver: SliverToBoxAdapter(
            child: _EmptyStateCard(
              icon: Icons.manage_search_outlined,
              title: '输入关键词开始搜索',
              description: '如果该源未实现搜索功能，可随时切换到「ID / 链接」直接输入作品 ID 或详情页地址。',
              actionLabel: '改用 ID / 链接输入',
              onAction: () {
                setState(() {
                  _workInputMode = _WorkInputMode.direct;
                });
              },
            ),
          ),
        ),
      );
      return slivers;
    }

    if (_searchResults.isEmpty) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPadding,
            vertical: 8,
          ),
          sliver: SliverToBoxAdapter(
            child: _EmptyStateCard(
              icon: Icons.search_off_outlined,
              title: '未找到匹配作品',
              description: '可尝试更换关键词，或切换到「ID / 链接」直接获取作品详情。',
              actionLabel: '改用 ID / 链接输入',
              onAction: () {
                setState(() {
                  _workInputMode = _WorkInputMode.direct;
                });
              },
            ),
          ),
        ),
      );
      return slivers;
    }

    slivers.add(
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          0,
          horizontalPadding,
          8,
        ),
        sliver: SliverToBoxAdapter(
          child: Text(
            '关键词「$_activeSearchQuery」：已加载 ${_searchResults.length} 项（第 $_searchPage 页）',
            style: Theme.of(context).textTheme.bodySmall?.copyWith(
              color: Theme.of(context).colorScheme.onSurfaceVariant,
            ),
          ),
        ),
      ),
    );

    slivers.add(
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          0,
          horizontalPadding,
          8,
        ),
        sliver: SliverList(
          delegate: SliverChildBuilderDelegate(
            (context, index) {
              final book = _searchResults[index];
              final isLoadingThis =
                  _loadingDetails && _loadingDetailsBookId == book.id;
              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: _BookTile(
                  book: book,
                  loading: isLoadingThis,
                  enabled: !_loadingDetails && !_submitting,
                  onTap: () => _loadDetails(
                    book.id,
                    loadingBookId: book.id,
                  ),
                ),
              );
            },
            childCount: _searchResults.length,
          ),
        ),
      ),
    );

    slivers.add(
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          4,
          horizontalPadding,
          24,
        ),
        sliver: SliverToBoxAdapter(
          child: Center(
            child: _hasMoreSearchResults
                ? OutlinedButton.icon(
                    onPressed: _loadingMoreSearch || _loadingDetails
                        ? null
                        : () => _runSearch(reset: false),
                    icon: _loadingMoreSearch
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.expand_more),
                    label: Text(
                      _loadingMoreSearch
                          ? '正在加载第 ${_searchPage + 1} 页...'
                          : '加载下一页（第 ${_searchPage + 1} 页）',
                    ),
                  )
                : Text(
                    '已显示全部加载结果',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
          ),
        ),
      ),
    );

    return slivers;
  }

  Widget _buildSelectedSourceHeader(VeneraSource source) {
    final theme = Theme.of(context);
    final displayName =
        source.name.trim().isNotEmpty ? source.name.trim() : source.key;
    final versionLabel = _formatVersion(source.version);

    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Row(
            children: <Widget>[
              Icon(
                Icons.extension_outlined,
                size: 20,
                color: theme.colorScheme.primary,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  displayName,
                  style: theme.textTheme.titleMedium,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                ),
              ),
              if (versionLabel.isNotEmpty) ...<Widget>[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: theme.colorScheme.secondaryContainer,
                    borderRadius: BorderRadius.circular(999),
                  ),
                  child: Text(
                    versionLabel,
                    style: theme.textTheme.labelSmall?.copyWith(
                      color: theme.colorScheme.onSecondaryContainer,
                    ),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 4),
          Text(
            '标识：${source.key}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton.icon(
                onPressed: _hasAnyBlockingBusy ? null : _openSourceSettings,
                icon: const Icon(Icons.tune, size: 18),
                label: const Text('源设置'),
              ),
              OutlinedButton.icon(
                onPressed: _hasAnyBlockingBusy ? null : _openSourceLogin,
                icon: const Icon(Icons.login, size: 18),
                label: const Text('源登录'),
              ),
              TextButton.icon(
                onPressed: _hasAnyBlockingBusy
                    ? null
                    : () => _goToStep(_SourceStep.catalog),
                icon: const Icon(Icons.swap_horiz, size: 18),
                label: const Text('切换源'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildSearchInputCard() {
    return _SectionCard(
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: <Widget>[
          Expanded(
            child: TextField(
              controller: _searchController,
              enabled: !_searching && !_loadingDetails,
              textInputAction: TextInputAction.search,
              decoration: InputDecoration(
                labelText: '搜索关键词',
                hintText: '输入标题、作者或标签',
                border: const OutlineInputBorder(),
                isDense: true,
                suffixIcon: _searchController.text.isEmpty
                    ? null
                    : IconButton(
                        tooltip: '清空',
                        onPressed: _searching
                            ? null
                            : () {
                                _searchController.clear();
                                setState(() {});
                              },
                        icon: const Icon(Icons.clear),
                      ),
              ),
              onChanged: (_) => setState(() {}),
              onSubmitted: (_) => _runSearch(reset: true),
            ),
          ),
          const SizedBox(width: 8),
          FilledButton(
            onPressed: _searching || _loadingMoreSearch || _loadingDetails
                ? null
                : () => _runSearch(reset: true),
            style: FilledButton.styleFrom(
              minimumSize: const Size(68, 48),
            ),
            child: const Text('搜索'),
          ),
        ],
      ),
    );
  }

  Widget _buildDirectInputCard() {
    final theme = Theme.of(context);
    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '直接输入作品 ID 或链接',
            style: theme.textTheme.titleSmall,
          ),
          const SizedBox(height: 6),
          Text(
            '适合已知作品标识/详情页网址，或当前源不支持关键词搜索的情况。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _directInputController,
            enabled: !_loadingDetails && !_submitting,
            textInputAction: TextInputAction.go,
            decoration: InputDecoration(
              labelText: '作品 ID 或详情链接',
              hintText: '例如：123456 或 https://...',
              errorText: _directInputValidationError,
              border: const OutlineInputBorder(),
              isDense: true,
              suffixIcon: _directInputController.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: '清空',
                      onPressed: _loadingDetails
                          ? null
                          : () {
                              _directInputController.clear();
                              setState(() {
                                _directInputValidationError = null;
                              });
                            },
                      icon: const Icon(Icons.clear),
                    ),
            ),
            onChanged: (_) {
              setState(() {
                if (_directInputValidationError != null) {
                  _directInputValidationError = null;
                }
              });
            },
            onSubmitted: (_) => _submitDirectInput(),
          ),
          const SizedBox(height: 12),
          Align(
            alignment: Alignment.centerLeft,
            child: FilledButton.icon(
              onPressed: _loadingDetails || _submitting
                  ? null
                  : _submitDirectInput,
              icon: _loadingDetails
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.arrow_forward),
              label: Text(_loadingDetails ? '正在获取详情...' : '获取作品详情'),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildChaptersStepSlivers(double horizontalPadding) {
    final source = _selectedSource;
    final details = _details;
    if (source == null || details == null) {
      return <Widget>[
        SliverPadding(
          padding: EdgeInsets.all(horizontalPadding),
          sliver: SliverToBoxAdapter(
            child: _EmptyStateCard(
              icon: Icons.menu_book_outlined,
              title: '尚未选择作品',
              description: '请先返回上一步搜索作品或输入作品 ID / 链接。',
              actionLabel: '返回查找作品',
              onAction: () => _goToStep(
                _selectedSource == null
                    ? _SourceStep.catalog
                    : _SourceStep.work,
              ),
            ),
          ),
        ),
      ];
    }

    final chapters = details.chapters;
    final visibleIndices = _visibleChapterIndices(chapters);
    final bookTitle = details.title.trim().isNotEmpty
        ? details.title.trim()
        : details.id;

    final slivers = <Widget>[
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          12,
          horizontalPadding,
          12,
        ),
        sliver: SliverToBoxAdapter(
          child: _buildDetailsSummaryCard(source, details, bookTitle),
        ),
      ),
    ];

    if (_detailsError != null) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            0,
            horizontalPadding,
            12,
          ),
          sliver: SliverToBoxAdapter(
            child: _ErrorBanner(
              title: '刷新作品详情失败',
              message: _detailsError!,
              onRetry: _loadingDetails
                  ? null
                  : () => _loadDetails(
                        _lastDetailsInput ?? details.id,
                        stayOnCurrentStepOnSuccess: true,
                      ),
            ),
          ),
        ),
      );
    }

    if (_submitting) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            0,
            horizontalPadding,
            12,
          ),
          sliver: SliverToBoxAdapter(
            child: _SectionCard(
              child: Row(
                children: <Widget>[
                  const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 12),
                  Expanded(
                    child: Text(
                      _submitTotal > 1
                          ? '正在提交章节到队列（$_submitCompleted / $_submitTotal）...'
                          : '正在提交任务到队列...',
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
    }

    if (_submitError != null) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            0,
            horizontalPadding,
            12,
          ),
          sliver: SliverToBoxAdapter(
            child: _ErrorBanner(
              title: '提交队列出错',
              message: _submitError!,
              onRetry: _submitting ? null : _submitToQueue,
            ),
          ),
        ),
      );
    }

    if (chapters.isEmpty) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.fromLTRB(
            horizontalPadding,
            0,
            horizontalPadding,
            24,
          ),
          sliver: SliverToBoxAdapter(
            child: _SectionCard(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Row(
                    children: <Widget>[
                      Icon(
                        Icons.auto_stories_outlined,
                        color: Theme.of(context).colorScheme.primary,
                      ),
                      const SizedBox(width: 8),
                      Expanded(
                        child: Text(
                          '整本作品（无分章节）',
                          style: Theme.of(context).textTheme.titleSmall,
                        ),
                      ),
                      if (_submittedWholeBook)
                        _StatusBadge(
                          label: '已提交',
                          color: Theme.of(context).colorScheme.primaryContainer,
                          textColor:
                              Theme.of(context).colorScheme.onPrimaryContainer,
                        ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    '提交后将以标题「$bookTitle」直接加入现有下载队列，并使用当前首页转换设置。',
                    style: Theme.of(context).textTheme.bodySmall?.copyWith(
                      color: Theme.of(context).colorScheme.onSurfaceVariant,
                    ),
                  ),
                ],
              ),
            ),
          ),
        ),
      );
      return slivers;
    }

    slivers.add(
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          0,
          horizontalPadding,
          12,
        ),
        sliver: SliverToBoxAdapter(
          child: _buildChapterToolbarCard(chapters, visibleIndices),
        ),
      ),
    );

    if (visibleIndices.isEmpty) {
      slivers.add(
        SliverPadding(
          padding: EdgeInsets.symmetric(
            horizontal: horizontalPadding,
            vertical: 8,
          ),
          sliver: SliverToBoxAdapter(
            child: _EmptyStateCard(
              icon: Icons.filter_alt_off_outlined,
              title: '没有匹配的章节',
              description: '可修改筛选条件或清空筛选查看全部章节。',
              actionLabel: '清空筛选',
              onAction: () {
                _chapterFilterController.clear();
                setState(() {});
              },
            ),
          ),
        ),
      );
      return slivers;
    }

    slivers.add(
      SliverPadding(
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          0,
          horizontalPadding,
          24,
        ),
        sliver: SliverList(
          delegate: SliverChildBuilderDelegate(
            (context, listIndex) {
              final chapterIndex = visibleIndices[listIndex];
              final chapter = chapters[chapterIndex];
              final selected = _selectedChapterIndices.contains(chapterIndex);
              final submitted = _submittedChapterIndices.contains(chapterIndex);
              final chapterTitle = chapter.title.trim().isNotEmpty
                  ? chapter.title.trim()
                  : chapter.id;
              final theme = Theme.of(context);

              return Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Material(
                  color: selected
                      ? theme.colorScheme.primaryContainer.withAlpha(80)
                      : theme.colorScheme.surface,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(12),
                    side: BorderSide(
                      color: selected
                          ? theme.colorScheme.primary
                          : theme.colorScheme.outlineVariant,
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: CheckboxListTile(
                    value: selected,
                    controlAffinity: ListTileControlAffinity.leading,
                    dense: true,
                    onChanged: _submitting
                        ? null
                        : (checked) {
                            setState(() {
                              if (checked == true) {
                                _selectedChapterIndices.add(chapterIndex);
                              } else {
                                _selectedChapterIndices.remove(chapterIndex);
                              }
                            });
                          },
                    title: Text(
                      chapterTitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    subtitle: Text(
                      'ID：${chapter.id}',
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
                    ),
                    secondary: submitted
                        ? _StatusBadge(
                            label: '已提交',
                            color: theme.colorScheme.secondaryContainer,
                            textColor: theme.colorScheme.onSecondaryContainer,
                          )
                        : null,
                  ),
                ),
              );
            },
            childCount: visibleIndices.length,
          ),
        ),
      ),
    );

    return slivers;
  }

  Widget _buildDetailsSummaryCard(
    VeneraSource source,
    VeneraDetails details,
    String bookTitle,
  ) {
    final theme = Theme.of(context);
    final sourceName =
        source.name.trim().isNotEmpty ? source.name.trim() : source.key;

    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            bookTitle,
            style: theme.textTheme.titleMedium,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 6),
          Text(
            '来源：$sourceName',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 2),
          Text(
            '作品 ID：${details.id}',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton.icon(
                onPressed: _loadingDetails || _submitting
                    ? null
                    : () => _loadDetails(
                          _lastDetailsInput ?? details.id,
                          stayOnCurrentStepOnSuccess: true,
                        ),
                icon: const Icon(Icons.refresh, size: 18),
                label: const Text('刷新详情'),
              ),
              OutlinedButton.icon(
                onPressed: _hasAnyBlockingBusy ? null : _openSourceSettings,
                icon: const Icon(Icons.tune, size: 18),
                label: const Text('源设置'),
              ),
              OutlinedButton.icon(
                onPressed: _hasAnyBlockingBusy ? null : _openSourceLogin,
                icon: const Icon(Icons.login, size: 18),
                label: const Text('源登录'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildChapterToolbarCard(
    List<VeneraBook> chapters,
    List<int> visibleIndices,
  ) {
    final theme = Theme.of(context);
    return _SectionCard(
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: <Widget>[
          Text(
            '章节选择（共 ${chapters.length} 章，已选 ${_selectedChapterIndices.length} 章）',
            style: theme.textTheme.titleSmall,
          ),
          const SizedBox(height: 4),
          Text(
            '提交时会将作品名与章节名组合作为任务标题，并使用当前首页下载设置。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          const SizedBox(height: 10),
          TextField(
            controller: _chapterFilterController,
            enabled: !_submitting,
            decoration: InputDecoration(
              labelText: '筛选章节',
              hintText: '输入章节标题或 ID',
              prefixIcon: const Icon(Icons.filter_list),
              border: const OutlineInputBorder(),
              isDense: true,
              suffixIcon: _chapterFilterController.text.isEmpty
                  ? null
                  : IconButton(
                      tooltip: '清空筛选',
                      onPressed: _submitting
                          ? null
                          : () {
                              _chapterFilterController.clear();
                              setState(() {});
                            },
                      icon: const Icon(Icons.clear),
                    ),
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: <Widget>[
              OutlinedButton(
                onPressed: _submitting || visibleIndices.isEmpty
                    ? null
                    : () {
                        setState(() {
                          _selectedChapterIndices.addAll(visibleIndices);
                        });
                      },
                child: const Text('全选当前'),
              ),
              OutlinedButton(
                onPressed: _submitting || visibleIndices.isEmpty
                    ? null
                    : () {
                        setState(() {
                          for (final idx in visibleIndices) {
                            if (_selectedChapterIndices.contains(idx)) {
                              _selectedChapterIndices.remove(idx);
                            } else {
                              _selectedChapterIndices.add(idx);
                            }
                          }
                        });
                      },
                child: const Text('反选'),
              ),
              OutlinedButton(
                onPressed: _submitting || _selectedChapterIndices.isEmpty
                    ? null
                    : () {
                        setState(() {
                          _selectedChapterIndices.clear();
                        });
                      },
                child: const Text('清空选择'),
              ),
              OutlinedButton.icon(
                onPressed: _submitting
                    ? null
                    : () {
                        setState(() {
                          _reverseChapters = !_reverseChapters;
                        });
                      },
                icon: const Icon(Icons.swap_vert, size: 18),
                label: Text(_reverseChapters ? '切换正序' : '切换倒序'),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildBottomBar(double horizontalPadding) {
    final theme = Theme.of(context);

    if (_step == _SourceStep.catalog) {
      if (_selectedSource == null) {
        return const SizedBox.shrink();
      }
      final name = _selectedSource!.name.trim().isNotEmpty
          ? _selectedSource!.name.trim()
          : _selectedSource!.key;
      return _BottomActionBar(
        horizontalPadding: horizontalPadding,
        child: Row(
          children: <Widget>[
            Expanded(
              child: Text(
                '当前已选：$name',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: theme.colorScheme.onSurfaceVariant,
                ),
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
            const SizedBox(width: 12),
            FilledButton.icon(
              onPressed: _loadingCatalog
                  ? null
                  : () => _goToStep(_SourceStep.work),
              icon: const Icon(Icons.arrow_forward),
              label: const Text('继续查找'),
            ),
          ],
        ),
      );
    }

    if (_step == _SourceStep.work) {
      return _BottomActionBar(
        horizontalPadding: horizontalPadding,
        child: Row(
          children: <Widget>[
            OutlinedButton.icon(
              onPressed: _hasAnyBlockingBusy ? null : _goPreviousStep,
              icon: const Icon(Icons.arrow_back),
              label: const Text('上一步'),
            ),
            const Spacer(),
            if (_details != null)
              Flexible(
                child: FilledButton.tonalIcon(
                  onPressed: _hasAnyBlockingBusy
                      ? null
                      : () => _goToStep(_SourceStep.chapters),
                  icon: const Icon(Icons.arrow_forward),
                  label: const Text(
                    '返回已打开作品',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
              ),
          ],
        ),
      );
    }

    final details = _details;
    final hasChapters = details != null && details.chapters.isNotEmpty;
    final selectedCount = _selectedChapterIndices.length;
    final canSubmit =
        details != null &&
        !_submitting &&
        !_loadingDetails &&
        (!hasChapters || selectedCount > 0);

    final submitLabel = _submitting
        ? (_submitTotal > 1
            ? '提交中 ($_submitCompleted/$_submitTotal)'
            : '提交中...')
        : (hasChapters
            ? (selectedCount > 0 ? '提交所选 ($selectedCount)' : '请选择章节')
            : (_submittedWholeBook ? '再次提交到队列' : '提交到队列'));

    return _BottomActionBar(
      horizontalPadding: horizontalPadding,
      child: Row(
        children: <Widget>[
          OutlinedButton.icon(
            onPressed: _submitting || _loadingDetails ? null : _goPreviousStep,
            icon: const Icon(Icons.arrow_back),
            label: const Text('上一步'),
          ),
          const SizedBox(width: 12),
          Expanded(
            child: FilledButton.icon(
              onPressed: canSubmit ? _submitToQueue : null,
              icon: _submitting
                  ? const SizedBox(
                      width: 16,
                      height: 16,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.queue_outlined),
              label: Text(
                submitLabel,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _StepIndicatorBar extends StatelessWidget {
  const _StepIndicatorBar({
    required this.currentStep,
    required this.canOpenWork,
    required this.canOpenChapters,
    required this.disabled,
    required this.onStepTap,
  });

  final _SourceStep currentStep;
  final bool canOpenWork;
  final bool canOpenChapters;
  final bool disabled;
  final ValueChanged<_SourceStep> onStepTap;

  @override
  Widget build(BuildContext context) {
    return Row(
      children: <Widget>[
        Expanded(
          child: _StepPill(
            index: 1,
            label: '选择源',
            active: currentStep == _SourceStep.catalog,
            completed: currentStep.index > _SourceStep.catalog.index,
            enabled: !disabled,
            onTap: () => onStepTap(_SourceStep.catalog),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: _StepPill(
            index: 2,
            label: '查找作品',
            active: currentStep == _SourceStep.work,
            completed: currentStep.index > _SourceStep.work.index,
            enabled: !disabled && canOpenWork,
            onTap: () => onStepTap(_SourceStep.work),
          ),
        ),
        const SizedBox(width: 6),
        Expanded(
          child: _StepPill(
            index: 3,
            label: '选择章节',
            active: currentStep == _SourceStep.chapters,
            completed: false,
            enabled: !disabled && canOpenChapters,
            onTap: () => onStepTap(_SourceStep.chapters),
          ),
        ),
      ],
    );
  }
}

class _StepPill extends StatelessWidget {
  const _StepPill({
    required this.index,
    required this.label,
    required this.active,
    required this.completed,
    required this.enabled,
    required this.onTap,
  });

  final int index;
  final String label;
  final bool active;
  final bool completed;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final bgColor = active
        ? colors.primaryContainer
        : completed
            ? colors.secondaryContainer.withAlpha(140)
            : colors.surface;
    final fgColor = active
        ? colors.onPrimaryContainer
        : enabled
            ? colors.onSurface
            : colors.onSurfaceVariant.withAlpha(140);
    final borderColor = active ? colors.primary : colors.outlineVariant;

    return Material(
      color: bgColor,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(10),
        side: BorderSide(color: borderColor),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: enabled && !active ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 8),
          child: Row(
            mainAxisAlignment: MainAxisAlignment.center,
            children: <Widget>[
              if (completed)
                Icon(Icons.check_circle, size: 15, color: fgColor)
              else
                Text(
                  '$index.',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: fgColor,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: fgColor,
                    fontWeight: active ? FontWeight.w600 : FontWeight.w500,
                  ),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SectionCard extends StatelessWidget {
  const _SectionCard({required this.child});

  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Material(
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: colors.outlineVariant),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: child,
      ),
    );
  }
}

class _BottomActionBar extends StatelessWidget {
  const _BottomActionBar({
    required this.horizontalPadding,
    required this.child,
  });

  final double horizontalPadding;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    final colors = Theme.of(context).colorScheme;
    return Container(
      decoration: BoxDecoration(
        color: colors.surface,
        border: Border(
          top: BorderSide(color: colors.outlineVariant),
        ),
      ),
      padding: EdgeInsets.fromLTRB(
        horizontalPadding,
        10,
        horizontalPadding,
        10,
      ),
      child: child,
    );
  }
}

class _ErrorBanner extends StatelessWidget {
  const _ErrorBanner({
    required this.title,
    required this.message,
    this.onRetry,
    this.secondaryLabel,
    this.onSecondary,
  });

  final String title;
  final String message;
  final VoidCallback? onRetry;
  final String? secondaryLabel;
  final VoidCallback? onSecondary;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return Material(
      color: colors.errorContainer,
      borderRadius: BorderRadius.circular(12),
      child: Padding(
        padding: const EdgeInsets.all(12),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: <Widget>[
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: <Widget>[
                Icon(
                  Icons.error_outline,
                  color: colors.onErrorContainer,
                  size: 20,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: <Widget>[
                      Text(
                        title,
                        style: theme.textTheme.titleSmall?.copyWith(
                          color: colors.onErrorContainer,
                        ),
                      ),
                      const SizedBox(height: 4),
                      Text(
                        message,
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onErrorContainer,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            if (onRetry != null ||
                (secondaryLabel != null && onSecondary != null)) ...<Widget>[
              const SizedBox(height: 10),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: <Widget>[
                  if (onRetry != null)
                    FilledButton.tonalIcon(
                      onPressed: onRetry,
                      icon: const Icon(Icons.refresh, size: 18),
                      label: const Text('重试'),
                    ),
                  if (secondaryLabel != null && onSecondary != null)
                    OutlinedButton(
                      onPressed: onSecondary,
                      child: Text(secondaryLabel!),
                    ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _EmptyStateCard extends StatelessWidget {
  const _EmptyStateCard({
    required this.icon,
    required this.title,
    required this.description,
    this.actionLabel,
    this.onAction,
  });

  final IconData icon;
  final String title;
  final String description;
  final String? actionLabel;
  final VoidCallback? onAction;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    return _SectionCard(
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12, horizontal: 8),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: <Widget>[
            Icon(icon, size: 36, color: colors.onSurfaceVariant),
            const SizedBox(height: 10),
            Text(
              title,
              textAlign: TextAlign.center,
              style: theme.textTheme.titleSmall,
            ),
            const SizedBox(height: 6),
            Text(
              description,
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: colors.onSurfaceVariant,
              ),
            ),
            if (actionLabel != null) ...<Widget>[
              const SizedBox(height: 14),
              FilledButton.tonal(
                onPressed: onAction,
                child: Text(actionLabel!),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _StatusBadge extends StatelessWidget {
  const _StatusBadge({
    required this.label,
    required this.color,
    required this.textColor,
  });

  final String label;
  final Color color;
  final Color textColor;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: color,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Text(
        label,
        style: Theme.of(context).textTheme.labelSmall?.copyWith(
          color: textColor,
        ),
      ),
    );
  }
}

class _SourceTile extends StatelessWidget {
  const _SourceTile({
    required this.source,
    required this.selected,
    required this.onTap,
  });

  final VeneraSource source;
  final bool selected;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final title = source.name.trim().isNotEmpty
        ? source.name.trim()
        : source.key;
    final versionLabel = _formatVersion(source.version);

    return Material(
      color: selected
          ? colors.primaryContainer.withAlpha(90)
          : colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(
          color: selected ? colors.primary : colors.outlineVariant,
        ),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: onTap,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Row(
                      children: <Widget>[
                        Expanded(
                          child: Text(
                            title,
                            style: theme.textTheme.titleSmall,
                            maxLines: 2,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                        if (versionLabel.isNotEmpty) ...<Widget>[
                          const SizedBox(width: 8),
                          _StatusBadge(
                            label: versionLabel,
                            color: colors.secondaryContainer,
                            textColor: colors.onSecondaryContainer,
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      '标识：${source.key}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                    if (source.scriptUrl.trim().isNotEmpty) ...<Widget>[
                      const SizedBox(height: 2),
                      Text(
                        source.scriptUrl.trim(),
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSurfaceVariant,
                        ),
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                      ),
                    ],
                  ],
                ),
              ),
              const SizedBox(width: 8),
              Icon(
                selected ? Icons.check_circle : Icons.chevron_right,
                color: selected ? colors.primary : colors.onSurfaceVariant,
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _BookTile extends StatelessWidget {
  const _BookTile({
    required this.book,
    required this.loading,
    required this.enabled,
    required this.onTap,
  });

  final VeneraBook book;
  final bool loading;
  final bool enabled;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;
    final title = book.title.trim().isNotEmpty ? book.title.trim() : book.id;

    return Material(
      color: colors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(12),
        side: BorderSide(color: colors.outlineVariant),
      ),
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        onTap: enabled ? onTap : null,
        child: Padding(
          padding: const EdgeInsets.all(12),
          child: Row(
            children: <Widget>[
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Text(
                      title,
                      style: theme.textTheme.titleSmall,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                    ),
                    const SizedBox(height: 4),
                    Text(
                      'ID：${book.id}',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: colors.onSurfaceVariant,
                      ),
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ],
                ),
              ),
              const SizedBox(width: 8),
              if (loading)
                const SizedBox(
                  width: 20,
                  height: 20,
                  child: CircularProgressIndicator(strokeWidth: 2),
                )
              else
                Icon(
                  Icons.chevron_right,
                  color: colors.onSurfaceVariant,
                ),
            ],
          ),
        ),
      ),
    );
  }
}

class _RepositoryManagerDialog extends StatefulWidget {
  const _RepositoryManagerDialog({
    required this.initialRepositories,
    required this.activeRepository,
    required this.onRepositoriesChanged,
  });

  final List<String> initialRepositories;
  final String? activeRepository;
  final ValueChanged<List<String>> onRepositoriesChanged;

  @override
  State<_RepositoryManagerDialog> createState() =>
      _RepositoryManagerDialogState();
}

class _RepositoryManagerDialogState extends State<_RepositoryManagerDialog> {
  final TextEditingController _inputController = TextEditingController();
  late List<String> _items;
  bool _saving = false;
  String? _inputError;
  String? _saveError;
  List<String>? _pendingRetryItems;

  @override
  void initState() {
    super.initState();
    _items = List<String>.from(widget.initialRepositories);
  }

  @override
  void dispose() {
    _inputController.dispose();
    super.dispose();
  }

  Future<void> _persist(List<String> next, {bool clearInputOnSuccess = false}) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _saveError = null;
      _pendingRetryItems = next;
    });

    try {
      await VeneraLibrary.instance.setRepositories(next);
      if (!mounted) return;
      setState(() {
        _items = List<String>.from(next);
        _saving = false;
        _pendingRetryItems = null;
        if (clearInputOnSuccess) {
          _inputController.clear();
        }
      });
      widget.onRepositoriesChanged(_items);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saveError = _formatError(error);
      });
    }
  }

  Future<void> _addRepository() async {
    final value = _inputController.text.trim();
    if (value.isEmpty) {
      setState(() {
        _inputError = '请输入仓库配置地址';
      });
      return;
    }
    if (_items.contains(value)) {
      setState(() {
        _inputError = '该仓库已存在';
      });
      return;
    }
    setState(() {
      _inputError = null;
    });
    await _persist(<String>[..._items, value], clearInputOnSuccess: true);
  }

  Future<void> _confirmRemoveRepository(String repo) async {
    if (_saving) return;
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (context) => AlertDialog(
        title: const Text('删除仓库'),
        content: Text('确认从列表中移除该仓库配置？\n\n$repo'),
        actions: <Widget>[
          TextButton(
            onPressed: () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(context).pop(true),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (!mounted || confirmed != true) return;
    final next = _items.where((item) => item != repo).toList();
    await _persist(next);
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final colors = theme.colorScheme;

    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 560, maxHeight: 620),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '管理自定义仓库',
                      style: theme.textTheme.titleLarge,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: _saving ? null : () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              Container(
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: colors.secondaryContainer,
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: <Widget>[
                    Icon(
                      Icons.verified_user_outlined,
                      size: 18,
                      color: colors.onSecondaryContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '安全提示：请仅添加和使用您信任的仓库配置。源目录包含外部脚本地址，请勿使用来源不明的配置。',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: colors.onSecondaryContainer,
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 12),
              Row(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: <Widget>[
                  Expanded(
                    child: TextField(
                      controller: _inputController,
                      enabled: !_saving,
                      textInputAction: TextInputAction.done,
                      decoration: InputDecoration(
                        labelText: '添加仓库配置',
                        hintText: '输入受信任的仓库 JSON 链接或配置地址',
                        errorText: _inputError,
                        border: const OutlineInputBorder(),
                        isDense: true,
                      ),
                      onChanged: (_) {
                        if (_inputError != null) {
                          setState(() {
                            _inputError = null;
                          });
                        }
                      },
                      onSubmitted: (_) => _addRepository(),
                    ),
                  ),
                  const SizedBox(width: 8),
                  FilledButton(
                    onPressed: _saving ? null : _addRepository,
                    style: FilledButton.styleFrom(
                      minimumSize: const Size(68, 48),
                    ),
                    child: _saving
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Text('添加'),
                  ),
                ],
              ),
              if (_saveError != null) ...<Widget>[
                const SizedBox(height: 12),
                _ErrorBanner(
                  title: '保存仓库配置失败',
                  message: _saveError!,
                  onRetry: _saving || _pendingRetryItems == null
                      ? null
                      : () => _persist(_pendingRetryItems!),
                ),
              ],
              const SizedBox(height: 12),
              Flexible(
                child: _items.isEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.symmetric(vertical: 20),
                          child: Text(
                            '当前没有已保存的仓库配置',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: colors.onSurfaceVariant,
                            ),
                          ),
                        ),
                      )
                    : ListView.separated(
                        shrinkWrap: true,
                        itemCount: _items.length,
                        separatorBuilder: (_, __) => const SizedBox(height: 8),
                        itemBuilder: (context, index) {
                          final repo = _items[index];
                          final isActive = repo == widget.activeRepository;
                          return Material(
                            color: colors.surface,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(10),
                              side: BorderSide(color: colors.outlineVariant),
                            ),
                            child: ListTile(
                              dense: true,
                              title: Tooltip(
                                message: repo,
                                child: Text(
                                  repo,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                ),
                              ),
                              subtitle: isActive
                                  ? Text(
                                      '当前已选中',
                                      style: theme.textTheme.labelSmall?.copyWith(
                                        color: colors.primary,
                                      ),
                                    )
                                  : null,
                              trailing: IconButton(
                                tooltip: '删除仓库',
                                onPressed: _saving
                                    ? null
                                    : () => _confirmRemoveRepository(repo),
                                icon: const Icon(Icons.delete_outline),
                              ),
                            ),
                          );
                        },
                      ),
              ),
              const SizedBox(height: 12),
              Align(
                alignment: Alignment.centerRight,
                child: TextButton(
                  onPressed: _saving ? null : () => Navigator.of(context).pop(),
                  child: const Text('完成'),
                ),
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _SettingOption {
  const _SettingOption({
    required this.value,
    required this.text,
  });

  final dynamic value;
  final String text;
}

class _SettingField {
  const _SettingField({
    required this.key,
    required this.title,
    required this.type,
    required this.initialValue,
    required this.options,
  });

  final String key;
  final String title;
  final String type;
  final dynamic initialValue;
  final List<_SettingOption> options;
}

class _SourceSettingsDialog extends StatefulWidget {
  const _SourceSettingsDialog({required this.source});

  final VeneraSource source;

  @override
  State<_SourceSettingsDialog> createState() => _SourceSettingsDialogState();
}

class _SourceSettingsDialogState extends State<_SourceSettingsDialog> {
  bool _loading = true;
  bool _saving = false;
  String? _loadError;
  String? _saveError;
  int _loadToken = 0;

  List<_SettingField> _fields = <_SettingField>[];
  final Map<String, TextEditingController> _inputControllers =
      <String, TextEditingController>{};
  final Map<String, bool> _switchValues = <String, bool>{};
  final Map<String, int?> _selectIndices = <String, int?>{};

  @override
  void initState() {
    super.initState();
    _loadSettings();
  }

  @override
  void dispose() {
    _disposeControllers();
    super.dispose();
  }

  void _disposeControllers() {
    for (final controller in _inputControllers.values) {
      controller.dispose();
    }
    _inputControllers.clear();
  }

  Future<void> _loadSettings() async {
    final token = ++_loadToken;
    setState(() {
      _loading = true;
      _loadError = null;
      _saveError = null;
    });

    try {
      final raw = await VeneraLibrary.instance.settings(widget.source);
      if (!mounted || token != _loadToken) return;

      _disposeControllers();
      _switchValues.clear();
      _selectIndices.clear();

      final parsed = <_SettingField>[];
      raw.forEach((key, value) {
        final field = _parseSettingField(key, value);
        parsed.add(field);
        if (field.type == 'switch') {
          _switchValues[key] = _parseBool(field.initialValue);
        } else if (field.type == 'select' && field.options.isNotEmpty) {
          _selectIndices[key] = _matchOptionIndex(
            field.options,
            field.initialValue,
          );
        } else {
          _inputControllers[key] = TextEditingController(
            text: field.initialValue?.toString() ?? '',
          );
        }
      });

      setState(() {
        _fields = parsed;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || token != _loadToken) return;
      setState(() {
        _loading = false;
        _loadError = _formatError(error);
      });
    }
  }

  _SettingField _parseSettingField(String key, dynamic raw) {
    if (raw is! Map) {
      return _SettingField(
        key: key,
        title: key,
        type: 'input',
        initialValue: raw,
        options: const <_SettingOption>[],
      );
    }

    final rawTitle = raw['title']?.toString().trim() ?? '';
    final title = rawTitle.isNotEmpty ? rawTitle : key;
    final rawType = (raw['type']?.toString().trim().toLowerCase() ?? 'input');
    final type = (rawType == 'input' ||
            rawType == 'select' ||
            rawType == 'switch')
        ? rawType
        : 'input';

    final options = <_SettingOption>[];
    final rawOptions = raw['options'];
    if (rawOptions is List) {
      for (final item in rawOptions) {
        if (item is Map) {
          final optValue = item['value'];
          final optText = item['text']?.toString() ?? optValue?.toString() ?? '';
          options.add(_SettingOption(value: optValue, text: optText));
        } else {
          options.add(
            _SettingOption(value: item, text: item?.toString() ?? ''),
          );
        }
      }
    }

    return _SettingField(
      key: key,
      title: title,
      type: type,
      initialValue: raw['value'],
      options: options,
    );
  }

  bool _parseBool(dynamic value) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) {
      final lower = value.trim().toLowerCase();
      return lower == 'true' || lower == '1' || lower == 'yes' || lower == 'on';
    }
    return false;
  }

  int? _matchOptionIndex(List<_SettingOption> options, dynamic value) {
    for (var i = 0; i < options.length; i++) {
      if (options[i].value == value) return i;
    }
    if (value != null) {
      final asText = value.toString();
      for (var i = 0; i < options.length; i++) {
        if (options[i].value?.toString() == asText) return i;
      }
    }
    return null;
  }

  Future<void> _saveSettings() async {
    if (_saving || _loading) return;
    final payload = <String, dynamic>{};
    for (final field in _fields) {
      if (field.type == 'switch') {
        payload[field.key] = _switchValues[field.key] ?? false;
      } else if (field.type == 'select' && field.options.isNotEmpty) {
        final idx = _selectIndices[field.key];
        payload[field.key] = idx != null
            ? field.options[idx].value
            : field.initialValue;
      } else {
        payload[field.key] = _inputControllers[field.key]?.text ?? '';
      }
    }

    setState(() {
      _saving = true;
      _saveError = null;
    });

    try {
      await VeneraLibrary.instance.saveSettings(widget.source, payload);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _saveError = _formatError(error);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final sourceName = widget.source.name.trim().isNotEmpty
        ? widget.source.name.trim()
        : widget.source.key;

    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 520, maxHeight: 620),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '源设置 · $sourceName',
                      style: theme.textTheme.titleMedium,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed: _saving ? null : () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 32),
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        CircularProgressIndicator(),
                        SizedBox(height: 12),
                        Text('正在读取源设置...'),
                      ],
                    ),
                  ),
                )
              else if (_loadError != null)
                _ErrorBanner(
                  title: '读取源设置失败',
                  message: _loadError!,
                  onRetry: _loadSettings,
                )
              else if (_fields.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(
                    '当前源没有可配置的设置项。',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        if (_saveError != null) ...<Widget>[
                          _ErrorBanner(
                            title: '保存源设置失败',
                            message: _saveError!,
                            onRetry: _saving ? null : _saveSettings,
                          ),
                          const SizedBox(height: 12),
                        ],
                        for (var i = 0; i < _fields.length; i++) ...<Widget>[
                          _buildFieldControl(_fields[i]),
                          if (i != _fields.length - 1)
                            const SizedBox(height: 12),
                        ],
                      ],
                    ),
                  ),
                ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  TextButton(
                    onPressed: _saving ? null : () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                  if (!_loading && _loadError == null && _fields.isNotEmpty) ...<Widget>[
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _saving ? null : _saveSettings,
                      child: _saving
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('保存设置'),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildFieldControl(_SettingField field) {
    if (field.type == 'switch') {
      final value = _switchValues[field.key] ?? false;
      return Material(
        color: Theme.of(context).colorScheme.surface,
        shape: RoundedRectangleBorder(
          borderRadius: BorderRadius.circular(10),
          side: BorderSide(color: Theme.of(context).colorScheme.outlineVariant),
        ),
        child: SwitchListTile(
          title: Text(field.title),
          value: value,
          onChanged: _saving
              ? null
              : (next) {
                  setState(() {
                    _switchValues[field.key] = next;
                  });
                },
        ),
      );
    }

    if (field.type == 'select' && field.options.isNotEmpty) {
      final selectedIndex = _selectIndices[field.key];
      return InputDecorator(
        decoration: InputDecoration(
          labelText: field.title,
          border: const OutlineInputBorder(),
          isDense: true,
          contentPadding: const EdgeInsets.symmetric(
            horizontal: 12,
            vertical: 4,
          ),
        ),
        child: DropdownButtonHideUnderline(
          child: DropdownButton<int>(
            isExpanded: true,
            value: selectedIndex,
            hint: const Text('请选择'),
            items: List<DropdownMenuItem<int>>.generate(
              field.options.length,
              (index) {
                final option = field.options[index];
                return DropdownMenuItem<int>(
                  value: index,
                  child: Text(
                    option.text,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                );
              },
            ),
            onChanged: _saving
                ? null
                : (nextIndex) {
                    setState(() {
                      _selectIndices[field.key] = nextIndex;
                    });
                  },
          ),
        ),
      );
    }

    final controller = _inputControllers[field.key];
    return TextField(
      controller: controller,
      enabled: !_saving,
      decoration: InputDecoration(
        labelText: field.title,
        border: const OutlineInputBorder(),
        isDense: true,
      ),
    );
  }
}

class _SourceLoginDialog extends StatefulWidget {
  const _SourceLoginDialog({required this.source});

  final VeneraSource source;

  @override
  State<_SourceLoginDialog> createState() => _SourceLoginDialogState();
}

class _SourceLoginDialogState extends State<_SourceLoginDialog> {
  bool _loading = true;
  bool _submitting = false;
  String? _loadError;
  String? _submitError;
  String? _validationError;
  int _loadToken = 0;

  List<String> _fields = <String>[];
  List<TextEditingController> _controllers = <TextEditingController>[];
  List<bool> _obscureText = <bool>[];
  List<bool> _isSecretField = <bool>[];

  @override
  void initState() {
    super.initState();
    _loadFields();
  }

  @override
  void dispose() {
    _disposeControllers();
    super.dispose();
  }

  void _disposeControllers() {
    for (final controller in _controllers) {
      controller.dispose();
    }
    _controllers = <TextEditingController>[];
  }

  bool _looksLikeSecret(String fieldName) {
    final lower = fieldName.toLowerCase();
    return lower.contains('pass') ||
        lower.contains('pwd') ||
        lower.contains('secret') ||
        lower.contains('token') ||
        lower.contains('cookie') ||
        fieldName.contains('密码') ||
        fieldName.contains('口令') ||
        fieldName.contains('密钥');
  }

  Future<void> _loadFields() async {
    final token = ++_loadToken;
    setState(() {
      _loading = true;
      _loadError = null;
      _submitError = null;
      _validationError = null;
    });

    try {
      final fields = await VeneraLibrary.instance.loginFields(widget.source);
      if (!mounted || token != _loadToken) return;

      _disposeControllers();
      final nextFields = List<String>.from(fields);
      _controllers = List<TextEditingController>.generate(
        nextFields.length,
        (_) => TextEditingController(),
      );
      _isSecretField = nextFields.map(_looksLikeSecret).toList();
      _obscureText = List<bool>.from(_isSecretField);

      setState(() {
        _fields = nextFields;
        _loading = false;
      });
    } catch (error) {
      if (!mounted || token != _loadToken) return;
      setState(() {
        _loading = false;
        _loadError = _formatError(error);
      });
    }
  }

  Future<void> _submitLogin() async {
    if (_submitting || _loading) return;
    final values = _controllers.map((c) => c.text).toList();
    final allEmpty = values.every((v) => v.trim().isEmpty);
    if (allEmpty) {
      setState(() {
        _validationError = '请先填写登录信息';
      });
      return;
    }

    setState(() {
      _submitting = true;
      _submitError = null;
      _validationError = null;
    });

    try {
      await VeneraLibrary.instance.login(widget.source, values);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _submitError = _formatError(error);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final sourceName = widget.source.name.trim().isNotEmpty
        ? widget.source.name.trim()
        : widget.source.key;

    return Dialog(
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 480, maxHeight: 580),
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: <Widget>[
              Row(
                children: <Widget>[
                  Expanded(
                    child: Text(
                      '源登录 · $sourceName',
                      style: theme.textTheme.titleMedium,
                      maxLines: 1,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  IconButton(
                    tooltip: '关闭',
                    onPressed:
                        _submitting ? null : () => Navigator.of(context).pop(),
                    icon: const Icon(Icons.close),
                  ),
                ],
              ),
              const SizedBox(height: 12),
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 32),
                  child: Center(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      children: <Widget>[
                        CircularProgressIndicator(),
                        SizedBox(height: 12),
                        Text('正在读取登录表单...'),
                      ],
                    ),
                  ),
                )
              else if (_loadError != null)
                _ErrorBanner(
                  title: '读取登录表单失败',
                  message: _loadError!,
                  onRetry: _loadFields,
                )
              else if (_fields.isEmpty)
                Padding(
                  padding: const EdgeInsets.symmetric(vertical: 24),
                  child: Text(
                    '当前源无需登录或未提供账号登录方式。',
                    textAlign: TextAlign.center,
                    style: theme.textTheme.bodyMedium?.copyWith(
                      color: theme.colorScheme.onSurfaceVariant,
                    ),
                  ),
                )
              else
                Flexible(
                  child: SingleChildScrollView(
                    child: Column(
                      mainAxisSize: MainAxisSize.min,
                      crossAxisAlignment: CrossAxisAlignment.stretch,
                      children: <Widget>[
                        if (_submitError != null) ...<Widget>[
                          _ErrorBanner(
                            title: '登录失败',
                            message: _submitError!,
                            onRetry: _submitting ? null : _submitLogin,
                          ),
                          const SizedBox(height: 12),
                        ],
                        for (var i = 0; i < _fields.length; i++) ...<Widget>[
                          TextField(
                            controller: _controllers[i],
                            enabled: !_submitting,
                            obscureText: _obscureText[i],
                            textInputAction: i == _fields.length - 1
                                ? TextInputAction.done
                                : TextInputAction.next,
                            decoration: InputDecoration(
                              labelText: _fields[i],
                              border: const OutlineInputBorder(),
                              isDense: true,
                              suffixIcon: _isSecretField[i]
                                  ? IconButton(
                                      tooltip: _obscureText[i] ? '显示' : '隐藏',
                                      onPressed: _submitting
                                          ? null
                                          : () {
                                              setState(() {
                                                _obscureText[i] =
                                                    !_obscureText[i];
                                              });
                                            },
                                      icon: Icon(
                                        _obscureText[i]
                                            ? Icons.visibility_outlined
                                            : Icons.visibility_off_outlined,
                                      ),
                                    )
                                  : null,
                            ),
                            onChanged: (_) {
                              if (_validationError != null) {
                                setState(() {
                                  _validationError = null;
                                });
                              }
                            },
                            onSubmitted: i == _fields.length - 1
                                ? (_) => _submitLogin()
                                : null,
                          ),
                          if (i != _fields.length - 1)
                            const SizedBox(height: 12),
                        ],
                        if (_validationError != null) ...<Widget>[
                          const SizedBox(height: 8),
                          Text(
                            _validationError!,
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: theme.colorScheme.error,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                ),
              const SizedBox(height: 16),
              Row(
                mainAxisAlignment: MainAxisAlignment.end,
                children: <Widget>[
                  TextButton(
                    onPressed:
                        _submitting ? null : () => Navigator.of(context).pop(),
                    child: const Text('取消'),
                  ),
                  if (!_loading &&
                      _loadError == null &&
                      _fields.isNotEmpty) ...<Widget>[
                    const SizedBox(width: 8),
                    FilledButton(
                      onPressed: _submitting ? null : _submitLogin,
                      child: _submitting
                          ? const SizedBox(
                              width: 16,
                              height: 16,
                              child: CircularProgressIndicator(strokeWidth: 2),
                            )
                          : const Text('登录'),
                    ),
                  ],
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

String _formatVersion(String raw) {
  final trimmed = raw.trim();
  if (trimmed.isEmpty) return '';
  if (trimmed.startsWith('v') || trimmed.startsWith('V')) {
    return trimmed;
  }
  return 'v$trimmed';
}

String _formatError(Object error) {
  final text = error.toString().trim();
  if (text.isEmpty) return '操作失败，请稍后重试';
  if (text.startsWith('Exception: ')) {
    final stripped = text.substring('Exception: '.length).trim();
    return stripped.isNotEmpty ? stripped : '操作失败，请稍后重试';
  }
  return text;
}
