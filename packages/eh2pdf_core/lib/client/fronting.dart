/// 域名前置(domain fronting,移植自 JHenTai 的 eh_ip_provider.dart +
/// NetworkSetting.host2IPs):请求直连站点 IP,Host 头保持原域名,
/// 用于绕过 DNS 污染 / SNI 封锁。轮询取 IP,连接失败 IP 进入 5 分钟黑名单。
library;

/// 各 EH 域名的前置 IP 池(与 JHenTai NetworkSetting.host2IPs 同源)。
const Map<String, List<String>> ehHostIps = {
  'e-hentai.org': ['172.66.132.196', '172.66.140.62'],
  'exhentai.org': [
    '178.175.128.251',
    '178.175.128.252',
    '178.175.128.253',
    '178.175.128.254',
    '178.175.129.251',
    '178.175.129.252',
    '178.175.129.253',
    '178.175.129.254',
    '178.175.132.19',
    '178.175.132.20',
    '178.175.132.21',
    '178.175.132.22',
  ],
  'upld.e-hentai.org': ['95.211.208.236', '89.149.221.236'],
  'api.e-hentai.org': [
    '37.48.92.161',
    '212.7.202.51',
    '5.79.104.110',
    '37.48.81.204',
    '212.7.200.104',
  ],
  'forums.e-hentai.org': ['172.66.132.196', '172.66.140.62'],
};

/// 轮询 IP 提供器(移植自 RoundRobinIpProvider):
/// - nextIp:轮询;跳过 5 分钟黑名单中的 IP;
/// - addUnavailableIp:连接失败时拉黑 5 分钟。
class HostIpProvider {
  HostIpProvider([Map<String, List<String>>? host2Ips])
      : _host2Ips = {...?host2Ips} {
    for (final host in _host2Ips.keys) {
      _host2Index[host] = 0;
    }
  }

  final Map<String, List<String>> _host2Ips;
  final Map<String, int> _host2Index = {};
  final Map<String, Map<String, DateTime>> _host2Unavailable = {};

  bool supports(String host) => (_host2Ips[host] ?? const []).isNotEmpty;

  bool get isEmpty => _host2Ips.isEmpty;

  /// 全部可用 IP(供 TLS 证书豁免判定:仅对这些 IP 放宽证书校验)。
  Set<String> get allIps => _host2Ips.values.expand((e) => e).toSet();

  String nextIp(String host) {
    final ips = _host2Ips[host];
    if (ips == null || ips.isEmpty) return host;

    var index = _host2Index[host] ?? 0;
    do {
      final ip = ips[index];
      final blockedAt = _host2Unavailable[host]?[ip];
      if (blockedAt != null &&
          DateTime.now().difference(blockedAt).inMinutes < 5) {
        index = (index + 1) % ips.length;
      } else {
        break;
      }
    } while (index != (_host2Index[host] ?? 0));

    final ip = ips[index];
    _host2Index[host] = (index + 1) % ips.length;
    return ip;
  }

  void addUnavailableIp(String host, String ip) {
    _host2Unavailable.putIfAbsent(host, () => {})[ip] = DateTime.now();
  }
}
