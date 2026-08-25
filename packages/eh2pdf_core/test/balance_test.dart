/// 账号余额解析测试:夹具按实抓(2026-08)exchange.php?t=gp 与 hathperks.php
/// 的 DOM 结构编写(移植 JHenTai exchangePage2Assets / hathPage2Hath)。
import 'package:eh2pdf_core/eh2pdf_core.dart';
import 'package:test/test.dart';

/// exchange.php?t=gp 中 Buy/Sell GP 区(与实抓结构一致:form 外套一层 div,
/// 其下一兄弟为「Available: …」div)。
String _exchangeHtml({String credits = '404', String gp = '0 kGP'}) => '''
<html><body>
<div class="outer">
  <div>
    <h2>Buy GP</h2>
    <div>
      <form id="buyform" action="" method="post">
        Count: <input id="bid_count" value="0" /> kGP
        <a href="#" onclick="return do_buy('kGP')">Buy GP!</a>
      </form>
    </div>
    <div style="margin-top:5px; font-weight:bold">Available: $credits Credits</div>
  </div>
  <div>
    <h2>Sell GP</h2>
    <div>
      <form id="sellform" action="" method="post">
        Count: <input id="ask_count" value="0" /> kGP
        <a href="#" onclick="return do_sell('kGP')">Sell GP!</a>
      </form>
    </div>
    <div style="margin-top:5px; font-weight:bold">Available: $gp</div>
  </div>
</div>
</body></html>
''';

/// hathperks.php 的 stuffbox(.stuffbox > div > p 共 4 段,第 4 段为余额)。
String _hathHtml({String hath = '0'}) => '''
<html><body>
<div class="stuffbox">
  <h1>Hath Perks</h1>
  <div style="font-size:9pt; padding:10px 20px; margin:auto; text-align:justify">
    <p>By running the Hentai@Home client, you will over time gain Hath.</p>
    <p>If running H@H is not an option, you can exchange Credits for Hath.</p>
    <p>While the Hath Perks for the HentaiVerse cannot be obtained in any other way.</p>
    <p style="margin-top:5px; text-align:center">You currently have <span style="font-weight:bold">$hath</span> Hath.</p>
  </div>
</div>
</body></html>
''';

void main() {
  group('exchangePage2Assets(JHenTai exchangePage2Assets 移植)', () {
    test('实抓结构:同步解析 GP(kGP 单位)与 Credits', () {
      final assets = exchangePage2Assets(_exchangeHtml());
      expect(assets['gp'], '0 k');
      expect(assets['credit'], '404');
    });

    test('大额数字带千分位逗号', () {
      final assets = exchangePage2Assets(
          _exchangeHtml(credits: '19,462,023,893', gp: '1,234 kGP'));
      expect(assets['gp'], '1,234 k');
      expect(assets['credit'], '19,462,023,893');
    });

    test('未登录登录页(JHenTai 语义)→ -1/-1', () {
      final assets = exchangePage2Assets('''
<html><head><title>E-Hentai.org Login</title></head>
<body><div class="d"><p>This page requires you to log on.</p></div></body></html>
''');
      expect(assets['gp'], '-1');
      expect(assets['credit'], '-1');
    });
  });

  group('hathPage2Hath(JHenTai hathPage2Hath 移植)', () {
    test('实抓结构:取第 4 段 .stuffbox > div > p', () {
      expect(hathPage2Hath(_hathHtml()), '0');
    });

    test('非零 Hath', () {
      expect(hathPage2Hath(_hathHtml(hath: '4,205')), '4,205');
    });

    test('段落不足 4 段或结构变化 → null', () {
      expect(hathPage2Hath('<html><body><div class="stuffbox"><div><p>a</p></div></div></body></html>'),
          isNull);
      expect(hathPage2Hath('<html><body></body></html>'), isNull);
    });
  });

  group('AccountBalance', () {
    test('complete 判定', () {
      const b = AccountBalance(gp: '0 k', credits: '404', hath: '0');
      expect(b.complete, isTrue);
      const b2 = AccountBalance(gp: null, credits: '404', hath: '0');
      expect(b2.complete, isFalse);
    });
  });
}
