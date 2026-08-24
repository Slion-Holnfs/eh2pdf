/// 账号管理:多账号 cookie 配置、登录校验、EX 权限探测。
library;

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';

import '../workers/coordinator_host.dart';

class AccountsPage extends StatefulWidget {
  const AccountsPage({super.key});

  @override
  State<AccountsPage> createState() => _AccountsPageState();
}

class _AccountsPageState extends State<AccountsPage> {
  List<Account> _accounts = const [];

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _load() => setState(() => _accounts = Config.load().accounts);

  Future<void> _save(List<Account> accounts) async {
    final cfg = Config.load();
    await Config(accounts: accounts, aahKeys: cfg.aahKeys, settings: cfg.settings)
        .save();
    CoordinatorHost.instance.reloadConfig();
    _load();
  }

  Future<void> _test(Account account) async {
    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (_) => const AlertDialog(
        content: Row(children: [
          CircularProgressIndicator(),
          SizedBox(width: 16),
          Text('校验中...'),
        ]),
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
            Text('登录态: ${result.loggedIn ? '有效' : '无效'}'
                '${result.username != null ? '(${result.username})' : ''}'),
            const SizedBox(height: 8),
            Text('exhentai 权限: ${result.exhentaiOk ? '可用' : '不可用'}'),
            for (final n in result.notes)
              Padding(
                padding: const EdgeInsets.only(top: 4),
                child: Text('· $n', style: Theme.of(context).textTheme.bodySmall),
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

  Future<void> _edit([Account? existing]) async {
    final nameCtrl = TextEditingController(text: existing?.name ?? '');
    final cookieCtrl = TextEditingController(text: existing?.rawCookie ?? '');
    final igneousCtrl = TextEditingController(text: existing?.igneous ?? '');
    final throttleCtrl =
        TextEditingController(text: '${existing?.throttleSeconds ?? 3.0}');
    final proxyCtrl = TextEditingController(text: existing?.proxy ?? '');
    var enabled = existing?.enabled ?? true;

    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(existing == null ? '添加账号' : '编辑账号'),
        content: StatefulBuilder(
          builder: (ctx, setSt) => SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: nameCtrl,
                  decoration: const InputDecoration(labelText: '名称'),
                ),
                TextField(
                  controller: cookieCtrl,
                  minLines: 2,
                  maxLines: 4,
                  decoration: const InputDecoration(
                    labelText: 'Cookie(可粘贴完整串,自动拆解)',
                    hintText: 'ipb_member_id=...; ipb_pass_hash=...; igneous=...',
                  ),
                ),
                TextField(
                  controller: igneousCtrl,
                  decoration: const InputDecoration(
                      labelText: 'igneous(可选;cookie 串未含时填)'),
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
              ],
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

    final name = nameCtrl.text.trim();
    if (name.isEmpty) return;
    String? ipbId, ipbHash, ign = igneousCtrl.text.trim();
    if (ign.isEmpty) ign = null;
    for (final part in cookieCtrl.text.split(';')) {
      final kv = part.trim().split('=');
      if (kv.length < 2) continue;
      final k = kv[0].trim();
      final v = kv.sublist(1).join('=').trim();
      if (k == 'ipb_member_id') ipbId = v;
      if (k == 'ipb_pass_hash') ipbHash = v;
      if (k == 'igneous' && ign == null) ign = v;
    }
    final raw = cookieCtrl.text.trim();
    final account = Account(
      id: existing?.id ?? '${DateTime.now().millisecondsSinceEpoch}',
      name: name,
      ipbMemberId: ipbId,
      ipbPassHash: ipbHash,
      igneous: ign,
      rawCookie: raw.isEmpty ? null : raw,
      proxy: proxyCtrl.text.trim().isEmpty ? null : proxyCtrl.text.trim(),
      throttleSeconds:
          double.tryParse(throttleCtrl.text) ?? 3.0,
      enabled: enabled,
      exhentaiOk: existing?.exhentaiOk,
    );
    await _save([
      for (final a in _accounts)
        if (a.id == account.id) account else a,
      if (!_accounts.any((a) => a.id == account.id)) account,
    ]);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: const Text('账号管理')),
      floatingActionButton: FloatingActionButton(
        onPressed: () => _edit(),
        child: const Icon(Icons.add),
      ),
      body: _accounts.isEmpty
          ? const Center(child: Text('尚未配置账号\nCookie 获取:浏览器登录后 F12 → 应用 → Cookie'))
          : ListView.builder(
              itemCount: _accounts.length,
              itemBuilder: (_, i) {
                final a = _accounts[i];
                return ListTile(
                  leading: Icon(
                    a.enabled ? Icons.person : Icons.person_off_outlined,
                    color: a.enabled ? null : Colors.grey,
                  ),
                  title: Text(a.name),
                  subtitle: Text(
                    [
                      if (a.exhentaiOk == true) 'EX ✓',
                      if (a.exhentaiOk == false) 'EX ✗',
                      if (a.igneous != null) '含 igneous',
                      '限速 ${a.throttleSeconds}s',
                      if (a.proxy != null) '代理',
                    ].join(' · '),
                  ),
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      IconButton(
                        tooltip: '校验',
                        icon: const Icon(Icons.fact_check_outlined),
                        onPressed: () => _test(a),
                      ),
                      IconButton(
                        tooltip: '编辑',
                        icon: const Icon(Icons.edit_outlined),
                        onPressed: () => _edit(a),
                      ),
                      IconButton(
                        tooltip: '删除',
                        icon: const Icon(Icons.delete_outline),
                        onPressed: () async {
                          final ok = await showDialog<bool>(
                            context: context,
                            builder: (ctx) => AlertDialog(
                              title: Text('删除账号 ${a.name}?'),
                              actions: [
                                TextButton(
                                  onPressed: () => Navigator.of(ctx).pop(false),
                                  child: const Text('取消'),
                                ),
                                FilledButton(
                                  onPressed: () => Navigator.of(ctx).pop(true),
                                  child: const Text('删除'),
                                ),
                              ],
                            ),
                          );
                          if (ok == true) {
                            await _save(_accounts.where((x) => x.id != a.id).toList());
                          }
                        },
                      ),
                    ],
                  ),
                );
              },
            ),
    );
  }
}
