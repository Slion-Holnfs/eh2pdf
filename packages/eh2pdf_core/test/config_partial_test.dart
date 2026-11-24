import 'vault_fixture.dart';
import 'dart:convert';
import 'dart:io';
import 'package:path/path.dart' as p;

import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  useTestVault();
  late Directory tmp;

  setUp(() {
    tmp = Directory.systemTemp.createTempSync('config_test');
    Config.dirOverride = tmp.path;
  });

  tearDown(() {
    Config.dirOverride = null;
    try {
      tmp.deleteSync(recursive: true);
    } catch (_) {}
  });

  test('逐条容错:一条坏账号不拖垮其余配置(修复整包回退)', () {
    final dir = Directory(p.join(tmp.path, 'config'))
      ..createSync(recursive: true);
    File(p.join(dir.path, 'config.json')).writeAsStringSync(jsonEncode({
      'accounts': [
        {
          'id': '1',
          'name': '好账号',
          'ipb_member_id': '123',
          'ipb_pass_hash': 'abc'
        },
        {'id': '2', 'name': 42}, // 类型错误条目
        {'id': 3, 'name': '坏id类型'},
      ],
      'aah_keys': [
        {'id': 'k1', 'label': '好密钥', 'key': 'sk-1'},
        {'id': 'k2', 'key': null}, // 缺 label?label 可空;缺 key 类型错误
      ],
      'settings': {'max_concurrency': 'oops'}, // 类型错误 → 默认设置
    }));
    final cfg = Config.load();
    expect(cfg.accounts.length, 1, reason: '只保留可解析的账号');
    expect(cfg.accounts.first.name, '好账号');
    expect(cfg.aahKeys.length, 1);
    expect(cfg.settings.maxConcurrency, 4, reason: '损坏设置回退默认值');
  });

  test('save 为原子写:保存后文件是完整合法 JSON', () async {
    await const Config(accounts: [
      Account(
        id: '1',
        name: 'a',
        ipbMemberId: '123',
        ipbPassHash: 'abc',
      )
    ]).save();
    final f = File(p.join(tmp.path, 'config', 'config.json'));
    expect(f.existsSync(), isTrue);
    final j = CredentialVault.readJson(f, 'config') as Map<String, dynamic>;
    expect((j['accounts'] as List).length, 1);
    // 原子写不残留 tmp 文件
    expect(tmp.listSync(recursive: true).where((e) => e.path.endsWith('.tmp')),
        isEmpty);
  });
}
