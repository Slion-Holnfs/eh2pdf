/// The default catalog has two transports (jsDelivr CDN and GitHub raw). Keep
/// its raw URL as the durable storage identity while aliasing historical
/// upstream roots so upgrading users retain existing profiles and settings.
const _cdn = 'https://cdn.jsdelivr.net/gh/Slion-Holnfs/venera-configs@main/';
const _raw =
    'https://raw.githubusercontent.com/Slion-Holnfs/venera-configs/main/';
const _rawHead =
    'https://raw.githubusercontent.com/Slion-Holnfs/venera-configs/HEAD/';
const _cdnHead =
    'https://cdn.jsdelivr.net/gh/Slion-Holnfs/venera-configs@HEAD/';
const _legacyRaw =
    'https://raw.githubusercontent.com/venera-app/venera-configs/main/';
const _legacyCdn =
    'https://cdn.jsdelivr.net/gh/venera-app/venera-configs@main/';
const _legacyRawHead =
    'https://raw.githubusercontent.com/venera-app/venera-configs/HEAD/';
const _legacyCdnHead =
    'https://cdn.jsdelivr.net/gh/venera-app/venera-configs@HEAD/';
const _aliases = [
  _cdn,
  _rawHead,
  _cdnHead,
  _legacyRaw,
  _legacyCdn,
  _legacyRawHead,
  _legacyCdnHead,
];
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
  for (final root in _aliases) {
    final normalized = _replaceCatalogRoot(url, root, _raw);
    if (normalized != url) return normalized;
  }
  return url;
}

String veneraFetchUrl(String url) =>
    _replaceCatalogRoot(veneraStorageUrl(url), _raw, _cdn);

Iterable<String> veneraStorageAliases(String url) sync* {
  final raw = veneraStorageUrl(url);
  yield raw;
  if (veneraFetchUrl(raw) == raw) return;
  for (final root in _aliases) {
    yield _replaceCatalogRoot(raw, _raw, root);
  }
}
