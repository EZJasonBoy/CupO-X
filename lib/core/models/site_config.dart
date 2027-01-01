import 'dart:convert';

enum SiteType {
  cmsJson,
  cmsXml,
  panHtml,
  catvodJs,
  appYsV2,
  xbpq;

  String toJsonValue() => name;

  static SiteType fromJsonValue(String? value) {
    switch (value) {
      case 'cmsXml':
        return SiteType.cmsXml;
      case 'panHtml':
        return SiteType.panHtml;
      case 'catvodJs':
        return SiteType.catvodJs;
      case 'appYsV2':
        return SiteType.appYsV2;
      case 'xbpq':
        return SiteType.xbpq;
      case 'cmsJson':
      default:
        return SiteType.cmsJson;
    }
  }
}

class SiteConfig {
  const SiteConfig({
    required this.key,
    required this.name,
    required this.type,
    required this.apiUrl,
    this.searchable = true,
    this.quickSearch = true,
    this.ext = '',
    this.warehouseUrl = '',
    this.routeUrl = '',
    this.order = 0,
    this.enabled = true,
  });

  final String key;
  final String name;
  final SiteType type;
  final String apiUrl;
  final bool searchable;
  final bool quickSearch;
  final String ext;
  final String warehouseUrl;
  final String routeUrl;
  String get sourceId =>
      jsonEncode([warehouseUrl, routeUrl, key, type.name, apiUrl, ext]);
  final int order;
  final bool enabled;

  bool get isAppYsV2 => type == SiteType.appYsV2;
  bool get isXbpq => type == SiteType.xbpq;
  bool get isPanSite => type == SiteType.panHtml;
  bool get isCatvodJs => type == SiteType.catvodJs;

  SiteConfig copyWith({
    String? key,
    String? name,
    SiteType? type,
    String? apiUrl,
    bool? searchable,
    bool? quickSearch,
    String? ext,
    String? warehouseUrl,
    String? routeUrl,
    int? order,
    bool? enabled,
  }) {
    return SiteConfig(
      key: key ?? this.key,
      name: name ?? this.name,
      type: type ?? this.type,
      apiUrl: apiUrl ?? this.apiUrl,
      searchable: searchable ?? this.searchable,
      quickSearch: quickSearch ?? this.quickSearch,
      ext: ext ?? this.ext,
      warehouseUrl: warehouseUrl ?? this.warehouseUrl,
      routeUrl: routeUrl ?? this.routeUrl,
      order: order ?? this.order,
      enabled: enabled ?? this.enabled,
    );
  }

  Map<String, dynamic> toJson() => {
        'key': key,
        'name': name,
        'type': type.toJsonValue(),
        'apiUrl': apiUrl,
        'searchable': searchable,
        'quickSearch': quickSearch,
        'ext': ext,
        if (warehouseUrl.isNotEmpty) 'warehouseUrl': warehouseUrl,
        if (routeUrl.isNotEmpty) 'routeUrl': routeUrl,
        'order': order,
        'enabled': enabled,
      };

  factory SiteConfig.fromJson(Map<String, dynamic> json) {
    return SiteConfig(
      key: (json['key'] ?? '').toString(),
      name: (json['name'] ?? '').toString(),
      type: SiteType.fromJsonValue(json['type']?.toString()),
      apiUrl: (json['apiUrl'] ?? '').toString(),
      searchable: json['searchable'] is bool ? json['searchable'] as bool : true,
      quickSearch:
          json['quickSearch'] is bool ? json['quickSearch'] as bool : true,
      warehouseUrl: (json['warehouseUrl'] ?? '').toString(),
      routeUrl: (json['routeUrl'] ?? '').toString(),
      ext: (json['ext'] ?? '').toString(),
      order: json['order'] is num ? (json['order'] as num).toInt() : 0,
      enabled: json['enabled'] is bool ? json['enabled'] as bool : true,
    );
  }
}

class LiveSourceConfig {
  const LiveSourceConfig({
    required this.name,
    required this.url,
  });

  final String name;
  final String url;

  LiveSourceConfig copyWith({String? name, String? url}) {
    return LiveSourceConfig(
      name: name ?? this.name,
      url: url ?? this.url,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'url': url,
      };

  factory LiveSourceConfig.fromJson(Map<String, dynamic> json) {
    return LiveSourceConfig(
      name: (json['name'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
    );
  }
}

class RepoRouteItem {
  const RepoRouteItem({
    required this.name,
    required this.url,
    this.storeHouseName = '',
  });

  final String name;
  final String url;
  final String storeHouseName;

  RepoRouteItem copyWith({
    String? name,
    String? url,
    String? storeHouseName,
  }) {
    return RepoRouteItem(
      name: name ?? this.name,
      url: url ?? this.url,
      storeHouseName: storeHouseName ?? this.storeHouseName,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'url': url,
        if (storeHouseName.isNotEmpty) 'storeHouseName': storeHouseName,
      };

  factory RepoRouteItem.fromJson(Map<String, dynamic> json) {
    return RepoRouteItem(
      name: (json['name'] ?? '').toString(),
      url: (json['url'] ?? '').toString(),
      storeHouseName: (json['storeHouseName'] ?? '').toString(),
    );
  }
}

class StoreHouseItem {
  const StoreHouseItem({
    required this.name,
    required this.url,
  });

  final String name;
  final String url;

  StoreHouseItem copyWith({
    String? name,
    String? url,
  }) {
    return StoreHouseItem(
      name: name ?? this.name,
      url: url ?? this.url,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'url': url,
      };

  factory StoreHouseItem.fromJson(Map<String, dynamic> json) {
    return StoreHouseItem(
      name: (json['name'] ?? json['sourceName'] ?? '').toString(),
      url: (json['url'] ?? json['sourceUrl'] ?? '').toString(),
    );
  }
}

class MultiRepoConfig {
  const MultiRepoConfig({
    this.rootUrl = '',
    this.storeHouses = const [],
    this.activeStoreHouseIndex = -1,
    this.activeStoreHouseName = '',
    this.activeStoreHouseUrl = '',
    this.routes = const [],
    this.activeRouteIndex = -1,
    this.activeRouteName = '',
    this.activeRouteUrl = '',
  });

  final String rootUrl;
  final List<StoreHouseItem> storeHouses;
  final int activeStoreHouseIndex;
  final String activeStoreHouseName;
  final String activeStoreHouseUrl;
  final List<RepoRouteItem> routes;
  final int activeRouteIndex;
  final String activeRouteName;
  final String activeRouteUrl;

  bool get hasStoreHouses => storeHouses.isNotEmpty;

  /// True when the subscription exposes selectable warehouses (`storeHouse`)
  /// or 2+ routes (`urls`). Single-route configs stay invisible to avoid UI clutter.
  bool get isMultiRepo => routes.length >= 2 || storeHouses.isNotEmpty;

  int get totalOptionCount =>
      routes.isNotEmpty ? routes.length : storeHouses.length;

  StoreHouseItem? get activeStoreHouse {
    if (activeStoreHouseIndex >= 0 &&
        activeStoreHouseIndex < storeHouses.length) {
      return storeHouses[activeStoreHouseIndex];
    }
    if (activeStoreHouseUrl.isNotEmpty) {
      for (final item in storeHouses) {
        if (item.url == activeStoreHouseUrl) return item;
      }
    }
    return null;
  }

  RepoRouteItem? get activeRoute {
    if (activeRouteIndex >= 0 && activeRouteIndex < routes.length) {
      return routes[activeRouteIndex];
    }
    if (activeRouteUrl.isNotEmpty) {
      for (final item in routes) {
        if (item.url == activeRouteUrl) return item;
      }
    }
    return null;
  }

  String get displayLabel {
    final sh = activeStoreHouseName.trim();
    final route = activeRouteName.trim();
    if (sh.isNotEmpty && route.isNotEmpty && sh != route) {
      return '$sh · $route';
    }
    if (route.isNotEmpty) return route;
    if (sh.isNotEmpty) return sh;
    return '多仓订阅（尚未启用）';
  }

  MultiRepoConfig copyWith({
    String? rootUrl,
    List<StoreHouseItem>? storeHouses,
    int? activeStoreHouseIndex,
    String? activeStoreHouseName,
    String? activeStoreHouseUrl,
    List<RepoRouteItem>? routes,
    int? activeRouteIndex,
    String? activeRouteName,
    String? activeRouteUrl,
  }) {
    return MultiRepoConfig(
      rootUrl: rootUrl ?? this.rootUrl,
      storeHouses: storeHouses ?? this.storeHouses,
      activeStoreHouseIndex:
          activeStoreHouseIndex ?? this.activeStoreHouseIndex,
      activeStoreHouseName: activeStoreHouseName ?? this.activeStoreHouseName,
      activeStoreHouseUrl: activeStoreHouseUrl ?? this.activeStoreHouseUrl,
      routes: routes ?? this.routes,
      activeRouteIndex: activeRouteIndex ?? this.activeRouteIndex,
      activeRouteName: activeRouteName ?? this.activeRouteName,
      activeRouteUrl: activeRouteUrl ?? this.activeRouteUrl,
    );
  }

  Map<String, dynamic> toJson() => {
        'rootUrl': rootUrl,
        'storeHouses': storeHouses.map((e) => e.toJson()).toList(),
        'activeStoreHouseIndex': activeStoreHouseIndex,
        'activeStoreHouseName': activeStoreHouseName,
        'activeStoreHouseUrl': activeStoreHouseUrl,
        'routes': routes.map((e) => e.toJson()).toList(),
        'activeRouteIndex': activeRouteIndex,
        'activeRouteName': activeRouteName,
        'activeRouteUrl': activeRouteUrl,
      };

  factory MultiRepoConfig.fromJson(Map<String, dynamic> json) {
    final storeHouses = <StoreHouseItem>[];
    if (json['storeHouses'] is List) {
      for (final item in json['storeHouses'] as List) {
        if (item is Map) {
          final parsed =
              StoreHouseItem.fromJson(Map<String, dynamic>.from(item));
          if (parsed.url.isNotEmpty) {
            storeHouses.add(parsed);
          }
        }
      }
    }
    final routes = <RepoRouteItem>[];
    if (json['routes'] is List) {
      for (final item in json['routes'] as List) {
        if (item is Map) {
          final parsed =
              RepoRouteItem.fromJson(Map<String, dynamic>.from(item));
          if (parsed.url.isNotEmpty) {
            routes.add(parsed);
          }
        }
      }
    }
    return MultiRepoConfig(
      rootUrl: (json['rootUrl'] ?? '').toString(),
      storeHouses: storeHouses,
      activeStoreHouseIndex: json['activeStoreHouseIndex'] is num
          ? (json['activeStoreHouseIndex'] as num).toInt()
          : -1,
      activeStoreHouseName: (json['activeStoreHouseName'] ?? '').toString(),
      activeStoreHouseUrl: (json['activeStoreHouseUrl'] ?? '').toString(),
      routes: routes,
      activeRouteIndex: json['activeRouteIndex'] is num
          ? (json['activeRouteIndex'] as num).toInt()
          : -1,
      activeRouteName: (json['activeRouteName'] ?? '').toString(),
      activeRouteUrl: (json['activeRouteUrl'] ?? '').toString(),
    );
  }
}

class SubscriptionImportResult {
  static const String kJarCompatNotice = '检测到 JAR 源，已做兼容处理';
  static const Duration kJarCompatToastDuration = Duration(milliseconds: 2800);

  const SubscriptionImportResult({
    this.sites = const [],
    this.lives = const [],
    this.skippedJarCount = 0,
    this.adaptedJarCount = 0,
    this.skippedPythonCount = 0,
    this.warnings = const [],
    this.multiRepo,
  });

  SubscriptionImportResult withSelection(
    MultiRepoConfig? config, {
    List<String>? messages,
    int? skippedPython,
    int? adaptedJar,
    List<SiteConfig>? effectiveSites,
  }) =>
      SubscriptionImportResult(
          sites: effectiveSites ?? sites,
          lives: lives,
          skippedJarCount: skippedJarCount,
          adaptedJarCount: adaptedJar ?? adaptedJarCount,
          skippedPythonCount: skippedPython ?? skippedPythonCount,
          warnings: messages ?? warnings,
          multiRepo: config);

  final List<SiteConfig> sites;
  final List<LiveSourceConfig> lives;
  final int skippedJarCount;
  final int adaptedJarCount;
  bool get hasJarCompatibilityApplied =>
      sites.isNotEmpty && (adaptedJarCount > 0 || skippedJarCount > 0);
  final int skippedPythonCount;
  bool get usable => sites.isNotEmpty || lives.isNotEmpty;
  String get loadSummary {
    final skipped = skippedJarCount > 0 ? '（跳过 $skippedJarCount 个安卓 .jar 源）' : '';
    if (sites.isEmpty) {
      final live = lives.isEmpty ? '' : '已切换 ${lives.length} 个直播源，';
      return '$live当前线路无可用跨平台点播站$skipped，已保留原有点播列表';
    }
    if (hasJarCompatibilityApplied) return kJarCompatNotice;
    return '加载 ${sites.length} 个站源，${lives.isEmpty ? '直播沿用原列表' : '同步 ${lives.length} 个直播源'}';
  }

  final List<String> warnings;
  final MultiRepoConfig? multiRepo;

  /// True when the subscription contained Android-only `.jar` spiders and zero
  /// cross-platform playable sites.
  bool get isAndroidJarOnly => !usable && skippedJarCount > 0;

  Map<String, dynamic> toJson() => {
        'sites': sites.map((s) => s.toJson()).toList(),
        'lives': lives.map((l) => l.toJson()).toList(),
        'skippedJarCount': skippedJarCount,
        'adaptedJarCount': adaptedJarCount,
        'skippedPythonCount': skippedPythonCount,
        'warnings': warnings,
        if (multiRepo != null) 'multiRepo': multiRepo!.toJson(),
      };

  factory SubscriptionImportResult.fromJson(Map<String, dynamic> json) {
    final sites = <SiteConfig>[];
    if (json['sites'] is List) {
      for (final item in json['sites'] as List) {
        if (item is Map) {
          sites.add(SiteConfig.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final lives = <LiveSourceConfig>[];
    if (json['lives'] is List) {
      for (final item in json['lives'] as List) {
        if (item is Map) {
          lives.add(LiveSourceConfig.fromJson(Map<String, dynamic>.from(item)));
        }
      }
    }
    final warnings = <String>[];
    if (json['warnings'] is List) {
      for (final item in json['warnings'] as List) {
        warnings.add(item.toString());
      }
    }
    MultiRepoConfig? multiRepo;
    if (json['multiRepo'] is Map) {
      multiRepo = MultiRepoConfig.fromJson(
        Map<String, dynamic>.from(json['multiRepo'] as Map),
      );
    }
    return SubscriptionImportResult(
      sites: sites,
      lives: lives,
      skippedPythonCount: (json['skippedPythonCount'] as num?)?.toInt() ?? 0,
      adaptedJarCount: (json['adaptedJarCount'] as num?)?.toInt() ?? 0,
      skippedJarCount: json['skippedJarCount'] is num
          ? (json['skippedJarCount'] as num).toInt()
          : 0,
      warnings: warnings,
      multiRepo: multiRepo,
    );
  }
}
