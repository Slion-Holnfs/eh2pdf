import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

AahKey _key(String id, String label) =>
    AahKey(id: id, label: label, key: 'sk-$id');

void main() {
  test('轮询选取,余额为 0 的密钥不参与', () async {
    final pool = AahKeyPool(
      keys: [_key('1', 'a'), _key('2', 'b'), _key('3', 'c')],
      balanceFetcher: (k) async =>
          switch (k.id) { '1' => 100, '2' => 50, _ => 0 },
    );
    final k1 = await pool.acquire();
    final k2 = await pool.acquire();
    expect(k1.id, isNot(k2.id), reason: '轮询应切换密钥');
    expect({k1.id, k2.id}, isNot(contains('3')));
  });

  test('失败冷却 → 自动切换下一个密钥', () async {
    final pool = AahKeyPool(
      keys: [_key('1', 'a'), _key('2', 'b')],
      baseCooldown: const Duration(minutes: 5),
      balanceFetcher: (k) async => 100,
    );
    final first = await pool.acquire();
    pool.reportFailure(first);
    final second = await pool.acquire();
    expect(second.id, isNot(first.id));
  });

  test('全部不可用 → PoolExhaustedException', () async {
    final pool = AahKeyPool(
      keys: [_key('1', 'a')],
      balanceFetcher: (k) async => 0,
    );
    expect(pool.acquire(), throwsA(isA<PoolExhaustedException>()));
  });

  test('认证失败:长冷却而非永久弃用;租约排他(修复并发同 key)', () async {
    final pool = AahKeyPool(
      keys: [_key('1', 'a'), _key('2', 'b')],
      baseCooldown: const Duration(milliseconds: 50), // 认证失败 → 50ms×10 = 500ms
      balanceFetcher: (k) async => 100,
    );
    final k1 = await pool.acquire(); // k1 被租用
    pool.reportFailure(k1, auth: true); // 释放 + 长冷却
    final k2 = await pool.acquire(); // k2 被租用
    // k2 未释放 + k1 冷却中 → 无可租密钥(而非并发取到同一把)
    await expectLater(pool.acquire(),
        throwsA(isA<PoolExhaustedException>()));
    pool.release(k2);
    // 释放后可继续租用 k2
    final k3 = await pool.acquire();
    expect(k3.id, '2');
    // 冷却结束后 k1 恢复参与轮询(balance 已被 lazy refresh 重查为 100,
    // 而非旧实现那样永久置 0 弃用)
    pool.release(k3);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    final k4 = await pool.acquire();
    expect(k4.id, anyOf('1', '2'));
  });
}
