/// State captured from one top-level document in the app's login browser.
class BrowserLoginSnapshot {
  const BrowserLoginSnapshot({
    required this.url,
    required this.title,
    required this.cookies,
    required this.localStorage,
  });

  final Uri url;
  final String title;
  final List<Map<String, dynamic>> cookies;
  final Map<String, String> localStorage;

  Map<String, Object> toMap() => {
    'url': url.toString(),
    'title': title,
    'cookies': cookies,
    'localStorage': localStorage,
  };
}
