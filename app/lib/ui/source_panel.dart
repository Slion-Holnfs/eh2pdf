import 'package:flutter/material.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/venera_library.dart';
import '../state.dart';

enum _EntryTab { id, link, search, favorites }

String _profileLabel(String id) => id == 'default' ? '默认档案' : id;

String _errorText(Object error) {
  var text = error.toString().trim();
  const prefixes = [
    'Bad state: ',
    'StateError: ',
    'Exception: ',
    'FormatException: ',
  ];
  var changed = true;
  while (changed) {
    changed = false;
    for (final p in prefixes) {
      if (text.startsWith(p)) {
        text = text.substring(p.length).trim();
        changed = true;
      }
    }
  }
  return text.isEmpty ? '操作失败' : text;
}

bool _isPasswordFieldLabel(String name) {
  final trimmed = name.trim();
  final lower = trimmed.toLowerCase();
  final normalized = lower.replaceAll(RegExp(r'[\s_\-:：]+'), ' ').trim();
  return normalized == 'pass' ||
      normalized == 'pwd' ||
      normalized == 'password' ||
      normalized == 'passphrase' ||
      lower.contains('password') ||
      trimmed.contains('密码') ||
      trimmed.contains('口令');
}

bool _isPlainLoginField(String name, {Iterable<String> allFields = const []}) {
  final trimmed = name.trim();
  if (trimmed.isEmpty) return false;
  final lower = trimmed.toLowerCase();
  const explicitSecretKeywords = [
    'pass',
    'pwd',
    'secret',
    'token',
    'auth',
    'session',
    'sess',
    'hash',
    'signature',
    'csrf',
    'xsrf',
    'jwt',
    'bearer',
    'cred',
    'ticket',
    'clearance',
    'igneous',
    'value',
    '密码',
    '口令',
    '令牌',
    '会话',
    '密钥',
    '秘钥',
    '凭证',
    '授权',
    '值',
  ];
  for (final kw in explicitSecretKeywords) {
    if (lower.contains(kw)) return false;
  }

  final normalized = lower
      .replaceAll(RegExp(r'[\s_\-·・:：()（）\[\]【】]+'), ' ')
      .trim();
  final compact = lower.replaceAll(RegExp(r'[\s_\-·・:：()（）\[\]【】]+'), '');

  const cookieNameLabels = {
    'cookie name',
    'cookie key',
    'cookie 名称',
    'cookie 名',
    'cookie 名字',
    'cookie 键',
    'cookie 键名',
    'cookiename',
    'cookiekey',
    'cookie名称',
    'cookie名',
    'cookie名字',
    'cookie键',
    'cookie键名',
  };
  if (cookieNameLabels.contains(normalized) ||
      cookieNameLabels.contains(compact)) {
    return true;
  }
  if (lower.contains('cookie') || lower.contains('key')) {
    return false;
  }

  const plainLabels = {
    'username',
    'user name',
    'account',
    'account name',
    'acct',
    'email',
    'e mail',
    'email address',
    'mail',
    'phone',
    'phone number',
    'mobile',
    'mobile number',
    'tel',
    'login name',
    'login account',
    'nick',
    'nickname',
    '用户名',
    '账号',
    '帐号',
    '账户',
    '帐户',
    '邮箱',
    '电子邮箱',
    '电子邮件',
    '邮箱地址',
    '手机',
    '手机号',
    '手机号码',
    '电话',
    '登录名',
    '登录账号',
    '登录帐号',
    '昵称',
  };
  const passwordPairedPlainLabels = {
    'user',
    'login',
    'id',
    'user id',
    'account id',
    '用户',
    '用户id',
    '用户 id',
    '账号id',
    '账号 id',
  };

  final hasPassword = allFields.any(_isPasswordFieldLabel);
  bool isAllowed(String label) =>
      plainLabels.contains(label) ||
      (hasPassword && passwordPairedPlainLabels.contains(label));

  if (isAllowed(normalized) || isAllowed(compact)) {
    return true;
  }

  final parts = lower
      .split(RegExp(r'\s*(?:/|／|\||,|，|、|\(|\)|（|）|\bor\b|或)\s*'))
      .map((p) => p.replaceAll(RegExp(r'[\s_\-·・:：\[\]【】]+'), ' ').trim())
      .where((p) => p.isNotEmpty)
      .toList();
  return parts.length > 1 && parts.every(isAllowed);
}

bool _isSecretField(String name, {Iterable<String> allFields = const []}) =>
    !_isPlainLoginField(name, allFields: allFields);

List<String> _normalizeProfiles(Iterable<String> raw, {String? ensure}) {
  final seen = <String>{};
  final result = <String>[];
  void add(String id) {
    final trimmed = id.trim();
    if (trimmed.isNotEmpty && seen.add(trimmed)) result.add(trimmed);
  }

  add('default');
  for (final id in raw) {
    add(id);
  }
  if (ensure != null) add(ensure);
  return result;
}

class SourcePanel extends StatefulWidget {
  const SourcePanel({super.key, required this.source});

  final VeneraSource source;

  @override
  State<SourcePanel> createState() => _SourcePanelState();
}

class _SourcePanelState extends State<SourcePanel> {
  final _idCtrl = TextEditingController();
  final _linkCtrl = TextEditingController();
  final _searchCtrl = TextEditingController();

  late String _profileId;
  List<String> _profiles = const ['default'];

  VeneraCapabilities? _caps;
  bool _capsLoading = true;
  String? _capsError;
  bool _authBusy = false;
  bool _qualityBusy = false;

  _EntryTab? _tab;

  int _sessionGen = 0;
  int _capGen = 0;
  int _qualityGen = 0;
  int _searchGen = 0;
  int _favGen = 0;
  int _detailsGen = 0;

  String _activeQuery = '';
  List<VeneraBook> _searchBooks = const [];
  int _searchPage = 1;
  bool _searchHasMore = false;
  bool _searchLoading = false;
  String? _searchError;

  List<VeneraBook> _folders = const [];
  String? _selectedFolderId;
  bool _foldersLoaded = false;
  List<VeneraBook> _favBooks = const [];
  int _favPage = 1;
  bool _favHasMore = false;
  bool _favLoading = false;
  String? _favError;

  VeneraDetails? _details;
  String? _detailsInput;
  bool _detailsByLink = false;
  String? _detailsTitleHint;
  bool _detailsLoading = false;
  String? _detailsError;
  Set<int> _selectedChapters = {};
  bool _submitting = false;

  VeneraSource get _activeSource => widget.source.withProfile(_profileId);

  @override
  void initState() {
    super.initState();
    _profileId = widget.source.profileId;
    _profiles = _normalizeProfiles(const [], ensure: _profileId);
    _initSource();
  }

  @override
  void didUpdateWidget(covariant SourcePanel oldWidget) {
    super.didUpdateWidget(oldWidget);
    final old = oldWidget.source;
    final cur = widget.source;
    final sourceChanged =
        old.key != cur.key ||
        old.scriptUrl != cur.scriptUrl ||
        old.version != cur.version;
    if (sourceChanged || old.profileId != cur.profileId) {
      _profileId = cur.profileId;
      _profiles = _normalizeProfiles(
        sourceChanged ? const [] : _profiles,
        ensure: _profileId,
      );
      _resetSessionState(clearInputs: sourceChanged, resetTab: sourceChanged);
      _initSource();
    }
  }

  @override
  void dispose() {
    _idCtrl.dispose();
    _linkCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  List<_EntryTab> _availableTabs(VeneraCapabilities c) => [
    if (c.id) _EntryTab.id,
    if (c.link) _EntryTab.link,
    if (c.search) _EntryTab.search,
    if (c.favorites) _EntryTab.favorites,
  ];

  bool _canBrowseFavorites(VeneraCapabilities c) =>
      c.favorites && (c.loggedIn || (!c.login && !c.webLogin));

  void _clearDetailsState() {
    _detailsGen++;
    _details = null;
    _detailsInput = null;
    _detailsByLink = false;
    _detailsTitleHint = null;
    _detailsLoading = false;
    _detailsError = null;
    _selectedChapters = {};
    _submitting = false;
  }

  void _clearFavoritesState() {
    _favGen++;
    _folders = const [];
    _selectedFolderId = null;
    _foldersLoaded = false;
    _favBooks = const [];
    _favPage = 1;
    _favHasMore = false;
    _favLoading = false;
    _favError = null;
  }

  void _clearSearchState() {
    _searchGen++;
    _activeQuery = '';
    _searchBooks = const [];
    _searchPage = 1;
    _searchHasMore = false;
    _searchLoading = false;
    _searchError = null;
  }

  void _resetSessionState({bool clearInputs = false, bool resetTab = false}) {
    _sessionGen++;
    _capGen++;
    _qualityGen++;
    _caps = null;
    _capsError = null;
    _capsLoading = true;
    _authBusy = false;
    _qualityBusy = false;
    if (resetTab) _tab = null;
    if (clearInputs) {
      _idCtrl.clear();
      _linkCtrl.clear();
      _searchCtrl.clear();
    }
    _clearSearchState();
    _clearFavoritesState();
    _clearDetailsState();
  }

  void _initSource() {
    _loadProfiles();
    _loadCapabilities();
  }

  Future<void> _loadProfiles() async {
    final sGen = _sessionGen;
    try {
      final list = await VeneraLibrary.instance.profiles(widget.source);
      if (!mounted || sGen != _sessionGen) return;
      setState(() {
        _profiles = _normalizeProfiles(list, ensure: _profileId);
      });
    } catch (_) {
      if (!mounted || sGen != _sessionGen) return;
      setState(() {
        _profiles = _normalizeProfiles(_profiles, ensure: _profileId);
      });
    }
  }

  Future<void> _loadCapabilities() async {
    final sGen = _sessionGen;
    final gen = ++_capGen;
    final source = _activeSource;
    setState(() {
      _capsLoading = true;
      _capsError = null;
    });
    try {
      final caps = await VeneraLibrary.instance.capabilities(source);
      if (!mounted || sGen != _sessionGen || gen != _capGen) return;
      final tabs = _availableTabs(caps);
      final nextTab = _tab != null && tabs.contains(_tab)
          ? _tab
          : (tabs.isEmpty ? null : tabs.first);
      setState(() {
        _caps = caps;
        _capsLoading = false;
        _capsError = null;
        _tab = nextTab;
      });
      if (nextTab == _EntryTab.favorites && _canBrowseFavorites(caps)) {
        _loadFavoritesRoot();
      }
    } catch (e) {
      if (!mounted || sGen != _sessionGen || gen != _capGen) return;
      setState(() {
        _capsLoading = false;
        _capsError = _errorText(e);
      });
    }
  }

  void _switchProfile(String next) {
    if (next == _profileId) return;
    setState(() {
      _profileId = next;
      _profiles = _normalizeProfiles(_profiles, ensure: next);
      _resetSessionState();
    });
    _loadCapabilities();
  }

  Future<void> _addProfile() async {
    final source = _activeSource;
    final sGen = _sessionGen;
    final created = await showDialog<String>(
      context: context,
      builder: (_) => _AddProfileDialog(source: source, existing: _profiles),
    );
    if (!mounted || sGen != _sessionGen || created == null) return;
    final prev = Set<String>.from(_profiles);
    var updated = _profiles;
    try {
      updated = await VeneraLibrary.instance.profiles(widget.source);
    } catch (_) {}
    if (!mounted || sGen != _sessionGen) return;
    final target = updated.contains(created)
        ? created
        : updated.firstWhere((p) => !prev.contains(p), orElse: () => created);
    setState(() {
      _profiles = _normalizeProfiles(updated, ensure: target);
    });
    _switchProfile(target);
  }

  Future<void> _openLogin() async {
    final source = _activeSource;
    final sGen = _sessionGen;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _LoginDialog(source: source),
    );
    if (!mounted || sGen != _sessionGen || ok != true) return;
    setState(() => _resetSessionState());
    _loadCapabilities();
    _showSnack('登录成功');
  }

  Future<void> _openWebLogin() async {
    final source = _activeSource;
    final sGen = _sessionGen;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _WebLoginDialog(source: source),
    );
    if (!mounted || sGen != _sessionGen || ok != true) return;
    setState(() => _resetSessionState());
    _loadCapabilities();
    _showSnack('登录成功');
  }

  Future<void> _logout() async {
    if (_authBusy) return;
    final source = _activeSource;
    final sGen = _sessionGen;
    setState(() => _authBusy = true);
    try {
      await VeneraLibrary.instance.logout(source);
      if (!mounted || sGen != _sessionGen) return;
      setState(() => _resetSessionState());
      _loadCapabilities();
      _showSnack('已退出登录');
    } catch (e) {
      if (!mounted || sGen != _sessionGen) return;
      setState(() => _authBusy = false);
      _showSnack('退出失败：${_errorText(e)}');
    }
  }

  Future<void> _openSettings() async {
    final source = _activeSource;
    final sGen = _sessionGen;
    final saved = await showDialog<bool>(
      context: context,
      builder: (_) => _SettingsDialog(source: source),
    );
    if (!mounted || sGen != _sessionGen || saved != true) return;
    _showSnack('设置已保存');
    _loadCapabilities();
  }

  void _selectTab(_EntryTab tab) {
    if (_tab == tab) return;
    final caps = _caps;
    setState(() {
      if (_tab == _EntryTab.favorites) _clearFavoritesState();
      if (_tab == _EntryTab.search) _clearSearchState();
      _clearDetailsState();
      _tab = tab;
    });
    if (tab == _EntryTab.favorites &&
        caps != null &&
        _canBrowseFavorites(caps)) {
      _loadFavoritesRoot();
    }
  }

  Future<void> _loadFavoritesRoot() async {
    final caps = _caps;
    if (caps == null || !_canBrowseFavorites(caps)) return;
    final sGen = _sessionGen;
    final gen = ++_favGen;
    final source = _activeSource;
    setState(() {
      _clearDetailsState();
      _folders = const [];
      _selectedFolderId = null;
      _foldersLoaded = false;
      _favBooks = const [];
      _favPage = 1;
      _favHasMore = false;
      _favError = null;
      _favLoading = true;
    });
    try {
      String? folderId;
      var folders = <VeneraBook>[];
      if (caps.folders) {
        final raw = await VeneraLibrary.instance.favoriteFolders(source);
        if (!mounted || sGen != _sessionGen || gen != _favGen) return;
        final seen = <String>{};
        folders = [
          for (final f in raw)
            if (seen.add(f.id)) f,
        ];
        folderId = folders.isEmpty ? null : folders.first.id;
      }
      if (!mounted || sGen != _sessionGen || gen != _favGen) return;
      setState(() {
        _folders = folders;
        _selectedFolderId = folderId;
        _foldersLoaded = true;
      });
      await _fetchFavorites(
        source,
        folder: folderId,
        page: 1,
        sGen: sGen,
        gen: gen,
      );
    } catch (e) {
      if (!mounted || sGen != _sessionGen || gen != _favGen) return;
      setState(() {
        _favLoading = false;
        _favError = _errorText(e);
      });
    }
  }

  void _selectFolder(String? folderId) {
    if (folderId == _selectedFolderId && _favError == null) return;
    setState(() {
      _selectedFolderId = folderId;
      _clearDetailsState();
    });
    _loadFavoritesPage(1);
  }

  Future<void> _loadFavoritesPage(int page) async {
    final sGen = _sessionGen;
    final gen = ++_favGen;
    final source = _activeSource;
    setState(() {
      _clearDetailsState();
      _favBooks = const [];
      _favPage = page;
      _favHasMore = false;
      _favError = null;
      _favLoading = true;
    });
    await _fetchFavorites(
      source,
      folder: _selectedFolderId,
      page: page,
      sGen: sGen,
      gen: gen,
    );
  }

  Future<void> _fetchFavorites(
    VeneraSource source, {
    required String? folder,
    required int page,
    required int sGen,
    required int gen,
  }) async {
    try {
      final res = await VeneraLibrary.instance.favorites(
        source,
        folder: folder,
        page: page,
      );
      if (!mounted || sGen != _sessionGen || gen != _favGen) return;
      setState(() {
        _favBooks = res.books;
        _favPage = page;
        _favHasMore = res.hasMore;
        _favLoading = false;
        _favError = null;
      });
    } catch (e) {
      if (!mounted || sGen != _sessionGen || gen != _favGen) return;
      setState(() {
        _favLoading = false;
        _favError = _errorText(e);
      });
    }
  }

  Future<void> _runSearch({required int page, String? query}) async {
    final term = (query ?? _searchCtrl.text).trim();
    if (term.isEmpty) {
      setState(() {
        _clearSearchState();
        _clearDetailsState();
        _searchError = '请输入搜索关键词';
      });
      return;
    }
    final sGen = _sessionGen;
    final gen = ++_searchGen;
    final source = _activeSource;
    setState(() {
      _clearDetailsState();
      _activeQuery = term;
      _searchBooks = const [];
      _searchPage = page;
      _searchHasMore = false;
      _searchError = null;
      _searchLoading = true;
    });
    try {
      final res = await VeneraLibrary.instance.searchPage(source, term, page);
      if (!mounted || sGen != _sessionGen || gen != _searchGen) return;
      setState(() {
        _searchBooks = res.books;
        _searchPage = page;
        _searchHasMore = res.hasMore;
        _searchLoading = false;
        _searchError = null;
      });
    } catch (e) {
      if (!mounted || sGen != _sessionGen || gen != _searchGen) return;
      setState(() {
        _searchLoading = false;
        _searchError = _errorText(e);
      });
    }
  }

  Future<void> _openDetails(
    String rawInput, {
    required bool byLink,
    String? titleHint,
  }) async {
    final input = rawInput.trim();
    if (input.isEmpty) {
      setState(() {
        _clearDetailsState();
        _detailsError = byLink ? '请输入作品链接' : '请输入作品 ID';
      });
      return;
    }
    final sGen = _sessionGen;
    final gen = ++_detailsGen;
    final source = _activeSource;
    setState(() {
      _details = null;
      _detailsInput = input;
      _detailsByLink = byLink;
      _detailsTitleHint = titleHint;
      _detailsError = null;
      _detailsLoading = true;
      _selectedChapters = {};
      _submitting = false;
    });
    try {
      final d = byLink
          ? await VeneraLibrary.instance.detailsByLink(source, input)
          : await VeneraLibrary.instance.detailsById(source, input);
      if (!mounted || sGen != _sessionGen || gen != _detailsGen) return;
      setState(() {
        _details = d;
        _detailsLoading = false;
        _detailsError = null;
        _selectedChapters = d.chapters.length == 1 ? {0} : {};
      });
    } catch (e) {
      if (!mounted || sGen != _sessionGen || gen != _detailsGen) return;
      setState(() {
        _detailsLoading = false;
        _detailsError = _errorText(e);
      });
    }
  }

  int _qualityIndex(VeneraQuality quality) {
    final exact = quality.options.indexWhere((o) => o.value == quality.value);
    if (exact >= 0 || quality.value == null) return exact;
    final text = '${quality.value}';
    return quality.options.indexWhere((o) => '${o.value}' == text);
  }

  Future<void> _selectQuality(VeneraQuality quality, int index) async {
    if (_qualityBusy || _capsLoading || _authBusy || _submitting) return;
    if (index < 0 ||
        index >= quality.options.length ||
        index == _qualityIndex(quality)) {
      return;
    }
    final source = _activeSource;
    final sGen = _sessionGen;
    final qGen = ++_qualityGen;
    bool active() => mounted && sGen == _sessionGen && qGen == _qualityGen;
    setState(() => _qualityBusy = true);
    try {
      await VeneraLibrary.instance.saveSettings(source, {
        quality.key: quality.options[index].value,
      });
      if (!active()) return;
      await _loadCapabilities();
      if (active() && _capsError != null) _showSnack('刷新画质失败：$_capsError');
    } catch (e) {
      if (active()) _showSnack('保存画质失败：${_errorText(e)}');
    } finally {
      if (active()) setState(() => _qualityBusy = false);
    }
  }

  Future<void> _submitSelected() async {
    final d = _details;
    if (d == null || _submitting) return;
    if (_qualityBusy || _capsLoading) {
      _showSnack(_qualityBusy ? '正在保存画质设置，请稍后再提交' : '正在刷新图源状态，请稍后再提交');
      return;
    }
    final source = _activeSource;
    final sGen = _sessionGen;
    final quality = _caps?.quality;
    final options = AppState.instance.homeSettings.toOptions();
    final bookTitle = d.title.trim().isNotEmpty
        ? d.title.trim()
        : (_detailsTitleHint?.trim().isNotEmpty == true
              ? _detailsTitleHint!.trim()
              : d.id);

    if (d.chapters.isEmpty) {
      setState(() => _submitting = true);
      try {
        await AppState.instance.submitSource(
          source,
          d.id,
          null,
          bookTitle,
          options,
          quality: quality,
        );
        if (!mounted || sGen != _sessionGen) return;
        _showSnack('已加入任务：$bookTitle');
      } catch (e) {
        if (!mounted || sGen != _sessionGen) return;
        _showSnack('加入任务失败：${_errorText(e)}');
      } finally {
        if (mounted && sGen == _sessionGen) setState(() => _submitting = false);
      }
      return;
    }

    final indices =
        _selectedChapters.where((i) => i >= 0 && i < d.chapters.length).toList()
          ..sort();
    if (indices.isEmpty) {
      _showSnack('请至少选择一个章节');
      return;
    }

    setState(() => _submitting = true);
    var count = 0;
    try {
      for (final idx in indices) {
        if (!mounted || sGen != _sessionGen) break;
        final ch = d.chapters[idx];
        final chTitle = ch.title.trim().isNotEmpty ? ch.title.trim() : ch.id;
        await AppState.instance.submitSource(
          source,
          d.id,
          ch.id,
          '$bookTitle - $chTitle',
          options,
          quality: quality,
        );
        count++;
      }
      if (!mounted || sGen != _sessionGen) return;
      _showSnack('已加入 $count 个章节任务');
    } catch (e) {
      if (!mounted || sGen != _sessionGen) return;
      _showSnack(
        count > 0
            ? '已加入 $count 个任务，其余失败：${_errorText(e)}'
            : '加入任务失败：${_errorText(e)}',
      );
    } finally {
      if (mounted && sGen == _sessionGen) setState(() => _submitting = false);
    }
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context)
      ..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final caps = _caps;
    return Container(
      decoration: BoxDecoration(
        color: cs.surface,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant),
      ),
      padding: const EdgeInsets.all(12),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          _buildHeader(theme),
          const SizedBox(height: 10),
          if (_capsLoading && caps == null)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 20),
              child: Center(child: CircularProgressIndicator(strokeWidth: 2.5)),
            )
          else if (_capsError != null && caps == null)
            _buildErrorBox(theme, _capsError!, onRetry: _loadCapabilities)
          else if (caps != null)
            _buildBody(theme, caps),
        ],
      ),
    );
  }

  Widget _buildHeader(ThemeData theme) {
    final cs = theme.colorScheme;
    final caps = _caps;
    final busy = _capsLoading || _authBusy || _qualityBusy;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: Text(
                widget.source.name,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: theme.textTheme.titleMedium?.copyWith(
                  fontWeight: FontWeight.w600,
                ),
              ),
            ),
            if (caps?.loggedIn == true)
              Container(
                margin: const EdgeInsets.only(left: 8),
                padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 2),
                decoration: BoxDecoration(
                  color: cs.primaryContainer,
                  borderRadius: BorderRadius.circular(999),
                ),
                child: Text(
                  '已登录',
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onPrimaryContainer,
                  ),
                ),
              ),
            IconButton(
              tooltip: '刷新状态',
              visualDensity: VisualDensity.compact,
              onPressed: busy ? null : _loadCapabilities,
              icon: const Icon(Icons.refresh, size: 20),
            ),
          ],
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 8,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 168),
                  child: _CompactDropdown<String>(
                    value: _profileId,
                    enabled: !busy,
                    items: [
                      for (final id in _profiles)
                        DropdownMenuItem(
                          value: id,
                          child: Text(
                            _profileLabel(id),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null) _switchProfile(v);
                    },
                  ),
                ),
                const SizedBox(width: 2),
                IconButton(
                  tooltip: '新建档案',
                  visualDensity: VisualDensity.compact,
                  onPressed: busy ? null : _addProfile,
                  icon: const Icon(Icons.person_add_alt_1_outlined, size: 20),
                ),
              ],
            ),
            if (caps != null) ...[
              if (caps.loggedIn)
                OutlinedButton.icon(
                  onPressed: busy ? null : _logout,
                  icon: const Icon(Icons.logout, size: 16),
                  label: const Text('退出'),
                  style: _compactBtnStyle,
                )
              else ...[
                if (caps.formLogin)
                  FilledButton.tonalIcon(
                    onPressed: busy ? null : _openLogin,
                    icon: const Icon(Icons.login, size: 16),
                    label: const Text('登录'),
                    style: _compactBtnStyle,
                  ),
                if (caps.webLogin)
                  OutlinedButton.icon(
                    onPressed: busy ? null : _openWebLogin,
                    icon: const Icon(Icons.language, size: 16),
                    label: const Text('网页登录'),
                    style: _compactBtnStyle,
                  ),
              ],
              if (caps.settings)
                OutlinedButton.icon(
                  onPressed: busy ? null : _openSettings,
                  icon: const Icon(Icons.tune, size: 16),
                  label: const Text('图源设置'),
                  style: _compactBtnStyle,
                ),
              if (caps.quality != null && caps.quality!.options.isNotEmpty)
                _buildQualityControl(theme, caps.quality!, busy),
            ],
          ],
        ),
      ],
    );
  }

  Widget _buildQualityControl(
    ThemeData theme,
    VeneraQuality quality,
    bool busy,
  ) {
    final idx = _qualityIndex(quality);
    final raw = '${quality.value ?? ''}';
    final custom = idx < 0 && raw.isNotEmpty;
    final title = quality.title.trim().isNotEmpty ? quality.title.trim() : '画质';
    Widget itemText(String s) =>
        Text(s, maxLines: 1, overflow: TextOverflow.ellipsis);
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 100),
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
        ),
        const SizedBox(width: 6),
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 168),
          child: _CompactDropdown<int>(
            value: custom ? -1 : (idx >= 0 ? idx : 0),
            enabled: !busy && !_submitting,
            items: [
              if (custom) DropdownMenuItem(value: -1, child: itemText(raw)),
              for (var i = 0; i < quality.options.length; i++)
                DropdownMenuItem(
                  value: i,
                  child: itemText(
                    quality.options[i].label.trim().isNotEmpty
                        ? quality.options[i].label
                        : '${quality.options[i].value}',
                  ),
                ),
            ],
            onChanged: (v) {
              if (v != null && v >= 0) _selectQuality(quality, v);
            },
          ),
        ),
        if (_qualityBusy)
          const Padding(
            padding: EdgeInsets.only(left: 6),
            child: SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
      ],
    );
  }

  ButtonStyle get _compactBtnStyle => ButtonStyle(
    visualDensity: VisualDensity.compact,
    padding: const WidgetStatePropertyAll(
      EdgeInsets.symmetric(horizontal: 10, vertical: 6),
    ),
    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
  );

  Widget _buildBody(ThemeData theme, VeneraCapabilities caps) {
    final tabs = _availableTabs(caps);
    if (tabs.isEmpty) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Text(
          '当前图源暂无可用的导入或浏览入口。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: theme.colorScheme.onSurfaceVariant,
          ),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (tabs.length > 1) ...[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final tab in tabs)
                ChoiceChip(
                  label: Text(_tabLabel(tab)),
                  selected: _tab == tab,
                  visualDensity: VisualDensity.compact,
                  onSelected: (_) => _selectTab(tab),
                ),
            ],
          ),
          const SizedBox(height: 10),
        ],
        switch (_tab) {
          _EntryTab.id => _buildDirectInput(theme, isLink: false),
          _EntryTab.link => _buildDirectInput(theme, isLink: true),
          _EntryTab.search => _buildSearchView(theme),
          _EntryTab.favorites => _buildFavoritesView(theme, caps),
          null => const SizedBox.shrink(),
        },
        if (_detailsLoading || _detailsError != null || _details != null) ...[
          const SizedBox(height: 12),
          _buildDetailsCard(theme),
        ],
      ],
    );
  }

  String _tabLabel(_EntryTab tab) => switch (tab) {
    _EntryTab.id => '作品ID',
    _EntryTab.link => '链接',
    _EntryTab.search => '搜索',
    _EntryTab.favorites => '收藏夹',
  };

  Widget _buildDirectInput(ThemeData theme, {required bool isLink}) {
    final ctrl = isLink ? _linkCtrl : _idCtrl;
    return Row(
      children: [
        Expanded(
          child: TextField(
            controller: ctrl,
            textInputAction: TextInputAction.go,
            onSubmitted: (v) => _openDetails(v, byLink: isLink),
            decoration: InputDecoration(
              isDense: true,
              border: const OutlineInputBorder(),
              hintText: isLink ? '粘贴作品链接' : '输入作品 ID',
            ),
          ),
        ),
        const SizedBox(width: 8),
        FilledButton(
          onPressed: _detailsLoading
              ? null
              : () => _openDetails(ctrl.text, byLink: isLink),
          child: const Text('解析'),
        ),
      ],
    );
  }

  Widget _buildSearchView(ThemeData theme) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        Row(
          children: [
            Expanded(
              child: TextField(
                controller: _searchCtrl,
                textInputAction: TextInputAction.search,
                onSubmitted: (_) => _runSearch(page: 1),
                decoration: const InputDecoration(
                  isDense: true,
                  border: OutlineInputBorder(),
                  hintText: '输入关键词搜索',
                ),
              ),
            ),
            const SizedBox(width: 8),
            FilledButton(
              onPressed: _searchLoading ? null : () => _runSearch(page: 1),
              child: const Text('搜索'),
            ),
          ],
        ),
        const SizedBox(height: 10),
        if (_searchLoading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Center(child: CircularProgressIndicator(strokeWidth: 2.5)),
          )
        else if (_searchError != null)
          _buildErrorBox(
            theme,
            _searchError!,
            onRetry: _activeQuery.isEmpty
                ? null
                : () => _runSearch(page: _searchPage, query: _activeQuery),
          )
        else if (_activeQuery.isEmpty)
          Text(
            '输入关键词后开始检索。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          )
        else if (_searchBooks.isEmpty)
          Text(
            '未找到相关作品。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          )
        else ...[
          _buildBookList(theme, _searchBooks),
          if (_searchPage > 1 || _searchHasMore) ...[
            const SizedBox(height: 8),
            _buildPager(
              page: _searchPage,
              hasMore: _searchHasMore,
              loading: _searchLoading,
              onPage: (p) => _runSearch(page: p, query: _activeQuery),
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildFavoritesView(ThemeData theme, VeneraCapabilities caps) {
    if (!_canBrowseFavorites(caps)) {
      return Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: theme.colorScheme.surfaceContainerLow,
          borderRadius: BorderRadius.circular(10),
        ),
        child: Wrap(
          spacing: 10,
          runSpacing: 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text('请先登录当前档案后再浏览收藏夹。', style: theme.textTheme.bodyMedium),
            if (caps.formLogin)
              FilledButton.tonal(
                onPressed: _authBusy ? null : _openLogin,
                style: _compactBtnStyle,
                child: const Text('登录'),
              ),
            if (caps.webLogin)
              OutlinedButton(
                onPressed: _authBusy ? null : _openWebLogin,
                style: _compactBtnStyle,
                child: const Text('网页登录'),
              ),
          ],
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (caps.folders && _folders.isNotEmpty) ...[
          Row(
            children: [
              Expanded(
                child: _CompactDropdown<String>(
                  value: _selectedFolderId,
                  enabled: !_favLoading,
                  items: [
                    for (final f in _folders)
                      DropdownMenuItem(
                        value: f.id,
                        child: Text(
                          f.title.trim().isEmpty ? f.id : f.title.trim(),
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                        ),
                      ),
                  ],
                  onChanged: _selectFolder,
                ),
              ),
              const SizedBox(width: 4),
              IconButton(
                tooltip: '刷新收藏夹',
                visualDensity: VisualDensity.compact,
                onPressed: _favLoading ? null : _loadFavoritesRoot,
                icon: const Icon(Icons.refresh, size: 20),
              ),
            ],
          ),
          const SizedBox(height: 8),
        ],
        if (_favLoading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Center(child: CircularProgressIndicator(strokeWidth: 2.5)),
          )
        else if (_favError != null)
          _buildErrorBox(
            theme,
            _favError!,
            onRetry: _foldersLoaded
                ? () => _loadFavoritesPage(_favPage)
                : _loadFavoritesRoot,
          )
        else if (_favBooks.isEmpty)
          Row(
            children: [
              Expanded(
                child: Text(
                  '当前收藏夹暂无作品。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: theme.colorScheme.onSurfaceVariant,
                  ),
                ),
              ),
              if (!caps.folders || _folders.isEmpty)
                TextButton(
                  onPressed: _loadFavoritesRoot,
                  style: _compactBtnStyle,
                  child: const Text('刷新'),
                ),
            ],
          )
        else ...[
          _buildBookList(theme, _favBooks),
          if (_favPage > 1 || _favHasMore) ...[
            const SizedBox(height: 8),
            _buildPager(
              page: _favPage,
              hasMore: _favHasMore,
              loading: _favLoading,
              onPage: _loadFavoritesPage,
            ),
          ],
        ],
      ],
    );
  }

  Widget _buildBookList(ThemeData theme, List<VeneraBook> books) {
    final cs = theme.colorScheme;
    return DecoratedBox(
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(10),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            for (var i = 0; i < books.length; i++) ...[
              if (i > 0) const Divider(height: 1),
              _buildBookTile(theme, books[i]),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildBookTile(ThemeData theme, VeneraBook book) {
    final cs = theme.colorScheme;
    final selected = _detailsInput == book.id;
    final label = book.title.trim().isEmpty ? book.id : book.title.trim();
    return Material(
      color: selected ? cs.primaryContainer.withAlpha(90) : Colors.transparent,
      child: InkWell(
        onTap: () =>
            _openDetails(book.id, byLink: false, titleHint: book.title),
        child: Padding(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 9),
          child: Row(
            children: [
              Expanded(
                child: Text(
                  label,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.bodyMedium,
                ),
              ),
              const SizedBox(width: 6),
              Icon(Icons.chevron_right, size: 18, color: cs.onSurfaceVariant),
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildPager({
    required int page,
    required bool hasMore,
    required bool loading,
    required void Function(int) onPage,
  }) {
    return Row(
      mainAxisAlignment: MainAxisAlignment.spaceBetween,
      children: [
        OutlinedButton(
          onPressed: !loading && page > 1 ? () => onPage(page - 1) : null,
          style: _compactBtnStyle,
          child: const Text('上一页'),
        ),
        Flexible(
          child: Text(
            '第 $page 页',
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
          ),
        ),
        OutlinedButton(
          onPressed: !loading && hasMore ? () => onPage(page + 1) : null,
          style: _compactBtnStyle,
          child: const Text('下一页'),
        ),
      ],
    );
  }

  Widget _buildDetailsCard(ThemeData theme) {
    final cs = theme.colorScheme;
    final d = _details;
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
              Expanded(
                child: Text(
                  d != null
                      ? (d.title.trim().isEmpty ? d.id : d.title.trim())
                      : (_detailsTitleHint?.trim().isNotEmpty == true
                            ? _detailsTitleHint!.trim()
                            : '作品详情'),
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleSmall?.copyWith(
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              IconButton(
                tooltip: '关闭',
                visualDensity: VisualDensity.compact,
                onPressed: () => setState(_clearDetailsState),
                icon: const Icon(Icons.close, size: 18),
              ),
            ],
          ),
          if (_detailsLoading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 14),
              child: Center(child: CircularProgressIndicator(strokeWidth: 2.5)),
            )
          else if (_detailsError != null)
            _buildErrorBox(
              theme,
              _detailsError!,
              onRetry: _detailsInput == null
                  ? null
                  : () => _openDetails(
                      _detailsInput!,
                      byLink: _detailsByLink,
                      titleHint: _detailsTitleHint,
                    ),
            )
          else if (d != null) ...[
            if (d.chapters.isEmpty)
              Padding(
                padding: const EdgeInsets.only(top: 4, bottom: 10),
                child: Text(
                  '无分章节，将整本加入转换任务。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              )
            else ...[
              Wrap(
                spacing: 6,
                runSpacing: 4,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '共 ${d.chapters.length} 章 · 已选 ${_selectedChapters.length}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  TextButton(
                    onPressed: _submitting
                        ? null
                        : () => setState(() {
                            _selectedChapters = {
                              for (var i = 0; i < d.chapters.length; i++) i,
                            };
                          }),
                    style: _compactBtnStyle,
                    child: const Text('全选'),
                  ),
                  TextButton(
                    onPressed: _submitting
                        ? null
                        : () => setState(() {
                            _selectedChapters = {
                              for (var i = 0; i < d.chapters.length; i++)
                                if (!_selectedChapters.contains(i)) i,
                            };
                          }),
                    style: _compactBtnStyle,
                    child: const Text('反选'),
                  ),
                  TextButton(
                    onPressed: _submitting || _selectedChapters.isEmpty
                        ? null
                        : () => setState(() => _selectedChapters = {}),
                    style: _compactBtnStyle,
                    child: const Text('清空'),
                  ),
                ],
              ),
              const SizedBox(height: 6),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: DecoratedBox(
                  decoration: BoxDecoration(
                    color: cs.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: cs.outlineVariant),
                  ),
                  child: ListView.separated(
                    shrinkWrap: true,
                    itemCount: d.chapters.length,
                    separatorBuilder: (_, _) => const Divider(height: 1),
                    itemBuilder: (_, idx) {
                      final ch = d.chapters[idx];
                      final checked = _selectedChapters.contains(idx);
                      final title = ch.title.trim().isEmpty
                          ? ch.id
                          : ch.title.trim();
                      return InkWell(
                        onTap: _submitting
                            ? null
                            : () => setState(() {
                                if (checked) {
                                  _selectedChapters.remove(idx);
                                } else {
                                  _selectedChapters.add(idx);
                                }
                              }),
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 8,
                            vertical: 6,
                          ),
                          child: Row(
                            children: [
                              Checkbox(
                                value: checked,
                                visualDensity: VisualDensity.compact,
                                materialTapTargetSize:
                                    MaterialTapTargetSize.shrinkWrap,
                                onChanged: _submitting
                                    ? null
                                    : (v) => setState(() {
                                        if (v == true) {
                                          _selectedChapters.add(idx);
                                        } else {
                                          _selectedChapters.remove(idx);
                                        }
                                      }),
                              ),
                              const SizedBox(width: 6),
                              Expanded(
                                child: Text(
                                  title,
                                  maxLines: 2,
                                  overflow: TextOverflow.ellipsis,
                                  style: theme.textTheme.bodyMedium,
                                ),
                              ),
                            ],
                          ),
                        ),
                      );
                    },
                  ),
                ),
              ),
              const SizedBox(height: 10),
            ],
            ListenableBuilder(
              listenable: AppState.instance,
              builder: (_, _) => Wrap(
                spacing: 8,
                runSpacing: 8,
                alignment: WrapAlignment.spaceBetween,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: [
                  Text(
                    '按首页设置入队：${AppState.instance.homeSettings.label}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                  FilledButton.icon(
                    onPressed:
                        _submitting ||
                            (d.chapters.isNotEmpty && _selectedChapters.isEmpty)
                        ? null
                        : _submitSelected,
                    icon: _submitting
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.playlist_add, size: 18),
                    label: Text(
                      d.chapters.isEmpty
                          ? '整本加入任务'
                          : '加入任务 (${_selectedChapters.length})',
                    ),
                  ),
                ],
              ),
            ),
          ],
        ],
      ),
    );
  }

  Widget _buildErrorBox(
    ThemeData theme,
    String message, {
    VoidCallback? onRetry,
  }) {
    final cs = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
      decoration: BoxDecoration(
        color: cs.errorContainer.withAlpha(140),
        borderRadius: BorderRadius.circular(8),
      ),
      child: Row(
        children: [
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onErrorContainer,
              ),
            ),
          ),
          if (onRetry != null) ...[
            const SizedBox(width: 8),
            TextButton(
              onPressed: onRetry,
              style: _compactBtnStyle,
              child: const Text('重试'),
            ),
          ],
        ],
      ),
    );
  }
}

class _CompactDropdown<T> extends StatelessWidget {
  const _CompactDropdown({
    required this.value,
    required this.items,
    required this.onChanged,
    this.enabled = true,
  });

  final T? value;
  final List<DropdownMenuItem<T>> items;
  final ValueChanged<T?> onChanged;
  final bool enabled;

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final hasMatch = items.any((item) => item.value == value);
    return InputDecorator(
      decoration: InputDecoration(
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: cs.outlineVariant),
        ),
      ),
      child: DropdownButtonHideUnderline(
        child: DropdownButton<T>(
          value: hasMatch ? value : null,
          isDense: true,
          isExpanded: true,
          items: items,
          onChanged: enabled ? onChanged : null,
        ),
      ),
    );
  }
}

class _AddProfileDialog extends StatefulWidget {
  const _AddProfileDialog({required this.source, required this.existing});

  final VeneraSource source;
  final List<String> existing;

  @override
  State<_AddProfileDialog> createState() => _AddProfileDialogState();
}

class _AddProfileDialogState extends State<_AddProfileDialog> {
  final _ctrl = TextEditingController();
  bool _saving = false;
  String? _error;

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    final name = _ctrl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '请输入档案名称');
      return;
    }
    if (name == 'default' || name == '默认档案') {
      setState(() => _error = '请使用其他档案名称');
      return;
    }
    if (widget.existing.contains(name)) {
      setState(() => _error = '该档案已存在');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await VeneraLibrary.instance.addProfile(widget.source, name);
      if (!mounted) return;
      Navigator.of(context).pop(name);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = _errorText(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('新建账号档案'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 360),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextField(
                controller: _ctrl,
                autofocus: true,
                enabled: !_saving,
                onSubmitted: (_) => _submit(),
                decoration: const InputDecoration(
                  isDense: true,
                  border: OutlineInputBorder(),
                  labelText: '档案名称',
                  hintText: '例如：小号、工作账号',
                ),
              ),
              if (_error != null) ...[
                const SizedBox(height: 8),
                Text(
                  _error!,
                  style: TextStyle(color: Theme.of(context).colorScheme.error),
                ),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _saving ? null : _submit,
          child: Text(_saving ? '创建中...' : '创建'),
        ),
      ],
    );
  }
}

class _LoginDialog extends StatefulWidget {
  const _LoginDialog({required this.source});

  final VeneraSource source;

  @override
  State<_LoginDialog> createState() => _LoginDialogState();
}

class _LoginDialogState extends State<_LoginDialog> {
  List<String> _fields = const [];
  List<TextEditingController> _ctrls = const [];
  List<bool> _obscure = const [];
  bool _loading = true;
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final c in _ctrls) {
      c.dispose();
    }
    super.dispose();
  }

  Future<void> _load() async {
    try {
      final fields = await VeneraLibrary.instance.loginFields(widget.source);
      if (!mounted) return;
      setState(() {
        _fields = fields;
        _ctrls = [for (final _ in fields) TextEditingController()];
        _obscure = [
          for (final f in fields) _isSecretField(f, allFields: fields),
        ];
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _errorText(e);
      });
    }
  }

  Future<void> _submit() async {
    if (_submitting || _fields.isEmpty) return;
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await VeneraLibrary.instance.login(widget.source, [
        for (final c in _ctrls) c.text,
      ]);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = _errorText(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
      title: Text('登录 · ${widget.source.name}'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 400),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 20),
                  child: Center(
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                )
              else if (_fields.isEmpty && _error == null)
                const Text('该图源未提供登录字段。')
              else
                for (var i = 0; i < _fields.length; i++) ...[
                  if (i > 0) const SizedBox(height: 10),
                  TextField(
                    controller: _ctrls[i],
                    enabled: !_submitting,
                    obscureText: _obscure[i],
                    autocorrect: false,
                    enableSuggestions: false,
                    textInputAction: i == _fields.length - 1
                        ? TextInputAction.done
                        : TextInputAction.next,
                    onSubmitted: i == _fields.length - 1
                        ? (_) => _submit()
                        : null,
                    decoration: InputDecoration(
                      isDense: true,
                      border: const OutlineInputBorder(),
                      labelText: _fields[i],
                      suffixIcon: _isSecretField(_fields[i], allFields: _fields)
                          ? IconButton(
                              onPressed: () =>
                                  setState(() => _obscure[i] = !_obscure[i]),
                              icon: Icon(
                                _obscure[i]
                                    ? Icons.visibility_outlined
                                    : Icons.visibility_off_outlined,
                                size: 18,
                              ),
                            )
                          : null,
                    ),
                  ),
                ],
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(_error!, style: TextStyle(color: cs.error)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        if (!_loading && _fields.isNotEmpty)
          FilledButton(
            onPressed: _submitting ? null : _submit,
            child: Text(_submitting ? '登录中...' : '登录'),
          ),
      ],
    );
  }
}

class _WebLoginDialog extends StatefulWidget {
  const _WebLoginDialog({required this.source});

  final VeneraSource source;

  @override
  State<_WebLoginDialog> createState() => _WebLoginDialogState();
}

class _WebLoginDialogState extends State<_WebLoginDialog> {
  String _url = '';
  List<String> _fields = const [];
  final Map<String, TextEditingController> _ctrls = {};
  final Map<String, bool> _obscure = {};
  bool _loading = true;
  bool _submitting = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final c in _ctrls.values) {
      c.dispose();
    }
    super.dispose();
  }

  Uri? get _validUri {
    final uri = Uri.tryParse(_url.trim());
    if (uri == null || uri.host.isEmpty) return null;
    if (uri.scheme != 'http' && uri.scheme != 'https') return null;
    return uri;
  }

  Future<void> _load() async {
    try {
      final fieldsFuture = VeneraLibrary.instance.webLoginFields(widget.source);
      final urlFuture = VeneraLibrary.instance
          .webLoginUrl(widget.source)
          .catchError((_) => '');
      final rawFields = await fieldsFuture;
      final rawUrl = (await urlFuture).trim();
      if (!mounted) return;
      final seen = <String>{};
      final fields = [
        for (final f in rawFields)
          if (f.trim().isNotEmpty && seen.add(f.trim())) f.trim(),
      ];
      for (final f in fields) {
        _ctrls[f] = TextEditingController();
      }
      setState(() {
        _url = rawUrl;
        _fields = fields;
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _errorText(e);
      });
    }
  }

  Future<void> _openBrowser() async {
    final uri = _validUri;
    if (uri == null) return;
    try {
      final ok = await launchUrl(uri, mode: LaunchMode.externalApplication);
      if (!ok && mounted) {
        setState(() => _error = '无法打开系统浏览器，请手动访问：$_url');
      }
    } catch (e) {
      if (mounted) setState(() => _error = _errorText(e));
    }
  }

  Future<void> _submit() async {
    if (_submitting || _fields.isEmpty) return;
    final values = <String, String>{};
    for (final f in _fields) {
      final v = _ctrls[f]!.text.trim();
      if (v.isNotEmpty) values[f] = v;
    }
    if (values.isEmpty) {
      setState(() => _error = '请至少填写一项会话字段');
      return;
    }
    setState(() {
      _submitting = true;
      _error = null;
    });
    try {
      await VeneraLibrary.instance.loginWebSession(widget.source, values);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _error = _errorText(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return AlertDialog(
      title: Text('网页登录 · ${widget.source.name}'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 20),
                  child: Center(
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                )
              else if (_fields.isEmpty)
                Text(
                  _error ?? '此图源未提供可用的网页会话字段，网页登录方式暂不可用。',
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: _error != null ? cs.error : cs.onSurfaceVariant,
                  ),
                )
              else ...[
                Text(
                  '请在自己的浏览器中打开原站并完成登录，然后手工填入下方要求的会话字段。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                if (_validUri != null) ...[
                  const SizedBox(height: 10),
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      onPressed: _submitting ? null : _openBrowser,
                      icon: const Icon(Icons.open_in_new, size: 16),
                      label: const Text('在浏览器中打开原站'),
                    ),
                  ),
                ],
                const SizedBox(height: 10),
                for (var i = 0; i < _fields.length; i++) ...[
                  if (i > 0) const SizedBox(height: 10),
                  TextField(
                    controller: _ctrls[_fields[i]],
                    enabled: !_submitting,
                    obscureText: _obscure[_fields[i]] ?? true,
                    autocorrect: false,
                    enableSuggestions: false,
                    maxLines: 1,
                    decoration: InputDecoration(
                      isDense: true,
                      border: const OutlineInputBorder(),
                      labelText: _fields[i],
                      suffixIcon: IconButton(
                        onPressed: _submitting
                            ? null
                            : () => setState(() {
                                final key = _fields[i];
                                _obscure[key] = !(_obscure[key] ?? true);
                              }),
                        tooltip: (_obscure[_fields[i]] ?? true) ? '显示' : '隐藏',
                        icon: Icon(
                          (_obscure[_fields[i]] ?? true)
                              ? Icons.visibility
                              : Icons.visibility_off,
                          size: 18,
                        ),
                      ),
                    ),
                  ),
                ],
                if (_error != null) ...[
                  const SizedBox(height: 10),
                  Text(_error!, style: TextStyle(color: cs.error)),
                ],
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _submitting ? null : () => Navigator.of(context).pop(),
          child: Text(_fields.isEmpty ? '关闭' : '取消'),
        ),
        if (!_loading && _fields.isNotEmpty)
          FilledButton(
            onPressed: _submitting ? null : _submit,
            child: Text(_submitting ? '提交中...' : '保存会话'),
          ),
      ],
    );
  }
}

enum _SettingKind { toggle, select, text }

class _SelectOption {
  const _SelectOption(this.value, this.label);

  final dynamic value;
  final String label;
}

class _SettingEntry {
  _SettingEntry({
    required this.key,
    required this.title,
    required this.kind,
    this.options = const [],
    this.boolValue = false,
    this.selectValue,
    this.controller,
  });

  final String key;
  final String title;
  final _SettingKind kind;
  final List<_SelectOption> options;
  bool boolValue;
  dynamic selectValue;
  final TextEditingController? controller;
}

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog({required this.source});

  final VeneraSource source;

  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  List<_SettingEntry> _entries = const [];
  bool _loading = true;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _load();
  }

  @override
  void dispose() {
    for (final e in _entries) {
      e.controller?.dispose();
    }
    super.dispose();
  }

  List<_SettingEntry> _parse(Map<String, dynamic> raw) {
    final result = <_SettingEntry>[];
    for (final item in raw.entries) {
      final k = item.key;
      final v = item.value;
      if (v is Map) {
        final type = (v['type'] ?? '').toString().toLowerCase();
        if (type == 'callback' || type == 'action') continue;
        final rawTitle = (v['title'] ?? v['label'] ?? v['name'] ?? k)
            .toString()
            .trim();
        final title = rawTitle.isEmpty ? k : rawTitle;
        final current = v['value'] ?? v['current'] ?? v['default'];
        final opts = _parseOptions(v['options']);
        if (type == 'switch' ||
            type == 'bool' ||
            (type.isEmpty && current is bool)) {
          result.add(
            _SettingEntry(
              key: k,
              title: title,
              kind: _SettingKind.toggle,
              boolValue: current == true,
            ),
          );
        } else if ((type == 'select' || (type.isEmpty && opts.isNotEmpty)) &&
            opts.isNotEmpty) {
          dynamic selected = opts.first.value;
          for (final o in opts) {
            if (o.value == current ||
                (current != null && o.value.toString() == current.toString())) {
              selected = o.value;
              break;
            }
          }
          result.add(
            _SettingEntry(
              key: k,
              title: title,
              kind: _SettingKind.select,
              options: opts,
              selectValue: selected,
            ),
          );
        } else {
          result.add(
            _SettingEntry(
              key: k,
              title: title,
              kind: _SettingKind.text,
              controller: TextEditingController(
                text: current?.toString() ?? '',
              ),
            ),
          );
        }
      } else if (v is bool) {
        result.add(
          _SettingEntry(
            key: k,
            title: k,
            kind: _SettingKind.toggle,
            boolValue: v,
          ),
        );
      } else {
        result.add(
          _SettingEntry(
            key: k,
            title: k,
            kind: _SettingKind.text,
            controller: TextEditingController(text: v?.toString() ?? ''),
          ),
        );
      }
    }
    return result;
  }

  List<_SelectOption> _parseOptions(dynamic raw) {
    final opts = <_SelectOption>[];
    final seen = <dynamic>{};
    if (raw is List) {
      for (final o in raw) {
        final dynamic val;
        final String text;
        if (o is Map) {
          val = o['value'] ?? o['key'] ?? o['id'];
          text =
              (o['text'] ?? o['label'] ?? o['title'] ?? o['name'] ?? val ?? '')
                  .toString();
        } else {
          val = o;
          text = o.toString();
        }
        if (val != null && seen.add(val)) {
          opts.add(_SelectOption(val, text.isEmpty ? val.toString() : text));
        }
      }
    } else if (raw is Map) {
      for (final e in raw.entries) {
        if (seen.add(e.key)) {
          opts.add(
            _SelectOption(e.key, e.value?.toString() ?? e.key.toString()),
          );
        }
      }
    }
    return opts;
  }

  Future<void> _load() async {
    try {
      final raw = await VeneraLibrary.instance.settings(widget.source);
      if (!mounted) return;
      setState(() {
        _entries = _parse(raw);
        _loading = false;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loading = false;
        _error = _errorText(e);
      });
    }
  }

  Future<void> _save() async {
    if (_saving || _entries.isEmpty) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    final payload = <String, dynamic>{};
    for (final e in _entries) {
      payload[e.key] = switch (e.kind) {
        _SettingKind.toggle => e.boolValue,
        _SettingKind.select => e.selectValue,
        _SettingKind.text => e.controller!.text,
      };
    }
    try {
      await VeneraLibrary.instance.saveSettings(widget.source, payload);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = _errorText(e);
      });
    }
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return AlertDialog(
      title: Text('图源设置 · ${widget.source.name}'),
      content: ConstrainedBox(
        constraints: const BoxConstraints(maxWidth: 420),
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_loading)
                const Padding(
                  padding: EdgeInsets.symmetric(vertical: 20),
                  child: Center(
                    child: CircularProgressIndicator(strokeWidth: 2.5),
                  ),
                )
              else if (_entries.isEmpty && _error == null)
                const Text('该图源暂无可配置项。')
              else
                for (var i = 0; i < _entries.length; i++) ...[
                  if (i > 0) const SizedBox(height: 10),
                  _buildEntry(theme, _entries[i]),
                ],
              if (_error != null) ...[
                const SizedBox(height: 10),
                Text(_error!, style: TextStyle(color: theme.colorScheme.error)),
              ],
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: _saving ? null : () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        if (!_loading && _entries.isNotEmpty)
          FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '保存中...' : '保存'),
          ),
      ],
    );
  }

  Widget _buildEntry(ThemeData theme, _SettingEntry e) {
    return switch (e.kind) {
      _SettingKind.toggle => SwitchListTile(
        contentPadding: EdgeInsets.zero,
        dense: true,
        title: Text(e.title),
        value: e.boolValue,
        onChanged: _saving ? null : (v) => setState(() => e.boolValue = v),
      ),
      _SettingKind.select => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(e.title, style: theme.textTheme.labelMedium),
          const SizedBox(height: 4),
          _CompactDropdown<dynamic>(
            value: e.selectValue,
            enabled: !_saving,
            items: [
              for (final o in e.options)
                DropdownMenuItem(
                  value: o.value,
                  child: Text(
                    o.label,
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
            ],
            onChanged: (v) => setState(() => e.selectValue = v),
          ),
        ],
      ),
      _SettingKind.text => TextField(
        controller: e.controller,
        enabled: !_saving,
        decoration: InputDecoration(
          isDense: true,
          border: const OutlineInputBorder(),
          labelText: e.title,
        ),
      ),
    };
  }
}
