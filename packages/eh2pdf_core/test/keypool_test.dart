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

  test('认证失败密钥立即弃用', () async {
    final pool = AahKeyPool(
      keys: [_key('1', 'a'), _key('2', 'b')],
      baseCooldown: const Duration(minutes: 5),
      balanceFetcher: (k) async => 100,
    );
    final k1 = await pool.acquire();
    pool.reportFailure(k1, auth: true);
    final k2 = await pool.acquire();
    final k3 = await pool.acquire();
    expect(k2.id, '2');
    expect(k3.id, '2', reason: '失效密钥余额被置 0,不再参与轮询');
  });
}
