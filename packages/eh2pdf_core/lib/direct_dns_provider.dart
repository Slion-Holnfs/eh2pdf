import 'dart:io';

/// An RFC 8484 endpoint. The endpoint URL may contain a private access token.
final class DirectDnsProvider {
  const DirectDnsProvider._(this.name, this.url, this.bootstrapIps);

  static const alidns = DirectDnsProvider._(
    'alidns',
    'https://dns.alidns.com/dns-query',
    ['223.5.5.5', '2400:3200::1', '223.6.6.6', '2400:3200:baba::1'],
  );
  // These providers publish hostnames for DoH. Their plain DNS anycast IPs
  // are not necessarily endpoints for HTTPS.
  static const dnspod = DirectDnsProvider._(
    'dnspod',
    'https://doh.pub/dns-query',
    [],
  );
  static const dns360 = DirectDnsProvider._(
    'dns360',
    'https://doh.360.cn/dns-query',
    [],
  );
  static const adguard = DirectDnsProvider._(
    'adguard',
    'https://unfiltered.adguard-dns.com/dns-query',
    ['94.140.14.140', '2a10:50c0::1:ff', '94.140.14.141', '2a10:50c0::2:ff'],
  );
  static const cloudflare = DirectDnsProvider._(
    'cloudflare',
    'https://cloudflare-dns.com/dns-query',
    ['1.1.1.1', '2606:4700:4700::1111', '1.0.0.1', '2606:4700:4700::1001'],
  );
  static const google = DirectDnsProvider._(
    'google',
    'https://dns.google/dns-query',
    ['8.8.8.8', '2001:4860:4860::8888', '8.8.4.4', '2001:4860:4860::8844'],
  );
  static const controlD = DirectDnsProvider._(
    'controld',
    'https://freedns.controld.com/p0',
    ['76.76.2.0', '2606:1a40::', '76.76.10.0', '2606:1a40:1::'],
  );
  static const openDns = DirectDnsProvider._(
    'opendns',
    'https://doh.opendns.com/dns-query',
    ['208.67.222.222', '2620:119:35::35', '208.67.220.220', '2620:119:53::53'],
  );
  static const wikimedia = DirectDnsProvider._(
    'wikimedia',
    'https://wikimedia-dns.org/dns-query',
    ['185.71.138.138', '2001:67c:930::1'],
  );
  static const cleanBrowsing = DirectDnsProvider._(
    'cleanbrowsing',
    'https://doh.cleanbrowsing.org/doh/security-filter/',
    ['185.228.168.9', '2a0d:2a00:1::2', '185.228.169.9', '2a0d:2a00:2::2'],
  );
  static const values = [
    alidns,
    dnspod,
    dns360,
    cloudflare,
    google,
    adguard,
    controlD,
    openDns,
    wikimedia,
    cleanBrowsing,
  ];

  final String name, url;
  final List<String> bootstrapIps;
  bool get isCustom => name == 'custom';

  factory DirectDnsProvider.custom(
    String url, {
    Iterable<String> bootstrapIps = const [],
  }) {
    final text = url.trim();
    final endpoint = Uri.tryParse(text);
    // Do not include the submitted URL in a validation error or log.
    if (endpoint == null) throw const FormatException('Invalid DoH URL');
    try {
      if (!endpoint.isScheme('https') ||
          !endpoint.hasAuthority ||
          endpoint.host.isEmpty ||
          endpoint.authority.contains('@') ||
          endpoint.hasFragment ||
          endpoint.port < 1 ||
          endpoint.port > 65535 ||
          RegExp(r'[\s\\]').hasMatch(text) ||
          endpoint.queryParameters.containsKey('dns')) {
        throw const FormatException();
      }
    } on FormatException {
      throw const FormatException('Invalid DoH URL');
    }
    final ips = <String>{};
    for (final value in bootstrapIps) {
      final ip = InternetAddress.tryParse(value.trim());
      if (ip == null) throw const FormatException('Invalid bootstrap IP');
      ips.add(ip.address);
    }
    if (ips.length > 16) throw const FormatException('Too many bootstrap IPs');
    final normalized = endpoint.path.isEmpty
        ? endpoint.replace(path: '/dns-query')
        : endpoint;
    return DirectDnsProvider._(
      'custom',
      normalized.toString(),
      List.unmodifiable(ips),
    );
  }

  static DirectDnsProvider? readCustom(Object? value) {
    if (value is! Map || value['url'] is! String) return null;
    final ips = value['bootstrap_ips'] ?? const [];
    if (ips is! List || ips.any((ip) => ip is! String)) return null;
    try {
      return DirectDnsProvider.custom(
        value['url'],
        bootstrapIps: ips.cast<String>(),
      );
    } on FormatException {
      return null;
    }
  }

  Map<String, Object> toJson() => {'url': url, 'bootstrap_ips': bootstrapIps};

  @override
  bool operator ==(Object other) =>
      other is DirectDnsProvider &&
      name == other.name &&
      url == other.url &&
      bootstrapIps.length == other.bootstrapIps.length &&
      bootstrapIps.indexed.every(
        (pair) => other.bootstrapIps[pair.$1] == pair.$2,
      );

  @override
  int get hashCode => Object.hash(name, url, Object.hashAll(bootstrapIps));
}
