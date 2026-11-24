/// The public catalog has two transports. Keep its historical raw URL as the
/// durable identity of a file so that changing endpoints does not change users.
const _cdn = 'https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/';
const _raw =
    'https://raw.githubusercontent.com/venera-app/venera-configs/main/';
const _rawHead =
    'https://raw.githubusercontent.com/venera-app/venera-configs/HEAD/';
const _cdnHead = 'https://cdn.jsdelivr.net/gh/venera-app/venera-configs@HEAD/';
const defaultVeneraIndex = '${_cdn}index.json';
const officialGalleryScript = '${_cdn}ehentai.js';
final _catalogFile = RegExp(r'^[\w-]+(?:[./][\w-]+)*\.(?:js|json)$');

String _replaceCatalogRoot(String url, String from, String to) {
  if (!url.startsWith(from)) return url;
  final file = url.substring(from.length);
  if (!_catalogFile.hasMatch(file) || file.endsWith('.min.js')) return url;
  return '$to$file';
}

String veneraStorageUrl(String url) {
  for (final root in const [_cdn, _rawHead, _cdnHead]) {
    final old = _replaceCatalogRoot(url, root, _raw);
    if (old != url) return old;
  }
  return url;
}

String veneraFetchUrl(String url) =>
    _replaceCatalogRoot(veneraStorageUrl(url), _raw, _cdn);

Iterable<String> veneraStorageAliases(String url) sync* {
  final raw = veneraStorageUrl(url);
  yield raw;
  if (veneraFetchUrl(raw) == raw) return;
  for (final root in const [_cdn, _rawHead, _cdnHead]) {
    yield _replaceCatalogRoot(raw, _raw, root);
  }
}
