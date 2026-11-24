import 'dart:io';

import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html_parser;

import '../models.dart';
import 'session.dart';

class AccountCheckResult {
  const AccountCheckResult({
    required this.loggedIn,
    required this.exhentaiOk,
    this.loginDetermined = true,
    this.username,
    this.notes = const [],
  });

  final bool loggedIn, exhentaiOk, loginDetermined;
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
                connectTimeout: const Duration(seconds: 12),
                receiveTimeout: const Duration(seconds: 15)));

  final Dio _dio;

  Options _options(Account account, {bool includeIgneous = false}) {
    final headers = EhSession(account: account).headers();
    if (!includeIgneous && headers.containsKey('Cookie')) {
      headers['Cookie'] = headers['Cookie']!
          .split(';')
          .map((s) => s.trim())
          .where((pair) => pair.split('=').first != 'igneous')
          .join('; ');
    }
    return Options(
        headers: headers,
        followRedirects: false,
        responseType: ResponseType.plain,
        validateStatus: (_) => true);
  }

  /// Ask EX to issue its own cookie using the profile's existing forum login.
  /// A challenge, login redirect or deletion never replaces a working cookie.
  Future<Cookie?> requestIgneous(Account account) async {
    if (account.ipbMemberId == null ||
        account.ipbPassHash?.isNotEmpty != true) {
      throw StateError('当前账号缺少登录凭据');
    }
    final origin = Uri.https('exhentai.org', '/');
    var url = origin;
    Cookie? issued;
    for (var i = 0; i < 4; i++) {
      final options = _options(account);
      if (issued != null) {
        options.headers!['Cookie'] =
            "${options.headers!['Cookie']}; igneous=${issued.value}";
      }
      final r = await _dio.getUri<String>(url, options: options);
      final code = r.statusCode ?? 0;
      if (code < 200 || code >= 400) return null;
      for (final header in r.headers['set-cookie'] ?? const <String>[]) {
        try {
          final c = Cookie.fromSetCookieValue(header);
          if (c.name != 'igneous') continue;
          final domain =
              c.domain?.toLowerCase().replaceFirst(RegExp(r'^\.'), '');
          if ((domain != null && domain != origin.host) ||
              (c.path != null && c.path != '/')) continue;
          if (c.value.isEmpty ||
              const {'0', 'mystery', 'deleted', 'null'}
                  .contains(c.value.toLowerCase()) ||
              (c.maxAge != null
                  ? c.maxAge! <= 0
                  : c.expires?.isAfter(DateTime.now()) == false)) {
            issued = null;
          } else {
            issued = c
              ..path = '/'
              ..secure = true;
          }
        } on FormatException {
          continue;
        }
      }
      if (code >= 300) {
        final location = r.headers.value('location');
        if (location == null) return null;
        url = url.resolve(location);
        if (url.origin != origin.origin || url.userInfo.isNotEmpty) return null;
        continue;
      }
      return issued;
    }
    return null;
  }

  Future<AccountCheckResult> check(Account account,
      {Account? exAccount}) async {
    final notes = <String>[];
    bool? authenticated;
    bool exOk = false;
    String? username;
    final opts = _options(account);
    final ex = exAccount ?? account;
    await Future.wait([
      () async {
        try {
          final r = await _dio.get<String>('https://e-hentai.org/home.php',
              options: opts);
          final body = r.data ?? '';
          if (r.statusCode == 401 ||
              body.contains('This page requires you to log on') ||
              body.contains('Failed login redirect') ||
              r.headers.value('location')?.contains('act=Login') == true) {
            authenticated = false;
          } else if (r.statusCode == 200) {
            final doc = html_parser.parse(body);
            if (doc.querySelector('#homebox, #homebox3, #statsform') != null ||
                RegExp(r'My Stats|Logged in as|Image Limits',
                        caseSensitive: false)
                    .hasMatch(doc.body?.text ?? '')) {
              authenticated = true;
            }
          }
          final id = account.ipbMemberId;
          if (id != null &&
              id.isNotEmpty &&
              id != '0' &&
              authenticated != false) {
            try {
              final profile = await _dio.getUri<String>(
                  Uri.https(
                      'forums.e-hentai.org', '/index.php', {'showuser': id}),
                  options: opts);
              if (profile.statusCode == 200) {
                final doc = html_parser.parse(profile.data ?? '');
                if (doc.querySelector('.pcen') != null) {
                  authenticated = false;
                } else {
                  username = doc
                      .querySelector('#profilename, .home > b > a')
                      ?.text
                      .trim();
                  // A publicly viewable profile name alone does not prove login.
                  if (doc.querySelector(
                          'a[href*="act=Login"][href*="CODE=03"]') !=
                      null) authenticated = true;
                }
              }
            } on DioException {
              /* EH home can verify the account independently. */
            }
          }
        } on DioException {
          notes.add('E-Hentai 请求失败');
        }
        if (authenticated != true)
          notes.add(
              authenticated == false ? 'E-Hentai 登录已失效' : '未能确认 E-Hentai 登录状态');
      }(),
      () async {
        try {
          final r = await _dio.get<String>('https://exhentai.org/',
              options: _options(ex, includeIgneous: true));
          final doc = html_parser.parse(r.data ?? '');
          exOk = r.statusCode == 200 &&
              doc.querySelector(
                    '#searchbox, .itg, #nb a[href*="favorites.php"], a[href*="/g/"]',
                  ) !=
                  null;
          if (!exOk) notes.add('未能确认 ExHentai 访问权限');
        } on DioException {
          notes.add('ExHentai 请求失败');
        }
      }(),
    ]);
    return AccountCheckResult(
        loggedIn: authenticated == true,
        exhentaiOk: exOk,
        loginDetermined: authenticated != null,
        username: username,
        notes: notes);
  }
}
