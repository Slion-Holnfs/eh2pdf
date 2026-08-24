import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

void main() {
  group('EhCookie', () {
    test('从 Cookie 头解析三要素', () {
      final c = EhCookie.parse(
          'nw=1; ipb_member_id=123456; ipb_pass_hash=deadbeef32hex; igneous=abcdef12');
      expect(c, isNotNull);
      expect(c!.ipbMemberId, '123456');
      expect(c.ipbPassHash, 'deadbeef32hex');
      expect(c.igneous, 'abcdef12');
      expect(c.valid, isTrue);
    });

    test('支持 k: v 冒号格式(剪切板粘贴)', () {
      final c = EhCookie.parse('ipb_member_id: 777\nipb_pass_hash: aa11bb22');
      expect(c!.ipbMemberId, '777');
      expect(c.ipbPassHash, 'aa11bb22');
      expect(c.igneous, isNull);
    });

    test('igneous 特殊值视为缺失', () {
      for (final v in ['null', 'mystery', 'deleted']) {
        final c = EhCookie.parse(
            'ipb_member_id=1; ipb_pass_hash=aa; igneous=$v');
        expect(c!.igneous, isNull, reason: 'igneous=$v');
      }
    });

    test('id/hash 为 0 或缺失时无效', () {
      expect(EhCookie.parse('ipb_member_id=0; ipb_pass_hash=aa'), isNull);
      expect(EhCookie.parse('ipb_pass_hash=aa'), isNull);
      final c = EhCookie.parse('ipb_member_id=9; ipb_pass_hash=0');
      expect(c, isNotNull);
      expect(c!.valid, isFalse);
    });

    test('toHeader 组装', () {
      const c = EhCookie(
          ipbMemberId: '9', ipbPassHash: 'aa', igneous: 'bb');
      expect(c.toHeader(),
          'ipb_member_id=9; ipb_pass_hash=aa; igneous=bb');
      const c2 = EhCookie(ipbMemberId: '9', ipbPassHash: 'aa');
      expect(c2.toHeader(), 'ipb_member_id=9; ipb_pass_hash=aa');
    });
  });
}
