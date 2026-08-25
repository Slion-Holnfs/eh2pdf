/// 账号校验:登录有效性 + exhentai 权限探测。
///
/// 补强对齐 JHenTai:论坛 profile 页(showuser)用 .pcen 判未登录,
/// #profilename / .home > b > a 取昵称与用户名(比首页文案启发式更稳)。
library;

import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html_parser;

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
  AccountChecker({Dio? dio})
      : _dio = dio ??
            Dio(BaseOptions(
              connectTimeout: const Duration(seconds: 20),
              receiveTimeout: const Duration(seconds: 20),
            ));

  final Dio _dio;

  /// 校验账号:
  /// 1. 访问 e-hentai 首页检查登录态;
  /// 2. 访问 exhentai.org 探测权限(sad panda 判定)。
  Future<AccountCheckResult> check(Account account) async {
    final session = EhSession(account: account, proxy: account.proxy);
    final opts = Options(
      headers: session.headers(),
      followRedirects: false,
      validateStatus: (s) => true,
    );
    final notes = <String>[];

    if (account.igneous == null || account.igneous!.isEmpty) {
      notes.add('缺少 igneous cookie,exhentai 大概率不可用');
    }

    // 1. 登录态:home.php 文案启发式 + 论坛 profile 页(JHenTai 方案)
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
      if (!loggedIn && body.isEmpty) {
        notes.add('e-hentai 响应为空(可能被限流或网络问题)');
      }
      // 论坛 profile:用户名/昵称(.pcen 存在 = 未登录,镜像 JHenTai profilePage2UserInfo)
      final memberId = account.ipbMemberId;
      if (memberId != null && memberId.isNotEmpty && memberId != '0') {
        try {
          final profResp = await _dio.get(
              'https://forums.e-hentai.org/index.php?showuser=$memberId',
              options: opts.copyWith(responseType: ResponseType.plain));
          final doc = html_parser.parse(profResp.data as String? ?? '');
          final notLoggedIn = doc.querySelector('.pcen') != null;
          if (notLoggedIn) {
            loggedIn = false;
            notes.add('论坛 profile 页显示未登录(.pcen)');
          } else {
            final profileName = doc.querySelector('#profilename')?.text.trim();
            final homeName = doc.querySelector('.home > b > a')?.text.trim();
            username = (profileName != null && profileName.isNotEmpty)
                ? profileName
                : homeName;
          }
        } catch (_) {
          // 论坛探测失败不影响整体判定
        }
      }
      if (loggedIn && username == null) {
        final m = RegExp(r'Logged in as[^<]*<[^>]*>\s*<a[^>]*>([^<]+)</a>')
            .firstMatch(body);
        username = m?.group(1)?.trim();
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
