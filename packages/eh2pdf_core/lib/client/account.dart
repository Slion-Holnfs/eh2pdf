import 'dart:io';

import 'package:dio/dio.dart';
import 'package:html/parser.dart' as html_parser;

import '../diagnostics.dart';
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
  AccountChecker({Dio? dio, this.forumCookies})
    : _dio =
          dio ??
          Dio(
            BaseOptions(
              connectTimeout: const Duration(seconds: 12),
              receiveTimeout: const Duration(seconds: 15),
            ),
          );

  final Dio _dio;
  final String Function(Uri)? forumCookies;

  Options _options(Account account, {bool includeIgneous = false, Uri? forum}) {
    final headers = EhSession(account: account).headers();
    if (forum != null) {
      final scoped =
          forumCookies?.call(forum) ??
          [
            if (account.ipbMemberId?.isNotEmpty == true)
              'ipb_member_id=${account.ipbMemberId}',
            if (account.ipbPassHash?.isNotEmpty == true)
              'ipb_pass_hash=${account.ipbPassHash}',
          ].join('; ');
      headers.remove('Cookie');
      if (scoped.isNotEmpty) headers['Cookie'] = scoped;
    }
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
      validateStatus: (_) => true,
    );
  }

  /// Ask EX to issue its own cookie using the profile's existing forum login.
  /// A challenge, login redirect or deletion never replaces a working cookie.
  Future<Cookie?> requestIgneous(Account account) async {
    if (account.ipbMemberId == null ||
        account.ipbPassHash?.isNotEmpty != true) {
      throw StateError('当前账号缺少登录凭据');
    }
    return (await _exPage(account, refresh: true))?.issued;
  }

  // EX can hand an existing login to the forum and back before showing a
  // gallery. Cookie updates apply only to the issuing origin and path.
  Future<({Response<String> page, Cookie? issued})?> _exPage(
    Account ex, {
    Account? forum,
    bool refresh = false,
  }) async {
    final origin = Uri.https('exhentai.org', '/');
    final changes = <(String, String, String), (String, bool)>{};
    var uri = origin;
    Cookie? issued;
    for (var step = 0; step < 8; step++) {
      final onEx = uri.origin == origin.origin;
      final options = onEx
          ? _options(ex, includeIgneous: !refresh)
          : _options(forum ?? ex, forum: uri);
      final initial = options.headers!['Cookie'] as String? ?? '';
      final outgoing = <String, String>{};
      for (final pair in initial.split(';')) {
        final i = pair.indexOf('=');
        if (i > 0)
          outgoing[pair.substring(0, i).trim()] = pair.substring(i + 1).trim();
      }
      for (final entry in changes.entries) {
        final (host, path, name) = entry.key;
        if (host != uri.host ||
            !(uri.path == path ||
                uri.path.startsWith(path.endsWith('/') ? path : '$path/')))
          continue;
        if (entry.value.$2) {
          outgoing.remove(name);
        } else {
          outgoing[name] = entry.value.$1;
        }
      }
      if (!onEx) outgoing.remove('igneous');
      options.headers!.remove('Cookie');
      if (outgoing.isNotEmpty) {
        options.headers!['Cookie'] = outgoing.entries
            .map((e) => '${e.key}=${e.value}')
            .join('; ');
      }
      final r = await _dio.getUri<String>(uri, options: options);
      final code = r.statusCode ?? 0;
      if (code < 200 || code >= 400) return null;
      for (final header in r.headers['set-cookie'] ?? const <String>[]) {
        try {
          final c = Cookie.fromSetCookieValue(header);
          final domain = c.domain?.toLowerCase().replaceFirst(
            RegExp(r'^\.'),
            '',
          );
          if (domain != null &&
              domain != uri.host &&
              !(domain == 'e-hentai.org' && !onEx))
            continue;
          final slash = uri.path.lastIndexOf('/');
          final path = c.path?.startsWith('/') == true
              ? c.path!
              : (slash > 0 ? uri.path.substring(0, slash) : '/');
          final expired = c.maxAge != null
              ? c.maxAge! <= 0
              : c.expires?.isAfter(DateTime.now()) == false;
          final discard =
              expired ||
              c.value.isEmpty ||
              (c.name == 'igneous' &&
                  const {
                    '0',
                    'mystery',
                    'deleted',
                    'null',
                  }.contains(c.value.toLowerCase()));
          changes[(uri.host, path, c.name)] = (c.value, discard);
          if (onEx && c.name == 'igneous' && path == '/') {
            issued = discard
                ? null
                : (c
                    ..path = '/'
                    ..secure = true);
          }
        } on FormatException {
          continue;
        } on HttpException {
          continue;
        }
      }
      if (code < 300) return onEx ? (page: r, issued: issued) : null;
      final location = r.headers.value('location');
      if (!const {301, 302, 303, 307, 308}.contains(code) || location == null)
        return null;
      final destination = Uri.tryParse(location);
      if (destination == null) return null;
      final next = uri.resolveUri(destination);
      if (!next.isScheme('https') ||
          next.port != 443 ||
          next.userInfo.isNotEmpty ||
          !(next.host == origin.host ||
              (next.host == 'forums.e-hentai.org' &&
                  next.path == '/remoteapi.php'))) {
        return null;
      }
      uri = next;
    }
    return null;
  }

  Future<AccountCheckResult> check(
    Account account, {
    Account? exAccount,
  }) async {
    final notes = <String>[];
    bool? authenticated;
    bool exOk = false;
    String? username;
    final opts = _options(account);
    final ex = exAccount ?? account;
    await Future.wait([
      () async {
        try {
          final r = await _dio.get<String>(
            'https://e-hentai.org/home.php',
            options: opts,
          );
          final body = r.data ?? '';
          if (r.statusCode == 401 ||
              body.contains('This page requires you to log on') ||
              body.contains('Failed login redirect') ||
              r.headers.value('location')?.contains('act=Login') == true) {
            authenticated = false;
          } else if (r.statusCode == 200) {
            final doc = html_parser.parse(body);
            if (doc.querySelector('#homebox, #homebox3, #statsform') != null ||
                RegExp(
                  r'My Stats|Logged in as|Image Limits',
                  caseSensitive: false,
                ).hasMatch(doc.body?.text ?? '')) {
              authenticated = true;
            }
          }
          final id = account.ipbMemberId;
          if (id != null &&
              id.isNotEmpty &&
              id != '0' &&
              authenticated != false) {
            try {
              final uri = Uri.https('forums.e-hentai.org', '/index.php', {
                'showuser': id,
              });
              final profile = await _dio.getUri<String>(
                uri,
                options: _options(account, forum: uri),
              );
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
                        'a[href*="act=Login"][href*="CODE=03"]',
                      ) !=
                      null)
                    authenticated = true;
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
            authenticated == false ? 'E-Hentai 登录已失效' : '未能确认 E-Hentai 登录状态',
          );
      }(),
      () async {
        try {
          final result = await _exPage(ex, forum: account);
          final doc = html_parser.parse(result?.page.data ?? '');
          exOk =
              result?.page.statusCode == 200 &&
              doc.querySelector(
                    '#searchbox, .itg, #nb a[href*="favorites.php"], a[href*="/g/"]',
                  ) !=
                  null;
          if (!exOk) notes.add('未能确认 ExHentai 访问权限');
        } on DioException catch (e, st) {
          Diagnostics.handled('network/gallery', 'ExHentai', e, st);
          notes.add('ExHentai 请求失败');
        }
      }(),
    ]);
    return AccountCheckResult(
      loggedIn: authenticated == true,
      exhentaiOk: exOk,
      loginDetermined: authenticated != null,
      username: username,
      notes: notes,
    );
  }
}
