/// 账号管理:Cookie 三字段(ipb_member_id / ipb_pass_hash / igneous)、
/// 剪切板自动导入、浏览器登录(Android 应用内 WebView;桌面读取浏览器
/// Cookie)、空白名称默认值、登录校验与 EX 权限探测。
library;

import 'dart:io';

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../workers/coordinator_host.dart';
import 'browser_import_sheet.dart';
import 'confirm_dialog.dart';
import 'login_sheet.dart';

class AccountsPage extends StatefulWidget {
  const AccountsPage({super.key});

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

  void _load() => setState(() => _accounts = Config.load().accounts);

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
    for (final a in _accounts) {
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
    if (_balanceLoading.contains(a.id)) return '余额查询中…';
    if (_balanceErrors.containsKey(a.id)) return '余额:获取失败(点右侧刷新重试)';
    final b = _balances[a.id];
    if (b == null) return '余额:未获取(点右侧刷新)';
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
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(
          children: [
            CircularProgressIndicator(),
            SizedBox(width: 16),
            Text('校验中...'),
          ],
        ),
      ),
    );
    final result = await AccountChecker().check(account);
    if (!mounted) return;
    Navigator.of(context).pop();
    await showDialog<void>(
      context: context,
      builder: (_) => AlertDialog(
        title: Text('${account.name} 校验结果'),
        content: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '登录态: ${result.loggedIn ? '有效' : '无效'}'
              '${result.username != null ? '(${result.username})' : ''}',
            ),
            const SizedBox(height: 8),
            Text('exhentai 权限: ${result.exhentaiOk ? '可用' : '不可用'}'),
            for (final n in result.notes)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text(
                  '· $n',
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(context).pop(),
            child: const Text('关闭'),
          ),
        ],
      ),
    );
    if (result.loggedIn && result.exhentaiOk != account.exhentaiOk) {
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
              exhentaiOk: result.exhentaiOk,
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
    final throttleCtrl = TextEditingController(
      text: '${existing?.throttleSeconds ?? 3.0}',
    );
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
                children: [
                  TextField(
                    controller: nameCtrl,
                    decoration: const InputDecoration(
                      labelText: '名称(留空自动生成默认名称)',
                    ),
                  ),
                  TextField(
                    controller: idCtrl,
                    obscureText: !showSecrets,
                    decoration: const InputDecoration(
                      labelText: 'ipb_member_id(必填)',
                    ),
                  ),
                  TextField(
                    controller: hashCtrl,
                    obscureText: !showSecrets,
                    decoration: const InputDecoration(
                      labelText: 'ipb_pass_hash(必填)',
                    ),
                  ),
                  TextField(
                    controller: igneousCtrl,
                    obscureText: !showSecrets,
                    decoration: InputDecoration(
                      labelText: 'igneous(可选,exhentai 权限)',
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
                    controller: throttleCtrl,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(labelText: '限速(秒/请求)'),
                  ),
                  TextField(
                    controller: proxyCtrl,
                    decoration: const InputDecoration(labelText: '代理(可选)'),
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
      throttleSeconds: double.tryParse(throttleCtrl.text) ?? 3.0,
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

  /// 浏览器登录:Android 应用内 WebView(参考 JHenTai);
  /// 桌面端扫描已安装浏览器 Cookie 库或打开系统浏览器。
  Future<void> _browserLogin(
    TextEditingController idCtrl,
    TextEditingController hashCtrl,
    TextEditingController igneousCtrl,
    StateSetter setSt,
  ) async {
    final EhCookie? cookie;
    if (Platform.isAndroid) {
      // 参考 JHenTai 移动端 WebView 登录(toRoute(Routes.webview) 整页):
      // 全屏路由 + Scaffold/AppBar 承接系统状态栏 inset;
      // 此前用 isScrollControlled 全高底部弹层承载 Scaffold,弹层
      // 收不到状态栏 padding,页面最上方与安卓状态栏重叠。
      cookie = await Navigator.of(context).push<EhCookie>(
        MaterialPageRoute<EhCookie>(builder: (_) => const LoginSheet()),
      );
    } else {
      cookie = await showModalBottomSheet<EhCookie>(
        context: context,
        builder: (_) => const BrowserImportSheet(),
      );
    }
    if (cookie == null || !mounted) return;
    idCtrl.text = cookie.ipbMemberId;
    if (cookie.ipbPassHash != null) hashCtrl.text = cookie.ipbPassHash!;
    if (cookie.igneous != null) igneousCtrl.text = cookie.igneous!;
    setSt(() {});
    _snack('已从浏览器导入登录 Cookie');
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('账号管理'),
        actions: [
          IconButton(
            tooltip: '刷新全部余额',
            icon: const Icon(Icons.refresh),
            onPressed: _accounts.isEmpty ? null : _refreshBalances,
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton(
        onPressed: () => _edit(),
        child: const Icon(Icons.add),
      ),
      body: _accounts.isEmpty
          ? Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      Icons.person_add_alt_outlined,
                      size: 56,
                      color: theme.colorScheme.outline,
                    ),
                    const SizedBox(height: 16),
                    const Text(
                      '尚未配置账号',
                      style: TextStyle(
                        fontSize: 16,
                        fontWeight: FontWeight.w600,
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '获取 Cookie 的三种方式:\n'
                      '· 剪切板导入(复制 Cookie 后一键粘贴)\n'
                      '· 浏览器登录(桌面读取浏览器 Cookie / Android 应用内登录)\n'
                      '· 手动填写 ipb_member_id / ipb_pass_hash / igneous',
                      textAlign: TextAlign.center,
                      style: theme.textTheme.bodyMedium,
                    ),
                  ],
                ),
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 88),
              itemCount: _accounts.length,
              itemBuilder: (_, i) {
                final a = _accounts[i];
                return _AccountCard(
                  account: a,
                  balance: _balanceLine(a),
                  balanceLoading: _balanceLoading.contains(a.id),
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
                      title: '删除账号 ${a.name}?',
                      content: '删除后该账号将从队列调度中移除。',
                      okText: '删除',
                      danger: true,
                    );
                    if (ok) {
                      await _save(
                        _accounts.where((x) => x.id != a.id).toList(),
                      );
                    }
                  },
                );
              },
            ),
    );
  }
}

/// 单个账号卡片:头像 + 名称/元信息/余额 + 启用开关 + 更多操作。
class _AccountCard extends StatelessWidget {
  const _AccountCard({
    required this.account,
    required this.balance,
    required this.balanceLoading,
    required this.onToggle,
    required this.onRefreshBalance,
    required this.onVerify,
    required this.onEdit,
    required this.onDelete,
  });

  final Account account;
  final String balance;
  final bool balanceLoading;
  final ValueChanged<bool> onToggle;
  final VoidCallback onRefreshBalance;
  final VoidCallback onVerify;
  final VoidCallback onEdit;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final a = account;
    return Card(
      margin: const EdgeInsets.symmetric(vertical: 4),
      child: Padding(
        padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
        child: Row(
          children: [
            CircleAvatar(
              radius: 20,
              backgroundColor: theme.colorScheme.primaryContainer,
              child: Text(
                a.name.isEmpty ? '?' : a.name.characters.first.toUpperCase(),
                style: TextStyle(
                  color: theme.colorScheme.onPrimaryContainer,
                  fontWeight: FontWeight.w600,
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
                          a.name,
                          maxLines: 1,
                          overflow: TextOverflow.ellipsis,
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                      ),
                      if (!a.enabled) ...[
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 6,
                            vertical: 1,
                          ),
                          decoration: BoxDecoration(
                            color: theme.colorScheme.surfaceContainerHighest,
                            borderRadius: BorderRadius.circular(8),
                          ),
                          child: Text(
                            '未启用',
                            style: theme.textTheme.labelSmall,
                          ),
                        ),
                      ],
                    ],
                  ),
                  const SizedBox(height: 2),
                  Text(
                    [
                      if (a.exhentaiOk == true) 'EX ✓',
                      if (a.exhentaiOk == false) 'EX ✗',
                      if (a.igneous != null) '含 igneous',
                      '限速 ${a.throttleSeconds}s',
                      if (a.proxy != null) '代理',
                    ].join(' · '),
                    style: theme.textTheme.bodySmall,
                  ),
                  const SizedBox(height: 2),
                  Row(
                    children: [
                      Expanded(
                        child: Text(
                          balance,
                          maxLines: 2,
                          overflow: TextOverflow.ellipsis,
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.outline,
                          ),
                        ),
                      ),
                      IconButton(
                        visualDensity: VisualDensity.compact,
                        iconSize: 18,
                        tooltip: '刷新余额',
                        icon: balanceLoading
                            ? const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                ),
                              )
                            : const Icon(Icons.refresh),
                        onPressed: balanceLoading
                            ? null
                            : onRefreshBalance,
                      ),
                    ],
                  ),
                ],
              ),
            ),
            Switch(value: a.enabled, onChanged: onToggle),
            PopupMenuButton<String>(
              tooltip: '更多操作',
              onSelected: (v) => switch (v) {
                'verify' => onVerify(),
                'edit' => onEdit(),
                _ => onDelete(),
              },
              itemBuilder: (_) => const [
                PopupMenuItem(
                  value: 'verify',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.fact_check_outlined),
                    title: Text('校验'),
                  ),
                ),
                PopupMenuItem(
                  value: 'edit',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.edit_outlined),
                    title: Text('编辑'),
                  ),
                ),
                PopupMenuItem(
                  value: 'delete',
                  child: ListTile(
                    dense: true,
                    contentPadding: EdgeInsets.zero,
                    leading: Icon(Icons.delete_outline),
                    title: Text('删除'),
                  ),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }
}
