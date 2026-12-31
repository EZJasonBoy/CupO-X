import 'dart:io';

typedef PhysicalInterfaceInfo = ({String name, InternetAddress address});
typedef LanInterfaceCandidate = ({String interfaceName, String address});

abstract final class CupoNetworkInterfaces {
  static const List<String> _virtualIfacePrefixes = [
    'utun',
    'tun',
    'tap',
    'ppp',
    'wg',
    'ipsec',
    'lo',
    'awdl',
    'llw',
    'bridge',
    'anpi',
    'ap',
    'veth',
    'docker',
    'vmnet',
    'vbox',
    'zt',
    'tailscale',
    'gif',
    'stf',
    'wintun',
    'clash',
    'mihomo',
    'sing-box',
    'singbox',
    'meta',
    'nekoray',
    'v2ray',
    'vethernet',
    'hyper-v',
    'vmware',
    'zerotier',
    'flclash',
    'surge',
    'loon',
    'shadowrocket',
  ];

  static const List<String> _virtualIfaceKeywords = [
    'wintun',
    'clash',
    'mihomo',
    'sing-box',
    'singbox',
    'nekoray',
    'v2ray',
    'vethernet',
    'hyper-v',
    'vmware',
    'tailscale',
    'zerotier',
    'flclash',
    'wireguard',
    'tap-windows',
    'utun',
    'virtualbox',
  ];

  static final _metaWordRegex = RegExp(r'(?:^|[\s\-_()./])meta(?:$|[\s\-_()./])');

  static bool isVirtualInterfaceName(String name, {bool excludeCellular = false}) {
    final lower = name.trim().toLowerCase();
    return lower.isEmpty ||
        (excludeCellular && lower.startsWith('pdp_ip')) ||
        _virtualIfacePrefixes.any(lower.startsWith) ||
        _virtualIfaceKeywords.any(lower.contains) ||
        _metaWordRegex.hasMatch(lower);
  }

  static List<int>? parseIpv4Octets(String ip) {
    final address = InternetAddress.tryParse(ip.trim());
    return address?.type == InternetAddressType.IPv4 ? address!.rawAddress : null;
  }

  static bool isUsablePhysicalInterfaceIp(String ip) => _usable(parseIpv4Octets(ip));

  static bool _usable(List<int>? bytes) {
    if (bytes == null) return false;
    final b0 = bytes[0], b1 = bytes[1];
    if (b0 == 0 || b0 == 127) return false;
    if (b0 == 169 && b1 == 254) return false;
    if (b0 == 198 && (b1 == 18 || b1 == 19)) return false;
    if (b0 >= 224) return false;
    return true;
  }

  static int physicalInterfaceRank(String name) {
    final lower = name.trim().toLowerCase();
    if (lower == 'en0') return 0;
    if (lower == 'pdp_ip0') return 1;
    if (lower == 'wlan0') return 2;
    if (lower.startsWith('eth') && !lower.startsWith('ethernet')) return 3;
    if (lower == 'en1') return 4;
    if (lower.contains('wi-fi') || lower.contains('wifi') || lower == 'wlan') {
      return 5;
    }
    if (lower.contains('ethernet') || lower.contains('以太网')) return 6;
    if (lower.startsWith('en')) return 7;
    if (lower.startsWith('pdp_ip')) return 8;
    return 20;
  }

  /// Filters and priority-ranks raw IPv4 interface records, excluding virtual
  /// VPN/tunnel adapters (`utun*`, `tun*`, `wg*`, `wintun`, `clash`, `mihomo`,
  /// `sing-box`, `meta`, `nekoray`, `v2ray`, etc.) while retaining cellular
  /// CGNAT interfaces like `pdp_ip0` (`100.64.x.x`).
  static List<PhysicalInterfaceInfo> filterPhysicalIpv4Interfaces(
    Iterable<PhysicalInterfaceInfo> rawInterfaces,
  ) {
    final candidates = <PhysicalInterfaceInfo>[];
    for (final entry in rawInterfaces) {
      if (isVirtualInterfaceName(entry.name)) continue;
      if (entry.address.type != InternetAddressType.IPv4) continue;
      final ip = entry.address.address.trim();
      if (!isUsablePhysicalInterfaceIp(ip)) continue;
      candidates.add(entry);
    }
    candidates.sort(
      (a, b) => physicalInterfaceRank(a.name).compareTo(physicalInterfaceRank(b.name)),
    );
    return candidates;
  }

  static Future<List<PhysicalInterfaceInfo>> _listIpv4() async {
    try {
      final interfaces = await NetworkInterface.list(type: InternetAddressType.IPv4);
      return [
        for (final iface in interfaces)
          for (final addr in iface.addresses) (name: iface.name, address: addr),
      ];
    } on SocketException {
      return const [];
    }
  }

  static Future<List<PhysicalInterfaceInfo>> discoverPhysicalIpv4Interfaces() async =>
      filterPhysicalIpv4Interfaces(await _listIpv4());

  static Future<List<LanInterfaceCandidate>> listIpv4Candidates() async => [
    for (final item in await _listIpv4()) (interfaceName: item.name, address: item.address.address),
  ];

  static String? selectBestLanIpv4(
    List<LanInterfaceCandidate> candidates, {
    String? targetHost,
    bool physicalLanOnly = false,
  }) {
    final target = parseIpv4Octets(targetHost ?? '');
    String? best;
    var bestScore = -1;
    for (final item in candidates) {
      final ip = item.address.trim();
      final bytes = parseIpv4Octets(ip);
      if (bytes == null || !_usable(bytes)) continue;
      final name = item.interfaceName.trim().toLowerCase();
      if (isVirtualInterfaceName(name, excludeCellular: true)) continue;
      // Hotel Wi-Fi can use CGNAT. Only physical LAN adapters qualify.
      var score = ip.startsWith('192.168.')
          ? 300
          : bytes[0] == 10
          ? 240
          : bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31
          ? 200
          : bytes[0] == 100 && bytes[1] >= 64 && bytes[1] <= 127
          ? 180
          : 100;
      if (physicalLanOnly && score == 100) continue;
      if (target != null && bytes[0] == target[0] && bytes[1] == target[1]) {
        if (bytes[2] == target[2]) {
          score += 500;
        } else if (score > 100) {
          score += 150;
        }
      }
      if (const {'en0', 'wlan0', 'eth0'}.contains(name)) score += 20;
      if (score > bestScore) {
        bestScore = score;
        best = ip;
      }
    }
    return best;
  }

  static List<String> buildLanUnicastTargets(List<LanInterfaceCandidate> candidates) {
    final ip = selectBestLanIpv4(candidates, physicalLanOnly: true);
    if (ip == null) return const [];
    final prefix = ip.substring(0, ip.lastIndexOf('.') + 1);
    final local = candidates.map((item) => item.address.trim()).toSet();
    return [
      for (var i = 1; i <= 254; i++)
        if (!local.contains('$prefix$i')) '$prefix$i',
    ];
  }
}
