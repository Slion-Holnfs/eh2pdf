/// 账号管理:Cookie 三字段(ipb_member_id / ipb_pass_hash / igneous)、
/// 剪切板自动导入、浏览器登录(Android 应用内 WebView;桌面读取浏览器
/// Cookie)、空白名称默认值、登录校验与 EX 权限探测。
library;


import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../workers/coordinator_host.dart';
import 'confirm_dialog.dart';
import 'adaptive.dart';
import 'login_sheet.dart';
import 'workspace_page.dart';

class AccountsPage extends StatefulWidget {
  const AccountsPage({super.key, this.checkAccount, this.initialAccounts});

  /// 测试可注入校验实现；正常运行时使用 [AccountChecker]。
  final Future<AccountCheckResult> Function(Account account)? checkAccount;

  /// 测试用账号快照；传入后不访问配置或网络余额接口。
  final List<Account>? initialAccounts;

  @override
  State<AccountsPage> createState() => _AccountsPageState();
}

class _AccountsPageState extends State<AccountsPage> {
  List<Account> _accounts = const [];

  /// 各账号余额(按账号 id;取数成功前为 null)。
  final Map<String, AccountBalance> _balances = {};
  final Map<String, String> _balanceErrors = {};
  final Set<String> _balanceLoading = {};

  @override
  void initState() {
    super.initState();
    _load();
    _refreshBalances();
  }

  void _load() => setState(
    () => _accounts = widget.initialAccounts ?? Config.load().accounts,
  );

  Future<void> _save(List<Account> accounts) async {
    final cfg = Config.load();
    await Config(
      accounts: accounts,
      aahKeys: cfg.aahKeys,
      settings: cfg.settings,
    ).save();
    CoordinatorHost.instance.reloadConfig();
    _load();
    _refreshBalances();
  }

  /// 逐账号拉取余额(GP/Credits/Hath,移植 JHenTai:exchange.php?t=gp +
  /// hathperks.php)。
  void _refreshBalances() {
    if (widget.initialAccounts != null) return;
    for (final a in _accounts.where((account) => account.enabled)) {
      _fetchBalance(a);
    }
  }

  Future<void> _fetchBalance(Account a) async {
    if (_balanceLoading.contains(a.id)) return;
    setState(() {
      _balanceLoading.add(a.id);
      _balanceErrors.remove(a.id);
    });
    try {
      final b = await AccountBalanceChecker().check(a);
      if (!mounted) return;
      setState(() => _balances[a.id] = b);
    } catch (e) {
      if (!mounted) return;
      setState(() => _balanceErrors[a.id] = '$e');
    } finally {
      if (mounted) {
        setState(() => _balanceLoading.remove(a.id));
      }
    }
  }

  String _balanceLine(Account a) {
    if (_balanceLoading.contains(a.id)) return '正在查询余额…';
    if (_balanceErrors.containsKey(a.id)) return '余额获取失败';
    final b = _balances[a.id];
    if (b == null) return '余额未获取';
    final parts = [
      'GP: ${b.gp ?? '?'}',
      'Credits: ${b.credits ?? '?'}',
      if (b.hath != null) 'Hath: ${b.hath}',
    ];
    var line = parts.join(' · ');
    if (!b.complete && b.notes.isNotEmpty) {
      line += ' · ${b.notes.join('; ')}';
    }
    return line;
  }

  void _snack(String msg) {
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
    }
  }

  Future<void> _test(Account account) async {
    final checked = await showDialog<AccountCheckResult>(
      context: context,
      builder: (_) => _AccountCheckDialog(
        account: account,
        check: () =>
            widget.checkAccount?.call(account) ??
            AccountChecker().check(account),
      ),
    );
    if (!mounted || checked == null) return;
    if (checked.loggedIn && checked.exhentaiOk != account.exhentaiOk) {
      await _save([
        for (final a in _accounts)
          if (a.id == account.id)
            Account(
              id: a.id,
              name: a.name,
              ipbMemberId: a.ipbMemberId,
              ipbPassHash: a.ipbPassHash,
              igneous: a.igneous,
              rawCookie: a.rawCookie,
              proxy: a.proxy,
              throttleSeconds: a.throttleSeconds,
              enabled: a.enabled,
              exhentaiOk: checked.exhentaiOk,
            )
          else
            a,
      ]);
    }
  }

  /// 添加/编辑账号:三字段 Cookie + 剪切板/浏览器导入 + 默认名称。
  Future<void> _edit([Account? existing]) async {
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final idCtrl = TextEditingController(text: existing?.ipbMemberId ?? '');
    final hashCtrl = TextEditingController(text: existing?.ipbPassHash ?? '');
    final igneousCtrl = TextEditingController(text: existing?.igneous ?? '');
    final proxyCtrl = TextEditingController(text: existing?.proxy ?? '');
    var enabled = existing?.enabled ?? true;
    var showSecrets = false;

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(existing == null ? '添加账号' : '编辑账号'),
        // 固定宽度:输入文本长短不影响对话框尺寸(镜像 JHenTai
        // UIConfig 固定 SizedBox 的对话框风格)
        content: SizedBox(
          width: 400,
          child: StatefulBuilder(
            builder: (ctx, setSt) => SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                spacing: 12,
                children: [
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(labelText: '名称（可选）'),
                  ),
                  TextField(
                    controller: idCtrl,
                    obscureText: !showSecrets,
                    decoration: const InputDecoration(
                      labelText: 'ipb_member_id',
                    ),
                  ),
                  TextField(
                    controller: hashCtrl,
                    obscureText: !showSecrets,
                    decoration: const InputDecoration(
                      labelText: 'ipb_pass_hash',
                    ),
                  ),
                  TextField(
                    controller: igneousCtrl,
                    obscureText: !showSecrets,
                    decoration: InputDecoration(
                      labelText: 'igneous（ExHentai，可选）',
                      suffixIcon: IconButton(
                        icon: Icon(
                          showSecrets ? Icons.visibility_off : Icons.visibility,
                        ),
                        tooltip: showSecrets ? '隐藏凭据' : '显示凭据',
                        onPressed: () =>
                            setSt(() => showSecrets = !showSecrets),
                      ),
                    ),
                  ),
                  TextField(
                    controller: proxyCtrl,
                    decoration: const InputDecoration(labelText: '代理（可选）'),
                  ),
                  SwitchListTile(
                    title: const Text('启用'),
                    value: enabled,
                    onChanged: (v) => setSt(() => enabled = v),
                  ),
                  const SizedBox(height: 4),
                  Wrap(
                    spacing: 8,
                    runSpacing: 4,
                    children: [
                      OutlinedButton.icon(
                        icon: const Icon(Icons.content_paste_outlined),
                        label: const Text('从剪切板导入'),
                        onPressed: () => _pasteClipboard(
                          idCtrl,
                          hashCtrl,
                          igneousCtrl,
                          setSt,
                        ),
                      ),
                      OutlinedButton.icon(
                        icon: const Icon(Icons.public_outlined),
                        label: const Text('浏览器登录'),
                        onPressed: () =>
                            _browserLogin(idCtrl, hashCtrl, igneousCtrl, setSt),
                      ),
                    ],
                  ),
                ],
              ),
            ),
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('保存'),
          ),
        ],
      ),
    );
    if (saved != true) return;

    final id = idCtrl.text.trim();
    final hash = hashCtrl.text.trim();
    if (id.isEmpty || hash.isEmpty) {
      _snack('ipb_member_id 与 ipb_pass_hash 为必填(可用剪切板或浏览器导入)');
      return;
    }
    var ign = igneousCtrl.text.trim();
    if (ign.isEmpty || const {'null', 'mystery', 'deleted'}.contains(ign)) {
      ign = '';
    }
    var name = nameCtrl.text.trim();
    if (name.isEmpty) {
      // 空白名称 → 默认名称「账号 N」,自动跳过已占用编号
      var n = _accounts.length + 1;
      while (_accounts.any((a) => a.name == '账号 $n')) {
        n++;
      }
      name = '账号 $n';
    }
    final cookie = EhCookie(
      ipbMemberId: id,
      ipbPassHash: hash,
      igneous: ign.isEmpty ? null : ign,
    );
    final account = Account(
      id: existing?.id ?? '${DateTime.now().millisecondsSinceEpoch}',
      name: name,
      ipbMemberId: cookie.ipbMemberId,
      ipbPassHash: cookie.ipbPassHash,
      igneous: cookie.igneous,
      rawCookie: cookie.toHeader(),
      proxy: proxyCtrl.text.trim().isEmpty ? null : proxyCtrl.text.trim(),
      // 单账号限速不再暴露为添加/编辑选项；保留旧账号已有值，新账号使用
      // 安全默认值。全局节奏统一在设置页控制。
      throttleSeconds: existing?.throttleSeconds ?? 3.0,
      enabled: enabled,
      exhentaiOk: existing?.exhentaiOk,
    );
    await _save([
      for (final a in _accounts)
        if (a.id == account.id) account else a,
      if (!_accounts.any((a) => a.id == account.id)) account,
    ]);
  }

  Future<void> _pasteClipboard(
    TextEditingController idCtrl,
    TextEditingController hashCtrl,
    TextEditingController igneousCtrl,
    StateSetter setSt,
  ) async {
    final text = (await Clipboard.getData('text/plain'))?.text ?? '';
    final c = EhCookie.parse(text);
    if (c == null) {
      _snack('剪切板中没有找到 EH 登录 Cookie');
      return;
    }
    idCtrl.text = c.ipbMemberId;
    if (c.ipbPassHash != null) hashCtrl.text = c.ipbPassHash!;
    if (c.igneous != null) igneousCtrl.text = c.igneous!;
    setSt(() {});
    _snack('已从剪切板导入 Cookie');
  }

  /// 浏览器登录：Android / Linux / Windows 统一进入应用内浏览器登录页，
  /// 需要时可在登录页内显式切换到外部浏览器或导入。
  Future<void> _browserLogin(
    TextEditingController idCtrl,
    TextEditingController hashCtrl,
    TextEditingController igneousCtrl,
    StateSetter setSt,
  ) async {
    final cookie = await Navigator.of(context).push<EhCookie>(
      MaterialPageRoute<EhCookie>(builder: (_) => const LoginSheet()),
    );
    if (cookie == null || !mounted) return;
    idCtrl.text = cookie.ipbMemberId;
    if (cookie.ipbPassHash != null) hashCtrl.text = cookie.ipbPassHash!;
    if (cookie.igneous != null) igneousCtrl.text = cookie.igneous!;
    setSt(() {});
    _snack('已从浏览器导入登录 Cookie');
  }

  @override
  Widget build(BuildContext context) {
    final cs = Theme.of(context).colorScheme;
    final isWide = MediaQuery.sizeOf(context).width >= 600;
    final horizontalPadding = isWide ? 24.0 : 16.0;

    Widget buildCard(Account a) => _AccountCard(
      account: a,
      balance: _balanceLine(a),
      onToggle: (v) => _save([
        for (final x in _accounts)
          if (x.id == a.id)
            Account(
              id: a.id,
              name: a.name,
              ipbMemberId: a.ipbMemberId,
              ipbPassHash: a.ipbPassHash,
              igneous: a.igneous,
              rawCookie: a.rawCookie,
              proxy: a.proxy,
              throttleSeconds: a.throttleSeconds,
              enabled: v,
              exhentaiOk: a.exhentaiOk,
            )
          else
            x,
      ]),
      onRefreshBalance: () => _fetchBalance(a),
      onVerify: () => _test(a),
      onEdit: () => _edit(a),
      onDelete: () async {
        final ok = await showEhConfirm(
          context,
          title: '删除账号 ${a.name}？',
          content: '该账号将不再用于下载。',
          okText: '删除',
          danger: true,
        );
        if (ok) {
          await _save(_accounts.where((x) => x.id != a.id).toList());
        }
      },
    );

    return WorkspacePage(
      title: '账号管理',
      actions: [
        IconButton(
          tooltip: '刷新全部余额',
          icon: const Icon(Icons.refresh),
          onPressed: _accounts.isEmpty ? null : _refreshBalances,
        ),
        if (_accounts.isNotEmpty && isWide)
          Padding(
            padding: const EdgeInsets.only(right: 12),
            child: FilledButton.tonalIcon(
              onPressed: () => _edit(),
              icon: const Icon(Icons.person_add_alt_1_rounded, size: 18),
              label: const Text('添加账号'),
            ),
          )
        else if (_accounts.isNotEmpty)
          IconButton(
            tooltip: '添加账号',
            icon: const Icon(Icons.person_add_alt_1_rounded),
            onPressed: () => _edit(),
          ),
      ],
      body: _accounts.isEmpty
          ? LayoutBuilder(
              builder: (context, constraints) => SingleChildScrollView(
                padding: EdgeInsets.symmetric(
                  horizontal: horizontalPadding,
                  vertical: 16,
                ),
                child: ConstrainedBox(
                  constraints: BoxConstraints(
                    minHeight:
                        constraints.hasBoundedHeight &&
                            constraints.maxHeight > 32
                        ? constraints.maxHeight - 32
                        : 0.0,
                  ),
                  child: Center(
                    child: AppEmptyState(
                      icon: Icons.person_add_alt_1_rounded,
                      title: '暂无账号',
                      message: '导入 Cookie 或手动填写。账号仅保存在本机。',
                      action: FilledButton.icon(
                        onPressed: () => _edit(),
                        icon: const Icon(Icons.add_rounded),
                        label: const Text('添加账号'),
                      ),
                    ),
                  ),
                ),
              ),
            )
          : ListView(
              keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
              padding: EdgeInsets.fromLTRB(
                horizontalPadding,
                16,
                horizontalPadding,
                24,
              ),
              children: [
                WorkspaceSection(
                  title: 'E-Hentai',
                  children: [
                    for (var i = 0; i < _accounts.length; i++) ...[
                      if (i > 0)
                        Divider(
                          height: 1,
                          indent: 12,
                          endIndent: 12,
                          color: cs.outlineVariant.withAlpha(140),
                        ),
                      buildCard(_accounts[i]),
                    ],
                  ],
                ),
              ],
            ),
    );
  }
}

/// 单一路由承载加载、成功和失败三种状态，避免连续 push/pop 弹窗时的
/// Navigator 竞态；每个状态都提供明确的关闭入口。
class _AccountCheckDialog extends StatefulWidget {
  const _AccountCheckDialog({required this.account, required this.check});

  final Account account;
  final Future<AccountCheckResult> Function() check;

  @override
  State<_AccountCheckDialog> createState() => _AccountCheckDialogState();
}

class _AccountCheckDialogState extends State<_AccountCheckDialog> {
  late final Future<AccountCheckResult> _future;

  @override
  void initState() {
    super.initState();
    // 让 FutureBuilder 先订阅错误通道；同步失败也不会成为未处理异常。
    _future = Future<void>.delayed(Duration.zero).then((_) => widget.check());
  }

  @override
  Widget build(BuildContext context) => FutureBuilder<AccountCheckResult>(
    future: _future,
    builder: (context, snapshot) {
      if (snapshot.connectionState != ConnectionState.done) {
        return AlertDialog(
          title: Text('${widget.account.name} 账号校验'),
          content: const Row(
            children: [
              CircularProgressIndicator(),
              SizedBox(width: 16),
              Expanded(child: Text('正在校验账号…')),
            ],
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('隐藏'),
            ),
          ],
        );
      }
      if (snapshot.hasError) {
        return AlertDialog(
          icon: const Icon(Icons.error_outline_rounded),
          title: const Text('账号校验失败'),
          content: SelectableText('${snapshot.error}'),
          actions: [
            FilledButton(
              onPressed: () => Navigator.of(context).pop(),
              child: const Text('关闭'),
            ),
          ],
        );
      }
      final checked = snapshot.requireData;
      return AlertDialog(
        title: Text('${widget.account.name} 校验结果'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '登录状态：${checked.loggedIn ? '有效' : '无效'}'
              '${checked.username != null ? '(${checked.username})' : ''}',
            ),
            const SizedBox(height: 8),
            Text('ExHentai：${checked.exhentaiOk ? '可用' : '不可用'}'),
            for (final note in checked.notes)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '· $note',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
          ],
        ),
        actions: [
          FilledButton(
            onPressed: () => Navigator.of(context).pop(checked),
            child: const Text('关闭'),
          ),
        ],
      );
    },
  );
}

/// 单个账号卡片:头像 + 名称/状态徽章/余额 + 启用开关 + 更多操作。
class _AccountCard extends StatelessWidget {
  const _AccountCard({
    required this.account,
    required this.balance,
    required this.onToggle,
    required this.onRefreshBalance,
    required this.onVerify,
    required this.onEdit,
    required this.onDelete,
  });

  final Account account;
  final String balance;
  final ValueChanged<bool> onToggle;
  final VoidCallback onRefreshBalance;
  final VoidCallback onVerify;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final cs = theme.colorScheme;
    final a = account;
    final trimmedName = a.name.trim();
    final initial = trimmedName.isEmpty
        ? '?'
        : trimmedName.characters.first.toUpperCase();

    return Padding(
      padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              CircleAvatar(
                radius: 18,
                backgroundColor: a.enabled
                    ? cs.primaryContainer
                    : cs.surfaceContainerHighest,
                foregroundColor: a.enabled
                    ? cs.onPrimaryContainer
                    : cs.onSurfaceVariant,
                child: Text(
                  initial,
                  style: theme.textTheme.titleSmall?.copyWith(
                    color: a.enabled
                        ? cs.onPrimaryContainer
                        : cs.onSurfaceVariant,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              const SizedBox(width: 12),
              Expanded(
                child: Text(
                  a.name,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: theme.textTheme.titleMedium?.copyWith(
                    fontWeight: FontWeight.w600,
                    color: a.enabled ? cs.onSurface : cs.onSurfaceVariant,
                  ),
                ),
              ),
              const SizedBox(width: 4),
              Tooltip(
                message: a.enabled ? '停用账号' : '启用账号',
                child: Switch(value: a.enabled, onChanged: onToggle),
              ),
              PopupMenuButton<String>(
                tooltip: '更多操作',
                onSelected: (v) => switch (v) {
                  'refresh' => onRefreshBalance(),
                  'verify' => onVerify(),
                  'edit' => onEdit(),
                  _ => onDelete(),
                },
                itemBuilder: (_) => [
                  const PopupMenuItem<String>(
                    value: 'refresh',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.refresh),
                      title: Text('刷新余额'),
                    ),
                  ),
                  const PopupMenuItem<String>(
                    value: 'verify',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.fact_check_outlined),
                      title: Text('校验'),
                    ),
                  ),
                  const PopupMenuItem<String>(
                    value: 'edit',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.edit_outlined),
                      title: Text('编辑'),
                    ),
                  ),
                  PopupMenuItem<String>(
                    value: 'delete',
                    child: ListTile(
                      dense: true,
                      contentPadding: EdgeInsets.zero,
                      leading: Icon(Icons.delete_outline, color: cs.error),
                      title: Text('删除', style: TextStyle(color: cs.error)),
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
              _AccountBadge(
                label: a.enabled ? '已启用' : '未启用',
                backgroundColor: cs.surface,
                foregroundColor: a.enabled ? cs.onSurface : cs.onSurfaceVariant,
                borderColor: cs.outlineVariant,
              ),
              if (a.exhentaiOk == true)
                _AccountBadge(
                  label: 'EX ✓',
                  icon: Icons.verified_user_outlined,
                  backgroundColor: cs.secondaryContainer,
                  foregroundColor: cs.onSecondaryContainer,
                ),
              if (a.exhentaiOk == false)
                _AccountBadge(
                  label: 'EX ✗',
                  icon: Icons.error_outline,
                  backgroundColor: cs.errorContainer,
                  foregroundColor: cs.onErrorContainer,
                ),
              if (a.igneous != null)
                _AccountBadge(
                  label: '含 igneous',
                  backgroundColor: cs.surface,
                  foregroundColor: cs.onSurfaceVariant,
                  borderColor: cs.outlineVariant,
                ),
              if (a.proxy != null)
                _AccountBadge(
                  label: '代理',
                  backgroundColor: cs.surface,
                  foregroundColor: cs.onSurfaceVariant,
                  borderColor: cs.outlineVariant,
                ),
            ],
          ),
          if (balance.isNotEmpty) ...[
            const SizedBox(height: 8),
            Text(
              balance,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: theme.textTheme.bodySmall?.copyWith(
                color: cs.onSurfaceVariant,
                height: 1.4,
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class _AccountBadge extends StatelessWidget {
  const _AccountBadge({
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
