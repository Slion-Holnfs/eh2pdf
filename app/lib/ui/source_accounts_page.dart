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

  VeneraCapabilities? _capabilities;
  bool _loadingCaps = true;
  String? _capsError;
  int _capsEpoch = 0;

  bool _mutating = false;
  bool _navigating = false;

  bool get _busy => _mutating || _navigating;

  bool get _isGuestActive =>
      _activeSource.profileId == VeneraLibrary.guestProfileId;

  bool get _canFormLogin =>
      _capabilities != null &&
      (_capabilities!.formLogin ||
          (_capabilities!.login && !_capabilities!.webLogin));

  bool get _canWebLogin => _capabilities != null && _capabilities!.webLogin;

  bool get _supportsAnyLogin => _canFormLogin || _canWebLogin;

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
    if (rebuild) {
      if (!mounted) return;
      setState(() {
        _accounts = accounts;
        _activeSource = active;
        _signedInMap = signedIn;
      });
    } else {
      _accounts = accounts;
      _activeSource = active;
      _signedInMap = signedIn;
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
    final cs = Theme.of(context).colorScheme;
    final result = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: Text(title),
        content: ConstrainedBox(
          constraints: const BoxConstraints(maxWidth: 380),
          child: Text(
            message,
            style: Theme.of(dialogContext).textTheme.bodyMedium
                ?.copyWith(height: 1.45),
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
    } catch (e) {
      if (!mounted) return;
      _syncAccounts();
      _showSnack(_errorText(e), isError: true);
    } finally {
      if (mounted) {
        setState(() => _mutating = false);
      }
    }
  }

  Future<void> _openLoginPage(
    VeneraAccount account, {
    required bool web,
  }) async {
    if (_busy || !account.enabled) return;
    final target = widget.source.withProfile(account.id);
    if (target.profileId == VeneraLibrary.guestProfileId) return;
    final name = _displayName(account);

    setState(() => _navigating = true);
    try {
      final loggedIn = await Navigator.of(context).push<bool>(
        MaterialPageRoute<bool>(
          builder: (_) => web
              ? _WebLoginDialog(source: target, accountLabel: name)
              : _LoginDialog(source: target, accountLabel: name),
        ),
      );
      if (!mounted) return;
      _syncAccounts();
      if (loggedIn == true) {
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
      _syncAccounts();
      _showSnack('「$name」已退出登录');
    } catch (e) {
      if (!mounted) return;
      _syncAccounts();
      _showSnack(_errorText(e), isError: true);
    } finally {
      if (mounted) {
        setState(() => _mutating = false);
      }
    }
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
                  ? '当前没有已启用的账号，访客不提供登录。可新建账号或在下方重新启用。'
                  : '暂无可用账号，访客不提供登录。新建账号后会自动切换。',
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSecondaryContainer,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 12),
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
              onPressed: _loadingCaps ? null : _loadCapabilities,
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
    final horizontalPadding = isWide ? 24.0 : 16.0;
    final showNoLoginHint =
        !_loadingCaps &&
        _capsError == null &&
        _capabilities != null &&
        !_supportsAnyLogin;
    final currentIndex = _accounts.indexWhere(
      (a) => a.enabled && _activeSource.profileId == a.id,
    );

    return WorkspacePage(
      title: '账号管理',
      actions: [
        IconButton(
          onPressed: _loadingCaps || _busy ? null : _refreshAll,
          tooltip: '刷新',
          icon: const Icon(Icons.refresh, size: 20),
        ),
        if (isWide)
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
              WorkspaceSection(
                title: widget.source.name,
                children: _accounts.isEmpty
                    ? [_buildEmptyState(context)]
                    : [
                        for (var i = 0; i < _accounts.length; i++) ...[
                          if (i > 0)
                            (i == currentIndex || i - 1 == currentIndex)
                                ? const SizedBox(height: 6)
                                : Divider(
                                    height: 1,
                                    indent: 12,
                                    endIndent: 12,
                                    color: cs.outlineVariant.withAlpha(140),
                                  ),
                          _AccountCard(
                            account: _accounts[i],
                            displayName: _displayName(_accounts[i]),
                            isCurrent: i == currentIndex,
                            signedIn: _signedInMap[_accounts[i].id] ?? false,
                            loadingCaps: _loadingCaps && _capabilities == null,
                            canFormLogin: _canFormLogin,
                            canWebLogin: _canWebLogin,
                            busy: _busy,
                            onSelect: () => _selectAccount(_accounts[i]),
                            onToggleEnabled: (enabled) =>
                                _toggleAccountEnabled(_accounts[i], enabled),
                            onFormLogin: () =>
                                _openLoginPage(_accounts[i], web: false),
                            onWebLogin: () =>
                                _openLoginPage(_accounts[i], web: true),
                            onLogout: () => _confirmLogout(_accounts[i]),
                            onRename: () => _openRenameDialog(_accounts[i]),
                            onRemove: () => _confirmRemove(_accounts[i]),
                          ),
                        ],
                      ],
              ),
            ],
          ),
          if (_loadingCaps || _mutating)
            const Positioned(
              top: 0,
              left: 0,
              right: 0,
              child: LinearProgressIndicator(minHeight: 2),
            ),
        ],
      ),
    );
  }
}

class _AccountCard extends StatelessWidget {
  const _AccountCard({
    required this.account,
    required this.displayName,
    required this.isCurrent,
    required this.signedIn,
    required this.loadingCaps,
    required this.canFormLogin,
    required this.canWebLogin,
    required this.busy,
    required this.onSelect,
    required this.onToggleEnabled,
    required this.onFormLogin,
    required this.onWebLogin,
    required this.onLogout,
    required this.onRename,
    required this.onRemove,
  });

  final VeneraAccount account;
  final String displayName;
  final bool isCurrent;
  final bool signedIn;
  final bool loadingCaps;
  final bool canFormLogin;
  final bool canWebLogin;
  final bool busy;
  final VoidCallback onSelect;
  final ValueChanged<bool> onToggleEnabled;
  final VoidCallback onFormLogin;
  final VoidCallback onWebLogin;
  final VoidCallback onLogout;
  final VoidCallback onRename;
  final VoidCallback onRemove;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final bothLoginModes = canFormLogin && canWebLogin;
    final trimmedName = displayName.trim();
    final initial = trimmedName.isEmpty
        ? '?'
        : trimmedName.characters.first.toUpperCase();

    return Container(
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
              CircleAvatar(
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
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  displayName,
                  maxLines: 2,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: account.enabled ? cs.onSurface : cs.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Tooltip(
                message: account.enabled ? '停用账号' : '启用账号',
                child: Switch(
                  value: account.enabled,
                  onChanged: busy ? null : onToggleEnabled,
                ),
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
              _StatusBadge(
                label: account.enabled ? '已启用' : '已停用',
                backgroundColor: cs.surface,
                foregroundColor: account.enabled
                    ? cs.onSurface
                    : cs.onSurfaceVariant,
                borderColor: cs.outlineVariant,
              ),
              _StatusBadge(
                label: signedIn ? '已登录' : '未登录',
                icon: signedIn ? Icons.verified_user_outlined : null,
                backgroundColor: signedIn ? cs.secondaryContainer : cs.surface,
                foregroundColor: signedIn
                    ? cs.onSecondaryContainer
                    : cs.onSurfaceVariant,
                borderColor: signedIn ? null : cs.outlineVariant,
              ),
            ],
          ),
          const SizedBox(height: 12),
          Divider(height: 1, color: cs.outlineVariant.withAlpha(110)),
          const SizedBox(height: 10),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            crossAxisAlignment: WrapCrossAlignment.center,
            children: [
              if (account.enabled && !isCurrent)
                FilledButton.tonalIcon(
                  onPressed: busy ? null : onSelect,
                  icon: const Icon(Icons.check_circle_outline, size: 17),
                  label: const Text('设为当前'),
                ),
              if (account.enabled && canFormLogin)
                OutlinedButton.icon(
                  onPressed: busy ? null : onFormLogin,
                  icon: const Icon(Icons.login, size: 17),
                  label: Text(
                    bothLoginModes
                        ? (signedIn ? '重新登录' : '账号登录')
                        : (signedIn ? '重新登录' : '登录'),
                  ),
                ),
              if (account.enabled && canWebLogin)
                OutlinedButton.icon(
                  onPressed: busy ? null : onWebLogin,
                  icon: const Icon(Icons.public, size: 17),
                  label: Text(
                    bothLoginModes
                        ? (signedIn ? '网页重登' : '网页登录')
                        : (signedIn ? '重新登录' : '网页登录'),
                  ),
                ),
              if (account.enabled &&
                  loadingCaps &&
                  !canFormLogin &&
                  !canWebLogin)
                Padding(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 4,
                    vertical: 6,
                  ),
                  child: Text(
                    '正在读取登录方式...',
                    style: theme.textTheme.bodySmall?.copyWith(
                      color: cs.onSurfaceVariant,
                    ),
                  ),
                ),
              if (signedIn)
                TextButton.icon(
                  onPressed: busy ? null : onLogout,
                  icon: const Icon(Icons.logout, size: 17),
                  label: const Text('退出登录'),
                ),
              TextButton.icon(
                onPressed: busy ? null : onRename,
                icon: const Icon(Icons.edit_outlined, size: 17),
                label: const Text('改名'),
              ),
              TextButton.icon(
                style: TextButton.styleFrom(foregroundColor: cs.error),
                onPressed: busy ? null : onRemove,
                icon: const Icon(Icons.delete_outline, size: 17),
                label: const Text('删除'),
              ),
            ],
          ),
        ],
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
        borderRadius: BorderRadius.circular(999),
        border: borderColor != null ? Border.all(color: borderColor!) : null,
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          if (icon != null) ...[
            Icon(icon, size: 13, color: foregroundColor),
            const SizedBox(width: 4),
          ],
          Text(
            label,
            style: theme.textTheme.labelSmall?.copyWith(
              color: foregroundColor,
              fontWeight: FontWeight.w500,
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
    final cs = Theme.of(context).colorScheme;
    return AlertDialog(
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
                Text(_error!, style: TextStyle(color: cs.error, height: 1.35)),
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
          child: Text(_saving ? '处理中...' : widget.confirmLabel),
        ),
      ],
    );
  }
}
