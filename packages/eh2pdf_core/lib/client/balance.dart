/// 账号余额(GP / Credits / Hath)。
///
/// 移植自 JHenTai:
///  - `exchangePage2Assets`:`exchange.php?t=gp` 中 `#buyform`/`#sellform`
///    父节点下一兄弟的「Available: … Credits / … kGP」;
///  - `hathPage2Hath`:`hathperks.php` 中 `.stuffbox > div > p` 第 4 段
///    「You currently have N Hath」。
/// 与 JHenTai 一致,GP 在 exchange 页以 kGP 为单位(如 "0 k"),原样展示。
library;

import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html_parser;

import '../models.dart';
import 'adaptive_source.dart';
import 'session.dart';

/// 账号余额快照。
class AccountBalance {
  const AccountBalance({
    required this.gp,
    required this.credits,
    required this.hath,
    this.notes = const [],
  });

  /// GP 余额(kGP 单位串,如 "0 k"/"1,234 k";未登录/解析失败为 null)。
  final String? gp;

  /// Credits 余额(如 "404")。
  final String? credits;

  /// Hath 数量(如 "0")。
  final String? hath;

  /// 取数过程中的说明(未登录/页面结构变化等)。
  final List<String> notes;

  /// 三项是否都拿到(而非部分失败)。
  bool get complete => gp != null && credits != null && hath != null;

  @override
  String toString() => 'AccountBalance(gp: $gp, credits: $credits, '
      'hath: $hath, notes: $notes)';
}

/// 解析 `exchange.php?t=gp`(JHenTai exchangePage2Assets 移植)。
///
/// 返回 `{'gp': …, 'credit': …}`;与 JHenTai 一致,未匹配到返回 `'-1'`。
Map<String, String?> exchangePage2Assets(String html) {
  final doc = html_parser.parse(html);
  // #buyform 父节点 = 包裹表单的 <div>,下一兄弟 = 「Available: … Credits」
  final creditDesc =
      doc.querySelector('#buyform')?.parent?.nextElementSibling?.text;
  final gpDesc =
      doc.querySelector('#sellform')?.parent?.nextElementSibling?.text;
  final credit = RegExp(r'([\d,k ]+)Credits').firstMatch(creditDesc ?? '');
  final gp = RegExp(r'([\d,k ]+)GP').firstMatch(gpDesc ?? '');
  return {
    'credit': credit?.group(1)?.trim() ?? '-1',
    'gp': gp?.group(1)?.trim() ?? '-1',
  };
}

/// 解析 `hathperks.php`(JHenTai hathPage2Hath 移植)。
String? hathPage2Hath(String html) {
  final doc = html_parser.parse(html);
  final ps = doc.querySelectorAll('.stuffbox > div > p');
  if (ps.length < 4) return null;
  final m = RegExp(r'You currently have ([\d,.]+) Hath')
      .firstMatch(ps[3].text);
  return m?.group(1)?.trim();
}

/// 拉取账号余额:并发请求 exchange.php + hathperks.php(均为 e-hentai.org,
/// 与 JHenTai 一致,不随 exhentai 站点切换)。
class AccountBalanceChecker {
  AccountBalanceChecker({Dio? dio})
    : _dio =
          dio ??
          sourceDio(
            connectTimeout: const Duration(seconds: 20),
            receiveTimeout: const Duration(seconds: 20),
          );

  final Dio _dio;

  /// 用账号 Cookie 拉取余额。
  Future<AccountBalance> check(Account account) async {
    final session = EhSession(account: account, proxy: account.proxy);
    final opts = Options(headers: session.headers());
    final notes = <String>[];

    Future<String?> fetch(String url, String page) async {
      try {
        final resp = await _dio.get<String>(url, options: opts);
        return resp.data;
      } catch (e) {
        notes.add('$page 请求失败: $e');
        return null;
      }
    }

    final results = await Future.wait([
      fetch('https://e-hentai.org/exchange.php?t=gp', 'exchange'),
      fetch('https://e-hentai.org/hathperks.php', 'hathperks'),
    ]);

    final exchangeHtml = results[0];
    final hathHtml = results[1];

    String? gp;
    String? credits;
    if (exchangeHtml == null) {
      notes.add('exchange 页获取失败');
    } else if (exchangeHtml.contains('This page requires you to log on.') ||
        exchangeHtml.contains('<title>E-Hentai.org Login</title>')) {
      notes.add('未登录(Cookie 可能已失效)');
    } else {
      final assets = exchangePage2Assets(exchangeHtml);
      gp = assets['gp'];
      credits = assets['credit'];
      if (gp == '-1' && credits == '-1') {
        notes.add('exchange 页未解析到余额(页面结构可能已变化)');
      }
    }

    String? hath;
    if (hathHtml == null) {
      notes.add('hathperks 页获取失败');
    } else if (hathHtml.contains('Failed login redirect setup')) {
      notes.add('未登录(Cookie 可能已失效)');
    } else {
      hath = hathPage2Hath(hathHtml);
      if (hath == null) {
        notes.add('hathperks 页未解析到 Hath(页面结构可能已变化)');
      }
    }

    return AccountBalance(gp: gp, credits: credits, hath: hath, notes: notes);
  }
}
