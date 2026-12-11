import 'dart:convert';
import 'dart:io';

import 'package:dio/dio.dart' show CancelToken;
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';
import 'package:url_launcher/url_launcher.dart';

import '../services/venera_library.dart';
import '../state.dart';
import 'choice_field.dart';
import 'gallery_download_controls.dart';
import 'source_archive_choices.dart';
import 'workspace_page.dart';

import 'login_sheet.dart';
import 'source_tag_search.dart';
import 'source_book_label.dart';
import 'browser_import_sheet.dart';
part 'source_accounts_page.dart';
part 'source_panel_batch.dart';
part 'source_probe_button.dart';

enum _EntryTab { id, link }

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

enum _SourcePanelMode { home, search, favorites }

class SourcePanel extends StatefulWidget {
  const SourcePanel({super.key, required this.source, this.embedded = false})
    : _mode = _SourcePanelMode.home,
      _initialHasLogin = false;

  const SourcePanel._page({
    required this.source,
    required this._mode,
    required this._initialHasLogin,
  }) : embedded = false;

  final VeneraSource source;
  final bool embedded;
  final _SourcePanelMode _mode;
  final bool _initialHasLogin;

  @override
  State<SourcePanel> createState() => _SourcePanelState();
}

class _SourcePanelState extends State<SourcePanel> {
  final _idCtrl = TextEditingController();
  final _linkCtrl = TextEditingController();
  final _searchCtrl = TextEditingController();

  late VeneraSource _activeSource;
  List<VeneraAccount> _accounts = const [];
  bool _knownHasLogin = false;
  final _detailsKey = GlobalKey();

  VeneraCapabilities? _caps;
  bool _capsLoading = true;
  String? _capsError;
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

  int _searchHistoryGen = 0;
  List<String> _searchHistory = const [];
  bool _searchHistoryLoading = false;
  bool _searchHistoryClearing = false;

  int _batchGen = 0;
  _BatchRun? _batchRun;
  final Map<String, VeneraBook> _selectedBooks = {};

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
  bool _mergeChapters = false;
  bool _submitting = false;

  String get _profileId => _activeSource.profileId;

  bool get _isHome => widget._mode == _SourcePanelMode.home;

  bool get _isSearch => widget._mode == _SourcePanelMode.search;

  bool get _isFavorites => widget._mode == _SourcePanelMode.favorites;

  List<VeneraAccount> get _enabledAccounts {
    final seen = <String>{};
    return [
      for (final a in _accounts)
        if (a.enabled && seen.add(a.id)) a,
    ];
  }

  VeneraAccount? get _currentAccount {
    if (_profileId == VeneraLibrary.guestProfileId) return null;
    for (final a in _accounts) {
      if (a.id == _profileId && a.enabled) return a;
    }
    return null;
  }

  bool get _isGuest => _currentAccount == null;

  String _accountDisplayName(VeneraAccount account) {
    final name = account.name.trim();
    return name.isNotEmpty ? name : _profileLabel(account.id);
  }

  String get _currentAccountLabel {
    final acc = _currentAccount;
    return acc == null ? '访客' : _accountDisplayName(acc);
  }

  bool _hasLoginCapability(VeneraCapabilities? c) =>
      c != null && (c.login || c.formLogin || c.webLogin);

  bool get _showAccountsEntry =>
      _caps != null ? _hasLoginCapability(_caps) : _knownHasLogin;

  bool get _isSignedIn =>
      !_isGuest &&
      (_caps?.loggedIn ?? VeneraLibrary.instance.isSignedIn(_activeSource));

  @override
  void initState() {
    super.initState();
    _knownHasLogin = widget._initialHasLogin;
    _syncAccountsState();
    _loadCapabilities(notifyBeforeLoad: false);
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
    final modeChanged = oldWidget._mode != widget._mode;
    final prevProfileId = _profileId;
    final nextAccounts = VeneraLibrary.instance.accounts(cur);
    final nextActive = VeneraLibrary.instance.activeSource(cur);
    final profileChanged = nextActive.profileId != prevProfileId;
    _accounts = nextAccounts;
    _activeSource = nextActive;
    if (sourceChanged || modeChanged || profileChanged) {
      if (sourceChanged) _knownHasLogin = widget._initialHasLogin;
      _resetSessionState(
        clearInputs: sourceChanged,
        resetTab: sourceChanged || modeChanged,
      );
      _loadCapabilities(notifyBeforeLoad: false);
    }
  }

  @override
  void dispose() {
    _batchGen++;
    _searchHistoryGen++;
    _idCtrl.dispose();
    _linkCtrl.dispose();
    _searchCtrl.dispose();
    super.dispose();
  }

  void _mutate(VoidCallback fn) => setState(fn);

  List<_EntryTab> _availableDirectTabs(VeneraCapabilities c) => [
    if (c.id) _EntryTab.id,
    if (c.link) _EntryTab.link,
  ];

  bool _canBrowseFavorites(VeneraCapabilities c) =>
      c.favorites && ((!_isGuest && c.loggedIn) || !_hasLoginCapability(c) || c.publicFavoriteFolders);

  void _clearDetailsState() {
    _detailsGen++;
    _details = null;
    _detailsInput = null;
    _detailsByLink = false;
    _detailsTitleHint = null;
    _detailsLoading = false;
    _detailsError = null;
    _selectedChapters = {};
    _mergeChapters = false;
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
    _selectedBooks.clear();
  }

  void _clearSearchState() {
    _searchGen++;
    _activeQuery = '';
    _searchBooks = const [];
    _searchPage = 1;
    _searchHasMore = false;
    _searchLoading = false;
    _searchError = null;
    _selectedBooks.clear();
  }

  void _resetSessionState({bool clearInputs = false, bool resetTab = false}) {
    _sessionGen++;
    _capGen++;
    _qualityGen++;
    _caps = null;
    _capsError = null;
    _capsLoading = true;
    _qualityBusy = false;
    if (resetTab) _tab = null;
    if (clearInputs) {
      _idCtrl.clear();
      _linkCtrl.clear();
      _searchCtrl.clear();
    }
    _clearSearchState();
    _clearSearchHistoryState();
    _clearFavoritesState();
    _clearBatchState();
    _clearDetailsState();
  }

  void _syncAccountsState() {
    _accounts = VeneraLibrary.instance.accounts(widget.source);
    _activeSource = VeneraLibrary.instance.activeSource(widget.source);
  }

  Future<void> _loadCapabilities({
    bool autoLoadFavorites = true,
    bool forceReloadFavorites = false,
    bool notifyBeforeLoad = true,
  }) async {
    final sGen = _sessionGen;
    final gen = ++_capGen;
    final source = _activeSource;
    if (notifyBeforeLoad) {
      setState(() {
        _capsLoading = true;
        _capsError = null;
      });
    } else {
      _capsLoading = true;
      _capsError = null;
    }
    try {
      final caps = await VeneraLibrary.instance.capabilities(source);
      if (!mounted || sGen != _sessionGen || gen != _capGen) return;
      final directTabs = _availableDirectTabs(caps);
      final nextTab = _isHome
          ? (_tab != null && directTabs.contains(_tab)
                ? _tab
                : (directTabs.isEmpty ? null : directTabs.first))
          : null;
      final canFav = _canBrowseFavorites(caps);
      final needFavLoad =
          forceReloadFavorites ||
          (autoLoadFavorites &&
              !_favLoading &&
              (!_foldersLoaded || (_favBooks.isEmpty && _favError != null)));
      setState(() {
        if (_isHome && _tab != nextTab) {
          _clearBatchState();
        }
        _caps = caps;
        _knownHasLogin = _hasLoginCapability(caps);
        _capsLoading = false;
        _capsError = null;
        _tab = nextTab;
        if (_isSearch && !caps.search) {
          _clearSearchState();
          _clearSearchHistoryState();
          _clearBatchState();
        }
        if (_isFavorites && !canFav) {
          _clearFavoritesState();
          _clearBatchState();
          _clearDetailsState();
        }
      });
      if (_isFavorites && canFav && needFavLoad) {
        _loadFavoritesRoot();
      }
      if (_isSearch && caps.search && !_searchHistoryLoading) {
        _loadSearchHistory();
      }
    } catch (e) {
      if (!mounted || sGen != _sessionGen || gen != _capGen) return;
      setState(() {
        _capsLoading = false;
        _capsError = _errorText(e);
      });
    }
  }

  void _switchAccount(String nextId) {
    if (nextId == _profileId || nextId == VeneraLibrary.guestProfileId) return;
    final isEnabled = _accounts.any((a) => a.id == nextId && a.enabled);
    if (!isEnabled) return;
    VeneraLibrary.instance.selectProfile(widget.source, nextId);
    final nextAccounts = VeneraLibrary.instance.accounts(widget.source);
    final nextActive = VeneraLibrary.instance.activeSource(widget.source);
    if (nextActive.profileId == _profileId) {
      setState(() {
        _accounts = nextAccounts;
        _activeSource = nextActive;
      });
      return;
    }
    setState(() {
      _accounts = nextAccounts;
      _activeSource = nextActive;
      _resetSessionState();
    });
    _loadCapabilities();
  }

  Future<void> _openBrowsePage(_SourcePanelMode mode) async {
    final sGen = _sessionGen;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => SourcePanel._page(
          source: widget.source,
          mode: mode,
          initialHasLogin: _showAccountsEntry,
        ),
      ),
    );
    if (!mounted || sGen != _sessionGen) return;
    _syncAfterReturn();
  }

  Future<void> _openAccountsPage() async {
    final sGen = _sessionGen;
    await Navigator.of(context).push<void>(
      MaterialPageRoute<void>(
        builder: (_) => VeneraAccountsPage(source: widget.source),
      ),
    );
    if (!mounted || sGen != _sessionGen) return;
    _syncAfterReturn();
  }

  void _syncAfterReturn() {
    final prevProfileId = _profileId;
    final prevSignedIn = _isSignedIn;
    final nextAccounts = VeneraLibrary.instance.accounts(widget.source);
    final nextActive = VeneraLibrary.instance.activeSource(widget.source);
    final nextProfileId = nextActive.profileId;
    final nextIsGuest =
        nextProfileId == VeneraLibrary.guestProfileId ||
        !nextAccounts.any((a) => a.id == nextProfileId && a.enabled);
    final nextSignedIn =
        !nextIsGuest && VeneraLibrary.instance.isSignedIn(nextActive);
    final sessionChanged =
        nextProfileId != prevProfileId || nextSignedIn != prevSignedIn;
    setState(() {
      _accounts = nextAccounts;
      _activeSource = nextActive;
      if (sessionChanged) _resetSessionState();
    });
    _loadCapabilities();
  }

  void _refreshStatus() {
    final prevProfileId = _profileId;
    final nextAccounts = VeneraLibrary.instance.accounts(widget.source);
    final nextActive = VeneraLibrary.instance.activeSource(widget.source);
    setState(() {
      _accounts = nextAccounts;
      _activeSource = nextActive;
      if (nextActive.profileId != prevProfileId) _resetSessionState();
    });
    _loadCapabilities(forceReloadFavorites: _isFavorites);
  }

  void _scrollToDetails() {
    if (_isHome) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      final ctx = _detailsKey.currentContext;
      if (ctx == null) return;
      Scrollable.ensureVisible(
        ctx,
        duration: const Duration(milliseconds: 220),
        curve: Curves.easeOut,
        alignment: 0.1,
      );
    });
  }

  Future<void> _openSettings() async {
    final source = _activeSource;
    final sGen = _sessionGen;
    final saved = await Navigator.of(context).push<bool>(
      MaterialPageRoute<bool>(builder: (_) => _SettingsDialog(source: source)),
    );
    if (!mounted || sGen != _sessionGen || saved != true) return;
    _showSnack('设置已保存');
    _loadCapabilities(autoLoadFavorites: false);
  }

  void _selectDirectTab(_EntryTab tab) {
    if (_tab == tab) return;
    setState(() {
      _clearDetailsState();
      _clearBatchState();
      _tab = tab;
    });
  }

  Future<void> _loadFavoritesRoot({bool preserveSelectedFolder = false}) async {
    final caps = _caps;
    if (caps == null || !_canBrowseFavorites(caps)) return;
    final sGen = _sessionGen;
    final gen = ++_favGen;
    final source = _activeSource;
    final previousFolderId = preserveSelectedFolder ? _selectedFolderId : null;
    setState(() {
      _clearDetailsState();
      _selectedBooks.clear();
      if (!preserveSelectedFolder) {
        _folders = const [];
        _selectedFolderId = null;
      }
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
        if (previousFolderId != null &&
            folders.any((f) => f.id == previousFolderId)) {
          folderId = previousFolderId;
        } else {
          folderId = folders.isEmpty ? null : folders.first.id;
        }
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
      _selectedBooks.clear();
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
    final isNewQuery = term != _activeQuery;
    setState(() {
      _clearDetailsState();
      if (isNewQuery) _selectedBooks.clear();
      _activeQuery = term;
      _searchBooks = const [];
      _searchPage = page;
      _searchHasMore = false;
      _searchError = null;
      _searchLoading = true;
    });
    if (page == 1 && _caps?.search == true) {
      _recordSearchHistory(source, term, sGen);
    }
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

  VeneraBook? _detailsFallbackBook;
  int? _detailsFallbackGen;
  int? _detailsFallbackSessionGen;

  VeneraBook? get _currentDetailsFallbackBook =>
      (_detailsFallbackBook != null &&
          _detailsInput != null &&
          _detailsFallbackGen == _detailsGen &&
          _detailsFallbackSessionGen == _sessionGen)
      ? _detailsFallbackBook
      : null;

  void _clearDetailsFallback() {
    _detailsFallbackBook = null;
    _detailsFallbackGen = null;
    _detailsFallbackSessionGen = null;
  }

  Future<void> _openDetails(
    String rawInput, {
    required bool byLink,
    String? titleHint,
    VeneraBook? fallbackBook,
  }) async {
    final input = rawInput.trim();
    if (input.isEmpty) {
      setState(() {
        _clearDetailsState();
        _clearDetailsFallback();
        _detailsError = byLink ? '请输入作品链接' : '请输入作品 ID';
      });
      return;
    }
    final sGen = _sessionGen;
    final gen = ++_detailsGen;
    final source = _activeSource;
    final effectiveTitleHint = titleHint?.trim().isNotEmpty == true
        ? titleHint
        : (fallbackBook != null && fallbackBook.title.trim().isNotEmpty
              ? fallbackBook.title
              : titleHint);
    setState(() {
      _details = null;
      _detailsInput = input;
      _detailsByLink = byLink;
      _detailsTitleHint = effectiveTitleHint;
      _detailsFallbackBook = fallbackBook;
      _detailsFallbackGen = gen;
      _detailsFallbackSessionGen = sGen;
      _detailsError = null;
      _detailsLoading = true;
      _selectedChapters = {};
      _mergeChapters = false;
      _submitting = false;
    });
    try {
      final fetched = byLink
          ? await VeneraLibrary.instance.detailsByLink(source, input)
          : await VeneraLibrary.instance.detailsById(source, input);
      if (!mounted || sGen != _sessionGen || gen != _detailsGen) return;
      final d = fetched.withFallback(fallbackBook);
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
    if (_qualityBusy || _capsLoading || _submitting) return;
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
      await _loadCapabilities(autoLoadFavorites: false);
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
          metadata: d,
        );
        if (!mounted || sGen != _sessionGen) return;
        _showSnack('已加入任务：$bookTitle');
      } catch (e, stackTrace) {
        Diagnostics.handled('source_panel', '提交单本下载任务', e, stackTrace);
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
      if (_mergeChapters && indices.length > 1) {
        final unique = _deduplicateChapterIndices(indices, d.chapters);
        if (unique.isEmpty) {
          if (mounted && sGen == _sessionGen) {
            _showSnack('所选章节缺少有效标识，无法加入任务');
          }
          return;
        }
        if (unique.length == 1) {
          final ch = d.chapters[unique.single];
          final chTitle = ch.title.trim().isNotEmpty ? ch.title.trim() : ch.id;
          await AppState.instance.submitSource(
            source,
            d.id,
            ch.id,
            '$bookTitle - $chTitle',
            options,
            quality: quality,
            metadata: d,
          );
          if (mounted && sGen == _sessionGen) {
            _showSnack('已加入 1 个章节任务');
          }
          return;
        }
        final chapterIds = [for (final idx in unique) d.chapters[idx].id];
        await AppState.instance.submitSource(
          source,
          d.id,
          null,
          bookTitle,
          options,
          quality: quality,
          metadata: d,
          chapterIds: chapterIds,
        );
        if (mounted && sGen == _sessionGen) {
          _showSnack('已提交合并导出任务（共 ${chapterIds.length} 章）');
        }
        return;
      }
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
          metadata: d,
        );
        count++;
      }
      if (!mounted || sGen != _sessionGen) return;
      _showSnack('已加入 $count 个章节任务');
    } catch (e, stackTrace) {
      Diagnostics.handled('source_panel', '提交章节下载任务', e, stackTrace);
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
    return _isHome ? _buildHomeCard(theme) : _buildBrowseScaffold(theme);
  }

  Widget _buildHomeCard(ThemeData theme) {
    final cs = theme.colorScheme;
    final caps = _caps;
    final hasBodyDivider =
        caps != null &&
        (_activeSource.isEhGallery || _availableDirectTabs(caps).isNotEmpty);

    return LayoutBuilder(
      builder: (_, constraints) {
        final compact = constraints.maxWidth < 460;
        final content = Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            _buildHomeHeader(theme, compact: compact),
            if (_capsLoading && caps == null)
              const Padding(
                padding: EdgeInsets.symmetric(vertical: 18),
                child: Center(
                  child: CircularProgressIndicator(strokeWidth: 2.5),
                ),
              )
            else if (_capsError != null && caps == null) ...[
              const SizedBox(height: 10),
              _buildErrorBox(theme, _capsError!, onRetry: _refreshStatus),
            ] else if (caps != null) ...[
              if (hasBodyDivider)
                Padding(
                  padding: EdgeInsets.symmetric(vertical: compact ? 10 : 14),
                  child: Divider(
                    height: 1,
                    color: cs.outlineVariant.withValues(alpha: 0.7),
                  ),
                )
              else
                SizedBox(height: compact ? 8 : 12),
              _buildHomeBody(theme, caps),
            ],
          ],
        );

        if (widget.embedded) {
          return Padding(
            padding: compact
                ? const EdgeInsets.fromLTRB(12, 10, 12, 12)
                : const EdgeInsets.all(16),
            child: content,
          );
        }

        return Container(
          decoration: BoxDecoration(
            color: cs.surface,
            borderRadius: BorderRadius.circular(14),
            border: Border.all(color: cs.outlineVariant),
          ),
          padding: EdgeInsets.all(compact ? 12 : 14),
          child: content,
        );
      },
    );
  }

  bool get _showFavoritesLoginPrompt {
    final caps = _caps;
    return _isFavorites &&
        caps != null &&
        caps.favorites &&
        !_canBrowseFavorites(caps) &&
        _hasLoginCapability(caps);
  }

  Widget _buildHomeHeader(ThemeData theme, {required bool compact}) {
    final cs = theme.colorScheme;
    final caps = _caps;
    final busy = _capsLoading || _qualityBusy;
    final refreshButton = caps != null
        ? IconButton(
            tooltip: '刷新图源状态',
            onPressed: busy ? null : _refreshStatus,
            icon: const Icon(Icons.refresh_rounded),
          )
        : null;
    final hasSearch = caps != null && caps.search;
    final hasFavorites = caps != null && caps.favorites;
    final hasBrowse = hasSearch || hasFavorites;
    final hasQuality =
        caps != null &&
        caps.quality != null &&
        caps.quality!.options.isNotEmpty;
    final gap = compact ? 8.0 : 10.0;
    final secondaryStyle = compact
        ? OutlinedButton.styleFrom(
            padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 10),
            side: BorderSide(color: cs.outlineVariant.withValues(alpha: 0.75)),
          )
        : null;

    final searchButton = hasSearch
        ? FilledButton.tonalIcon(
            onPressed: busy
                ? null
                : () => _openBrowsePage(_SourcePanelMode.search),
            icon: const Icon(Icons.search_rounded),
            label: const Text('搜索'),
          )
        : null;
    final favoritesButton = hasFavorites
        ? FilledButton.tonalIcon(
            onPressed: busy
                ? null
                : () => _openBrowsePage(_SourcePanelMode.favorites),
            icon: const Icon(Icons.bookmarks_outlined),
            label: const Text('收藏夹'),
          )
        : null;

    final secondaryTools = <Widget>[
      if (caps != null && _hasLoginCapability(caps))
        OutlinedButton.icon(
          style: secondaryStyle,
          onPressed: busy ? null : _openAccountsPage,
          icon: Icon(
            Icons.manage_accounts_outlined,
            size: compact ? 16 : null,
          ),
          label: const Text('账号管理'),
        ),
      if (caps != null && caps.settings)
        OutlinedButton.icon(
          style: secondaryStyle,
          onPressed: busy ? null : _openSettings,
          icon: Icon(Icons.tune_rounded, size: compact ? 16 : null),
          label: const Text('图源设置'),
        ),
      _SourceProbeButton(source: _activeSource, compact: compact),
      if (!_showAccountsEntry && refreshButton != null) refreshButton,
    ];

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (_showAccountsEntry) ...[
          Row(
            children: [
              Expanded(
                child: Align(
                  alignment: Alignment.centerLeft,
                  child: _buildAccountStatusChip(theme, showLoginState: true),
                ),
              ),
              ?refreshButton,
            ],
          ),
          SizedBox(height: gap),
        ],
        if (hasBrowse) ...[
          if (compact)
            Row(
              children: [
                if (searchButton != null) Expanded(child: searchButton),
                if (searchButton != null && favoritesButton != null)
                  const SizedBox(width: 8),
                if (favoritesButton != null) Expanded(child: favoritesButton),
              ],
            )
          else
            Wrap(
              spacing: 8,
              runSpacing: 8,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [?searchButton, ?favoritesButton],
            ),
          SizedBox(height: gap),
        ],
        Wrap(
          spacing: compact ? 6 : 8,
          runSpacing: compact ? 6 : 8,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: secondaryTools,
        ),
        if (hasQuality) ...[
          SizedBox(height: gap),
          Container(
            padding: EdgeInsets.symmetric(
              horizontal: compact ? 10 : 12,
              vertical: compact ? 6 : 8,
            ),
            decoration: BoxDecoration(
              color: cs.surfaceContainer.withValues(alpha: 0.65),
              borderRadius: BorderRadius.circular(10),
            ),
            child: _buildQualityControl(theme, caps.quality!, busy),
          ),
        ],
      ],
    );
  }

  Widget _buildAccountStatusChip(
    ThemeData theme, {
    required bool showLoginState,
  }) {
    final cs = theme.colorScheme;
    final signedIn = showLoginState && _isSignedIn;
    final bg = signedIn ? cs.primaryContainer : cs.surfaceContainerHigh;
    final fg = signedIn ? cs.onPrimaryContainer : cs.onSurfaceVariant;
    final text = _isGuest
        ? '当前账号：访客'
        : showLoginState
        ? '$_currentAccountLabel · ${signedIn ? '已登录' : '未登录'}'
        : '当前账号：$_currentAccountLabel';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(999),
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(Icons.person_outline, size: 16, color: fg),
          const SizedBox(width: 4),
          Flexible(
            child: Text(
              text,
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.labelMedium?.copyWith(color: fg),
            ),
          ),
        ],
      ),
    );
  }

  List<Widget> _buildBrowseActions(VeneraCapabilities? caps, bool busy) {
    if (caps == null) return const [];
    if (_isFavorites) {
      if (!caps.favorites || !_canBrowseFavorites(caps)) {
        return [
          IconButton(
            tooltip: '刷新图源状态',
            onPressed: busy ? null : _refreshStatus,
            icon: const Icon(Icons.refresh),
          ),
        ];
      }
      if (_favError != null) return const [];
      return [
        IconButton(
          tooltip: '刷新收藏夹',
          onPressed: (busy || _favLoading)
              ? null
              : () => _loadFavoritesRoot(preserveSelectedFolder: true),
          icon: const Icon(Icons.refresh),
        ),
      ];
    }
    if (!caps.search) {
      return [
        IconButton(
          tooltip: '刷新图源状态',
          onPressed: busy ? null : _refreshStatus,
          icon: const Icon(Icons.refresh),
        ),
      ];
    }
    return const [];
  }

  Widget _buildBrowseScaffold(ThemeData theme) {
    final caps = _caps;
    final busy = _capsLoading || _qualityBusy;
    final title = _isSearch ? '搜索' : '收藏夹';
    final hasDetails =
        _detailsLoading || _detailsError != null || _details != null;
    final contextBar = _buildBrowseContextBar(theme, busy);
    return WorkspacePage(
      title: '$title · ${widget.source.name}',
      maxWidth: hasDetails ? 1120 : 840,
      actions: _buildBrowseActions(caps, busy),
      body: LayoutBuilder(
        builder: (context, constraints) {
          final isWide = constraints.maxWidth >= 880;
          return SizedBox(
            width: constraints.hasBoundedWidth ? constraints.maxWidth : null,
            height: constraints.hasBoundedHeight ? constraints.maxHeight : null,
            child: SingleChildScrollView(
              padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  if (contextBar != null) ...[
                    contextBar,
                    const SizedBox(height: 12),
                  ],
                  if (_capsLoading && caps == null)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 32),
                      child: Center(
                        child: CircularProgressIndicator(strokeWidth: 2.5),
                      ),
                    )
                  else if (_capsError != null && caps == null)
                    _buildErrorBox(theme, _capsError!, onRetry: _refreshStatus)
                  else if (caps != null)
                    _buildBrowseContent(
                      theme,
                      caps,
                      isWide: isWide,
                      hasDetails: hasDetails,
                    ),
                ],
              ),
            ),
          );
        },
      ),
    );
  }

  Widget? _buildBrowseContextBar(ThemeData theme, bool busy) {
    final cs = theme.colorScheme;
    final enabled = _enabledAccounts;
    final hasLogin = _showAccountsEntry;
    final showSwitcher = enabled.isNotEmpty && (hasLogin || enabled.length > 1);
    final showAccountsButton = hasLogin && !_showFavoritesLoginPrompt;
    if (!showSwitcher && !showAccountsButton) return null;
    final dropdownValue = _currentAccount?.id ?? VeneraLibrary.guestProfileId;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: Wrap(
        spacing: 10,
        runSpacing: 8,
        crossAxisAlignment: WrapCrossAlignment.center,
        children: [
          if (showSwitcher)
            Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Text(
                  '账号',
                  style: theme.textTheme.labelMedium?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
                const SizedBox(width: 6),
                ConstrainedBox(
                  constraints: const BoxConstraints(maxWidth: 180),
                  child: _CompactDropdown<String>(
                    value: dropdownValue,
                    enabled: !busy && !_submitting,
                    items: [
                      if (_isGuest)
                        const DropdownMenuItem<String>(
                          value: VeneraLibrary.guestProfileId,
                          child: Text(
                            '访客',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                      for (final acc in enabled)
                        DropdownMenuItem<String>(
                          value: acc.id,
                          child: Text(
                            _accountDisplayName(acc),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ),
                    ],
                    onChanged: (v) {
                      if (v != null) _switchAccount(v);
                    },
                  ),
                ),
              ],
            )
          else
            _buildAccountStatusChip(theme, showLoginState: false),
          if (hasLogin && !_isGuest)
            Container(
              padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 4),
              decoration: BoxDecoration(
                color: _isSignedIn
                    ? cs.primaryContainer
                    : cs.surfaceContainerHigh,
                borderRadius: BorderRadius.circular(999),
              ),
              child: Text(
                _isSignedIn ? '已登录' : '未登录',
                style: theme.textTheme.labelMedium?.copyWith(
                  fontWeight: FontWeight.w500,
                  color: _isSignedIn
                      ? cs.onPrimaryContainer
                      : cs.onSurfaceVariant,
                ),
              ),
            ),
          if (showAccountsButton)
            OutlinedButton.icon(
              onPressed: busy ? null : _openAccountsPage,
              icon: const Icon(Icons.manage_accounts_outlined),
              label: const Text('账号管理'),
            ),
        ],
      ),
    );
  }

  Widget _buildBrowseContent(
    ThemeData theme,
    VeneraCapabilities caps, {
    required bool isWide,
    required bool hasDetails,
  }) {
    final cs = theme.colorScheme;
    if (_isSearch && !caps.search) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Text(
          '当前图源不支持搜索。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.4,
          ),
        ),
      );
    }
    if (_isFavorites && !caps.favorites) {
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 16),
        child: Text(
          '当前图源不支持收藏夹。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.4,
          ),
        ),
      );
    }

    final browser = _isSearch
        ? _buildSearchView(theme)
        : _buildFavoritesView(theme, caps);
    if (isWide && hasDetails) {
      return Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Expanded(flex: 6, child: browser),
          const SizedBox(width: 16),
          Expanded(
            flex: 5,
            child: KeyedSubtree(
              key: _detailsKey,
              child: _buildDetailsCard(theme),
            ),
          ),
        ],
      );
    }
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        browser,
        if (hasDetails) ...[
          const SizedBox(height: 12),
          KeyedSubtree(key: _detailsKey, child: _buildDetailsCard(theme)),
        ],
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
      children: [
        ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 112),
          child: Text(
            title,
            maxLines: 1,
            overflow: TextOverflow.ellipsis,
            style: theme.textTheme.labelMedium?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ),
        const SizedBox(width: 10),
        Expanded(
          child: Align(
            alignment: Alignment.centerRight,
            child: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 220),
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
          ),
        ),
        if (_qualityBusy)
          const Padding(
            padding: EdgeInsets.only(left: 8),
            child: SizedBox(
              width: 14,
              height: 14,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          ),
      ],
    );
  }

  Widget _buildHomeBody(ThemeData theme, VeneraCapabilities caps) {
    if (_activeSource.isEhGallery) {
      return GalleryDownloadControls(source: _activeSource);
    }
    final cs = theme.colorScheme;
    final directTabs = _availableDirectTabs(caps);
    if (directTabs.isEmpty) {
      if (caps.search || caps.favorites) {
        final hint = caps.search && caps.favorites
            ? '请通过上方搜索或收藏夹选择作品。'
            : caps.search
            ? '请通过上方搜索选择作品。'
            : '请通过上方收藏夹选择作品。';
        return Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Text(
            hint,
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
        );
      }
      return Padding(
        padding: const EdgeInsets.symmetric(vertical: 10),
        child: Text(
          '当前图源暂无可用的导入或浏览入口。',
          style: theme.textTheme.bodyMedium?.copyWith(
            color: cs.onSurfaceVariant,
            height: 1.4,
          ),
        ),
      );
    }

    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (directTabs.length > 1) ...[
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              for (final tab in directTabs)
                ChoiceChip(
                  label: Text(_tabLabel(tab)),
                  selected: _tab == tab,
                  onSelected: (_) => _selectDirectTab(tab),
                ),
            ],
          ),
          const SizedBox(height: 10),
        ],
        if (_tab == _EntryTab.id)
          _buildDirectInput(theme, isLink: false)
        else if (_tab == _EntryTab.link)
          _buildDirectInput(theme, isLink: true),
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
  };

  Widget _buildDirectInput(ThemeData theme, {required bool isLink}) {
    return _buildDirectInputSection(theme, isLink: isLink);
  }

  Widget _buildSearchView(ThemeData theme) {
    final batch = _batchRun?.origin == _BatchOrigin.search ? _batchRun : null;
    final errorMessage = _searchError == null
        ? null
        : (_searchPage > 1 && _activeQuery.isNotEmpty
              ? '第 $_searchPage 页搜索失败：$_searchError'
              : _searchError!);
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        SourceTagSearchField(
          controller: _searchCtrl,
          source: _activeSource,
          enabled: _caps?.tagSuggestions == true,
          dismissToken: (_sessionGen, _searchGen),
          onSubmitted: (_) => _runSearch(page: 1),
          decoration: const InputDecoration(
            isDense: true,
            border: OutlineInputBorder(),
            hintText: '输入关键词搜索',
          ),
          actions: [
            FilledButton(
              onPressed: _searchLoading ? null : () => _runSearch(page: 1),
              child: const Text('搜索'),
            ),
          ],
        ),
        if (_searchHistory.isNotEmpty) ...[
          const SizedBox(height: 8),
          _buildSearchHistorySection(theme),
        ],
        if (batch != null) ...[
          const SizedBox(height: 10),
          _buildBatchPanel(theme, batch),
        ],
        const SizedBox(height: 10),
        if (_searchLoading)
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 16),
            child: Center(child: CircularProgressIndicator(strokeWidth: 2.5)),
          )
        else if (errorMessage != null)
          _buildErrorBox(
            theme,
            errorMessage,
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
        else if (_searchBooks.isEmpty) ...[
          if (_selectedBooks.isNotEmpty) ...[
            _buildSelectionToolbar(
              theme,
              const [],
              origin: _BatchOrigin.search,
            ),
            const SizedBox(height: 8),
          ],
          Text(
            '未找到相关作品。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: theme.colorScheme.onSurfaceVariant,
            ),
          ),
          if (_searchPage > 1) ...[
            const SizedBox(height: 8),
            _buildPager(
              page: _searchPage,
              hasMore: false,
              loading: _searchLoading,
              onPage: (p) => _runSearch(page: p, query: _activeQuery),
            ),
          ],
        ] else ...[
          _buildSelectionToolbar(
            theme,
            _searchBooks,
            origin: _BatchOrigin.search,
          ),
          const SizedBox(height: 8),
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
    final cs = theme.colorScheme;
    if (!_canBrowseFavorites(caps)) {
      final message = _isGuest
          ? '当前为访客状态，请先在账号管理中启用并登录账号。'
          : '账号「$_currentAccountLabel」未登录，请前往账号管理登录。';
      return Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(
          color: cs.surfaceContainerLow,
          borderRadius: BorderRadius.circular(10),
          border: Border.all(color: cs.outlineVariant),
        ),
        child: Wrap(
          spacing: 10,
          runSpacing: 10,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              message,
              style: theme.textTheme.bodyMedium?.copyWith(height: 1.45),
            ),
            if (_hasLoginCapability(caps))
              FilledButton.tonalIcon(
                onPressed: (_capsLoading || _qualityBusy)
                    ? null
                    : _openAccountsPage,
                icon: const Icon(Icons.manage_accounts_outlined),
                label: const Text('账号管理'),
              ),
          ],
        ),
      );
    }

    final batch = _batchRun?.origin == _BatchOrigin.favorites
        ? _batchRun
        : null;
    return Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        if (caps.folders && _folders.isNotEmpty) ...[
          _CompactDropdown<String>(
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
          const SizedBox(height: 8),
        ],
        if (batch != null) ...[
          _buildBatchPanel(theme, batch),
          const SizedBox(height: 10),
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
                : () => _loadFavoritesRoot(preserveSelectedFolder: true),
          )
        else if (_favBooks.isEmpty) ...[
          if (_selectedBooks.isNotEmpty) ...[
            _buildSelectionToolbar(
              theme,
              const [],
              origin: _BatchOrigin.favorites,
            ),
            const SizedBox(height: 8),
          ],
          Text(
            '当前收藏夹暂无作品。',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
              height: 1.4,
            ),
          ),
          if (_favPage > 1) ...[
            const SizedBox(height: 8),
            _buildPager(
              page: _favPage,
              hasMore: false,
              loading: _favLoading,
              onPage: _loadFavoritesPage,
            ),
          ],
        ] else ...[
          _buildSelectionToolbar(
            theme,
            _favBooks,
            origin: _BatchOrigin.favorites,
          ),
          const SizedBox(height: 8),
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
    final isDark = theme.brightness == Brightness.dark;
    final profileId = VeneraLibrary.instance.thumbnailSessionKey(_activeSource);
    return DecoratedBox(
      decoration: BoxDecoration(
        color: cs.surfaceContainerLowest,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(
          color: cs.outlineVariant.withAlpha(isDark ? 72 : 110),
        ),
      ),
      child: ClipRRect(
        borderRadius: BorderRadius.circular(12),
        child: Padding(
          padding: const EdgeInsets.all(4),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              for (var i = 0; i < books.length; i++) ...[
                if (i > 0) const SizedBox(height: 4),
                _buildBookTile(theme, books[i], profileId: profileId),
              ],
            ],
          ),
        ),
      ),
    );
  }

  Widget _buildBookTile(
    ThemeData theme,
    VeneraBook book, {
    required String profileId,
  }) {
    return _buildSelectableBookTile(theme, book, profileId: profileId);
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
          child: const Text('下一页'),
        ),
      ],
    );
  }

  Widget _buildDetailsCard(ThemeData theme) {
    final cs = theme.colorScheme;
    final d = _details;
    final encounterUrl = d?.encounterUrl;
    final fallbackBook = _currentDetailsFallbackBook;
    final headerBook = d ?? fallbackBook;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: _isHome ? null : Border.all(color: cs.outlineVariant),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: headerBook != null
                ? CrossAxisAlignment.start
                : CrossAxisAlignment.center,
            children: [
              Expanded(
                child: headerBook != null
                    ? SourceBookLabel(
                        source: _activeSource,
                        book: headerBook,
                        profileId: VeneraLibrary.instance.thumbnailSessionKey(
                          _activeSource,
                        ),
                        expanded: true,
                      )
                    : Text(
                        _detailsTitleHint?.trim().isNotEmpty == true
                            ? _detailsTitleHint!.trim()
                            : '作品详情',
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: theme.textTheme.titleSmall?.copyWith(
                          fontWeight: FontWeight.w600,
                        ),
                      ),
              ),
              IconButton(
                tooltip: '关闭',
                onPressed: () => setState(() {
                  _clearDetailsState();
                  _clearDetailsFallback();
                }),
                icon: const Icon(Icons.close),
              ),
            ],
          ),
          if (_detailsLoading)
            const Padding(
              padding: EdgeInsets.symmetric(vertical: 14),
              child: Center(child: CircularProgressIndicator(strokeWidth: 2.5)),
            )
          else if (_detailsError != null) ...[
            if (headerBook != null) const SizedBox(height: 8),
            _buildErrorBox(
              theme,
              _detailsError!,
              onRetry: _detailsInput == null
                  ? null
                  : () => _openDetails(
                      _detailsInput!,
                      byLink: _detailsByLink,
                      titleHint: _detailsTitleHint,
                      fallbackBook: fallbackBook,
                    ),
            ),
          ] else if (d != null) ...[
            const SizedBox(height: 8),
            if (encounterUrl != null) ...[
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 10,
                  vertical: 8,
                ),
                decoration: BoxDecoration(
                  color: cs.secondaryContainer,
                  borderRadius: BorderRadius.circular(10),
                  border: Border.all(
                    color: cs.outlineVariant.withAlpha(
                      theme.brightness == Brightness.dark ? 72 : 110,
                    ),
                  ),
                ),
                child: Row(
                  children: [
                    Icon(
                      Icons.auto_awesome_outlined,
                      size: 18,
                      color: cs.onSecondaryContainer,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Text(
                            '检测到 HentaiVerse 事件',
                            style: theme.textTheme.bodySmall?.copyWith(
                              color: cs.onSecondaryContainer,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            '点击后在外部浏览器中打开',
                            style: theme.textTheme.labelSmall?.copyWith(
                              color: cs.onSecondaryContainer.withAlpha(204),
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    TextButton.icon(
                      style: TextButton.styleFrom(
                        foregroundColor: cs.onSecondaryContainer,
                        visualDensity: VisualDensity.compact,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 10,
                          vertical: 6,
                        ),
                        tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                      ),
                      onPressed: () async {
                        final messenger = ScaffoldMessenger.maybeOf(context);
                        String? failureMessage;
                        try {
                          final launched = await launchUrl(
                            encounterUrl,
                            mode: LaunchMode.externalApplication,
                          );
                          if (!launched) {
                            failureMessage =
                                '无法打开 HentaiVerse 链接，请检查系统浏览器设置';
                          }
                        } catch (error) {
                          final message = error is PlatformException
                              ? error.message?.trim()
                              : null;
                          final detail = message != null && message.isNotEmpty
                              ? message
                              : _errorText(error);
                          failureMessage = '无法打开 HentaiVerse 链接：$detail';
                        }
                        if (failureMessage != null && mounted) {
                          messenger
                            ?..hideCurrentSnackBar()
                            ..showSnackBar(
                              SnackBar(content: Text(failureMessage)),
                            );
                        }
                      },
                      icon: const Icon(Icons.open_in_new, size: 16),
                      label: const Text('打开'),
                    ),
                  ],
                ),
              ),
              const SizedBox(height: 8),
            ],
            if (d.chapters.isEmpty)
              Padding(
                padding: const EdgeInsets.only(bottom: 10),
                child: Text(
                  '无分章节，将整本加入转换任务。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              )
            else ...[
              Wrap(
                spacing: 8,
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
                    onPressed:
                        _submitting ||
                            _selectedChapters.length == d.chapters.length
                        ? null
                        : () => setState(() {
                            _selectedChapters = {
                              for (var i = 0; i < d.chapters.length; i++) i,
                            };
                          }),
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
                    child: const Text('反选'),
                  ),
                  TextButton(
                    onPressed: _submitting || _selectedChapters.isEmpty
                        ? null
                        : () => setState(() => _selectedChapters = {}),
                    child: const Text('清空'),
                  ),
                ],
              ),
              const SizedBox(height: 8),
              ConstrainedBox(
                constraints: const BoxConstraints(maxHeight: 260),
                child: Material(
                  color: cs.surfaceContainerLowest,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(10),
                    side: BorderSide(
                      color: cs.outlineVariant.withAlpha(
                        theme.brightness == Brightness.dark ? 72 : 110,
                      ),
                    ),
                  ),
                  clipBehavior: Clip.antiAlias,
                  child: ListView.separated(
                    shrinkWrap: true,
                    padding: const EdgeInsets.symmetric(vertical: 4),
                    itemCount: d.chapters.length,
                    separatorBuilder: (_, _) => const SizedBox(height: 2),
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
                            vertical: 2,
                          ),
                          child: Row(
                            children: [
                              Checkbox(
                                value: checked,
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
              if (_selectedChapters.length > 1) ...[
                const SizedBox(height: 10),
                _ChapterExportPicker(
                  merged: _mergeChapters,
                  onChanged: _submitting
                      ? null
                      : (value) => setState(() => _mergeChapters = value),
                ),
              ],
              const SizedBox(height: 10),
            ],
            Wrap(
              spacing: 8,
              runSpacing: 8,
              alignment: WrapAlignment.spaceBetween,
              crossAxisAlignment: WrapCrossAlignment.center,
              children: [
                ValueListenableBuilder<HomeSettings>(
                  valueListenable: AppState.instance.homeSettingsListenable,
                  builder: (_, settings, _) => Text(
                    '按首页设置入队：${_sourceSettingsSummary(_activeSource, settings)}',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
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
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.playlist_add),
                  label: Text(
                    d.chapters.isEmpty
                        ? '整本加入任务'
                        : _mergeChapters && _selectedChapters.length > 1
                        ? '加入合并任务'
                        : '加入任务 (${_selectedChapters.length})',
                  ),
                ),
              ],
            ),
            if (_caps?.archives == true) ...[
              const SizedBox(height: 10),
              const Divider(height: 1),
              const SizedBox(height: 10),
              SourceArchiveChoices(
                key: ValueKey(
                  SourceArchiveChoices.buildScopeKey(
                    source: _activeSource,
                    comicId: d.id,
                    scopeToken: (
                      ArchiveIdentityToken(_caps),
                      _caps,
                      _knownHasLogin,
                      _sessionGen,
                      _capGen,
                      _qualityGen,
                      _profileId,
                      _currentAccount,
                      _currentAccountLabel,
                      widget._initialHasLogin,
                    ),
                  ),
                ),
                source: _activeSource,
                comicId: d.id,
                comicTitle: d.title,
                metadata: d,
                scopeToken: (
                  ArchiveIdentityToken(_caps),
                  _caps,
                  _knownHasLogin,
                  _sessionGen,
                  _capGen,
                  _qualityGen,
                  _profileId,
                  _currentAccount,
                  _currentAccountLabel,
                  widget._initialHasLogin,
                ),
              ),
            ],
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
            TextButton(onPressed: onRetry, child: const Text('重试')),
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
    return ChoiceField(
      value: value,
      isDense: true,
      isExpanded: true,
      enabled: enabled,
      items: items,
      onChanged: enabled ? onChanged : null,
      decoration: InputDecoration(
        isDense: true,
        contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
        border: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: cs.outlineVariant),
        ),
        enabledBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: cs.outlineVariant),
        ),
        focusedBorder: OutlineInputBorder(
          borderRadius: BorderRadius.circular(8),
          borderSide: BorderSide(color: cs.primary, width: 1.5),
        ),
      ),
    );
  }
}

class _LoginAccountBanner extends StatelessWidget {
  const _LoginAccountBanner({required this.label});

  final String label;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: cs.secondaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(Icons.person_outline, size: 18, color: cs.onSecondaryContainer),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              '目标账号：$label',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSecondaryContainer,
                fontWeight: FontWeight.w500,
              ),
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
            ),
          ),
        ],
      ),
    );
  }
}

class _LoginErrorBanner extends StatelessWidget {
  const _LoginErrorBanner({
    required this.message,
    this.onRetry,
    this.onOpenSettings,
  });

  final String message;
  final VoidCallback? onRetry;
  final VoidCallback? onOpenSettings;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final hasActions = onRetry != null || onOpenSettings != null;
    return Container(
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: cs.errorContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.error_outline, size: 18, color: cs.onErrorContainer),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  message,
                  style: theme.textTheme.bodyMedium?.copyWith(
                    color: cs.onErrorContainer,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
          if (hasActions) ...[
            const SizedBox(height: 10),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                if (onRetry != null)
                  FilledButton.tonalIcon(
                    onPressed: onRetry,
                    icon: const Icon(Icons.refresh),
                    label: const Text('重试'),
                  ),
                if (onOpenSettings != null)
                  FilledButton.tonalIcon(
                    onPressed: onOpenSettings,
                    icon: const Icon(Icons.settings_outlined),
                    label: const Text('图源设置'),
                  ),
              ],
            ),
          ],
        ],
      ),
    );
  }
}

class _LoginDialog extends StatefulWidget {
  const _LoginDialog({
    required this.source,
    this.accountLabel,
    this.allowWebLogin = false,
  });

  final VeneraSource source;
  final String? accountLabel;
  final bool allowWebLogin;

  @override
  State<_LoginDialog> createState() => _LoginDialogState();
}

class _LoginDialogState extends State<_LoginDialog> {
  static final RegExp _errorPrefixPattern = RegExp(
    r'^(?:Unhandled Exception|QuickJSException|QuickJsException|JSError|JsError|Bad state|StateError|FormatException|Exception|Error)\s*:\s*',
    caseSensitive: false,
  );
  static final RegExp _dartStackLinePattern = RegExp(
    r'^(?:#\d+\s{2,}\S|#\d+\s+.*?\([^)]*(?:\.dart|package:|dart:|file:|:\d+)[^)]*\)|<asynchronous suspension>$)',
  );
  static final RegExp _jsStackLinePattern = RegExp(
    r'^at\s+(?:(?:async|get|set|new)\s+)*(?:(?:[\w$.<>\[\]/:-]+\s+)?\([^)]*(?:[:./\\<>]|native|eval|anonymous)[^)]*\)|<[^>]+>(?::\d+(?::\d+)?)?|[\w$.<>/-]+:\d+(?::\d+)?)$',
  );
  static final RegExp _stackHeaderLinePattern = RegExp(
    r'^(?:stack(?:\s*trace)?|backtrace)\s*:?$',
    caseSensitive: false,
  );
  static final RegExp _inlineJsStackPattern = RegExp(
    r'\s+(?:stack(?:\s*trace)?:\s*)?at\s+(?:(?:async|get|set|new)\s+)*(?:(?:[\w$.<>\[\]/:-]+\s+)?\([^)]*(?:\.js|<eval>|<input>|<anonymous>|native|:\d+)[^)]*\)|<[^>]+>(?::\d+(?::\d+)?)?|[\w$.<>/-]+\.js:\d+(?::\d+)?).*$',
    caseSensitive: false,
  );
  static final RegExp _inlineDartStackPattern = RegExp(
    r'\s+#\d+\s+.*?\([^)]*(?:\.dart|package:|dart:|file:|:\d+)[^)]*\).*$',
  );

  List<String> _fields = const [];
  List<TextEditingController> _ctrls = const [];
  List<bool> _obscure = const [];
  bool _loading = true;
  bool _submitting = false;
  bool _importingCookie = false;
  bool _webLoggingIn = false;
  bool _openingSettings = false;
  String? _importingSource;
  bool _loadFailed = false;
  bool _errorCanRetryLoad = false;
  bool _errorCanOpenSettings = false;
  String? _error;
  int _loadEpoch = 0;

  bool get _isGuest => widget.source.profileId == VeneraLibrary.guestProfileId;
  bool get _isEhGallery => widget.source.isEhGallery;
  bool get _isOfficialPicacg => widget.source.isOfficialPicacg;
  bool get _canImportEhCookie => _isEhGallery && !_isGuest;
  bool get _canWebLogin => widget.allowWebLogin && !_isGuest;
  bool get _isDesktop =>
      Platform.isWindows || Platform.isMacOS || Platform.isLinux;
  bool get _busy =>
      _submitting || _importingCookie || _webLoggingIn || _openingSettings;

  String get _accountDisplayName {
    final label = widget.accountLabel?.trim();
    if (label != null && label.isNotEmpty) return label;
    return _profileLabel(widget.source.profileId);
  }

  String _formatConnectionError(VeneraLoginConnectionException error) {
    final host = error.host;
    final hasHost = host.isNotEmpty;
    if (_isOfficialPicacg && !_isGuest) {
      if (error.certificateFailure) {
        return hasHost
            ? '连接 $host 时 TLS 证书校验失败，请点击「图源设置」核对 API 地址，或检查账号卡片的「独立代理」后再重试。'
            : 'TLS 证书校验失败，请点击「图源设置」核对 API 地址，或检查账号卡片的「独立代理」后再重试。';
      }
      return hasHost
          ? '未能与 $host 建立 TLS 安全连接，请点击「图源设置」核对 API 地址，或检查账号卡片的「独立代理」后再重试。'
          : '未能建立 TLS 安全连接，请点击「图源设置」核对 API 地址，或检查账号卡片的「独立代理」后再重试。';
    }
    if (error.certificateFailure) {
      return hasHost
          ? '连接 $host 时 TLS 证书校验失败，请检查网络或代理设置后再重试。'
          : 'TLS 证书校验失败，请检查网络或代理设置后再重试。';
    }
    return hasHost
        ? '未能与 $host 建立 TLS 安全连接，请检查网络或代理设置后再重试。'
        : '未能建立 TLS 安全连接，请检查网络或代理设置后再重试。';
  }

  String _firstCleanErrorLine(String raw) {
    for (final rawLine in raw.split(RegExp(r'\r?\n'))) {
      var line = rawLine.trim();
      if (line.isEmpty) continue;
      if (_dartStackLinePattern.hasMatch(line) ||
          _jsStackLinePattern.hasMatch(line) ||
          _stackHeaderLinePattern.hasMatch(line)) {
        continue;
      }
      line = line.replaceFirst(_inlineJsStackPattern, '').trim();
      line = line.replaceFirst(_inlineDartStackPattern, '').trim();
      while (true) {
        final next = line.replaceFirst(_errorPrefixPattern, '').trim();
        if (next == line) break;
        line = next;
      }
      if (line.isNotEmpty) return line;
    }
    return '操作失败';
  }

  bool _canOpenSettingsForError(Object error) {
    if (!_isOfficialPicacg || _isGuest) return false;
    if (error is VeneraLoginConnectionException) return true;
    if (error is PicacgLoginException) {
      return error.reason == PicacgLoginFailure.invalidRequest ||
          error.reason == PicacgLoginFailure.invalidResponse;
    }
    return false;
  }

  String _formatPicacgLoginError(PicacgLoginException error) {
    final code = error.code?.trim();
    final meta = <String>[
      if (error.status > 0) 'HTTP ${error.status}',
      if (code != null && code.isNotEmpty) '错误码 $code',
    ];
    final suffix = meta.isEmpty ? '' : '（${meta.join('，')}）';
    final canOpenSettings = _isOfficialPicacg && !_isGuest;
    switch (error.reason) {
      case PicacgLoginFailure.credentials:
        return '账号或密码无效$suffix，请核对后重试。';
      case PicacgLoginFailure.clock:
        return '设备时间与站点不同步$suffix，请校准系统时间后重试。';
      case PicacgLoginFailure.invalidRequest:
        return canOpenSettings
            ? '登录请求无效$suffix，请核对输入或点击「图源设置」检查 API 地址后重试。'
            : '登录请求无效$suffix，请核对输入后重试。';
      case PicacgLoginFailure.denied:
        return '站点拒绝了本次登录$suffix，尚不能确认是密码错误，请检查账号状态、网络或代理后再试。';
      case PicacgLoginFailure.rateLimited:
        return '登录请求过于频繁$suffix，请稍后再试。';
      case PicacgLoginFailure.unavailable:
        return '站点登录服务暂不可用$suffix，请稍后重试或检查网络与代理。';
      case PicacgLoginFailure.invalidResponse:
        return canOpenSettings
            ? '登录接口响应不符合协议$suffix，请点击「图源设置」核对 API 地址，或检查账号卡片的「独立代理」后再重试。'
            : '登录接口响应不符合协议$suffix，请稍后重试或检查网络与代理。';
    }
  }

  String _sanitizeError(
    Object error, {
    Iterable<String> extraSecrets = const [],
  }) {
    if (error is VeneraLoginConnectionException) {
      return _formatConnectionError(error);
    }
    if (error is PicacgLoginException) {
      return _formatPicacgLoginError(error);
    }
    var text = _safeEhErrorText(error);
    for (final raw in extraSecrets) {
      final secret = raw.trim();
      if (secret.length >= 4 && text.contains(secret)) {
        text = text.replaceAll(secret, '***');
      }
    }
    return _firstCleanErrorLine(text);
  }

  List<String> _extraCookieSecrets(EhCookie cookie, [String? rawText]) {
    final secrets = <String>[];
    final igneous = cookie.igneous?.trim() ?? '';
    if (igneous.length >= 4) {
      secrets.add(igneous);
    }
    if (rawText != null && rawText.isNotEmpty) {
      final trimmed = rawText.trim();
      if (trimmed.length >= 8) {
        secrets.add(trimmed);
      }
      final secretPair = RegExp(
        r'''(?:ipb_pass_hash|igneous|sk|pass_hash|cookie)["']?\s*[:=]\s*["']?([^;\s,"'}]+)''',
        caseSensitive: false,
      );
      for (final match in secretPair.allMatches(rawText)) {
        final value = match.group(1)?.trim() ?? '';
        if (value.length >= 4) {
          secrets.add(value);
        }
      }
      final memberPair = RegExp(
        r'''(?:ipb_member_id|member_id)["']?\s*[:=]\s*["']?([^;\s,"'}]+)''',
        caseSensitive: false,
      );
      for (final match in memberPair.allMatches(rawText)) {
        final value = match.group(1)?.trim() ?? '';
        if (value.length >= 5) {
          secrets.add(value);
        }
      }
    }
    return secrets;
  }

  @override
  void initState() {
    super.initState();
    if (_isGuest) {
      _loading = false;
      _error = '访客模式不支持登录，请先启用或新建账号。';
    } else {
      _load(initial: true);
    }
  }

  @override
  void dispose() {
    _loadEpoch++;
    for (final c in _ctrls) {
      c.dispose();
    }
    super.dispose();
  }

  void _disposeControllersLater(List<TextEditingController> ctrls) {
    if (ctrls.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final c in ctrls) {
        c.dispose();
      }
    });
  }

  Future<void> _load({bool initial = false}) async {
    if (!initial && _busy) return;
    final epoch = ++_loadEpoch;
    if (!initial) {
      final oldCtrls = _ctrls;
      if (!mounted) return;
      setState(() {
        _loading = true;
        _loadFailed = false;
        _errorCanRetryLoad = false;
        _errorCanOpenSettings = false;
        _error = null;
        _fields = const [];
        _ctrls = const [];
        _obscure = const [];
      });
      _disposeControllersLater(oldCtrls);
    }
    try {
      final fields = await VeneraLibrary.instance.loginFields(widget.source);
      if (!mounted || epoch != _loadEpoch) return;
      final nextCtrls = [for (final _ in fields) TextEditingController()];
      final nextObscure = [
        for (final f in fields) _isSecretField(f, allFields: fields),
      ];
      setState(() {
        _fields = fields;
        _ctrls = nextCtrls;
        _obscure = nextObscure;
        _loading = false;
        _loadFailed = false;
        _errorCanRetryLoad = false;
        _errorCanOpenSettings = false;
        _error = null;
      });
    } catch (e) {
      if (!mounted || epoch != _loadEpoch) return;
      setState(() {
        _loading = false;
        _loadFailed = true;
        _errorCanRetryLoad = true;
        _errorCanOpenSettings = false;
        _error = _sanitizeError(e);
      });
    }
  }

  Future<void> _openSourceSettings() async {
    if (_busy || _isGuest) return;
    setState(() => _openingSettings = true);
    try {
      await Navigator.of(context).push<bool>(
        MaterialPageRoute<bool>(
          builder: (_) => _SettingsDialog(source: widget.source),
        ),
      );
    } finally {
      if (mounted) {
        setState(() => _openingSettings = false);
      }
    }
  }

  Future<void> _submit() async {
    if (_busy || _fields.isEmpty || _isGuest) return;
    if (_isOfficialPicacg) {
      final accountEmpty = _ctrls.isEmpty || _ctrls[0].text.trim().isEmpty;
      final passwordEmpty = _ctrls.length < 2 || _ctrls[1].text.isEmpty;
      if (accountEmpty || passwordEmpty) {
        setState(() {
          _errorCanRetryLoad = false;
          _errorCanOpenSettings = false;
          _error = '请同时填写账号和密码';
        });
        return;
      }
    } else if (_ctrls.every((c) => c.text.trim().isEmpty)) {
      setState(() {
        _errorCanRetryLoad = false;
        _errorCanOpenSettings = false;
        _error = '请填写登录信息';
      });
      return;
    }
    final values = [for (final c in _ctrls) c.text];
    final secretInputs = <String>[
      for (var i = 0; i < _fields.length; i++)
        if (_isSecretField(_fields[i], allFields: _fields) &&
            values[i].trim().length >= 6)
          values[i].trim(),
    ];
    setState(() {
      _submitting = true;
      _errorCanRetryLoad = false;
      _errorCanOpenSettings = false;
      _error = null;
    });
    try {
      await VeneraLibrary.instance.login(widget.source, values);
      if (!mounted) return;
      Navigator.of(context).pop(true);
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _submitting = false;
        _errorCanRetryLoad = false;
        _errorCanOpenSettings = _canOpenSettingsForError(e);
        _error = _sanitizeError(e, extraSecrets: secretInputs);
      });
    }
  }

  Future<bool> _confirmCookieOverwrite({required String sourceLabel}) async {
    final accountName = _accountDisplayName;
    final detail = sourceLabel == '剪贴板'
        ? '当前账号「$accountName」已有登录状态，导入剪贴板 Cookie 将覆盖现有登录凭据，是否继续？'
        : '当前账号「$accountName」已有登录状态，从$sourceLabel导入的 Cookie 将覆盖现有登录凭据，是否继续？';
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('覆盖当前账号 Cookie'),
        content: Text(detail),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(dialogContext).pop(true),
            child: const Text('覆盖并导入'),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  Future<bool> _applyImportedCookie(
    EhCookie cookie, {
    required String sourceLabel,
    String? rawText,
  }) async {
    if (!_canImportEhCookie) return false;
    final secrets = _extraCookieSecrets(cookie, rawText);
    try {
      if (VeneraLibrary.instance.isSignedIn(widget.source)) {
        final confirmed = await _confirmCookieOverwrite(
          sourceLabel: sourceLabel,
        );
        if (!mounted || !confirmed) return false;
      }
      await VeneraLibrary.instance.importGalleryCookie(widget.source, cookie);
      if (!mounted) return false;
      Navigator.of(context).pop(true);
      return true;
    } catch (e, stackTrace) {
      Diagnostics.handled(
        'source_login',
        '导入图源 Cookie',
        e,
        stackTrace,
        sensitive: true,
      );
      if (!mounted) return false;
      setState(() {
        _errorCanRetryLoad = false;
        _error = '导入 Cookie 失败：${_sanitizeError(e, extraSecrets: secrets)}';
      });
      return false;
    }
  }

  Future<void> _importCookieFromClipboard() async {
    if (!_canImportEhCookie || _busy) return;
    setState(() {
      _importingCookie = true;
      _importingSource = '剪贴板';
      _errorCanRetryLoad = false;
      _error = null;
    });
    var succeeded = false;
    try {
      final data = await Clipboard.getData(Clipboard.kTextPlain);
      if (!mounted) return;
      final rawText = data?.text?.trim() ?? '';
      if (rawText.isEmpty) {
        setState(() {
          _errorCanRetryLoad = false;
          _error = '剪贴板为空，请先复制 E-Hentai Cookie 后再试';
        });
        return;
      }
      final cookie = _parseClipboardEhCookie(rawText);
      if (cookie == null) {
        setState(() {
          _errorCanRetryLoad = false;
          _error =
              '剪贴板中未识别到有效的 E-Hentai Cookie（需包含 ipb_member_id 与 ipb_pass_hash）';
        });
        return;
      }
      succeeded = await _applyImportedCookie(
        cookie,
        sourceLabel: '剪贴板',
        rawText: rawText,
      );
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorCanRetryLoad = false;
        _error = '读取剪贴板失败：${_sanitizeError(e)}';
      });
    } finally {
      if (mounted && !succeeded) {
        setState(() {
          _importingCookie = false;
          _importingSource = null;
        });
      }
    }
  }

  Future<void> _importCookieFromBrowser() async {
    if (!_canImportEhCookie || !_isDesktop || _busy) return;
    setState(() {
      _importingCookie = true;
      _importingSource = '桌面浏览器';
      _errorCanRetryLoad = false;
      _error = null;
    });
    var succeeded = false;
    try {
      final cookie = await showModalBottomSheet<EhCookie>(
        context: context,
        isScrollControlled: true,
        useSafeArea: true,
        builder: (_) => const BrowserImportSheet(),
      );
      if (!mounted || cookie == null) return;
      succeeded = await _applyImportedCookie(cookie, sourceLabel: '桌面浏览器');
    } catch (e, stackTrace) {
      Diagnostics.handled(
        'source_login',
        '浏览器导入 Cookie',
        e,
        stackTrace,
        sensitive: true,
      );
      if (!mounted) return;
      setState(() {
        _errorCanRetryLoad = false;
        _error = '打开浏览器导入失败：${_sanitizeError(e)}';
      });
    } finally {
      if (mounted && !succeeded) {
        setState(() {
          _importingCookie = false;
          _importingSource = null;
        });
      }
    }
  }

  Future<void> _openWebLogin() async {
    if (!_canWebLogin || _busy) return;
    setState(() {
      _webLoggingIn = true;
      _errorCanRetryLoad = false;
      _error = null;
    });
    var succeeded = false;
    try {
      final ok = await Navigator.of(context).push<bool>(
        MaterialPageRoute<bool>(
          builder: (_) => _WebLoginDialog(
            source: widget.source,
            accountLabel: widget.accountLabel,
          ),
        ),
      );
      if (!mounted) return;
      if (ok == true) {
        succeeded = true;
        Navigator.of(context).pop(true);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _errorCanRetryLoad = false;
        _errorCanOpenSettings = false;
        _error = '打开网页登录失败：${_sanitizeError(e)}';
      });
    } finally {
      if (mounted && !succeeded) {
        setState(() => _webLoggingIn = false);
      }
    }
  }

  Widget _buildWebLoginSection(
    ThemeData theme,
    ColorScheme cs, {
    required bool primary,
  }) {
    final icon = _webLoggingIn
        ? const SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(strokeWidth: 2),
          )
        : const Icon(Icons.language);
    final label = Text(_webLoggingIn ? '正在打开网页...' : '网页登录');
    final button = primary
        ? FilledButton.icon(
            onPressed: _busy ? null : _openWebLogin,
            icon: icon,
            label: label,
          )
        : FilledButton.tonalIcon(
            onPressed: _busy ? null : _openWebLogin,
            icon: icon,
            label: label,
          );
    return WorkspaceSection(
      title: '在线登录',
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              '优先在内置页面完成认证并保存凭据，必要时可在下一页使用外部方式。',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 12),
            Align(alignment: Alignment.centerLeft, child: button),
          ],
        ),
      ],
    );
  }

  Widget _buildCredentialFormSection() {
    return WorkspaceSection(
      title: '登录凭据',
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            for (var i = 0; i < _fields.length; i++) ...[
              if (i > 0) const SizedBox(height: 14),
              TextField(
                controller: _ctrls[i],
                enabled: !_busy,
                obscureText: _obscure[i],
                autocorrect: false,
                enableSuggestions: false,
                textCapitalization: TextCapitalization.none,
                autofillHints:
                    _isOfficialPicacg &&
                        !_isSecretField(_fields[i], allFields: _fields)
                    ? const [AutofillHints.username]
                    : null,
                textInputAction: i == _fields.length - 1
                    ? TextInputAction.done
                    : TextInputAction.next,
                onSubmitted: i == _fields.length - 1 ? (_) => _submit() : null,
                decoration: InputDecoration(
                  border: const OutlineInputBorder(),
                  labelText: _fields[i],
                  suffixIcon: _isSecretField(_fields[i], allFields: _fields)
                      ? IconButton(
                          onPressed: _busy
                              ? null
                              : () =>
                                    setState(() => _obscure[i] = !_obscure[i]),
                          tooltip: _obscure[i] ? '显示' : '隐藏',
                          icon: Icon(
                            _obscure[i]
                                ? Icons.visibility_outlined
                                : Icons.visibility_off_outlined,
                          ),
                        )
                      : null,
                ),
              ),
            ],
          ],
        ),
      ],
    );
  }

  Widget _buildEhCookieImportSection(ThemeData theme, ColorScheme cs) {
    final importingClipboard = _importingCookie && _importingSource == '剪贴板';
    final importingBrowser = _importingCookie && _importingSource == '桌面浏览器';
    return WorkspaceSection(
      title: 'Cookie 导入',
      children: [
        Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(
              _isDesktop
                  ? '可从剪贴板或桌面浏览器导入当前账号的 E-Hentai Cookie（需包含 ipb_member_id 与 ipb_pass_hash，可选 igneous）。'
                  : '可从剪贴板导入当前账号的 E-Hentai Cookie（需包含 ipb_member_id 与 ipb_pass_hash，可选 igneous）。',
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 12,
              runSpacing: 10,
              children: [
                OutlinedButton.icon(
                  onPressed: _busy ? null : _importCookieFromClipboard,
                  icon: importingClipboard
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.content_paste_outlined),
                  label: Text(
                    importingClipboard ? '正在导入剪贴板 Cookie...' : '从剪贴板导入 Cookie',
                  ),
                ),
                if (_isDesktop)
                  OutlinedButton.icon(
                    onPressed: _busy ? null : _importCookieFromBrowser,
                    icon: importingBrowser
                        ? const SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          )
                        : const Icon(Icons.public_outlined),
                    label: Text(
                      importingBrowser ? '正在从桌面浏览器导入...' : '从桌面浏览器导入',
                    ),
                  ),
              ],
            ),
          ],
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isWide = MediaQuery.sizeOf(context).width >= 600;
    final accountLabel = widget.accountLabel?.trim();
    final canSubmit = !_loading && _fields.isNotEmpty;
    final submitButton = FilledButton(
      onPressed: _busy ? null : _submit,
      child: _submitting
          ? const Row(
              mainAxisAlignment: MainAxisAlignment.center,
              mainAxisSize: MainAxisSize.min,
              children: [
                SizedBox(
                  width: 16,
                  height: 16,
                  child: CircularProgressIndicator(strokeWidth: 2),
                ),
                SizedBox(width: 8),
                Text('登录中...'),
              ],
            )
          : const Text('登录'),
    );
    final sections = <Widget>[
      if (!_loading) ...[
        if (_error != null)
          _LoginErrorBanner(
            message: _error!,
            onRetry: (!_isGuest && _errorCanRetryLoad && !_busy) ? _load : null,
            onOpenSettings:
                (_isOfficialPicacg &&
                    !_isGuest &&
                    _errorCanOpenSettings &&
                    !_busy)
                ? _openSourceSettings
                : null,
          ),
        if (_canWebLogin)
          _buildWebLoginSection(theme, cs, primary: _fields.isEmpty),
        if (_fields.isNotEmpty)
          _buildCredentialFormSection()
        else if (!_isGuest && !_loadFailed && !_canWebLogin)
          WorkspaceSection(
            title: '登录凭据',
            children: [
              Text(
                '该图源未提供登录字段。',
                style: theme.textTheme.bodyMedium?.copyWith(
                  color: cs.onSurfaceVariant,
                  height: 1.45,
                ),
              ),
            ],
          ),
        if (_canImportEhCookie) _buildEhCookieImportSection(theme, cs),
      ],
    ];

    return WorkspacePage(
      title: '登录 · ${widget.source.name}',
      maxWidth: 640,
      bottomNavigationBar: canSubmit
          ? DecoratedBox(
              decoration: BoxDecoration(
                color: cs.surface,
                border: Border(top: BorderSide(color: cs.outlineVariant)),
              ),
              child: SafeArea(
                top: false,
                child: Center(
                  heightFactor: 1,
                  child: ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 640),
                    child: SizedBox(
                      width: double.infinity,
                      child: Padding(
                        padding: EdgeInsets.symmetric(
                          horizontal: isWide ? 24 : 16,
                          vertical: 10,
                        ),
                        child: Row(
                          mainAxisAlignment: isWide
                              ? MainAxisAlignment.end
                              : MainAxisAlignment.start,
                          children: [
                            OutlinedButton(
                              onPressed: _busy
                                  ? null
                                  : () => Navigator.of(context).pop(),
                              child: const Text('取消'),
                            ),
                            const SizedBox(width: 12),
                            if (isWide)
                              submitButton
                            else
                              Expanded(child: submitButton),
                          ],
                        ),
                      ),
                    ),
                  ),
                ),
              ),
            )
          : null,
      body: SingleChildScrollView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: WorkspacePage.pagePadding(context),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            if (accountLabel != null && accountLabel.isNotEmpty) ...[
              _LoginAccountBanner(label: accountLabel),
              const SizedBox(height: 16),
            ],
            if (_loading)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 40),
                child: Column(
                  children: [
                    const CircularProgressIndicator(strokeWidth: 2.5),
                    const SizedBox(height: 12),
                    Text(
                      '正在读取登录项...',
                      style: theme.textTheme.bodyMedium?.copyWith(
                        color: cs.onSurfaceVariant,
                      ),
                    ),
                  ],
                ),
              )
            else ...[
              for (var i = 0; i < sections.length; i++) ...[
                if (i > 0) const SizedBox(height: 16),
                sections[i],
              ],
              if (!canSubmit) ...[
                const SizedBox(height: 12),
                Align(
                  alignment: Alignment.centerLeft,
                  child: OutlinedButton(
                    onPressed: _busy ? null : () => Navigator.of(context).pop(),
                    child: const Text('返回'),
                  ),
                ),
              ],
            ],
          ],
        ),
      ),
    );
  }
}

class _WebLoginDialog extends StatelessWidget {
  const _WebLoginDialog({required this.source, this.accountLabel});

  final VeneraSource source;
  final String? accountLabel;

  @override
  Widget build(BuildContext context) {
    return LoginSheet.source(source, accountLabel: accountLabel);
  }
}

enum _SettingKind { toggle, select, text, callback }

bool _sameSettingValue(dynamic a, dynamic b) => a == b;

bool _looksLikeSensitiveValue(String value) {
  final trimmed = value.trim();
  if (trimmed.isEmpty) return false;
  final lower = trimmed.toLowerCase();
  if (RegExp(
    r'^[a-zA-Z][a-zA-Z0-9+.-]*://[^/\s@]+:[^/\s@]+@',
  ).hasMatch(trimmed)) {
    return true;
  }
  if ((trimmed.startsWith('{') && trimmed.endsWith('}')) ||
      (trimmed.startsWith('[') && trimmed.endsWith(']'))) {
    const jsonSecretKeys = [
      'password',
      'passwd',
      'pass',
      'pwd',
      'token',
      'secret',
      'cookie',
      'session',
      'auth',
      'authorization',
      'account',
      'username',
      'apikey',
      'api_key',
      'refresh_token',
      'access_token',
      'credential',
    ];
    for (final k in jsonSecretKeys) {
      if (lower.contains('"$k"') || lower.contains("'$k'")) {
        return true;
      }
    }
  }
  if (RegExp(
    r'^eyJ[A-Za-z0-9_-]{8,}\.[A-Za-z0-9_-]{8,}\.',
  ).hasMatch(trimmed)) {
    return true;
  }
  if (lower.contains('ipb_pass_hash=') ||
      lower.contains('igneous=') ||
      lower.startsWith('bearer ')) {
    return true;
  }
  return false;
}

bool _isSensitiveSetting(String key, String title, String value) {
  if (_isPasswordFieldLabel(key) || _isPasswordFieldLabel(title)) {
    return true;
  }
  final splitCamel = '$key $title'.replaceAllMapped(
    RegExp(r'([a-z0-9])([A-Z])'),
    (m) => '${m[1]} ${m[2]}',
  );
  final lower = splitCamel.toLowerCase();
  const exactSubstrings = [
    'password',
    'passwd',
    'passphrase',
    'secret',
    'token',
    'cookie',
    'session',
    'credential',
    'account',
    'login',
    'bearer',
    'jwt',
    'igneous',
    'clearance',
    'ticket',
    'apikey',
    'api key',
    'api_key',
    'api-key',
    'private key',
    'private_key',
    'private-key',
    'access key',
    'access_key',
    'access-key',
    '密码',
    '口令',
    '令牌',
    '密钥',
    '秘钥',
    '凭证',
    '会话',
    '授权',
    '账号',
    '账户',
    '帐号',
    '登录信息',
  ];
  for (final kw in exactSubstrings) {
    if (lower.contains(kw)) return true;
  }
  if (RegExp(
    r'(^|[\s_\-:：])(pass|pwd|sess|auth|oauth|authorization|creds)($|[\s_\-:：])',
  ).hasMatch(lower)) {
    return true;
  }
  return _looksLikeSensitiveValue(value);
}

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
    this.initialBoolValue = false,
    this.selectValue,
    this.initialSelectValue,
    this.controller,
    this.initialText = '',
    this.validator,
    this.sensitive = false,
    this.obscureText = false,
    this.buttonText,
    this.description,
  });

  final String key;
  final String title;
  final _SettingKind kind;
  final List<_SelectOption> options;
  bool boolValue;
  final bool initialBoolValue;
  dynamic selectValue;
  final dynamic initialSelectValue;
  final TextEditingController? controller;
  final String initialText;
  final RegExp? validator;
  String? validationError;
  final bool sensitive;
  bool obscureText;
  final String? buttonText;
  final String? description;

  bool get isEditable => kind != _SettingKind.callback;

  bool get isDirty => switch (kind) {
    _SettingKind.toggle => boolValue != initialBoolValue,
    _SettingKind.select => !_sameSettingValue(selectValue, initialSelectValue),
    _SettingKind.text => (controller?.text ?? '') != initialText,
    _SettingKind.callback => false,
  };
}

class _SettingsDialog extends StatefulWidget {
  const _SettingsDialog({required this.source});

  final VeneraSource source;

  @override
  State<_SettingsDialog> createState() => _SettingsDialogState();
}

class _SettingsDialogState extends State<_SettingsDialog> {
  static const _validationBannerText = '请先修正格式不正确的配置项';

  List<_SettingEntry> _entries = const [];
  bool _loading = true;
  bool _saving = false;
  bool _closing = false;
  String? _runningActionKey;
  CancelToken? _actionCancel;
  NavigatorState? _openDialogNavigator;
  ModalRoute<dynamic>? _openDialogRoute;
  String? _error;
  String? _statusMessage;
  int _loadGen = 0;
  int _actionGen = 0;

  bool get _isRunningAction => _runningActionKey != null;
  bool get _isBusy => _loading || _saving || _isRunningAction;
  bool get _hasEditableEntries => _entries.any((e) => e.isEditable);
  bool get _hasValidationErrors =>
      _entries.any((e) => e.validationError != null);

  String? get _runningActionTitle {
    final key = _runningActionKey;
    if (key == null) return null;
    for (final e in _entries) {
      if (e.key == key) return e.title;
    }
    return null;
  }

  @override
  void initState() {
    super.initState();
    _load(initial: true);
  }

  @override
  void dispose() {
    _loadGen++;
    _cancelActiveAction();
    for (final e in _entries) {
      e.controller?.dispose();
    }
    super.dispose();
  }

  void _disposeEntriesAfterFrame(List<_SettingEntry> entries) {
    if (entries.isEmpty) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      for (final e in entries) {
        e.controller?.dispose();
      }
    });
  }

  void _showSnack(String message) {
    if (!mounted) return;
    final trimmed = message.trim();
    if (trimmed.isEmpty) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(trimmed)));
  }

  void _dismissOpenDialog() {
    final nav = _openDialogNavigator;
    final route = _openDialogRoute;
    _openDialogNavigator = null;
    _openDialogRoute = null;
    if (nav == null || route == null || !route.isActive) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!route.isActive) return;
      if (route.isCurrent) {
        nav.pop(null);
      } else {
        nav.removeRoute(route);
      }
    });
  }

  void _cancelActiveAction() {
    _actionGen++;
    final cancel = _actionCancel;
    _actionCancel = null;
    cancel?.cancel();
    _dismissOpenDialog();
  }

  void _cancelRunningActionByUser() {
    if (!_isRunningAction) return;
    final title = _runningActionTitle;
    _cancelActiveAction();
    setState(() {
      _runningActionKey = null;
      _statusMessage = title == null ? '已取消操作' : '已取消「$title」';
    });
  }

  void _close() {
    if (_closing || _saving || !mounted) return;
    _closing = true;
    _cancelActiveAction();
    Navigator.of(context).pop();
  }

  RegExp? _compileValidator(dynamic raw) {
    final pattern = raw?.toString().trim();
    if (pattern == null || pattern.isEmpty) return null;
    try {
      return RegExp(pattern);
    } catch (_) {
      return null;
    }
  }

  String? _validateTextEntry(_SettingEntry e, {required bool onSubmit}) {
    if (e.kind != _SettingKind.text) return null;
    if (!e.isDirty) return null;
    final regex = e.validator;
    if (regex == null) return null;
    final value = e.controller?.text ?? '';
    if (regex.hasMatch(value)) return null;
    return '输入格式不符合要求';
  }

  List<_SettingEntry> _parse(Map<String, dynamic> raw) {
    final result = <_SettingEntry>[];
    for (final item in raw.entries) {
      final k = item.key;
      final v = item.value;
      if (v is Map) {
        final type = (v['type'] ?? '').toString().trim().toLowerCase();
        final rawTitle = (v['title'] ?? v['label'] ?? v['name'] ?? k)
            .toString()
            .trim();
        final title = rawTitle.isEmpty ? k : rawTitle;
        final rawDesc = (v['description'] ?? v['subtitle'] ?? v['help'] ?? '')
            .toString()
            .trim();
        final description = rawDesc.isEmpty ? null : rawDesc;

        if (type == 'callback' || type == 'action') {
          final rawButton =
              (v['buttonText'] ??
                      v['button_text'] ??
                      v['button'] ??
                      v['actionText'] ??
                      '')
                  .toString()
                  .trim();
          result.add(
            _SettingEntry(
              key: k,
              title: title,
              kind: _SettingKind.callback,
              buttonText: rawButton.isEmpty ? null : rawButton,
              description: description,
            ),
          );
          continue;
        }

        final current = v['value'] ?? v['current'] ?? v['default'];
        final opts = _parseOptions(v['options']);
        if (type == 'switch' ||
            type == 'bool' ||
            (type.isEmpty && current is bool)) {
          final b = current == true;
          result.add(
            _SettingEntry(
              key: k,
              title: title,
              kind: _SettingKind.toggle,
              boolValue: b,
              initialBoolValue: b,
              description: description,
            ),
          );
        } else if ((type == 'select' || (type.isEmpty && opts.isNotEmpty)) &&
            opts.isNotEmpty) {
          dynamic selected = opts.first.value;
          for (final o in opts) {
            if (_sameSettingValue(o.value, current)) {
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
              initialSelectValue: selected,
              description: description,
            ),
          );
        } else {
          final text = current?.toString() ?? '';
          final sensitive = _isSensitiveSetting(k, title, text);
          result.add(
            _SettingEntry(
              key: k,
              title: title,
              kind: _SettingKind.text,
              controller: TextEditingController(text: text),
              initialText: text,
              validator: _compileValidator(v['validator']),
              sensitive: sensitive,
              obscureText: sensitive,
              description: description,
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
            initialBoolValue: v,
          ),
        );
      } else {
        final text = v?.toString() ?? '';
        final sensitive = _isSensitiveSetting(k, k, text);
        result.add(
          _SettingEntry(
            key: k,
            title: k,
            kind: _SettingKind.text,
            controller: TextEditingController(text: text),
            initialText: text,
            sensitive: sensitive,
            obscureText: sensitive,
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

  Map<String, dynamic> _collectDraftValues({bool onlyDirty = false}) {
    final payload = <String, dynamic>{};
    for (final e in _entries) {
      if (onlyDirty && !e.isDirty) continue;
      switch (e.kind) {
        case _SettingKind.toggle:
          payload[e.key] = e.boolValue;
        case _SettingKind.select:
          payload[e.key] = e.selectValue;
        case _SettingKind.text:
          payload[e.key] = e.controller!.text;
        case _SettingKind.callback:
          break;
      }
    }
    return payload;
  }

  void _mergeChangedValidDrafts(
    List<_SettingEntry> previous,
    List<_SettingEntry> refreshed,
  ) {
    final prevByKey = <String, _SettingEntry>{
      for (final e in previous) e.key: e,
    };
    for (final next in refreshed) {
      final prev = prevByKey[next.key];
      if (prev == null ||
          prev.kind != next.kind ||
          !prev.isEditable ||
          !prev.isDirty) {
        continue;
      }
      switch (next.kind) {
        case _SettingKind.toggle:
          next.boolValue = prev.boolValue;
        case _SettingKind.select:
          for (final o in next.options) {
            if (_sameSettingValue(o.value, prev.selectValue)) {
              next.selectValue = o.value;
              break;
            }
          }
        case _SettingKind.text:
          final draftText = prev.controller?.text ?? '';
          final regex = next.validator;
          if (regex == null || regex.hasMatch(draftText)) {
            next.controller?.text = draftText;
            if (next.sensitive == prev.sensitive) {
              next.obscureText = prev.obscureText;
            }
          }
        case _SettingKind.callback:
          break;
      }
    }
  }

  Future<void> _load({bool initial = false}) async {
    if (!initial && (_isBusy || _closing)) return;
    final gen = ++_loadGen;
    if (!initial) {
      setState(() {
        _loading = true;
        _error = null;
        _statusMessage = null;
      });
    }
    try {
      final raw = await VeneraLibrary.instance.sourceSettings(widget.source);
      if (!mounted || gen != _loadGen) return;
      final prev = _entries;
      setState(() {
        _entries = _parse(raw);
        _loading = false;
        _error = null;
        _statusMessage = null;
      });
      _disposeEntriesAfterFrame(prev);
    } catch (e) {
      if (!mounted || gen != _loadGen) return;
      setState(() {
        _loading = false;
        _error = _errorText(e);
      });
    }
  }

  Future<int?> _showActionDialog({
    required String fallbackTitle,
    required String title,
    required String content,
    required List<Map<String, String>> actions,
  }) async {
    if (!mounted) return null;
    final trimmedTitle = title.trim();
    final effectiveTitle = trimmedTitle.isEmpty ? fallbackTitle : trimmedTitle;
    final trimmedContent = content.trim();
    var resolved = false;
    try {
      return await showDialog<int?>(
        context: context,
        barrierDismissible: true,
        useRootNavigator: false,
        builder: (dialogContext) {
          final route = ModalRoute.of(dialogContext);
          _openDialogNavigator = Navigator.maybeOf(dialogContext);
          _openDialogRoute = route;
          final dialogTheme = Theme.of(dialogContext);
          final cs = dialogTheme.colorScheme;

          void pick(int? index) {
            if (resolved) return;
            if (route != null && !route.isActive) return;
            resolved = true;
            Navigator.of(dialogContext).pop(index);
          }

          final actionButtons = <Widget>[];
          if (actions.isEmpty) {
            actionButtons.add(
              TextButton(
                onPressed: () => pick(null),
                child: const Text('关闭'),
              ),
            );
          } else {
            for (var i = 0; i < actions.length; i++) {
              final item = actions[i];
              final rawLabel =
                  (item['text'] ?? item['label'] ?? item['title'] ?? '').trim();
              final label = rawLabel.isEmpty ? '选项 ${i + 1}' : rawLabel;
              final style = (item['style'] ?? '').trim().toLowerCase();
              final button = switch (style) {
                'danger' || 'destructive' => FilledButton(
                  style: FilledButton.styleFrom(
                    backgroundColor: cs.error,
                    foregroundColor: cs.onError,
                  ),
                  onPressed: () => pick(i),
                  child: Text(label),
                ),
                'filled' || 'primary' => FilledButton(
                  onPressed: () => pick(i),
                  child: Text(label),
                ),
                _ => TextButton(
                  onPressed: () => pick(i),
                  child: Text(label),
                ),
              };
              actionButtons.add(button);
            }
          }

          return AlertDialog(
            title: Text(effectiveTitle),
            content: trimmedContent.isEmpty
                ? null
                : ConstrainedBox(
                    constraints: const BoxConstraints(maxWidth: 420),
                    child: SingleChildScrollView(
                      child: Text(
                        trimmedContent,
                        style: dialogTheme.textTheme.bodyMedium?.copyWith(
                          height: 1.45,
                        ),
                      ),
                    ),
                  ),
            actions: actionButtons,
          );
        },
      );
    } finally {
      _openDialogNavigator = null;
      _openDialogRoute = null;
    }
  }

  Future<void> _runAction(_SettingEntry entry) async {
    if (_isBusy || _closing || entry.kind != _SettingKind.callback) return;
    final gen = ++_actionGen;
    final cancel = CancelToken();
    final draftValues = _collectDraftValues();
    var receivedMessage = false;

    setState(() {
      _runningActionKey = entry.key;
      _actionCancel = cancel;
      _error = null;
      _statusMessage = null;
    });

    try {
      await VeneraLibrary.instance.runSettingAction(
        widget.source,
        entry.key,
        values: draftValues,
        onMessage: (String text) {
          if (!mounted || gen != _actionGen) return;
          final trimmed = text.trim();
          if (trimmed.isEmpty) return;
          receivedMessage = true;
          setState(() {
            _statusMessage = trimmed;
          });
          _showSnack(trimmed);
        },
        onDialog: (
          String title,
          String content,
          List<Map<String, String>> actions,
        ) async {
          if (!mounted || gen != _actionGen) return null;
          final selected = await _showActionDialog(
            fallbackTitle: entry.title,
            title: title,
            content: content,
            actions: actions,
          );
          if (!mounted || gen != _actionGen) return null;
          return selected;
        },
        cancel: cancel,
      );
      if (!mounted || gen != _actionGen) return;

      List<_SettingEntry>? refreshed;
      final loadGen = ++_loadGen;
      try {
        final raw = await VeneraLibrary.instance.sourceSettings(widget.source);
        if (!mounted || gen != _actionGen || loadGen != _loadGen) return;
        refreshed = _parse(raw);
        _mergeChangedValidDrafts(_entries, refreshed);
      } catch (_) {
        // Keep current entries if post-action refresh fails.
      }

      if (!mounted || gen != _actionGen) {
        if (refreshed != null) {
          for (final item in refreshed) {
            item.controller?.dispose();
          }
        }
        return;
      }

      final prev = refreshed != null ? _entries : const <_SettingEntry>[];
      final successMsg = receivedMessage
          ? _statusMessage
          : '已完成「${entry.title}」';
      setState(() {
        if (refreshed != null) {
          _entries = refreshed;
        }
        _runningActionKey = null;
        _actionCancel = null;
        _error = null;
        _statusMessage = successMsg;
      });
      _disposeEntriesAfterFrame(prev);
      if (!receivedMessage && successMsg != null) {
        _showSnack(successMsg);
      }
    } catch (e) {
      if (!mounted || gen != _actionGen) return;
      final msg = _errorText(e);
      setState(() {
        _runningActionKey = null;
        _actionCancel = null;
        _error = msg;
        _statusMessage = null;
      });
      _showSnack(msg);
    }
  }

  Future<void> _save() async {
    if (_isBusy || _closing || !_hasEditableEntries) return;
    var hasInvalid = false;
    for (final e in _entries) {
      if (e.kind == _SettingKind.text) {
        final err = _validateTextEntry(e, onSubmit: true);
        e.validationError = err;
        if (err != null) hasInvalid = true;
      }
    }
    if (hasInvalid) {
      setState(() {
        _error = _validationBannerText;
      });
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
      _statusMessage = null;
    });
    final payload = _collectDraftValues(onlyDirty: true);
    try {
      await VeneraLibrary.instance.saveSettings(widget.source, payload);
      if (!mounted || _closing) return;
      _closing = true;
      Navigator.of(context).pop(true);
    } catch (e, stackTrace) {
      Diagnostics.handled(
        'source_settings',
        '保存图源设置',
        e.runtimeType.toString(),
        stackTrace,
      );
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
    final cs = theme.colorScheme;
    final canSave = !_loading && _hasEditableEntries;
    final showAppBarReload = !_loading && !(_error != null && _entries.isEmpty);
    final sectionTitle = _hasEditableEntries ? '配置项' : '操作';
    return PopScope(
      canPop: !_saving,
      onPopInvokedWithResult: (didPop, _) {
        if (didPop) {
          _closing = true;
          _cancelActiveAction();
        }
      },
      child: WorkspacePage(
        title: '图源设置 · ${widget.source.name}',
        actions: [
          if (showAppBarReload)
            IconButton(
              tooltip: '重新加载设置',
              onPressed: _isBusy ? null : _load,
              icon: const Icon(Icons.refresh),
            ),
        ],
        bottomNavigationBar: canSave
            ? DecoratedBox(
                decoration: BoxDecoration(
                  color: cs.surface,
                  border: Border(top: BorderSide(color: cs.outlineVariant)),
                ),
                child: SafeArea(
                  top: false,
                  child: Center(
                    heightFactor: 1,
                    child: ConstrainedBox(
                      constraints: const BoxConstraints(maxWidth: 840),
                      child: SizedBox(
                        width: double.infinity,
                        child: Padding(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 16,
                            vertical: 10,
                          ),
                          child: Row(
                            mainAxisAlignment: MainAxisAlignment.end,
                            children: [
                              OutlinedButton(
                                onPressed: _saving ? null : _close,
                                child: const Text('取消'),
                              ),
                              const SizedBox(width: 12),
                              FilledButton(
                                onPressed: _isBusy ? null : _save,
                                child: Text(_saving ? '保存中...' : '保存'),
                              ),
                            ],
                          ),
                        ),
                      ),
                    ),
                  ),
                ),
              )
            : null,
        body: LayoutBuilder(
          builder: (context, constraints) {
            return SizedBox(
              width: constraints.hasBoundedWidth ? constraints.maxWidth : null,
              height: constraints.hasBoundedHeight
                  ? constraints.maxHeight
                  : null,
              child: SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(16, 16, 16, 24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (_loading)
                      const Padding(
                        padding: EdgeInsets.symmetric(vertical: 48),
                        child: Center(
                          child: CircularProgressIndicator(strokeWidth: 2.5),
                        ),
                      )
                    else if (_error != null && _entries.isEmpty)
                      _LoginErrorBanner(message: _error!, onRetry: _load)
                    else if (_entries.isEmpty)
                      WorkspaceSection(
                        title: '配置项',
                        children: [
                          Text(
                            '该图源暂无可配置项。',
                            style: theme.textTheme.bodyMedium?.copyWith(
                              color: cs.onSurfaceVariant,
                              height: 1.45,
                            ),
                          ),
                        ],
                      )
                    else ...[
                      if (_isRunningAction) ...[
                        _buildActionBusyBanner(theme),
                        const SizedBox(height: 12),
                      ],
                      if (_error != null) ...[
                        _LoginErrorBanner(message: _error!),
                        const SizedBox(height: 12),
                      ] else if (_statusMessage != null) ...[
                        _buildStatusBanner(theme, _statusMessage!),
                        const SizedBox(height: 12),
                      ],
                      WorkspaceSection(
                        title: sectionTitle,
                        children: [
                          for (var i = 0; i < _entries.length; i++) ...[
                            if (i > 0) const SizedBox(height: 12),
                            _buildEntry(theme, _entries[i]),
                          ],
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            );
          },
        ),
      ),
    );
  }

  Widget _buildActionBusyBanner(ThemeData theme) {
    final cs = theme.colorScheme;
    final title = _runningActionTitle;
    final label = title == null ? '正在执行操作...' : '正在执行「$title」...';
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      decoration: BoxDecoration(
        color: cs.secondaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          SizedBox(
            width: 16,
            height: 16,
            child: CircularProgressIndicator(
              strokeWidth: 2,
              color: cs.onSecondaryContainer,
            ),
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              label,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onSecondaryContainer,
              ),
            ),
          ),
          const SizedBox(width: 8),
          TextButton(
            onPressed: _cancelRunningActionByUser,
            child: const Text('取消操作'),
          ),
        ],
      ),
    );
  }

  Widget _buildStatusBanner(ThemeData theme, String message) {
    final cs = theme.colorScheme;
    return Container(
      padding: const EdgeInsets.fromLTRB(12, 8, 4, 8),
      decoration: BoxDecoration(
        color: cs.primaryContainer,
        borderRadius: BorderRadius.circular(10),
      ),
      child: Row(
        children: [
          Icon(
            Icons.check_circle_outline_rounded,
            size: 18,
            color: cs.onPrimaryContainer,
          ),
          const SizedBox(width: 10),
          Expanded(
            child: Text(
              message,
              style: theme.textTheme.bodyMedium?.copyWith(
                color: cs.onPrimaryContainer,
              ),
            ),
          ),
          IconButton(
            tooltip: '关闭提示',
            iconSize: 18,
            visualDensity: VisualDensity.compact,
            color: cs.onPrimaryContainer,
            onPressed: () => setState(() => _statusMessage = null),
            icon: const Icon(Icons.close),
          ),
        ],
      ),
    );
  }

  Widget _buildCallbackEntry(ThemeData theme, _SettingEntry e) {
    final cs = theme.colorScheme;
    final isThisRunning = _runningActionKey == e.key;
    final buttonLabel = (e.buttonText != null && e.buttonText!.isNotEmpty)
        ? e.buttonText!
        : '执行';
    final button = FilledButton.tonalIcon(
      onPressed: _isBusy ? null : () => _runAction(e),
      icon: isThisRunning
          ? const SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            )
          : const Icon(Icons.play_arrow_rounded, size: 18),
      label: Text(
        isThisRunning ? '执行中...' : buttonLabel,
        maxLines: 1,
        overflow: TextOverflow.ellipsis,
      ),
    );

    final labelWidget = Column(
      mainAxisSize: MainAxisSize.min,
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(e.title, style: theme.textTheme.bodyLarge),
        if (e.description != null) ...[
          const SizedBox(height: 2),
          Text(
            e.description!,
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ],
      ],
    );

    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outlineVariant),
      ),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final narrow = constraints.maxWidth < 340;
          if (narrow) {
            return Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                labelWidget,
                const SizedBox(height: 8),
                Align(alignment: Alignment.centerRight, child: button),
              ],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.center,
            children: [
              Expanded(child: labelWidget),
              const SizedBox(width: 12),
              ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: constraints.maxWidth * 0.45,
                ),
                child: button,
              ),
            ],
          );
        },
      ),
    );
  }

  Widget _buildEntry(ThemeData theme, _SettingEntry e) {
    return switch (e.kind) {
      _SettingKind.toggle => SwitchListTile(
        contentPadding: EdgeInsets.zero,
        dense: true,
        title: Text(e.title),
        subtitle: e.description == null ? null : Text(e.description!),
        value: e.boolValue,
        onChanged: _isBusy ? null : (v) => setState(() => e.boolValue = v),
      ),
      _SettingKind.select => Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Text(e.title, style: theme.textTheme.labelMedium),
          if (e.description != null) ...[
            const SizedBox(height: 2),
            Text(
              e.description!,
              style: theme.textTheme.bodySmall?.copyWith(
                color: theme.colorScheme.onSurfaceVariant,
              ),
            ),
          ],
          const SizedBox(height: 4),
          _CompactDropdown<dynamic>(
            value: e.selectValue,
            enabled: !_isBusy,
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
        enabled: !_isBusy,
        obscureText: e.obscureText,
        autocorrect: !e.sensitive,
        enableSuggestions: !e.sensitive,
        minLines: e.sensitive && !e.obscureText ? 1 : null,
        maxLines: e.sensitive && !e.obscureText ? 4 : 1,
        onChanged: (_) {
          if (e.validator == null && e.validationError == null) return;
          final nextErr = _validateTextEntry(e, onSubmit: false);
          if (nextErr != e.validationError) {
            setState(() {
              e.validationError = nextErr;
              if (_error == _validationBannerText && !_hasValidationErrors) {
                _error = null;
              }
            });
          }
        },
        decoration: InputDecoration(
          isDense: true,
          border: const OutlineInputBorder(),
          labelText: e.title,
          helperText: e.description,
          helperMaxLines: 2,
          errorText: e.validationError,
          suffixIcon: e.sensitive
              ? IconButton(
                  icon: Icon(
                    e.obscureText ? Icons.visibility : Icons.visibility_off,
                  ),
                  tooltip: e.obscureText ? '显示内容' : '隐藏内容',
                  onPressed: _isBusy
                      ? null
                      : () => setState(() => e.obscureText = !e.obscureText),
                )
              : null,
        ),
      ),
      _SettingKind.callback => _buildCallbackEntry(theme, e),
    };
  }
}
