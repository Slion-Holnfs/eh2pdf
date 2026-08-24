/// 账号校验:登录有效性 + exhentai 权限探测。
library;

import 'package:dio/dio.dart';

import '../models.dart';
import 'session.dart';

class AccountCheckResult {
  const AccountCheckResult({
    required this.loggedIn,
    required this.exhentaiOk,
    this.username,
    this.notes = const [],
  });

  final bool loggedIn;
  final bool exhentaiOk;
  final String? username;
  final List<String> notes;

  @override
  String toString() =>
      'loggedIn=$loggedIn, exhentaiOk=$exhentaiOk, username=$username, notes=$notes';
}

class AccountChecker {
  AccountChecker({Dio? dio}) : _dio = dio ?? Dio();

  final Dio _dio;

  /// 校验账号:
  /// 1. 访问 e-hentai 首页检查登录态;
  /// 2. 访问 exhentai.org 探测权限(sad panda 判定)。
  Future<AccountCheckResult> check(Account account) async {
    final session = EhSession(account: account, proxy: account.proxy);
    final opts = Options(headers: session.headers(), validateStatus: (s) => true);
    final notes = <String>[];

    if (account.igneous == null || account.igneous!.isEmpty) {
      notes.add('缺少 igneous cookie,exhentai 大概率不可用');
    }

    // 1. 登录态
    var loggedIn = false;
    String? username;
    try {
      final resp = await _dio.get('https://e-hentai.org/home.php',
          options: opts.copyWith(responseType: ResponseType.plain));
      final body = resp.data as String? ?? '';
      // 登录态标记:uconfig.php(My Settings)/ My Stats / Logged in as
      loggedIn = body.contains('uconfig.php') ||
          body.contains('My Stats') ||
          body.contains('Logged in as');
      if (loggedIn) {
        final m = RegExp(r'Logged in as[^<]*<[^>]*>\s*<a[^>]*>([^<]+)</a>')
            .firstMatch(body);
        username = m?.group(1)?.trim();
      } else if (body.isEmpty) {
        notes.add('e-hentai 响应为空(可能被限流或网络问题)');
      } else {
        notes.add('未检测到登录态(cookie 可能已失效)');
      }
    } catch (e) {
      notes.add('e-hentai 请求失败: $e');
    }

    // 2. exhentai 权限
    var exhentaiOk = false;
    try {
      final resp = await _dio.get('https://exhentai.org/',
          options: opts.copyWith(responseType: ResponseType.plain));
      final body = resp.data as String? ?? '';
      final sadPanda = body.contains('sadpanda') ||
          body.contains('This page requires you to log on') ||
          body.contains('Content Warning');
      exhentaiOk = !sadPanda && body.isNotEmpty;
      if (!exhentaiOk) {
        notes.add(body.isEmpty
            ? 'exhentai 响应为空(可能被限流或网络问题)'
            : 'exhentai 无权限(触发 sad panda)');
      }
    } catch (e) {
      notes.add('exhentai 请求失败: $e');
    }

    return AccountCheckResult(
      loggedIn: loggedIn,
      exhentaiOk: exhentaiOk,
      username: username,
      notes: notes,
    );
  }
}
