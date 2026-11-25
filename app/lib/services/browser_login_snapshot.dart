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
  });

  final Uri url;
  final String title;
  final List<Map<String, dynamic>> cookies;
  final Map<String, String> localStorage;
  final String? userAgent;
  final bool hasAccountLogout;
  final bool hasLoginForm;

  Map<String, Object> toMap() => {
    'url': url.toString(),
    'title': title,
    'cookies': cookies,
    'localStorage': localStorage,
    if (userAgent != null) 'userAgent': userAgent!,
    if (hasAccountLogout) 'hasAccountLogout': true,
    if (hasLoginForm) 'hasLoginForm': true,
  };
}
