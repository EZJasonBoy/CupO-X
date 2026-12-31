enum PanProvider {
  quark('夸克网盘', '夸克', ['quark.cn', 'quark.sm.cn']),
  uc('UC 网盘', 'UC', ['uc.cn', 'ucweb.com']),
  baidu(
    '百度网盘',
    '百度',
    ['baidupcs.com', 'pcs.baidu.com', 'pan.baidu.com', 'yun.baidu.com'],
    ['baidu.com', 'bdstatic.com', 'bcebos.com'],
  ),
  cloud115('115 网盘', '115', ['115.com', '115cdn.com', '115cdn.net', 'anxia.com']);

  const PanProvider(
    this.displayName,
    this.shortBadge,
    this.hostSuffixes, [
    this.domesticBypassExtraSuffixes = const [],
  ]);

  String get id => name;
  final String displayName;
  final String shortBadge;
  final List<String> hostSuffixes;
  final List<String> domesticBypassExtraSuffixes;

  static const List<String> extraDirectCloudHostSuffixes = ['aliyundrive.com', 'alipan.com'];
  static const List<String> extraDomesticBypassHostSuffixes = [
    ...extraDirectCloudHostSuffixes,
    'aliyuncs.com',
    'alicdn.com',
  ];

  static PanProvider? fromId(String raw) {
    final id = raw.trim().toLowerCase();
    for (final provider in values) {
      if (provider.id == id) return provider;
    }
    return null;
  }

  static String normalizeHost(String hostOrUrl) {
    final value = hostOrUrl.trim();
    return value.contains('/')
        ? Uri.tryParse(value)?.host.toLowerCase() ?? ''
        : value.toLowerCase();
  }

  static bool matchesHostSuffix(String host, String suffix) {
    final clean = normalizeHost(host);
    return _matchesSuffix(clean, suffix);
  }

  static PanProvider? detectProviderFromHost(
    String hostOrUrl, {
    bool includeBroadDomesticSuffixes = false,
  }) => _detect(normalizeHost(hostOrUrl), includeBroadDomesticSuffixes);

  static PanProvider? _detect(String host, bool includeBroadDomesticSuffixes) {
    if (host.isEmpty) return null;
    for (final provider in values) {
      if (_matches(host, provider.hostSuffixes) ||
          (includeBroadDomesticSuffixes && _matches(host, provider.domesticBypassExtraSuffixes))) {
        return provider;
      }
    }
    return null;
  }

  static bool _matchesSuffix(String host, String suffix) =>
      host == suffix || host.endsWith('.$suffix');

  static bool _matches(String host, List<String> suffixes) =>
      suffixes.any((suffix) => _matchesSuffix(host, suffix));

  static bool isManagedOrExtraCloudHost(
    String hostOrUrl, {
    bool includeBroadDomesticSuffixes = false,
  }) {
    final host = normalizeHost(hostOrUrl);
    final extra = includeBroadDomesticSuffixes
        ? extraDomesticBypassHostSuffixes
        : extraDirectCloudHostSuffixes;
    return _detect(host, includeBroadDomesticSuffixes) != null || _matches(host, extra);
  }

  static PanProvider? detectFromName(String name) {
    final lower = name.toLowerCase();
    for (final p in const [cloud115, baidu, quark, uc]) {
      if (lower.contains(p.shortBadge.toLowerCase())) return p;
    }
    return null;
  }

  static List<PanProvider> detectAllFromName(String name) {
    final lower = name.toLowerCase();
    return [
      for (final p in const [quark, uc, cloud115, baidu])
        if (lower.contains(p.shortBadge.toLowerCase())) p,
    ];
  }
}
