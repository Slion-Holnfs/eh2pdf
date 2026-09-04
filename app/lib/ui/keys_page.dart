/// Archive at Home 密钥管理:多密钥余额快照/冷却/增删(卡片式)。
library;

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';

import '../workers/coordinator_host.dart';
import 'confirm_dialog.dart';
import 'adaptive.dart';

class KeysPage extends StatefulWidget {
  const KeysPage({super.key});

  @override
  State<KeysPage> createState() => _KeysPageState();
}

class _KeysPageState extends State<KeysPage> {
  List<AahKey> _keys = const [];
  bool _refreshing = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  void _load() => setState(() => _keys = Config.load().aahKeys);

  Future<void> _save(List<AahKey> keys) async {
    final cfg = Config.load();
    await Config(
      accounts: cfg.accounts,
      aahKeys: keys,
      settings: cfg.settings,
    ).save();
    CoordinatorHost.instance.reloadConfig();
    _load();
  }

  /// 编辑弹窗(添加/修改共用):名称 + API Key(必填)。
  Future<void> _edit([AahKey? existing]) async {
    final labelCtrl = TextEditingController(text: existing?.label ?? '');
    final keyCtrl = TextEditingController(text: existing?.key ?? '');
    var showKey = false;
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: Text(existing == null ? '添加 AAH 密钥' : '编辑密钥'),
        content: SizedBox(
          width: 400,
          child: StatefulBuilder(
            builder: (ctx, setSt) => Column(
              mainAxisSize: MainAxisSize.min,
              spacing: 12,
              children: [
                TextField(
                  controller: labelCtrl,
                  autofocus: existing == null,
                  decoration: const InputDecoration(
                    labelText: '名称(留空自动生成默认名称)',
                  ),
                ),
                TextField(
                  controller: keyCtrl,
                  obscureText: !showKey,
                  decoration: InputDecoration(
                    labelText: 'API Key(必填)',
                    hintText: 'sk-...',
                    suffixIcon: IconButton(
                      icon: Icon(
                        showKey ? Icons.visibility_off : Icons.visibility,
                      ),
                      tooltip: showKey ? '隐藏密钥' : '显示密钥',
                      onPressed: () => setSt(() => showKey = !showKey),
                    ),
                  ),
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
    if (saved != true || !mounted) return;
    final key = keyCtrl.text.trim();
    if (key.isEmpty) {
      // 密钥为必填(镜像账号管理:必填缺失给提示,不静默丢弃)
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('API Key 为必填(ark-... 或 sk-...)')),
      );
      return;
    }
    var label = labelCtrl.text.trim();
    if (label.isEmpty) {
      // 空白名称 → 默认名称「密钥 N」,自动跳过已占用编号(镜像账号管理)
      var n = _keys.length + 1;
      while (_keys.any((k) => k.label == '密钥 $n')) {
        n++;
      }
      label = '密钥 $n';
    }
    final ka = AahKey(
      id: existing?.id ?? '${DateTime.now().millisecondsSinceEpoch}',
      label: label,
      key: key,
      balance: existing?.balance,
      cooldownUntil: existing?.cooldownUntil,
      enabled: existing?.enabled ?? true,
    );
    await _save([
      for (final k in _keys)
        if (k.id == ka.id) ka else k,
      if (!_keys.any((k) => k.id == ka.id)) ka,
    ]);
  }

  /// 单密钥刷新余额。
  Future<void> _refreshOne(AahKey k) async {
    if (_refreshing) return;
    setState(() => _refreshing = true);
    try {
      final balances = await AahKeyPool(keys: [k]).refreshAll();
      await _save([
        for (final x in _keys)
          if (x.id == k.id)
            AahKey(
              id: x.id,
              label: x.label,
              key: x.key,
              balance: balances[x.id] ?? x.balance,
              cooldownUntil: x.cooldownUntil,
              enabled: x.enabled,
            )
          else
            x,
      ]);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('刷新失败: $e')));
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  Future<void> _refreshAll() async {
    if (_keys.isEmpty || _refreshing) return;
    setState(() => _refreshing = true);
    try {
      final balances = await AahKeyPool(keys: _keys).refreshAll();
      await _save([
        for (final k in _keys)
          AahKey(
            id: k.id,
            label: k.label,
            key: k.key,
            balance: balances[k.id] ?? k.balance,
            cooldownUntil: k.cooldownUntil,
            enabled: k.enabled,
          ),
      ]);
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text('刷新失败: $e')));
      }
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  String _balanceText(AahKey k) {
    final b = k.balance;
    return b == null
        ? '未刷新'
        : '余额 ${b.toInt() >= 100000 ? '${(b / 10000).toStringAsFixed(2)} 万' : b}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return Scaffold(
      appBar: AppBar(
        title: const Text('归档密钥'),
        actions: [
          IconButton(
            tooltip: '刷新全部余额',
            icon: _refreshing
                ? const SizedBox(
                    width: 18,
                    height: 18,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.refresh),
            onPressed: _keys.isEmpty ? null : _refreshAll,
          ),
        ],
      ),
      floatingActionButton: FloatingActionButton.extended(
        onPressed: () => _edit(),
        icon: const Icon(Icons.add_rounded),
        label: const Text('添加密钥'),
      ),
      body: _keys.isEmpty
          ? AppEmptyState(
              icon: Icons.key_rounded,
              title: '还没有归档密钥',
              message: '添加 Archive at Home API Key 后，可在归档下载时自动轮换并避开冷却中的密钥。',
              action: FilledButton.icon(
                onPressed: () => _edit(),
                icon: const Icon(Icons.add_rounded),
                label: const Text('添加密钥'),
              ),
            )
          : Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 920),
                child: ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
                  itemCount: _keys.length,
                  itemBuilder: (_, i) {
                    final k = _keys[i];
                    final masked = k.key.length <= 8
                        ? '***'
                        : '${k.key.substring(0, 5)}...';
                    final cooling =
                        k.cooldownUntil != null &&
                        k.cooldownUntil!.isAfter(DateTime.now());
                    return Card(
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 10, 4, 10),
                        child: Row(
                          children: [
                            CircleAvatar(
                              radius: 20,
                              backgroundColor:
                                  theme.colorScheme.secondaryContainer,
                              child: Icon(
                                Icons.key,
                                size: 20,
                                color: theme.colorScheme.onSecondaryContainer,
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
                                          k.label,
                                          maxLines: 1,
                                          overflow: TextOverflow.ellipsis,
                                          style: const TextStyle(
                                            fontWeight: FontWeight.w600,
                                          ),
                                        ),
                                      ),
                                      if (!k.enabled) ...[
                                        const SizedBox(width: 6),
                                        Container(
                                          padding: const EdgeInsets.symmetric(
                                            horizontal: 6,
                                            vertical: 1,
                                          ),
                                          decoration: BoxDecoration(
                                            color: theme
                                                .colorScheme
                                                .surfaceContainerHighest,
                                            borderRadius: BorderRadius.circular(
                                              8,
                                            ),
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
                                      masked,
                                      _balanceText(k),
                                      if (cooling)
                                        '冷却至 ${k.cooldownUntil!.toLocal().toString().substring(0, 16)}',
                                    ].join(' · '),
                                    style: theme.textTheme.bodySmall,
                                  ),
                                ],
                              ),
                            ),
                            Switch(
                              value: k.enabled,
                              onChanged: (v) => _save([
                                for (final x in _keys)
                                  if (x.id == k.id)
                                    AahKey(
                                      id: x.id,
                                      label: x.label,
                                      key: x.key,
                                      balance: x.balance,
                                      cooldownUntil: x.cooldownUntil,
                                      enabled: v,
                                    )
                                  else
                                    x,
                              ]),
                            ),
                            PopupMenuButton<String>(
                              tooltip: '更多操作',
                              onSelected: (v) => switch (v) {
                                'refresh' => _refreshOne(k),
                                'edit' => _edit(k),
                                _ => _delete(k),
                              },
                              itemBuilder: (_) => const [
                                PopupMenuItem(
                                  value: 'refresh',
                                  child: ListTile(
                                    dense: true,
                                    contentPadding: EdgeInsets.zero,
                                    leading: Icon(Icons.refresh),
                                    title: Text('刷新余额'),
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
                  },
                ),
              ),
            ),
    );
  }

  Future<void> _delete(AahKey k) async {
    final ok = await showEhConfirm(
      context,
      title: '删除密钥 ${k.label}?',
      content: '删除后该密钥将从池中移除。',
      okText: '删除',
      danger: true,
    );
    if (ok) await _save(_keys.where((x) => x.id != k.id).toList());
  }
}
