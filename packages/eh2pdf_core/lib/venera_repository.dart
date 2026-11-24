/// The public catalog has two transports. Keep its historical raw URL as the
/// durable identity of a file so that changing endpoints does not change users.
const _cdn = 'https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/';
const _raw =
    'https://raw.githubusercontent.com/venera-app/venera-configs/main/';
const defaultVeneraIndex = '${_cdn}index.json';
const officialGalleryScript = '${_cdn}ehentai.js';
final _catalogFile = RegExp(r'^[\w-]+(?:[./][\w-]+)*\.(?:js|json)$');

String _replaceCatalogRoot(String url, String from, String to) {
  if (!url.startsWith(from)) return url;
  final file = url.substring(from.length);
  if (!_catalogFile.hasMatch(file) || file.endsWith('.min.js')) return url;
  return '$to$file';
}

String veneraStorageUrl(String url) => _replaceCatalogRoot(url, _cdn, _raw);
String veneraFetchUrl(String url) => _replaceCatalogRoot(url, _raw, _cdn);
