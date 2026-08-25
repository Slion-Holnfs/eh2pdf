/// Archive at Home 密钥管理:多密钥余额快照/冷却/增删。
library;

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:flutter/material.dart';

import '../workers/coordinator_host.dart';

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

  Future<void> _add() async {
    final labelCtrl = TextEditingController();
    final keyCtrl = TextEditingController();
    var showKey = false;
    final saved = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('添加 AAH 密钥'),
        // 固定宽度:输入文本长短不影响对话框尺寸(与添加账号对话框一致)
        content: SizedBox(
          width: 400,
          child: StatefulBuilder(
            builder: (ctx, setSt) => Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                TextField(
                  controller: labelCtrl,
                  decoration: const InputDecoration(labelText: '名称'),
                ),
                TextField(
                  controller: keyCtrl,
                  obscureText: !showKey,
                  decoration: InputDecoration(
                    labelText: 'API Key',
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
    if (saved != true) return;
    final key = keyCtrl.text.trim();
    if (key.isEmpty) {
      // 密钥为必填(镜像账号管理:必填缺失给提示,不静默丢弃)
      if (!mounted) return;
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('API Key 为必填(ark-... 或 sk-...)'),));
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
    await _save([
      ..._keys,
      AahKey(
        id: '${DateTime.now().millisecondsSinceEpoch}',
        label: label,
        key: key,
      ),
    ]);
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
            balance: balances[k.id],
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

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('归档密钥(Archive at Home)'),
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
      floatingActionButton: FloatingActionButton(
        onPressed: _add,
        child: const Icon(Icons.add),
      ),
      body: _keys.isEmpty
          ? const Center(
              child: Text(
                '尚未配置密钥\n在 archive-at-home.org 用 Telegram 登录获取 sk- 开头的 API Key\n多密钥会自动轮换(余额快照 + 429 冷却)',
              ),
            )
          : ListView.builder(
              itemCount: _keys.length,
              itemBuilder: (_, i) {
                final k = _keys[i];
                final masked = k.key.length <= 8
                    ? '***'
                    : '${k.key.substring(0, 5)}...';
                return ListTile(
                  leading: const Icon(Icons.key_outlined),
                  title: Text(k.label),
                  subtitle: Text(
                    [
                      masked,
                      if (k.balance != null) '余额 ${k.balance}',
                      if (k.cooldownUntil != null &&
                          k.cooldownUntil!.isAfter(DateTime.now()))
                        '冷却至 ${k.cooldownUntil!.toLocal().toString().substring(0, 19)}',
                    ].join(' · '),
                  ),
                  trailing: IconButton(
                    tooltip: '删除',
                    icon: const Icon(Icons.delete_outline),
                    onPressed: () =>
                        _save(_keys.where((x) => x.id != k.id).toList()),
                  ),
                );
              },
            ),
    );
  }
}
