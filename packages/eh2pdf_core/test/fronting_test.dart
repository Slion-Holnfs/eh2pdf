import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  group('HostIpProvider(移植自 JHenTai RoundRobinIpProvider)', () {
    test('轮询取 IP', () {
      final p = HostIpProvider({
        'e-hentai.org': ['1.1.1.1', '2.2.2.2'],
      });
      expect(p.supports('e-hentai.org'), isTrue);
      expect(p.supports('other.org'), isFalse);
      expect(p.nextIp('e-hentai.org'), '1.1.1.1');
      expect(p.nextIp('e-hentai.org'), '2.2.2.2');
      expect(p.nextIp('e-hentai.org'), '1.1.1.1');
    });

    test('不可用 IP 5 分钟内跳过', () {
      final p = HostIpProvider({
        'e-hentai.org': ['1.1.1.1', '2.2.2.2'],
      });
      p.addUnavailableIp('e-hentai.org', '1.1.1.1');
      expect(p.nextIp('e-hentai.org'), '2.2.2.2');
      expect(p.nextIp('e-hentai.org'), '2.2.2.2');
      // 1.1.1.1 仍在黑名单 → 继续 2.2.2.2
      expect(p.nextIp('e-hentai.org'), '2.2.2.2');
    });

    test('不支持的 host 原样返回', () {
      final p = HostIpProvider(const {});
      expect(p.nextIp('e-hentai.org'), 'e-hentai.org');
      expect(p.allIps, isEmpty);
    });
  });
}
