/// AAH 多密钥池:余额快照(TTL)+ 失败冷却 + 轮询,自动按密钥使用情况切换。
library;

import 'dart:math' as math;

import '../models.dart';
import 'aah.dart';

/// 密钥池内部状态。
class _KeyState {
  int? balance;
  DateTime? balanceAt;
  DateTime? cooldownUntil;
  int failures = 0;

  /// 是否正被某任务租用(并发 acquire 排他)。
  bool inUse = false;
}

class PoolExhaustedException implements Exception {
  PoolExhaustedException(this.reason);
  final String reason;
  @override
  String toString() => 'PoolExhaustedException: $reason';
}

class AahKeyPool {
  AahKeyPool({
    required this.keys,
    this.proxy,
    this.userAgent,
    this.balanceTtl = const Duration(minutes: 5),
    this.baseCooldown = const Duration(seconds: 60),
    Future<int?> Function(AahKey)? balanceFetcher,
  }) : _balanceFetcher = balanceFetcher;

  /// 已启用密钥(池只读配置;运行时状态在 [_states])。
  final List<AahKey> keys;
  final String? proxy;
  final String? userAgent;

  /// 余额快照有效期。
  final Duration balanceTtl;

  /// 冷却基数(失败按 2^failures 指数放大,认证失败直接 10×)。
  final Duration baseCooldown;

  /// 可注入的余额获取器(测试用);缺省走 AahClient。
  Future<int?> Function(AahKey)? _balanceFetcher;
  final _states = <String, _KeyState>{};
  int _cursor = 0;

  _KeyState _stateOf(AahKey k) => _states.putIfAbsent(k.id, () => _KeyState());

  Future<int> _fetchBalance(AahKey k) async {
    if (_balanceFetcher != null) return (await _balanceFetcher!(k)) ?? 0;
    final client = AahClient(proxy: proxy, userAgent: userAgent);
    try {
      return await client.balance(k.key);
    } finally {
      client.close(force: true);
    }
  }

  /// 取一个可用密钥:余额未知/充足且未冷却,轮询选取。
  ///
  /// 余额过期时先懒刷新;全部不可用时抛 [PoolExhaustedException]。
  Future<AahKey> acquire() async {
    final enabled = keys.where((k) => k.enabled).toList();
    if (enabled.isEmpty) throw PoolExhaustedException('没有启用的 AAH 密钥');

    // 懒刷新过期余额(并行)
    await Future.wait([
      for (final k in enabled)
        () async {
          final st = _stateOf(k);
          if (st.balance == null ||
              st.balanceAt == null ||
              DateTime.now().difference(st.balanceAt!) > balanceTtl) {
            try {
              st.balance = await _fetchBalance(k);
              st.balanceAt = DateTime.now();
            } catch (_) {
              st.balance = null; // 查询失败视为未知,仍可尝试
            }
          }
        }()
    ]);

    final now = DateTime.now();
    final candidates = enabled.where((k) {
      final st = _stateOf(k);
      final cooldown = st.cooldownUntil;
      final inCooldown = cooldown != null && now.isBefore(cooldown);
      final drained = st.balance != null && st.balance! <= 0;
      return !inCooldown && !drained && !st.inUse;
    }).toList();
    if (candidates.isEmpty) {
      throw PoolExhaustedException('所有 AAH 密钥均不可用(余额耗尽、冷却中或正在被其他任务使用)');
    }

    final pick = candidates[_cursor % candidates.length];
    _cursor = (_cursor + 1) % math.max(1, candidates.length);
    _stateOf(pick).inUse = true;
    return pick;
  }

  /// 释放租约(失败但并非密钥本身问题,如网络抖动——不计数不冷却)。
  void release(AahKey k) {
    _stateOf(k).inUse = false;
  }

  /// 上报失败:标记冷却(指数放大);[auth] 为密钥失效时加重。
  void reportFailure(AahKey k, {bool auth = false}) {
    final st = _stateOf(k);
    st.inUse = false;
    st.failures++;
    final factor = auth ? 10 : math.pow(2, math.min(st.failures, 6)).toInt();
    st.cooldownUntil = DateTime.now().add(baseCooldown * factor);
    if (auth) {
      // 认证失败:不再永久置零弃用(瞬时 401 会误封),置为"余额未知"
      // 使其在快照 TTL 过期后重新查询;10× 冷却保证不会立即重试
      st.balance = null;
      st.balanceAt = null;
    }
  }

  /// 重置失败计数(成功后调用)。
  void reportSuccess(AahKey k) {
    final st = _stateOf(k);
    st.inUse = false;
    st.failures = 0;
  }

  /// 刷新全部密钥余额,返回 id → balance。
  Future<Map<String, int>> refreshAll() async {
    final out = <String, int>{};
    await Future.wait([
      for (final k in keys.where((k) => k.enabled))
        () async {
          final st = _stateOf(k);
          try {
            st.balance = await _fetchBalance(k);
            st.balanceAt = DateTime.now();
            out[k.id] = st.balance!;
          } catch (_) {
            st.balance = null;
          }
        }()
    ]);
    return out;
  }

  /// 当前余额快照(id → balance),供 UI 展示。
  Map<String, int?> snapshot() => {
        for (final k in keys) k.id: _stateOf(k).balance,
      };
}
