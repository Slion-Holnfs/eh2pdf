/// Archive at Home 密钥管理：多密钥余额快照、冷却状态与增删管理。
library;

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:material_ui/material_ui.dart';

import '../workers/coordinator_host.dart';
import 'adaptive.dart';
import 'confirm_dialog.dart';
import 'field_body_hit_boundary.dart';

enum _KeyMenuAction { edit, delete }

class KeysPage extends StatefulWidget {
  const KeysPage({super.key});

  @override
  State<KeysPage> createState() => _KeysPageState();
}

class _KeysPageState extends State<KeysPage> {
  List<AahKey> _keys = const [];
  bool _refreshingAll = false;
  ({String id, String key})? _refreshingTarget;
  Future<void> _writeQueue = Future<void>.value();

  bool get _isRefreshing => _refreshingAll || _refreshingTarget != null;

  @override
  void initState() {
    super.initState();
    _keys = Config.load().aahKeys;
  }

  void _load() {
    if (!mounted) return;
    setState(() => _keys = Config.load().aahKeys);
  }

  void _showMessage(String message) {
    if (!mounted) return;
    ScaffoldMessenger.maybeOf(context)
      ?..hideCurrentSnackBar()
      ..showSnackBar(SnackBar(content: Text(message)));
  }

  Future<void> _updateKeys(
    List<AahKey>? Function(List<AahKey> current) transform,
  ) {
    final next = _writeQueue.then((_) async {
      final cfg = Config.load();
      final updated = transform(cfg.aahKeys);
      if (updated == null) return;
      await Config(
        accounts: cfg.accounts,
        aahKeys: updated,
        settings: cfg.settings,
      ).save();
      CoordinatorHost.instance.reloadConfig();
      _load();
    });
    _writeQueue = next.catchError((Object _) {});
    return next;
  }

  /// 编辑弹窗（添加/修改共用）：名称与 API 密钥。
  Future<void> _edit([AahKey? existing]) async {
    final result = await showDialog<({String label, String key})>(
      context: context,
      builder: (_) => _KeyEditDialog(existing: existing),
    );
    if (result == null || !mounted) return;

    await _updateKeys((current) {
      var label = result.label;
      if (label.isEmpty) {
        var n = current.length + 1;
        while (current.any((k) => k.id != existing?.id && k.label == '密钥 $n')) {
          n++;
        }
        label = '密钥 $n';
      }

      if (existing != null) {
        var found = false;
        final next = <AahKey>[];
        for (final x in current) {
          if (x.id == existing.id) {
            found = true;
            final keyChanged = x.key != result.key;
            next.add(
              AahKey(
                id: x.id,
                label: label,
                key: result.key,
                balance: keyChanged ? null : x.balance,
                cooldownUntil: keyChanged ? null : x.cooldownUntil,
                enabled: x.enabled,
              ),
            );
          } else {
            next.add(x);
          }
        }
        return found ? next : null;
      }

      var nextId = DateTime.now().millisecondsSinceEpoch;
      while (current.any((k) => k.id == '$nextId')) {
        nextId++;
      }
      return [
        ...current,
        AahKey(
          id: '$nextId',
          label: label,
          key: result.key,
          balance: null,
          cooldownUntil: null,
          enabled: true,
        ),
      ];
    });
  }

  /// 单项/批量刷新共用同一请求更新流程，且仅回写仍匹配 id+key 的档案。
  Future<void> _refreshKeys(List<AahKey> targets, {required bool all}) async {
    if (_isRefreshing || targets.isEmpty) return;
    final snapshot = List<AahKey>.unmodifiable(targets);
    final expectedKeys = <String, String>{
      for (final k in snapshot) k.id: k.key,
    };
    setState(() {
      _refreshingAll = all;
      _refreshingTarget = all
          ? null
          : (id: snapshot.first.id, key: snapshot.first.key);
    });

    try {
      final settings = Config.load().settings;
      final balances = await AahKeyPool(
        keys: snapshot,
        proxy: settings.effectiveGlobalProxy,
        userAgent: settings.userAgent,
      ).refreshAll();
      var matchedCount = 0;
      var updatedCount = 0;
      String? singleLabel;

      await _updateKeys((current) {
        matchedCount = 0;
        updatedCount = 0;
        singleLabel = null;
        var changed = false;
        final next = <AahKey>[];
        for (final x in current) {
          final expectedKey = expectedKeys[x.id];
          if (expectedKey == null || expectedKey != x.key) {
            next.add(x);
            continue;
          }
          matchedCount++;
          singleLabel = x.label;
          final fetched = balances[x.id];
          if (fetched == null) {
            next.add(x);
            continue;
          }
          updatedCount++;
          if (fetched != x.balance) {
            changed = true;
            next.add(
              AahKey(
                id: x.id,
                label: x.label,
                key: x.key,
                balance: fetched,
                cooldownUntil: x.cooldownUntil,
                enabled: x.enabled,
              ),
            );
          } else {
            next.add(x);
          }
        }
        return changed ? next : null;
      });

      if (!mounted || matchedCount == 0) return;
      if (all) {
        if (updatedCount == 0) {
          _showMessage('未能获取密钥余额，请检查网络或密钥后重试');
        } else if (updatedCount < matchedCount) {
          _showMessage('已刷新 $updatedCount/$matchedCount 个密钥余额，部分刷新失败');
        } else if (matchedCount > 1) {
          _showMessage('已刷新全部 $updatedCount 个密钥余额');
        } else {
          _showMessage('已刷新 $updatedCount 个密钥余额');
        }
      } else {
        final label = singleLabel ?? snapshot.first.label;
        _showMessage(
          updatedCount > 0 ? '已刷新「$label」余额' : '未能获取「$label」余额，请检查网络或密钥',
        );
      }
    } catch (_) {
      if (!mounted) return;
      final active = _keys
          .where((x) => expectedKeys[x.id] == x.key)
          .toList(growable: false);
      if (active.isEmpty) return;
      _showMessage(
        all
            ? '刷新全部余额失败，请检查网络或密钥后重试'
            : '刷新「${active.first.label}」余额失败，请检查网络或密钥后重试',
      );
    } finally {
      if (mounted) {
        setState(() {
          _refreshingAll = false;
          _refreshingTarget = null;
        });
      }
    }
  }

  Future<void> _setEnabled(AahKey target, bool enabled) => _updateKeys((
    current,
  ) {
    var changed = false;
    final next = <AahKey>[];
    for (final x in current) {
      if (x.id == target.id && x.key == target.key && x.enabled != enabled) {
        changed = true;
        next.add(
          AahKey(
            id: x.id,
            label: x.label,
            key: x.key,
            balance: x.balance,
            cooldownUntil: x.cooldownUntil,
            enabled: enabled,
          ),
        );
      } else {
        next.add(x);
      }
    }
    return changed ? next : null;
  });

  Future<void> _delete(AahKey k) async {
    final ok = await showEhConfirm(
      context,
      title: '删除密钥「${k.label}」？',
      content: '该密钥将不再用于归档下载。',
      okText: '删除',
      danger: true,
    );
    if (!ok || !mounted) return;
    await _updateKeys((current) {
      final next = current.where((x) => x.id != k.id).toList();
      return next.length == current.length ? null : next;
    });
  }

  String _maskKey(String key) =>
      key.length <= 8 ? '***' : '${key.substring(0, 4)}...';

  String _balanceText(AahKey k) {
    final b = k.balance;
    return b == null
        ? '未刷新'
        : '余额 ${b.toInt() >= 100000 ? '${(b / 10000).toStringAsFixed(2)} 万' : b}';
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final showBatchRefresh = _keys.length > 1;
    return Scaffold(
      appBar: AppBar(
        title: const Text('归档密钥'),
        actions: [
          if (showBatchRefresh)
            Padding(
              padding: const EdgeInsets.only(right: 8),
              child: Tooltip(
                message: '刷新全部余额',
                excludeFromSemantics: true,
                child: TextButton.icon(
                  onPressed: _isRefreshing
                      ? null
                      : () => _refreshKeys(_keys, all: true),
                  icon: _refreshingAll
                      ? const ExcludeSemantics(
                          child: SizedBox(
                            width: 16,
                            height: 16,
                            child: CircularProgressIndicator(strokeWidth: 2),
                          ),
                        )
                      : const Icon(Icons.refresh, size: 18),
                  label: Text(
                    _refreshingAll ? '刷新中…' : '刷新全部',
                    semanticsLabel: _refreshingAll ? '正在刷新全部密钥余额' : '刷新全部密钥余额',
                  ),
                ),
              ),
            ),
        ],
      ),
      floatingActionButton: _keys.isEmpty
          ? null
          : FloatingActionButton.extended(
              onPressed: () => _edit(),
              icon: const Icon(Icons.add_rounded),
              label: const Text('添加密钥'),
            ),
      body: _keys.isEmpty
          ? AppEmptyState(
              icon: Icons.key_rounded,
              title: '暂无归档密钥',
              message: '添加 AAH API 密钥，用于归档下载。AAH 公共服务的归档额度按每秒 1 GP 自动恢复，无需签到。',
              action: FilledButton.icon(
                onPressed: () => _edit(),
                icon: const Icon(Icons.add_rounded),
                label: const Text('添加密钥'),
              ),
            )
          : Center(
              child: ConstrainedBox(
                constraints: const BoxConstraints(maxWidth: 720),
                child: ListView.builder(
                  padding: const EdgeInsets.fromLTRB(16, 12, 16, 96),
                  itemCount: _keys.length + 1,
                  itemBuilder: (_, i) {
                    if (i == 0) {
                      return Padding(
                        padding: const EdgeInsets.fromLTRB(4, 0, 4, 8),
                        child: Text(
                          'AAH 公共服务的归档额度按每秒 1 GP 自动恢复，无需签到。',
                          style: theme.textTheme.bodySmall?.copyWith(
                            color: theme.colorScheme.onSurfaceVariant,
                          ),
                        ),
                      );
                    }
                    final k = _keys[i - 1];
                    final isKeyRefreshing =
                        _refreshingTarget == (id: k.id, key: k.key);
                    final cooling =
                        k.cooldownUntil != null &&
                        k.cooldownUntil!.isAfter(DateTime.now());
                    return Card(
                      margin: const EdgeInsets.symmetric(vertical: 4),
                      child: Padding(
                        padding: const EdgeInsets.fromLTRB(12, 12, 8, 8),
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.stretch,
                          children: [
                            Row(
                              children: [
                                ExcludeSemantics(
                                  child: CircleAvatar(
                                    radius: 20,
                                    backgroundColor:
                                        theme.colorScheme.secondaryContainer,
                                    child: Icon(
                                      Icons.key,
                                      size: 20,
                                      color: theme
                                          .colorScheme
                                          .onSecondaryContainer,
                                    ),
                                  ),
                                ),
                                const SizedBox(width: 12),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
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
                                              padding:
                                                  const EdgeInsets.symmetric(
                                                    horizontal: 6,
                                                    vertical: 2,
                                                  ),
                                              decoration: BoxDecoration(
                                                color: theme
                                                    .colorScheme
                                                    .surfaceContainerHighest,
                                                borderRadius:
                                                    BorderRadius.circular(8),
                                              ),
                                              child: Text(
                                                '未启用',
                                                style:
                                                    theme.textTheme.labelSmall,
                                              ),
                                            ),
                                          ],
                                        ],
                                      ),
                                      const SizedBox(height: 4),
                                      Text(
                                        [
                                          _maskKey(k.key),
                                          _balanceText(k),
                                          if (cooling)
                                            '冷却至 ${k.cooldownUntil!.toLocal().toString().substring(0, 16)}',
                                        ].join(' · '),
                                        style: theme.textTheme.bodySmall,
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 4),
                                MergeSemantics(
                                  child: Semantics(
                                    label: '启用密钥 ${k.label}',
                                    child: Tooltip(
                                      message: k.enabled ? '停用密钥' : '启用密钥',
                                      excludeFromSemantics: true,
                                      child: Switch(
                                        value: k.enabled,
                                        onChanged: (v) => _setEnabled(k, v),
                                      ),
                                    ),
                                  ),
                                ),
                              ],
                            ),
                            const SizedBox(height: 4),
                            Row(
                              mainAxisAlignment: MainAxisAlignment.end,
                              children: [
                                Tooltip(
                                  message: '刷新「${k.label}」余额',
                                  excludeFromSemantics: true,
                                  child: TextButton.icon(
                                    onPressed: _isRefreshing
                                        ? null
                                        : () => _refreshKeys([k], all: false),
                                    icon: isKeyRefreshing
                                        ? const ExcludeSemantics(
                                            child: SizedBox(
                                              width: 16,
                                              height: 16,
                                              child: CircularProgressIndicator(
                                                strokeWidth: 2,
                                              ),
                                            ),
                                          )
                                        : const Icon(Icons.refresh, size: 18),
                                    label: Text(
                                      isKeyRefreshing ? '刷新中…' : '刷新余额',
                                      semanticsLabel: isKeyRefreshing
                                          ? '正在刷新 ${k.label} 余额'
                                          : '刷新 ${k.label} 余额',
                                    ),
                                  ),
                                ),
                                PopupMenuButton<_KeyMenuAction>(
                                  tooltip: '${k.label} 更多操作',
                                  onSelected: (action) => switch (action) {
                                    _KeyMenuAction.edit => _edit(k),
                                    _KeyMenuAction.delete => _delete(k),
                                  },
                                  itemBuilder: (_) => const [
                                    PopupMenuItem(
                                      value: _KeyMenuAction.edit,
                                      child: ListTile(
                                        dense: true,
                                        contentPadding: EdgeInsets.zero,
                                        leading: Icon(Icons.edit_outlined),
                                        title: Text('编辑'),
                                      ),
                                    ),
                                    PopupMenuItem(
                                      value: _KeyMenuAction.delete,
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
}

class _KeyEditDialog extends StatefulWidget {
  const _KeyEditDialog({this.existing});

  final AahKey? existing;

  @override
  State<_KeyEditDialog> createState() => _KeyEditDialogState();
}

class _KeyEditDialogState extends State<_KeyEditDialog> {
  late final TextEditingController _labelCtrl;
  late final TextEditingController _keyCtrl;
  bool _showKey = false;
  String? _keyError;

  @override
  void initState() {
    super.initState();
    _labelCtrl = TextEditingController(text: widget.existing?.label ?? '');
    _keyCtrl = TextEditingController(text: widget.existing?.key ?? '');
  }

  @override
  void dispose() {
    _labelCtrl.dispose();
    _keyCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final key = _keyCtrl.text.trim();
    if (key.isEmpty) {
      setState(() => _keyError = '请输入 API 密钥（ark-... 或 sk-...）');
      return;
    }
    Navigator.of(context).pop((label: _labelCtrl.text.trim(), key: key));
  }

  @override
  Widget build(BuildContext context) {
    final isCreate = widget.existing == null;
    return AlertDialog(
      title: Text(isCreate ? '添加归档密钥' : '编辑归档密钥'),
      content: SizedBox(
        width: 400,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          spacing: 12,
          children: [
            TextField(
              controller: _labelCtrl,
              autofocus: isCreate,
              textInputAction: TextInputAction.next,
              decoration: const InputDecoration(
                labelText: '名称（可选）',
                hintText: '留空将自动命名',
              ),
            ),
            FieldBodyHitBoundary(
              child: TextField(
                controller: _keyCtrl,
                obscureText: !_showKey,
                autocorrect: false,
                enableSuggestions: false,
                textInputAction: TextInputAction.done,
                onSubmitted: (_) => _submit(),
                onChanged: (_) {
                  if (_keyError != null) {
                    setState(() => _keyError = null);
                  }
                },
                decoration: InputDecoration(
                  labelText: 'API 密钥',
                  hintText: 'ark-... 或 sk-...',
                  errorText: _keyError,
                  suffixIcon: IconButton(
                    icon: Icon(
                      _showKey ? Icons.visibility_off : Icons.visibility,
                    ),
                    tooltip: _showKey ? '隐藏密钥' : '显示密钥',
                    onPressed: () => setState(() => _showKey = !_showKey),
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(onPressed: _submit, child: const Text('保存')),
      ],
    );
  }
}
