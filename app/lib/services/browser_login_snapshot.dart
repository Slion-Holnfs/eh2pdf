import 'dart:io';

const wnacgLoginForm =
    'input[name="login_pass"], form[action*="users-check_login"]';
const wnacgMemberControls =
    'select[name="favc_id"], form[action*="users-save_fav"], '
    '[onclick*="users-fav_del-id-"], a[href*="users-fav_del-id-"], '
    'a[href*="users-favc_modify-id-"], a[href*="users-favclass_del-id-"]';
const wnacgFolderOptions = 'select:not([name]) option[value]:not([value=""])';

final _nonSessionCookie = RegExp(
  r'^(?:cf_|__cf|_ga|_gid|_gat)',
  caseSensitive: false,
);

bool wnacgSessionCookie(Map cookie) =>
    cookie['value'] is String &&
    (cookie['value'] as String).isNotEmpty &&
    cookie['name'] is String &&
    !_nonSessionCookie.hasMatch(cookie['name'] as String);

/// State captured from one top-level document in the app's login browser.
class BrowserLoginSnapshot {
  const BrowserLoginSnapshot({
    required this.url,
    required this.title,
    required this.cookies,
    required this.localStorage,
    this.userAgent,
    this.hasAccountLogout = false,
    this.hasLoginForm = false,
    this.wnacgMembership,
  });

  final Uri url;
  final String title;
  final List<Map<String, dynamic>> cookies;
  final Map<String, String> localStorage;
  final String? userAgent;
  final bool hasAccountLogout;
  final bool hasLoginForm;

  /// Result of a protected, read-only request made by this WebView.
  /// Null means the document or the response did not establish membership.
  final bool? wnacgMembership;

  Map<String, Object> toMap() => {
    'url': url.toString(),
    'title': title,
    'cookies': cookies,
    'localStorage': localStorage,
    'userAgent': ?userAgent,
    if (hasAccountLogout) 'hasAccountLogout': true,
    if (hasLoginForm) 'hasLoginForm': true,
    'wnacgMembership': ?wnacgMembership,
  };
}

bool loginCookieMatchesDomain(String host, String domain) {
  final name = domain.toLowerCase().replaceFirst(RegExp(r'^\.'), '');
  return name.isNotEmpty && (host == name || host.endsWith('.$name'));
}

List<Map<String, dynamic>> parseAndroidLoginCookies(
  List<String> headers,
  String? requestHeader,
  Uri url,
) {
  final slash = url.path.lastIndexOf('/');
  final defaultPath = slash < 1 ? '/' : url.path.substring(0, slash);
  final cookies = <Map<String, dynamic>>[];
  for (final header in headers) {
    try {
      final c = Cookie.fromSetCookieValue(header);
      if (c.domain != null && !loginCookieMatchesDomain(url.host, c.domain!)) {
        continue;
      }
      final expires = c.maxAge == null
          ? c.expires
          : DateTime.now().add(Duration(seconds: c.maxAge!));
      cookies.add({
        'name': c.name,
        'value': c.value,
        'domain': c.domain,
        'path': c.path ?? defaultPath,
        'secure': c.secure || (url.scheme == 'https' && !header.contains(';')),
        'httpOnly': c.httpOnly,
        'expires': expires?.millisecondsSinceEpoch,
      });
    } on FormatException {
      continue;
    } on HttpException {
      // Some native providers return nonstandard Set-Cookie attributes.
      continue;
    }
  }
  final detailedNames = cookies.map((c) => c['name']).toSet();
  for (final entry in (requestHeader ?? '').split(';')) {
    final pair = entry.trim();
    final separator = pair.indexOf('=');
    if (separator <= 0 ||
        detailedNames.contains(pair.substring(0, separator))) {
      continue;
    }
    try {
      final c = Cookie(
        pair.substring(0, separator),
        pair.substring(separator + 1),
      );
      cookies.add({
        'name': c.name,
        'value': c.value,
        'domain': null,
        'path': defaultPath,
        'secure': url.isScheme('https'),
        'httpOnly': true,
      });
    } on FormatException {
      continue;
    }
  }
  return cookies;
}
