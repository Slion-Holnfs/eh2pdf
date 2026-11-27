part of 'source_panel.dart';

class VeneraAccountsPage extends StatefulWidget {
  const VeneraAccountsPage({super.key, required this.source});

  final VeneraSource source;

  @override
  State<VeneraAccountsPage> createState() => _VeneraAccountsPageState();
}

class _VeneraAccountsPageState extends State<VeneraAccountsPage> {
  List<VeneraAccount> _accounts = const [];
  late VeneraSource _activeSource;
  Map<String, bool> _signedInMap = const {};
  Map<String, String?> _proxySummaryMap = const {};

  VeneraCapabilities? _capabilities;
  bool _loadingCaps = true;
  String? _capsError;
  int _capsEpoch = 0;

  bool _mutating = false;
  bool _navigating = false;

  bool get _busy => _mutating || _navigating;

  bool get _isGuestActive =>
      _activeSource.profileId == VeneraLibrary.guestProfileId;

  bool get _isEhGallery => widget.source.isEhGallery;

  bool get _canFormLogin =>
      _isEhGallery ||
      (_capabilities != null &&
          (_capabilities!.formLogin ||
              (_capabilities!.login && !_capabilities!.webLogin)));

  bool get _canWebLogin => _capabilities != null && _capabilities!.webLogin;

  bool get _supportsAnyLogin => _canFormLogin || _canWebLogin;

  List<Account> _legacyAccounts = const [];
  String? _legacyError;
  String? _importingLegacyId;

  final Map<String, _EhSiteCheckView> _siteChecks = {};
  final Map<String, _EhBalanceView> _balances = {};

  final Map<String, _EhIgneousRefreshView> _igneousResults = {};
  final Map<String, String> _igneousErrors = {};
  final Set<String> _igneousLoadingProfiles = {};
  final Map<String, int> _igneousTokens = {};

  int _ehRequestSeq = 0;

  @override
  void initState() {
    super.initState();
    _syncAccounts(rebuild: false);
    _loadCapabilities(initial: true);
  }

  @override
  void didUpdateWidget(covariant VeneraAccountsPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.source != widget.source) {
      _legacyAccounts = const [];
      _legacyError = null;
      _importingLegacyId = null;
      _signedInMap = const {};
      _clearAllEhState();
      _syncAccounts(rebuild: false);
      _capabilities = null;
      _capsError = null;
      _loadingCaps = true;
      _loadCapabilities(initial: true);
    }
  }

  String _displayName(VeneraAccount account) {
    final trimmed = account.name.trim();
    if (trimmed.isNotEmpty) return trimmed;
    return account.id == 'default' ? '默认账号' : account.id;
  }

  void _syncAccounts({bool rebuild = true}) {
    final lib = VeneraLibrary.instance;
    final accounts = List<VeneraAccount>.from(lib.accounts(widget.source));
    final active = lib.activeSource(widget.source);
    final signedIn = <String, bool>{
      for (final account in accounts)
        account.id: lib.isSignedIn(widget.source.withProfile(account.id)),
    };
    final proxySummaries = <String, String?>{
      for (final account in accounts)
        account.id: _AccountProxyInfo.parse(
          lib.accountProxy(widget.source.withProfile(account.id)),
        )?.summary,
    };
    var legacyAccounts = const <Account>[];
    String? legacyError;
    if (_isEhGallery) {
      try {
        legacyAccounts = List<Account>.from(
          lib.legacyGalleryAccounts(widget.source),
        );
      } catch (e) {
        legacyError = _safeEhErrorText(e);
      }
    }
    final enabledIds = {
      for (final account in accounts)
        if (account.enabled) account.id,
    };
    final staleIds =
        <String>{
          ..._siteChecks.keys,
          ..._balances.keys,
          ..._igneousResults.keys,
          ..._igneousErrors.keys,
          ..._igneousLoadingProfiles,
          ..._igneousTokens.keys,
        }..removeWhere(
          (id) =>
              enabledIds.contains(id) &&
              (!_signedInMap.containsKey(id) ||
                  _signedInMap[id] == signedIn[id]),
        );
    void applyState() {
      _accounts = accounts;
      _activeSource = active;
      _signedInMap = signedIn;
      _proxySummaryMap = proxySummaries;
      _legacyAccounts = legacyAccounts;
      _legacyError = legacyError;
      for (final id in staleIds) {
        _clearProfileEhCache(id);
      }
    }

    if (rebuild) {
      if (!mounted) return;
      setState(applyState);
    } else {
      applyState();
    }
  }

  Future<void> _loadCapabilities({bool initial = false}) async {
    final epoch = ++_capsEpoch;
    if (!initial) {
      if (!mounted) return;
      setState(() {
        _loadingCaps = true;
        _capsError = null;
      });
    }
    try {
      final target = VeneraLibrary.instance.activeSource(widget.source);
      final caps = await VeneraLibrary.instance.capabilities(target);
      if (!mounted || epoch != _capsEpoch) return;
      setState(() {
        _capabilities = caps;
        _loadingCaps = false;
        _capsError = null;
      });
    } catch (e) {
      if (!mounted || epoch != _capsEpoch) return;
      setState(() {
        _loadingCaps = false;
        _capsError = _errorText(e);
      });
    }
  }

  void _refreshAll() {
    if (_busy) return;
    _syncAccounts();
    _loadCapabilities();
  }

  void _showSnack(String message, {bool isError = false}) {
    if (!mounted) return;
    final messenger = ScaffoldMessenger.maybeOf(context);
    if (messenger == null) return;
    final cs = Theme.of(context).colorScheme;
    messenger.hideCurrentSnackBar();
    messenger.showSnackBar(
      SnackBar(
        content: Text(
          message,
          style: isError ? TextStyle(color: cs.onErrorContainer) : null,
        ),
        backgroundColor: isError ? cs.errorContainer : null,
        behavior: SnackBarBehavior.floating,
      ),
    );
  }

  Future<bool> _confirmAction({
    required String title,
    required String message,
    required String confirmLabel,
    bool destructive = false,
  }) async {
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) {
        final theme = Theme.of(dialogContext);
        final cs = theme.colorScheme;
        return Theme(
          data: theme.copyWith(
            materialTapTargetSize: MaterialTapTargetSize.padded,
          ),
          child: AlertDialog(
            title: Text(title),
            content: ConstrainedBox(
              constraints: const BoxConstraints(maxWidth: 380),
              child: SingleChildScrollView(
                child: Text(
                  message,
                  style: theme.textTheme.bodyMedium?.copyWith(height: 1.45),
                ),
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('取消'),
              ),
              FilledButton(
                style: destructive
                    ? FilledButton.styleFrom(
                        backgroundColor: cs.error,
                        foregroundColor: cs.onError,
                      )
                    : null,
                onPressed: () => Navigator.of(dialogContext).pop(true),
                child: Text(confirmLabel),
              ),
            ],
          ),
        );
      },
    );
    return result == true;
  }

  Future<void> _openCreateDialog() async {
    if (_busy) return;
    final existingNames = {for (final a in _accounts) a.name.trim()};
    VeneraAccount? created;
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _AccountNameDialog(
        title: '新建账号',
        confirmLabel: '创建',
        hintText: '例如：主账号、小号',
        existingNames: existingNames,
        onSubmit: (name) async {
          final lib = VeneraLibrary.instance;
          final account = lib.createAccount(widget.source, name);
          if (account.enabled) {
            lib.selectProfile(widget.source, account.id);
          }
          created = account;
        },
      ),
    );
    if (!mounted || ok != true) return;
    _syncAccounts();
    if (_capsError != null) {
      _loadCapabilities();
    }
    final label = created != null ? _displayName(created!) : '新账号';
    _showSnack('已创建并切换到「$label」');
  }

  Future<void> _openRenameDialog(VeneraAccount account) async {
    if (_busy) return;
    final existingNames = {
      for (final a in _accounts)
        if (a.id != account.id) a.name.trim(),
    };
    final ok = await showDialog<bool>(
      context: context,
      builder: (_) => _AccountNameDialog(
        title: '重命名账号',
        confirmLabel: '保存',
        initialValue: account.name,
        hintText: '输入新的账号名称',
        existingNames: existingNames,
        onSubmit: (name) async {
          VeneraLibrary.instance.renameAccount(widget.source, account.id, name);
        },
      ),
    );
    if (!mounted || ok != true) return;
    _syncAccounts();
    _showSnack('账号名称已更新');
  }

  Future<void> _openProxyDialog(VeneraAccount account) async {
    if (_busy) return;
    final target = widget.source.withProfile(account.id);
    if (target.profileId == VeneraLibrary.guestProfileId) return;
    final name = _displayName(account);
    final currentRaw = VeneraLibrary.instance.accountProxy(target);
    final currentInfo = _AccountProxyInfo.parse(currentRaw);
    final initialInput =
        (currentRaw != null && currentInfo != null && !currentInfo.hasSecret)
        ? currentRaw.trim()
        : '';
    final result = await showDialog<_AccountProxyDialogResult>(
      context: context,
      builder: (_) => _AccountProxyDialog(
        accountLabel: name,
        currentSummary: currentInfo?.summary,
        initialHasSecret: currentInfo?.hasSecret ?? false,
        initialValue: initialInput,
        onSubmit: (proxy) async {
          VeneraLibrary.instance.setAccountProxy(target, proxy);
        },
      ),
    );
    if (!mounted || result == null) return;
    _clearProfileEhCache(account.id);
    _syncAccounts();
    if (_capsError != null && _activeSource.profileId == account.id) {
      _loadCapabilities();
    }
    _showSnack(
      result == _AccountProxyDialogResult.cleared
          ? '已清除「$name」的独立代理'
          : '已保存「$name」的独立代理',
    );
  }

  void _selectAccount(VeneraAccount account) {
    if (_busy || !account.enabled) return;
    if (_activeSource.profileId == account.id) return;
    try {
      VeneraLibrary.instance.selectProfile(widget.source, account.id);
      _syncAccounts();
      _showSnack('已切换到「${_displayName(account)}」');
    } catch (e) {
      _syncAccounts();
      _showSnack(_errorText(e), isError: true);
    }
  }

  Future<void> _toggleAccountEnabled(
    VeneraAccount account,
    bool enabled,
  ) async {
    if (_busy || account.enabled == enabled) return;
    final lib = VeneraLibrary.instance;
    final name = _displayName(account);

    if (enabled) {
      try {
        final wasGuest =
            lib.activeSource(widget.source).profileId ==
            VeneraLibrary.guestProfileId;
        lib.setAccountEnabled(widget.source, account.id, true);
        if (wasGuest ||
            lib.activeSource(widget.source).profileId ==
                VeneraLibrary.guestProfileId) {
          lib.selectProfile(widget.source, account.id);
        }
        _syncAccounts();
        if (_capsError != null) {
          _loadCapabilities();
        }
        final nowCurrent = _activeSource.profileId == account.id;
        _showSnack(nowCurrent ? '已启用并切换到「$name」' : '已启用「$name」');
      } catch (e) {
        _syncAccounts();
        _showSnack(_errorText(e), isError: true);
      }
      return;
    }

    final otherEnabled = [
      for (final a in _accounts)
        if (a.enabled && a.id != account.id) a,
    ];
    final willBecomeGuest = otherEnabled.isEmpty;
    final isCurrent = _activeSource.profileId == account.id;

    if (willBecomeGuest) {
      final confirmed = await _confirmAction(
        title: '停用账号',
        message: '「$name」是当前唯一已启用的账号。停用后将暂时切换为访客模式（访客不提供登录），账号数据会保留，随时可重新启用。',
        confirmLabel: '停用',
      );
      if (!mounted || !confirmed) return;
    }

    try {
      VeneraAccount? switchedTo;
      if (isCurrent && otherEnabled.isNotEmpty) {
        switchedTo = otherEnabled.first;
        lib.selectProfile(widget.source, switchedTo.id);
      }
      lib.setAccountEnabled(widget.source, account.id, false);
      _syncAccounts();
      if (willBecomeGuest) {
        _showSnack('已停用「$name」，当前为访客模式');
      } else if (switchedTo != null) {
        _showSnack('已停用「$name」，已切换到「${_displayName(switchedTo)}」');
      } else {
        _showSnack('已停用「$name」');
      }
    } catch (e) {
      _syncAccounts();
      _showSnack(_errorText(e), isError: true);
    }
  }

  Future<void> _confirmRemove(VeneraAccount account) async {
    if (_busy) return;
    final name = _displayName(account);
    final otherEnabled = [
      for (final a in _accounts)
        if (a.enabled && a.id != account.id) a,
    ];
    final willBecomeGuest = account.enabled && otherEnabled.isEmpty;
    final confirmed = await _confirmAction(
      title: '删除账号',
      message: willBecomeGuest
          ? '确定删除账号「$name」？其本地登录信息将被移除且无法恢复。删除后将没有已启用账号，会暂时切换为访客模式。'
          : '确定删除账号「$name」？其本地登录信息将被移除且无法恢复。',
      confirmLabel: '删除',
      destructive: true,
    );
    if (!mounted || !confirmed) return;

    setState(() => _mutating = true);
    try {
      final lib = VeneraLibrary.instance;
      final isCurrent = lib.activeSource(widget.source).profileId == account.id;
      VeneraAccount? switchedTo;
      if (isCurrent && otherEnabled.isNotEmpty) {
        switchedTo = otherEnabled.first;
        lib.selectProfile(widget.source, switchedTo.id);
      }
      await lib.removeAccount(widget.source, account.id);
      if (!mounted) return;
      _clearProfileEhCache(account.id);
      final remainingEnabled = [
        for (final a in lib.accounts(widget.source))
          if (a.enabled) a,
      ];
      if (remainingEnabled.isNotEmpty &&
          lib.activeSource(widget.source).profileId ==
              VeneraLibrary.guestProfileId) {
        switchedTo = remainingEnabled.first;
        lib.selectProfile(widget.source, switchedTo.id);
      }
      _syncAccounts();
      if (willBecomeGuest) {
        _showSnack('已删除「$name」，当前为访客模式');
      } else if (switchedTo != null) {
        _showSnack('已删除「$name」，已切换到「${_displayName(switchedTo)}」');
      } else {
        _showSnack('已删除「$name」');
      }
    } catch (e, stackTrace) {
      Diagnostics.handled('accounts', '删除图源账号', e, stackTrace, sensitive: true);
      if (!mounted) return;
      _syncAccounts();
      _showSnack(_errorText(e), isError: true);
    } finally {
      if (mounted) {
        setState(() => _mutating = false);
      }
    }
  }

  Future<void> _openLoginPage(VeneraAccount account) async {
    if (_busy || !account.enabled || !_supportsAnyLogin) return;
    final target = widget.source.withProfile(account.id);
    if (target.profileId == VeneraLibrary.guestProfileId) return;
    final name = _displayName(account);
    final webOnly = !_canFormLogin && _canWebLogin;

    setState(() => _navigating = true);
    try {
      final loggedIn = await Navigator.of(context).push<bool>(
        MaterialPageRoute<bool>(
          builder: (_) => webOnly
              ? _WebLoginDialog(source: target, accountLabel: name)
              : _LoginDialog(
                  source: target,
                  accountLabel: name,
                  allowWebLogin: _canWebLogin,
                ),
        ),
      );
      if (!mounted) return;
      if (loggedIn == true) {
        _clearProfileEhCache(account.id);
      }
      _syncAccounts();
      if (loggedIn == true) {
        if (_capsError != null) {
          _loadCapabilities();
        }
        _showSnack('「$name」已登录');
      }
    } finally {
      if (mounted) {
        setState(() => _navigating = false);
      }
    }
  }

  Future<void> _confirmLogout(VeneraAccount account) async {
    if (_busy) return;
    final name = _displayName(account);
    final confirmed = await _confirmAction(
      title: '退出登录',
      message: '确定退出账号「$name」？退出后将清除该账号的本地登录会话。',
      confirmLabel: '退出登录',
      destructive: true,
    );
    if (!mounted || !confirmed) return;

    setState(() => _mutating = true);
    try {
      final target = widget.source.withProfile(account.id);
      if (target.profileId == VeneraLibrary.guestProfileId) return;
      await VeneraLibrary.instance.logout(target);
      if (!mounted) return;
      _clearProfileEhCache(account.id);
      _syncAccounts();
      _showSnack('「$name」已退出登录');
    } catch (e, stackTrace) {
      Diagnostics.handled('accounts', '退出图源账号', e, stackTrace, sensitive: true);
      if (!mounted) return;
      _syncAccounts();
      _showSnack(_errorText(e), isError: true);
    } finally {
      if (mounted) {
        setState(() => _mutating = false);
      }
    }
  }

  String _currentDisplayName(String profileId, String fallback) {
    for (final account in _accounts) {
      if (account.id == profileId) {
        return _displayName(account);
      }
    }
    return fallback;
  }

  void _clearProfileEhCache(String profileId) {
    _siteChecks.remove(profileId);
    _balances.remove(profileId);
    _igneousResults.remove(profileId);
    _igneousErrors.remove(profileId);
    _igneousLoadingProfiles.remove(profileId);
    _igneousTokens.remove(profileId);
  }

  void _clearAllEhState() {
    _siteChecks.clear();
    _balances.clear();
    _igneousResults.clear();
    _igneousErrors.clear();
    _igneousLoadingProfiles.clear();
    _igneousTokens.clear();
  }

  Future<void> _openEhInspectPage(VeneraAccount account) async {
    if (!_isEhGallery || _busy || !account.enabled) return;
    final profileId = account.id;
    final target = widget.source.withProfile(profileId);
    if (target.profileId == VeneraLibrary.guestProfileId) return;
    final accountLabel = _displayName(account);
    final sourceSnapshot = widget.source;

    setState(() => _navigating = true);
    try {
      await Navigator.of(context).push<void>(
        MaterialPageRoute<void>(
          builder: (_) => _EhAccountInspectPage(
            target: target,
            accountLabel: accountLabel,
            initialSiteCheck: _siteChecks[profileId],
            initialBalance: _balances[profileId],
            onSiteCheckUpdated: (siteCheck) {
              if (!mounted || widget.source != sourceSnapshot) return;
              if (!_accounts.any((a) => a.id == profileId && a.enabled)) {
                return;
              }
              setState(() => _siteChecks[profileId] = siteCheck);
            },
            onBalanceUpdated: (balance) {
              if (!mounted || widget.source != sourceSnapshot) return;
              if (!_accounts.any((a) => a.id == profileId && a.enabled)) {
                return;
              }
              setState(() => _balances[profileId] = balance);
            },
          ),
        ),
      );
      if (!mounted) return;
      _syncAccounts();
    } finally {
      if (mounted) {
        setState(() => _navigating = false);
      }
    }
  }

  Future<void> _refreshIgneous(VeneraAccount account) async {
    if (!_isEhGallery || _busy || !account.enabled) return;
    final profileId = account.id;
    final target = widget.source.withProfile(profileId);
    if (target.profileId == VeneraLibrary.guestProfileId) return;
    if (_igneousLoadingProfiles.contains(profileId)) return;

    final sourceSnapshot = widget.source;
    final fallbackName = _displayName(account);
    final token = ++_ehRequestSeq;
    setState(() {
      _igneousTokens[profileId] = token;
      _igneousLoadingProfiles.add(profileId);
      _igneousResults.remove(profileId);
      _igneousErrors.remove(profileId);
    });
    try {
      final issued = await VeneraLibrary.instance.refreshIgneous(target);
      if (!mounted ||
          widget.source != sourceSnapshot ||
          _igneousTokens[profileId] != token) {
        return;
      }
      final name = _currentDisplayName(profileId, fallbackName);
      setState(() {
        _igneousResults[profileId] = _EhIgneousRefreshView(
          issued: issued,
          checkedAt: DateTime.now(),
        );
        _igneousErrors.remove(profileId);
        _siteChecks.remove(profileId);
      });
      _showSnack(
        issued ? '「$name」刷新 igneous：已获取站点签发值' : '「$name」刷新 igneous：站点未签发',
      );
    } catch (e, stackTrace) {
      Diagnostics.handled(
        'accounts',
        '刷新 igneous 状态',
        e,
        stackTrace,
        sensitive: true,
      );
      if (!mounted ||
          widget.source != sourceSnapshot ||
          _igneousTokens[profileId] != token) {
        return;
      }
      final msg = _safeEhErrorText(e);
      final name = _currentDisplayName(profileId, fallbackName);
      setState(() {
        _igneousResults.remove(profileId);
        _igneousErrors[profileId] = msg;
      });
      _showSnack('「$name」刷新 igneous 失败：$msg', isError: true);
    } finally {
      if (mounted &&
          widget.source == sourceSnapshot &&
          _igneousTokens[profileId] == token) {
        setState(() => _igneousLoadingProfiles.remove(profileId));
      }
    }
  }

  Future<void> _importLegacyAccount(Account legacy) async {
    if (!_isEhGallery || _busy) return;
    final trimmed = legacy.name.trim();
    final label = trimmed.isEmpty ? '未命名账号' : trimmed;

    setState(() {
      _mutating = true;
      _importingLegacyId = legacy.id;
    });
    try {
      await VeneraLibrary.instance.importGalleryAccount(
        widget.source,
        legacy.id,
      );
      if (!mounted) return;
      _syncAccounts();
      if (_capsError != null) {
        _loadCapabilities();
      }
      _showSnack('已导入旧版账号「$label」并创建独立档案');
    } catch (e, stackTrace) {
      Diagnostics.handled('accounts', '导入旧版账号', e, stackTrace, sensitive: true);
      if (!mounted) return;
      _syncAccounts();
      _showSnack('导入「$label」失败：${_safeEhErrorText(e)}', isError: true);
    } finally {
      if (mounted) {
        setState(() {
          _mutating = false;
          _importingLegacyId = null;
        });
      }
    }
  }

  Widget _buildAccountCard(VeneraAccount account, {required bool isCurrent}) {
    final id = account.id;
    return _AccountCard(
      key: ValueKey(id),
      account: account,
      accountSource: widget.source.withProfile(id),
      displayName: _displayName(account),
      isCurrent: isCurrent,
      isEhGallery: _isEhGallery,
      signedIn: _signedInMap[id] ?? false,
      proxySummary: _proxySummaryMap[id],
      loadingCaps: _loadingCaps && _capabilities == null,
      canLogin: _supportsAnyLogin,
      webOnlyLogin: !_canFormLogin && _canWebLogin,
      busy: _busy,
      siteCheck: _siteChecks[id],
      igneousRefresh: _igneousResults[id],
      igneousError: _igneousErrors[id],
      refreshingIgneous: _igneousLoadingProfiles.contains(id),
      onSelect: () => _selectAccount(account),
      onToggleEnabled: (enabled) => _toggleAccountEnabled(account, enabled),
      onLogin: () => _openLoginPage(account),
      onInspect: () => _openEhInspectPage(account),
      onRefreshIgneous: () => _refreshIgneous(account),
      onLogout: () => _confirmLogout(account),
      onProxy: () => _openProxyDialog(account),
      onRename: () => _openRenameDialog(account),
      onRemove: () => _confirmRemove(account),
    );
  }

  Widget _buildLegacyAccountsSection(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return WorkspaceSection(
      title: '旧版账号导入',
      children: [
        if (_legacyError != null)
          Padding(
            padding: const EdgeInsets.all(12),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Icon(Icons.error_outline, size: 18, color: cs.error),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        '旧版账号读取失败：$_legacyError',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.error,
                          height: 1.45,
                        ),
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 10),
                FilledButton.tonalIcon(
                  onPressed: _busy ? null : _syncAccounts,
                  icon: const Icon(Icons.refresh, size: 17),
                  label: const Text('重试'),
                ),
              ],
            ),
          )
        else ...[
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
            child: Text(
              '检测到 ${_legacyAccounts.length} 个旧版 E-Hentai 账号。逐个导入会自动创建独立档案并保留原有启用状态，导入后列表将自动刷新。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
          ),
          for (final legacy in _legacyAccounts)
            _LegacyAccountTile(
              key: ValueKey('legacy_${legacy.id}'),
              account: legacy,
              importing: _importingLegacyId == legacy.id,
              busy: _busy,
              onImport: () => _importLegacyAccount(legacy),
            ),
        ],
      ],
    );
  }

  Widget _buildGuestBanner(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final hasDisabled = _accounts.isNotEmpty;
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: cs.secondaryContainer,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: cs.outlineVariant.withAlpha(110)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Icon(
                  Icons.person_off_outlined,
                  size: 20,
                  color: cs.onSecondaryContainer,
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '当前为访客模式',
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: cs.onSecondaryContainer,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 6),
            Text(
              hasDisabled
                  ? '当前没有已启用的账号，访客模式不提供登录。可在下方启用账号，或通过右上角新建账号。'
                  : '暂无可用账号，访客模式不提供登录。新建账号后将自动切换。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSecondaryContainer,
                height: 1.45,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildCapsErrorBanner(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Card(
      margin: EdgeInsets.zero,
      elevation: 0,
      color: cs.errorContainer,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: BorderSide(color: cs.error.withAlpha(90)),
      ),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Icon(Icons.error_outline, size: 18, color: cs.onErrorContainer),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    '登录能力读取失败：$_capsError',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onErrorContainer,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            FilledButton.tonalIcon(
              onPressed: _loadingCaps || _busy ? null : _loadCapabilities,
              icon: const Icon(Icons.refresh, size: 17),
              label: const Text('重试'),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildEmptyState(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Center(
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 20, vertical: 28),
        child: Column(
          children: [
            Icon(
              Icons.manage_accounts_outlined,
              size: 36,
              color: cs.onSurfaceVariant,
            ),
            const SizedBox(height: 10),
            Text(
              '还没有账号',
              style: theme.textTheme.titleMedium?.copyWith(
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 6),
            Text(
              '新建后可独立管理登录状态与配置。',
              textAlign: TextAlign.center,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 16),
            FilledButton.icon(
              onPressed: _busy ? null : _openCreateDialog,
              icon: const Icon(Icons.add, size: 18),
              label: const Text('新建账号'),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isWide = MediaQuery.sizeOf(context).width >= 600;
    final useTextCreateAction =
        isWide && MediaQuery.textScalerOf(context).scale(14) <= 18;
    final horizontalPadding = isWide ? 24.0 : 16.0;
    final hasRefreshError = _capsError != null || _legacyError != null;
    final showNoLoginHint =
        !_loadingCaps &&
        _capsError == null &&
        _capabilities != null &&
        !_supportsAnyLogin;
    final currentIndex = _accounts.indexWhere(
      (a) => a.enabled && _activeSource.profileId == a.id,
    );

    return Theme(
      data: theme.copyWith(materialTapTargetSize: MaterialTapTargetSize.padded),
      child: WorkspacePage(
        title: '账号管理',
        actions: [
          if (!hasRefreshError)
            IconButton(
              onPressed: _loadingCaps || _busy ? null : _refreshAll,
              tooltip: '刷新',
              constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
              icon: const Icon(Icons.refresh, size: 20),
            ),
          if (_accounts.isNotEmpty)
            if (useTextCreateAction)
              Padding(
                padding: const EdgeInsets.only(right: 12),
                child: FilledButton.tonalIcon(
                  onPressed: _busy ? null : _openCreateDialog,
                  icon: const Icon(Icons.add, size: 18),
                  label: const Text('新建账号'),
                ),
              )
            else
              IconButton(
                onPressed: _busy ? null : _openCreateDialog,
                tooltip: '新建账号',
                constraints: const BoxConstraints(minWidth: 48, minHeight: 48),
                icon: const Icon(Icons.add),
              ),
        ],
        body: Stack(
          children: [
            ListView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: EdgeInsets.fromLTRB(
                horizontalPadding,
                16,
                horizontalPadding,
                24,
              ),
              children: [
                if (_isGuestActive) ...[
                  _buildGuestBanner(context),
                  const SizedBox(height: 12),
                ],
                if (_capsError != null) ...[
                  _buildCapsErrorBanner(context),
                  const SizedBox(height: 12),
                ] else if (showNoLoginHint) ...[
                  Padding(
                    padding: const EdgeInsets.fromLTRB(4, 0, 4, 12),
                    child: Text(
                      '该图源无需登录，仍可按需管理与切换多账号档案。',
                      style: theme.textTheme.bodySmall?.copyWith(
                        color: cs.onSurfaceVariant,
                        height: 1.45,
                      ),
                    ),
                  ),
                ],
                Padding(
                  padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                  child: Text(
                    widget.source.name,
                    style: theme.textTheme.titleSmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
                if (_accounts.isEmpty)
                  Card(
                    margin: EdgeInsets.zero,
                    child: _buildEmptyState(context),
                  )
                else
                  for (var i = 0; i < _accounts.length; i++) ...[
                    if (i > 0) const SizedBox(height: 8),
                    Material(
                      color: i == currentIndex
                          ? Colors.transparent
                          : cs.surfaceContainerLow,
                      shape: RoundedRectangleBorder(
                        borderRadius: BorderRadius.circular(12),
                        side: i == currentIndex
                            ? BorderSide.none
                            : BorderSide(color: cs.outlineVariant),
                      ),
                      clipBehavior: i == currentIndex
                          ? Clip.none
                          : Clip.antiAlias,
                      child: _buildAccountCard(
                        _accounts[i],
                        isCurrent: i == currentIndex,
                      ),
                    ),
                  ],
                if (_isEhGallery &&
                    (_legacyError != null || _legacyAccounts.isNotEmpty)) ...[
                  const SizedBox(height: 16),
                  _buildLegacyAccountsSection(context),
                ],
              ],
            ),
            if (_loadingCaps || _mutating || _igneousLoadingProfiles.isNotEmpty)
              const Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: LinearProgressIndicator(
                  minHeight: 2,
                  semanticsLabel: '加载中',
                ),
              ),
          ],
        ),
      ),
    );
  }
}

enum _AccountMenuAction { proxy, rename, logout, remove }

class _AccountMenuItemRow extends StatelessWidget {
  const _AccountMenuItemRow({
    required this.icon,
    required this.label,
    this.color,
  });

  final IconData icon;
  final String label;
  final Color? color;

  @override
  Widget build(BuildContext context) {
    final effectiveColor = color ?? Theme.of(context).colorScheme.onSurface;
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 18, color: effectiveColor),
        const SizedBox(width: 12),
        Flexible(
          child: Text(
            label,
            style: Theme.of(context).textTheme.bodyMedium
                ?.copyWith(color: effectiveColor),
          ),
        ),
      ],
    );
  }
}

class _AccountCard extends StatelessWidget {
  const _AccountCard({
    super.key,
    required this.account,
    required this.accountSource,
    required this.displayName,
    required this.isCurrent,
    required this.isEhGallery,
    required this.signedIn,
    required this.proxySummary,
    required this.loadingCaps,
    required this.canLogin,
    required this.webOnlyLogin,
    required this.busy,
    this.siteCheck,
    this.igneousRefresh,
    this.igneousError,
    this.refreshingIgneous = false,
    required this.onSelect,
    required this.onToggleEnabled,
    required this.onLogin,
    this.onInspect,
    this.onRefreshIgneous,
    required this.onLogout,
    required this.onProxy,
    required this.onRename,
    required this.onRemove,
  });

  final VeneraAccount account;
  final VeneraSource accountSource;
  final String displayName;
  final bool isCurrent;
  final bool isEhGallery;
  final bool signedIn;
  final String? proxySummary;
  final bool loadingCaps;
  final bool canLogin;
  final bool webOnlyLogin;
  final bool busy;
  final _EhSiteCheckView? siteCheck;
  final _EhIgneousRefreshView? igneousRefresh;
  final String? igneousError;
  final bool refreshingIgneous;
  final VoidCallback onSelect;
  final ValueChanged<bool> onToggleEnabled;
  final VoidCallback onLogin;
  final VoidCallback? onInspect;
  final VoidCallback? onRefreshIgneous;
  final VoidCallback onLogout;
  final VoidCallback onProxy;
  final VoidCallback onRename;
  final VoidCallback onRemove;

  Widget? _buildEhStatusPanel(BuildContext context) {
    if (!isEhGallery || !account.enabled) return null;
    final check = siteCheck;
    final igneous = igneousRefresh;
    final igneousErr = igneousError;
    if (check == null && igneousErr == null && igneous == null) {
      return null;
    }

    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final items = <Widget>[];

    if (check != null) {
      final checkedUsername = check.username?.trim() ?? '';
      final loginUndetermined = !check.loggedIn && !check.loginDetermined;
      final statusIcon = check.loggedIn
          ? Icons.verified_user_outlined
          : (loginUndetermined
                ? Icons.help_outline
                : Icons.warning_amber_outlined);
      final statusColor = check.loggedIn
          ? cs.primary
          : (loginUndetermined ? cs.onSurfaceVariant : cs.error);
      final loginSummary = check.loggedIn
          ? '登录有效'
          : (loginUndetermined ? '登录状态未能确认' : '已确认未登录');
      items.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(statusIcon, size: 16, color: statusColor),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '最近检查：$loginSummary'
                '${checkedUsername.isNotEmpty ? '（$checkedUsername）' : ''}'
                ' · ExHentai ${check.exhentaiOk ? '可用' : '未证实'}'
                ' · ${_formatInspectTime(check.checkedAt)}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurface,
                  height: 1.4,
                ),
              ),
            ),
          ],
        ),
      );
    }

    if (igneousErr != null) {
      items.add(
        Container(
          padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
          decoration: BoxDecoration(
            color: cs.errorContainer,
            borderRadius: BorderRadius.circular(8),
            border: Border.all(color: cs.error.withAlpha(90)),
          ),
          child: Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Icon(Icons.error_outline, size: 17, color: cs.onErrorContainer),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '刷新 igneous 失败：$igneousErr',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onErrorContainer,
                    height: 1.4,
                  ),
                ),
              ),
            ],
          ),
        ),
      );
    } else if (igneous != null) {
      items.add(
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              igneous.issued ? Icons.check_circle_outline : Icons.info_outline,
              size: 16,
              color: igneous.issued ? cs.primary : cs.onSurfaceVariant,
            ),
            const SizedBox(width: 6),
            Expanded(
              child: Text(
                '刷新 igneous：'
                '${igneous.issued ? '已获取站点签发值' : '站点未签发'}'
                ' · ${_formatInspectTime(igneous.checkedAt)}',
                style: theme.textTheme.bodySmall?.copyWith(
                  color: cs.onSurface,
                  height: 1.4,
                ),
              ),
            ),
          ],
        ),
      );
    }

    return Container(
      padding: const EdgeInsets.all(10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outlineVariant.withAlpha(110)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          for (var i = 0; i < items.length; i++) ...[
            if (i > 0) const SizedBox(height: 8),
            items[i],
          ],
        ],
      ),
    );
  }

  Widget _buildLoginButton() {
    final icon = Icon(webOnlyLogin ? Icons.public : Icons.login, size: 17);
    final label = Text(signedIn ? '重新登录' : '账号登录');
    final onPressed = busy ? null : onLogin;
    if (isCurrent && !signedIn) {
      return FilledButton.tonalIcon(
        onPressed: onPressed,
        icon: icon,
        label: label,
      );
    }
    return OutlinedButton.icon(onPressed: onPressed, icon: icon, label: label);
  }

  Widget _buildCheckAction() {
    if (isEhGallery) {
      return OutlinedButton.icon(
        onPressed: busy ? null : onInspect,
        icon: const Icon(Icons.fact_check_outlined, size: 17),
        label: const Text('账号检查'),
      );
    }
    return IgnorePointer(
      ignoring: busy,
      child: ExcludeFocus(
        excluding: busy,
        child: Opacity(
          opacity: busy ? 0.5 : 1,
          child: _SourceProbeButton(source: accountSource, account: true),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isGuestProfile =
        accountSource.profileId == VeneraLibrary.guestProfileId;
    final canRunAccountActions = account.enabled && !isGuestProfile;
    final trimmedName = displayName.trim();
    final initial = trimmedName.isEmpty
        ? '?'
        : trimmedName.characters.first.toUpperCase();
    final ehStatusPanel = _buildEhStatusPanel(context);

    final actionButtons = <Widget>[
      if (account.enabled && !isCurrent)
        FilledButton.tonalIcon(
          onPressed: busy ? null : onSelect,
          icon: const Icon(Icons.check_circle_outline, size: 17),
          label: const Text('设为当前'),
        ),
      if (canRunAccountActions && canLogin)
        _buildLoginButton()
      else if (canRunAccountActions && loadingCaps)
        Padding(
          padding: const EdgeInsets.symmetric(horizontal: 4, vertical: 6),
          child: Text(
            '正在读取登录方式…',
            style: theme.textTheme.bodySmall?.copyWith(
              color: cs.onSurfaceVariant,
            ),
          ),
        ),
      if (canRunAccountActions) _buildCheckAction(),
      if (canRunAccountActions && isEhGallery)
        OutlinedButton.icon(
          onPressed: busy || refreshingIgneous ? null : onRefreshIgneous,
          icon: refreshingIgneous
              ? const ExcludeSemantics(
                  child: SizedBox(
                    width: 15,
                    height: 15,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                )
              : const Icon(Icons.refresh, size: 17),
          label: Text(refreshingIgneous ? '刷新中…' : '刷新 igneous'),
        ),
    ];

    return Semantics(
      container: true,
      child: Container(
        margin: const EdgeInsets.symmetric(horizontal: 2, vertical: 2),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 12),
        decoration: BoxDecoration(
          color: isCurrent ? cs.primaryContainer.withAlpha(56) : null,
          borderRadius: BorderRadius.circular(12),
          border: isCurrent
              ? Border.all(color: cs.primary.withAlpha(140), width: 1.2)
              : null,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                ExcludeSemantics(
                  child: CircleAvatar(
                    radius: 18,
                    backgroundColor: account.enabled
                        ? cs.primaryContainer
                        : cs.surfaceContainerHighest,
                    foregroundColor: account.enabled
                        ? cs.onPrimaryContainer
                        : cs.onSurfaceVariant,
                    child: Text(
                      initial,
                      style: theme.textTheme.titleSmall?.copyWith(
                        color: account.enabled
                            ? cs.onPrimaryContainer
                            : cs.onSurfaceVariant,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                  ),
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Text(
                    displayName,
                    maxLines: 3,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.titleMedium?.copyWith(
                      fontWeight: FontWeight.w600,
                      color: account.enabled
                          ? cs.onSurface
                          : cs.onSurfaceVariant,
                    ),
                  ),
                ),
                const SizedBox(width: 4),
                Semantics(
                  label: '$displayName 启用开关',
                  child: Tooltip(
                    message: account.enabled ? '停用账号' : '启用账号',
                    child: Switch(
                      value: account.enabled,
                      materialTapTargetSize: MaterialTapTargetSize.padded,
                      onChanged: busy ? null : onToggleEnabled,
                    ),
                  ),
                ),
                PopupMenuButton<_AccountMenuAction>(
                  enabled: !busy,
                  tooltip: '更多操作',
                  padding: const EdgeInsets.all(12),
                  icon: const Icon(Icons.more_vert),
                  onSelected: (action) {
                    switch (action) {
                      case _AccountMenuAction.proxy:
                        onProxy();
                      case _AccountMenuAction.rename:
                        onRename();
                      case _AccountMenuAction.logout:
                        onLogout();
                      case _AccountMenuAction.remove:
                        onRemove();
                    }
                  },
                  itemBuilder: (menuContext) =>
                      <PopupMenuEntry<_AccountMenuAction>>[
                        if (!isGuestProfile)
                          const PopupMenuItem<_AccountMenuAction>(
                            value: _AccountMenuAction.proxy,
                            child: _AccountMenuItemRow(
                              icon: Icons.settings_ethernet,
                              label: '独立代理',
                            ),
                          ),
                        const PopupMenuItem<_AccountMenuAction>(
                          value: _AccountMenuAction.rename,
                          child: _AccountMenuItemRow(
                            icon: Icons.edit_outlined,
                            label: '重命名',
                          ),
                        ),
                        if (signedIn && !isGuestProfile)
                          const PopupMenuItem<_AccountMenuAction>(
                            value: _AccountMenuAction.logout,
                            child: _AccountMenuItemRow(
                              icon: Icons.logout,
                              label: '退出登录',
                            ),
                          ),
                        const PopupMenuDivider(),
                        PopupMenuItem<_AccountMenuAction>(
                          value: _AccountMenuAction.remove,
                          child: _AccountMenuItemRow(
                            icon: Icons.delete_outline,
                            label: '删除账号',
                            color: Theme.of(menuContext).colorScheme.error,
                          ),
                        ),
                      ],
                ),
              ],
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 6,
              runSpacing: 6,
              children: [
                if (isCurrent)
                  _StatusBadge(
                    label: '当前使用',
                    icon: Icons.check_circle,
                    backgroundColor: cs.primaryContainer,
                    foregroundColor: cs.onPrimaryContainer,
                  ),
                if (!account.enabled)
                  _StatusBadge(
                    label: '已停用',
                    icon: Icons.pause_circle_outline,
                    backgroundColor: cs.surface,
                    foregroundColor: cs.onSurfaceVariant,
                    borderColor: cs.outlineVariant,
                  ),
                _StatusBadge(
                  label: signedIn ? '已登录' : '未登录',
                  icon: signedIn ? Icons.verified_user_outlined : null,
                  backgroundColor: signedIn
                      ? cs.secondaryContainer
                      : cs.surface,
                  foregroundColor: signedIn
                      ? cs.onSecondaryContainer
                      : cs.onSurfaceVariant,
                  borderColor: signedIn ? null : cs.outlineVariant,
                ),
                if (proxySummary != null)
                  _StatusBadge(
                    label: '独立代理：$proxySummary',
                    icon: Icons.settings_ethernet,
                    backgroundColor: cs.tertiaryContainer,
                    foregroundColor: cs.onTertiaryContainer,
                  ),
              ],
            ),
            if (ehStatusPanel != null) ...[
              const SizedBox(height: 10),
              ehStatusPanel,
            ],
            if (actionButtons.isNotEmpty) ...[
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                crossAxisAlignment: WrapCrossAlignment.center,
                children: actionButtons,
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
    required this.backgroundColor,
    required this.foregroundColor,
    this.borderColor,
    this.icon,
  });

  final String label;
  final Color backgroundColor;
  final Color foregroundColor;
  final Color? borderColor;
  final IconData? icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
      decoration: BoxDecoration(
        color: backgroundColor,
        borderRadius: BorderRadius.circular(10),
        border: borderColor != null ? Border.all(color: borderColor!) : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: foregroundColor),
            const SizedBox(width: 4),
          ],
          Flexible(
            child: Text(
              label,
              softWrap: true,
              style: theme.textTheme.labelSmall?.copyWith(
                color: foregroundColor,
                fontWeight: FontWeight.w500,
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _AccountNameDialog extends StatefulWidget {
  const _AccountNameDialog({
    required this.title,
    required this.confirmLabel,
    required this.existingNames,
    required this.onSubmit,
    this.initialValue = '',
    this.hintText,
  });

  final String title;
  final String confirmLabel;
  final Set<String> existingNames;
  final Future<void> Function(String name) onSubmit;
  final String initialValue;
  final String? hintText;

  @override
  State<_AccountNameDialog> createState() => _AccountNameDialogState();
}

class _AccountNameDialogState extends State<_AccountNameDialog> {
  late final TextEditingController _ctrl;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialValue);
    if (widget.initialValue.isNotEmpty) {
      _ctrl.selection = TextSelection(
        baseOffset: 0,
        extentOffset: widget.initialValue.length,
      );
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _submit() async {
    if (_saving) return;
    final name = _ctrl.text.trim();
    if (name.isEmpty) {
      setState(() => _error = '请输入账号名称');
      return;
    }
    if (widget.initialValue.isNotEmpty && name == widget.initialValue.trim()) {
      Navigator.of(context).pop(false);
      return;
    }
    if (widget.existingNames.contains(name)) {
      setState(() => _error = '该账号名称已存在');
      return;
    }
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onSubmit(name);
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
    final cs = theme.colorScheme;
    return Theme(
      data: theme.copyWith(materialTapTargetSize: MaterialTapTargetSize.padded),
      child: AlertDialog(
        title: Text(widget.title),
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
                  onChanged: (_) {
                    if (_error != null) {
                      setState(() => _error = null);
                    }
                  },
                  onSubmitted: (_) => _submit(),
                  decoration: InputDecoration(
                    isDense: true,
                    border: const OutlineInputBorder(),
                    labelText: '账号名称',
                    hintText: widget.hintText,
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _error!,
                    style: TextStyle(color: cs.error, height: 1.35),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _saving ? null : _submit,
            child: Text(_saving ? '处理中…' : widget.confirmLabel),
          ),
        ],
      ),
    );
  }
}

class _EhSiteCheckView {
  const _EhSiteCheckView({
    required this.loggedIn,
    required this.loginDetermined,
    required this.username,
    required this.exhentaiOk,
    required this.notes,
    required this.checkedAt,
  });

  final bool loggedIn;
  final bool loginDetermined;
  final String? username;
  final bool exhentaiOk;
  final List<String> notes;
  final DateTime checkedAt;
}

class _EhBalanceView {
  const _EhBalanceView({
    required this.gp,
    required this.credits,
    required this.hath,
    required this.complete,
    required this.notes,
    required this.checkedAt,
  });

  final String? gp;
  final String? credits;
  final String? hath;
  final bool complete;
  final List<String> notes;
  final DateTime checkedAt;
}

class _EhIgneousRefreshView {
  const _EhIgneousRefreshView({required this.issued, required this.checkedAt});

  final bool issued;
  final DateTime checkedAt;
}

class _EhBalanceTile extends StatelessWidget {
  const _EhBalanceTile({
    required this.label,
    required this.value,
    required this.icon,
  });

  final String label;
  final String value;
  final IconData icon;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Container(
      constraints: const BoxConstraints(minWidth: 112),
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      decoration: BoxDecoration(
        color: cs.surfaceContainerLow,
        borderRadius: BorderRadius.circular(10),
        border: Border.all(color: cs.outlineVariant.withAlpha(110)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        mainAxisSize: MainAxisSize.min,
        children: [
          Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              Icon(icon, size: 15, color: cs.onSurfaceVariant),
              const SizedBox(width: 4),
              Flexible(
                child: Text(
                  label,
                  style: theme.textTheme.labelSmall?.copyWith(
                    color: cs.onSurfaceVariant,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          Text(
            value,
            style: theme.textTheme.titleMedium?.copyWith(
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
      ),
    );
  }
}

class _LegacyAccountTile extends StatelessWidget {
  const _LegacyAccountTile({
    super.key,
    required this.account,
    required this.importing,
    required this.busy,
    required this.onImport,
  });

  final Account account;
  final bool importing;
  final bool busy;
  final VoidCallback onImport;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final trimmed = account.name.trim();
    final displayName = trimmed.isEmpty ? '未命名账号' : trimmed;
    final initial = displayName.characters.first.toUpperCase();

    final infoColumn = Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(
          displayName,
          maxLines: 3,
          overflow: TextOverflow.ellipsis,
          style: theme.textTheme.titleSmall?.copyWith(
            fontWeight: FontWeight.w600,
          ),
        ),
        const SizedBox(height: 6),
        Wrap(
          spacing: 6,
          runSpacing: 6,
          children: [
            _StatusBadge(
              label: account.enabled ? '原状态：已启用' : '原状态：已停用',
              backgroundColor: cs.surface,
              foregroundColor: account.enabled
                  ? cs.onSurface
                  : cs.onSurfaceVariant,
              borderColor: cs.outlineVariant,
            ),
            if (account.exhentaiOk == true)
              _StatusBadge(
                label: 'ExHentai 可用',
                backgroundColor: cs.secondaryContainer,
                foregroundColor: cs.onSecondaryContainer,
              )
            else if (account.exhentaiOk == false)
              _StatusBadge(
                label: 'ExHentai 不可用',
                backgroundColor: cs.surface,
                foregroundColor: cs.onSurfaceVariant,
                borderColor: cs.outlineVariant,
              ),
          ],
        ),
      ],
    );

    final importButton = FilledButton.tonalIcon(
      onPressed: busy ? null : onImport,
      icon: importing
          ? const ExcludeSemantics(
              child: SizedBox(
                width: 15,
                height: 15,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            )
          : const Icon(Icons.download_outlined, size: 17),
      label: Text(importing ? '导入中…' : '导入'),
    );

    final avatar = ExcludeSemantics(
      child: CircleAvatar(
        radius: 17,
        backgroundColor: account.enabled
            ? cs.secondaryContainer
            : cs.surfaceContainerHighest,
        foregroundColor: account.enabled
            ? cs.onSecondaryContainer
            : cs.onSurfaceVariant,
        child: Text(
          initial,
          style: theme.textTheme.titleSmall?.copyWith(
            color: account.enabled
                ? cs.onSecondaryContainer
                : cs.onSurfaceVariant,
            fontWeight: FontWeight.w600,
          ),
        ),
      ),
    );

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final stackAction =
              constraints.maxWidth < 380 ||
              MediaQuery.textScalerOf(context).scale(14) > 18;
          if (stackAction) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    avatar,
                    const SizedBox(width: 12),
                    Expanded(child: infoColumn),
                  ],
                ),
                const SizedBox(height: 10),
                Align(alignment: Alignment.centerLeft, child: importButton),
              ],
            );
          }
          return Row(
            children: [
              avatar,
              const SizedBox(width: 12),
              Expanded(child: infoColumn),
              const SizedBox(width: 10),
              importButton,
            ],
          );
        },
      ),
    );
  }
}

class _EhAccountInspectPage extends StatefulWidget {
  const _EhAccountInspectPage({
    required this.target,
    required this.accountLabel,
    this.initialSiteCheck,
    this.initialBalance,
    this.onSiteCheckUpdated,
    this.onBalanceUpdated,
  });

  final VeneraSource target;
  final String accountLabel;
  final _EhSiteCheckView? initialSiteCheck;
  final _EhBalanceView? initialBalance;
  final ValueChanged<_EhSiteCheckView>? onSiteCheckUpdated;
  final ValueChanged<_EhBalanceView>? onBalanceUpdated;

  @override
  State<_EhAccountInspectPage> createState() => _EhAccountInspectPageState();
}

class _EhAccountInspectPageState extends State<_EhAccountInspectPage> {
  _EhSiteCheckView? _siteCheck;
  bool _siteLoading = false;
  String? _siteError;
  int _siteEpoch = 0;

  _EhBalanceView? _balance;
  bool _balanceLoading = false;
  String? _balanceError;
  int _balanceEpoch = 0;

  bool get _anyLoading => _siteLoading || _balanceLoading;

  @override
  void initState() {
    super.initState();
    _siteCheck = widget.initialSiteCheck;
    _balance = widget.initialBalance;
    if (_siteCheck == null) {
      _siteLoading = true;
      _runSiteCheck(initial: true);
    }
  }

  Future<void> _runSiteCheck({bool initial = false}) async {
    if (!initial && _siteLoading) return;
    final epoch = ++_siteEpoch;
    if (!initial) {
      if (!mounted) return;
      setState(() {
        _siteLoading = true;
        _siteError = null;
      });
    }
    try {
      if (initial) {
        await Future<void>.microtask(() {});
        if (!mounted || epoch != _siteEpoch) return;
      }
      final result = await VeneraLibrary.instance.checkGallerySites(
        widget.target,
      );
      if (!mounted || epoch != _siteEpoch) return;
      final view = _EhSiteCheckView(
        loggedIn: result.loggedIn,
        loginDetermined: result.loginDetermined,
        username: result.username,
        exhentaiOk: result.exhentaiOk,
        notes: List<String>.unmodifiable(result.notes),
        checkedAt: DateTime.now(),
      );
      setState(() {
        _siteCheck = view;
        _siteLoading = false;
        _siteError = null;
      });
      widget.onSiteCheckUpdated?.call(view);
    } catch (e) {
      if (!mounted || epoch != _siteEpoch) return;
      setState(() {
        _siteLoading = false;
        _siteError = _safeEhErrorText(e);
      });
    }
  }

  Future<void> _runBalanceCheck() async {
    if (_balanceLoading) return;
    final epoch = ++_balanceEpoch;
    if (!mounted) return;
    setState(() {
      _balanceLoading = true;
      _balanceError = null;
    });
    try {
      final result = await VeneraLibrary.instance.galleryBalance(widget.target);
      if (!mounted || epoch != _balanceEpoch) return;
      final view = _EhBalanceView(
        gp: result.gp == null ? null : '${result.gp}',
        credits: result.credits == null ? null : '${result.credits}',
        hath: result.hath == null ? null : '${result.hath}',
        complete: result.complete,
        notes: List<String>.unmodifiable(result.notes),
        checkedAt: DateTime.now(),
      );
      setState(() {
        _balance = view;
        _balanceLoading = false;
        _balanceError = null;
      });
      widget.onBalanceUpdated?.call(view);
    } catch (e) {
      if (!mounted || epoch != _balanceEpoch) return;
      setState(() {
        _balanceLoading = false;
        _balanceError = _safeEhErrorText(e);
      });
    }
  }

  Widget _buildDetailRow(
    BuildContext context, {
    required String label,
    required String value,
    Color? valueColor,
  }) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final labelText = Text(
      label,
      style: theme.textTheme.bodySmall?.copyWith(color: cs.onSurfaceVariant),
    );
    final valueText = Text(
      value,
      style: theme.textTheme.bodyMedium?.copyWith(
        color: valueColor ?? cs.onSurface,
        fontWeight: FontWeight.w500,
      ),
    );
    return Padding(
      padding: const EdgeInsets.symmetric(vertical: 4),
      child: LayoutBuilder(
        builder: (context, constraints) {
          final stack =
              constraints.maxWidth < 320 ||
              MediaQuery.textScalerOf(context).scale(14) > 18;
          if (stack) {
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [labelText, const SizedBox(height: 2), valueText],
            );
          }
          return Row(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              SizedBox(width: 108, child: labelText),
              const SizedBox(width: 8),
              Expanded(child: valueText),
            ],
          );
        },
      ),
    );
  }

  Widget _buildSectionActionButton({
    required bool loading,
    required bool emphasized,
    required VoidCallback onPressed,
    required IconData icon,
    required String label,
  }) {
    final buttonIcon = loading
        ? const ExcludeSemantics(
            child: SizedBox(
              width: 16,
              height: 16,
              child: CircularProgressIndicator(strokeWidth: 2),
            ),
          )
        : Icon(icon, size: 17);
    final buttonLabel = Text(label);
    final handler = loading ? null : onPressed;
    return Align(
      alignment: Alignment.centerLeft,
      child: emphasized
          ? FilledButton.tonalIcon(
              onPressed: handler,
              icon: buttonIcon,
              label: buttonLabel,
            )
          : OutlinedButton.icon(
              onPressed: handler,
              icon: buttonIcon,
              label: buttonLabel,
            ),
    );
  }

  Widget _buildSiteSection(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final checked = _siteCheck;
    final username = checked?.username?.trim() ?? '';
    final isLoggedIn = checked?.loggedIn ?? false;
    final loginUndetermined =
        checked != null && !isLoggedIn && !checked.loginDetermined;
    final statusBg = isLoggedIn
        ? cs.primaryContainer
        : (loginUndetermined ? cs.surfaceContainerHighest : cs.errorContainer);
    final statusBorder = loginUndetermined
        ? Border.all(color: cs.outlineVariant.withAlpha(110))
        : null;
    final statusIcon = isLoggedIn
        ? Icons.verified_user_outlined
        : (loginUndetermined
              ? Icons.help_outline
              : Icons.warning_amber_outlined);
    final statusIconColor = isLoggedIn
        ? cs.onPrimaryContainer
        : (loginUndetermined ? cs.onSurfaceVariant : cs.onErrorContainer);
    final statusTitleColor = isLoggedIn
        ? cs.onPrimaryContainer
        : (loginUndetermined ? cs.onSurface : cs.onErrorContainer);
    final statusBodyColor = isLoggedIn
        ? cs.onPrimaryContainer
        : (loginUndetermined ? cs.onSurfaceVariant : cs.onErrorContainer);
    final statusTitle = isLoggedIn
        ? '登录状态有效'
        : (loginUndetermined ? '登录状态未能确认' : '已确认未登录');
    final statusDescription = isLoggedIn
        ? (username.isNotEmpty ? '已识别站点账号：$username' : 'E-Hentai 会话检查通过')
        : (loginUndetermined
              ? '网络或站点暂时无法验证登录状态，不代表已退出，请稍后重试或检查代理设置。'
              : '已确认当前未登录 E-Hentai，可重新登录或重新导入 Cookie。');
    final loginRowValue = isLoggedIn
        ? '有效'
        : (loginUndetermined ? '未能确认' : '已确认未登录');
    final loginRowColor = isLoggedIn
        ? cs.primary
        : (loginUndetermined ? cs.onSurfaceVariant : cs.error);

    return WorkspaceSection(
      title: '站点登录与访问',
      children: [
        Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_siteLoading)
                Text(
                  '正在检查 E-Hentai 登录状态与 ExHentai 访问权限…',
                  style: theme.textTheme.bodyMedium?.copyWith(height: 1.45),
                )
              else if (_siteError != null)
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cs.errorContainer,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: cs.error.withAlpha(90)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.error_outline,
                        size: 20,
                        color: cs.onErrorContainer,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          '站点检查失败：$_siteError',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onErrorContainer,
                            height: 1.45,
                          ),
                        ),
                      ),
                    ],
                  ),
                )
              else if (checked != null) ...[
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: statusBg,
                    borderRadius: BorderRadius.circular(12),
                    border: statusBorder,
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(statusIcon, size: 22, color: statusIconColor),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text(
                              statusTitle,
                              style: theme.textTheme.titleSmall?.copyWith(
                                color: statusTitleColor,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            const SizedBox(height: 2),
                            Text(
                              statusDescription,
                              style: theme.textTheme.bodySmall?.copyWith(
                                color: statusBodyColor,
                                height: 1.4,
                              ),
                            ),
                          ],
                        ),
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 12),
                _buildDetailRow(
                  context,
                  label: 'E-Hentai 登录',
                  value: loginRowValue,
                  valueColor: loginRowColor,
                ),
                if (username.isNotEmpty)
                  _buildDetailRow(context, label: '用户名', value: username),
                _buildDetailRow(
                  context,
                  label: 'ExHentai 访问',
                  value: checked.exhentaiOk ? '可用' : '本次检查未证实',
                  valueColor: checked.exhentaiOk
                      ? cs.primary
                      : cs.onSurfaceVariant,
                ),
                _buildDetailRow(
                  context,
                  label: '检查时间',
                  value: _formatInspectTime(checked.checkedAt),
                ),
                if (checked.notes.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Divider(height: 1, color: cs.outlineVariant.withAlpha(110)),
                  const SizedBox(height: 10),
                  Text(
                    '检查说明',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (final note in checked.notes)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        '· ${_redactCookieTokens(note)}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                          height: 1.45,
                        ),
                      ),
                    ),
                ],
              ] else
                Text(
                  '尚未检查登录状态与 ExHentai 访问权限。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.45,
                  ),
                ),
              const SizedBox(height: 12),
              _buildSectionActionButton(
                loading: _siteLoading,
                emphasized: _siteError != null || checked == null,
                onPressed: _runSiteCheck,
                icon: checked != null || _siteError != null
                    ? Icons.refresh
                    : Icons.fact_check_outlined,
                label: _siteLoading
                    ? '检查中…'
                    : (_siteError != null
                          ? '重试检查'
                          : (checked != null ? '重新检查' : '开始检查')),
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildBalanceSection(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final balance = _balance;

    return WorkspaceSection(
      title: '账号余额',
      children: [
        Padding(
          padding: const EdgeInsets.all(14),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              if (_balanceLoading)
                Text(
                  '正在查询 GP / Credits / Hath 余额…',
                  style: theme.textTheme.bodyMedium?.copyWith(height: 1.45),
                )
              else if (_balanceError != null)
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: cs.errorContainer,
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: cs.error.withAlpha(90)),
                  ),
                  child: Row(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Icon(
                        Icons.error_outline,
                        size: 20,
                        color: cs.onErrorContainer,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          '余额查询失败：$_balanceError',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: cs.onErrorContainer,
                            height: 1.45,
                          ),
                        ),
                      ),
                    ],
                  ),
                )
              else if (balance != null) ...[
                Wrap(
                  spacing: 10,
                  runSpacing: 10,
                  children: [
                    _EhBalanceTile(
                      label: 'GP',
                      value: balance.gp ?? '未获取',
                      icon: Icons.bolt_outlined,
                    ),
                    _EhBalanceTile(
                      label: 'Credits',
                      value: balance.credits ?? '未获取',
                      icon: Icons.monetization_on_outlined,
                    ),
                    _EhBalanceTile(
                      label: 'Hath',
                      value: balance.hath ?? '未获取',
                      icon: Icons.stars_outlined,
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                _buildDetailRow(
                  context,
                  label: '获取状态',
                  value: balance.complete ? '完整获取' : '部分获取',
                  valueColor: balance.complete
                      ? cs.primary
                      : cs.onSurfaceVariant,
                ),
                _buildDetailRow(
                  context,
                  label: '查询时间',
                  value: _formatInspectTime(balance.checkedAt),
                ),
                if (balance.notes.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Divider(height: 1, color: cs.outlineVariant.withAlpha(110)),
                  const SizedBox(height: 10),
                  Text(
                    '备注',
                    style: theme.textTheme.labelMedium?.copyWith(
                      color: cs.onSurfaceVariant,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  const SizedBox(height: 6),
                  for (final note in balance.notes)
                    Padding(
                      padding: const EdgeInsets.only(bottom: 4),
                      child: Text(
                        '· ${_redactCookieTokens(note)}',
                        style: theme.textTheme.bodySmall?.copyWith(
                          color: cs.onSurfaceVariant,
                          height: 1.45,
                        ),
                      ),
                    ),
                ],
              ] else
                Text(
                  '按需查询当前账号的 GP / Credits / Hath 余额，不会在打开页面时自动请求。',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.45,
                  ),
                ),
              const SizedBox(height: 12),
              _buildSectionActionButton(
                loading: _balanceLoading,
                emphasized: _balanceError != null || balance == null,
                onPressed: _runBalanceCheck,
                icon: balance != null || _balanceError != null
                    ? Icons.refresh
                    : Icons.account_balance_wallet_outlined,
                label: _balanceLoading
                    ? '查询中…'
                    : (_balanceError != null
                          ? '重试查询'
                          : (balance != null ? '重新查询' : '查询余额')),
              ),
            ],
          ),
        ),
      ],
    );
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final isWide = MediaQuery.sizeOf(context).width >= 600;
    final horizontalPadding = isWide ? 24.0 : 16.0;

    return Theme(
      data: theme.copyWith(materialTapTargetSize: MaterialTapTargetSize.padded),
      child: WorkspacePage(
        title: '账号检查',
        actions: const [],
        body: Stack(
          children: [
            ListView(
              padding: EdgeInsets.fromLTRB(
                horizontalPadding,
                16,
                horizontalPadding,
                24,
              ),
              children: [
                Card(
                  margin: EdgeInsets.zero,
                  elevation: 0,
                  color: cs.surfaceContainerLow,
                  shape: RoundedRectangleBorder(
                    borderRadius: BorderRadius.circular(14),
                    side: BorderSide(color: cs.outlineVariant.withAlpha(110)),
                  ),
                  child: Padding(
                    padding: const EdgeInsets.all(14),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Icon(
                          Icons.shield_outlined,
                          size: 20,
                          color: cs.primary,
                        ),
                        const SizedBox(width: 10),
                        Expanded(
                          child: Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text(
                                '账号：${widget.accountLabel}',
                                style: theme.textTheme.titleSmall?.copyWith(
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                              const SizedBox(height: 4),
                              Text(
                                '仅展示站点可达性与余额结果，不会显示 Cookie 等敏感登录凭据。',
                                style: theme.textTheme.bodySmall?.copyWith(
                                  color: cs.onSurfaceVariant,
                                  height: 1.4,
                                ),
                              ),
                            ],
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
                const SizedBox(height: 16),
                _buildSiteSection(context),
                const SizedBox(height: 16),
                _buildBalanceSection(context),
              ],
            ),
            if (_anyLoading)
              const Positioned(
                top: 0,
                left: 0,
                right: 0,
                child: LinearProgressIndicator(
                  minHeight: 2,
                  semanticsLabel: '检查中',
                ),
              ),
          ],
        ),
      ),
    );
  }
}

String _redactCookieTokens(String text) {
  return text.replaceAllMapped(
    RegExp(
      r'(ipb_member_id|ipb_pass_hash|igneous)\s*[:=]\s*[^;\s,\r\n"]+',
      caseSensitive: false,
    ),
    (m) => '${m.group(1)}=***',
  );
}

String _safeEhErrorText(Object error) => _redactCookieTokens(_errorText(error));

String _formatInspectTime(DateTime time) {
  final h = time.hour.toString().padLeft(2, '0');
  final m = time.minute.toString().padLeft(2, '0');
  final s = time.second.toString().padLeft(2, '0');
  return '$h:$m:$s';
}

EhCookie? _parseClipboardEhCookie(String raw) {
  final text = raw.trim();
  if (text.isEmpty) return null;

  try {
    final direct = EhCookie.parse(text);
    if (direct != null &&
        direct.ipbMemberId.trim().isNotEmpty &&
        (direct.ipbPassHash ?? '').trim().isNotEmpty) {
      return direct;
    }
  } catch (_) {}

  String? memberId;
  String? passHash;
  String? igneous;

  void accept(String rawKey, String rawVal) {
    final key = rawKey.trim().toLowerCase();
    var val = rawVal.trim();
    if (val.length >= 2 &&
        ((val.startsWith('"') && val.endsWith('"')) ||
            (val.startsWith("'") && val.endsWith("'")))) {
      val = val.substring(1, val.length - 1).trim();
    }
    if (val.isEmpty) return;
    switch (key) {
      case 'ipb_member_id':
        memberId ??= val;
      case 'ipb_pass_hash':
        passHash ??= val;
      case 'igneous':
        if (igneous == null || (igneous == 'mystery' && val != 'mystery')) {
          igneous = val;
        }
    }
  }

  if (text.startsWith('{') || text.startsWith('[')) {
    try {
      final decoded = jsonDecode(text);
      if (decoded is Map) {
        for (final entry in decoded.entries) {
          if (entry.value != null) {
            accept('${entry.key}', '${entry.value}');
          }
        }
      } else if (decoded is List) {
        for (final item in decoded) {
          if (item is Map) {
            final name = item['name'] ?? item['key'];
            final value = item['value'];
            if (name != null && value != null) {
              accept('$name', '$value');
            }
          }
        }
      }
    } catch (_) {
      // Fallback to plain-text parsing below.
    }
  }

  if (memberId == null || passHash == null || igneous == null) {
    for (final line in text.split(RegExp(r'\r?\n'))) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      if (trimmed.contains('\t')) {
        final cols = trimmed.split('\t');
        if (cols.length >= 7) {
          accept(cols[5], cols[6]);
        } else if (cols.length >= 2) {
          accept(cols[0], cols[1]);
        }
      }
    }
  }

  if (memberId == null || passHash == null || igneous == null) {
    final cleaned = text.replaceFirst(
      RegExp(r'^\s*cookie\s*:\s*', caseSensitive: false),
      '',
    );
    for (final segment in cleaned.split(RegExp(r'[;\r\n,]+'))) {
      final part = segment.trim();
      if (part.isEmpty) continue;
      final eqIdx = part.indexOf('=');
      final colonIdx = part.indexOf(':');
      final sepIdx = eqIdx > 0 ? eqIdx : (colonIdx > 0 ? colonIdx : -1);
      if (sepIdx <= 0) continue;
      accept(part.substring(0, sepIdx), part.substring(sepIdx + 1));
    }
  }

  final id = memberId;
  final hash = passHash;
  if (id == null || id.isEmpty || hash == null || hash.isEmpty) {
    return null;
  }
  return EhCookie(ipbMemberId: id, ipbPassHash: hash, igneous: igneous);
}

enum _AccountProxyDialogResult { saved, cleared }

class _AccountProxyInfo {
  const _AccountProxyInfo({required this.summary, required this.hasSecret});

  final String summary;
  final bool hasSecret;

  static final _schemePattern = RegExp(r'^([A-Za-z][A-Za-z0-9+.-]*)://');
  static final _suffixPattern = RegExp(r'[/?#]');
  static final _unsafeHostPortPattern = RegExp(r'[\s@]');
  static final _safeHostPattern = RegExp(r'^[A-Za-z0-9._:-]+$');

  static _AccountProxyInfo? parse(String? raw) {
    if (raw == null) return null;
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return null;
    if (trimmed.contains('\n') || trimmed.contains('\r')) {
      return const _AccountProxyInfo(summary: '已设置', hasSecret: true);
    }

    final schemeMatch = _schemePattern.firstMatch(trimmed);
    final scheme = schemeMatch?.group(1)?.toLowerCase();
    final rest = schemeMatch != null
        ? trimmed.substring(schemeMatch.end)
        : trimmed;

    final suffixIdx = rest.indexOf(_suffixPattern);
    final authority = suffixIdx == -1 ? rest : rest.substring(0, suffixIdx);
    final suffix = suffixIdx == -1 ? '' : rest.substring(suffixIdx);
    final hasSensitiveSuffix = suffix.isNotEmpty && suffix != '/';

    final atIdx = authority.lastIndexOf('@');
    final hasAuth = atIdx != -1;
    final hostPort = hasAuth ? authority.substring(atIdx + 1) : authority;
    final fallbackSummary = hasAuth ? '已设置（含认证）' : '已设置';

    if (hostPort.isEmpty || _unsafeHostPortPattern.hasMatch(hostPort)) {
      return _AccountProxyInfo(summary: fallbackSummary, hasSecret: true);
    }

    final uri = Uri.tryParse('http://$hostPort');
    if (uri == null ||
        !uri.hasAuthority ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty ||
        uri.hasQuery ||
        uri.hasFragment ||
        uri.path.isNotEmpty ||
        !_safeHostPattern.hasMatch(uri.host)) {
      return _AccountProxyInfo(summary: fallbackSummary, hasSecret: true);
    }

    if (scheme == null && !uri.hasPort) {
      return _AccountProxyInfo(summary: fallbackSummary, hasSecret: true);
    }

    final hostText = uri.host.contains(':') ? '[${uri.host}]' : uri.host;
    final portText = uri.hasPort ? ':${uri.port}' : '';
    final schemePrefix = scheme != null ? '$scheme://' : '';
    final endpoint = '$schemePrefix$hostText$portText';
    final hasSecret = hasAuth || hasSensitiveSuffix;
    return _AccountProxyInfo(
      summary: hasAuth ? '$endpoint（含认证）' : endpoint,
      hasSecret: hasSecret,
    );
  }
}

class _AccountProxyDialog extends StatefulWidget {
  const _AccountProxyDialog({
    required this.accountLabel,
    required this.currentSummary,
    required this.initialHasSecret,
    required this.initialValue,
    required this.onSubmit,
  });

  final String accountLabel;
  final String? currentSummary;
  final bool initialHasSecret;
  final String initialValue;
  final Future<void> Function(String? proxy) onSubmit;

  @override
  State<_AccountProxyDialog> createState() => _AccountProxyDialogState();
}

class _AccountProxyDialogState extends State<_AccountProxyDialog> {
  late final TextEditingController _ctrl;
  bool _saving = false;
  String? _error;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialValue);
    if (widget.initialValue.isNotEmpty) {
      _ctrl.selection = TextSelection(
        baseOffset: 0,
        extentOffset: widget.initialValue.length,
      );
    }
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  Future<void> _submit(String? value) async {
    if (_saving) return;
    setState(() {
      _saving = true;
      _error = null;
    });
    try {
      await widget.onSubmit(value);
      if (!mounted) return;
      Navigator.of(context).pop(
        value == null
            ? _AccountProxyDialogResult.cleared
            : _AccountProxyDialogResult.saved,
      );
    } catch (e, stackTrace) {
      Diagnostics.handled(
        'accounts',
        '保存账号代理配置',
        e,
        stackTrace,
        sensitive: true,
      );
      if (!mounted) return;
      setState(() {
        _saving = false;
        _error = _errorText(e);
      });
    }
  }

  Future<void> _save() {
    final trimmed = _ctrl.text.trim();
    return _submit(trimmed.isEmpty ? null : trimmed);
  }

  Future<void> _clear() => _submit(null);

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    return Theme(
      data: theme.copyWith(materialTapTargetSize: MaterialTapTargetSize.padded),
      child: AlertDialog(
        title: const Text('独立代理'),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 400),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(
                  widget.currentSummary == null
                      ? '为「${widget.accountLabel}」设置独立代理；留空将跟随全局代理。'
                      : '账号「${widget.accountLabel}」当前独立代理：${widget.currentSummary}',
                  style: theme.textTheme.bodySmall?.copyWith(
                    color: cs.onSurfaceVariant,
                    height: 1.45,
                  ),
                ),
                if (widget.initialHasSecret) ...[
                  const SizedBox(height: 6),
                  Text(
                    '原代理包含认证或敏感参数，已隐藏原文。输入新地址保存可覆盖，留空保存或点「清除」将移除独立代理。',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                      height: 1.45,
                    ),
                  ),
                ],
                const SizedBox(height: 12),
                TextField(
                  controller: _ctrl,
                  autofocus: true,
                  enabled: !_saving,
                  autocorrect: false,
                  enableSuggestions: false,
                  keyboardType: TextInputType.url,
                  onChanged: (_) {
                    if (_error != null) {
                      setState(() => _error = null);
                    }
                  },
                  onSubmitted: (_) => _save(),
                  decoration: const InputDecoration(
                    isDense: true,
                    border: OutlineInputBorder(),
                    labelText: '代理地址',
                    hintText: 'http://127.0.0.1:7890 或 socks5://127.0.0.1:1080',
                  ),
                ),
                const SizedBox(height: 8),
                Padding(
                  padding: const EdgeInsets.symmetric(horizontal: 12),
                  child: Text(
                    '留空保存或点「清除」可取消独立代理',
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: theme.textTheme.bodySmall
                        ?.copyWith(color: cs.onSurfaceVariant)
                        .merge(theme.inputDecorationTheme.helperStyle),
                  ),
                ),
                if (_error != null) ...[
                  const SizedBox(height: 10),
                  Text(
                    _error!,
                    style: TextStyle(color: cs.error, height: 1.35),
                  ),
                ],
              ],
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: _saving ? null : _clear,
            child: const Text('清除'),
          ),
          TextButton(
            onPressed: _saving ? null : () => Navigator.of(context).pop(),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: _saving ? null : _save,
            child: Text(_saving ? '处理中…' : '保存'),
          ),
        ],
      ),
    );
  }
}
