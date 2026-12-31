import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';
import 'package:flutter/foundation.dart' show visibleForTesting;

import 'darwin_bound_http.dart';
import 'json_comment_stripper.dart';

/// Socket connection callback signature (injectable for deterministic unit tests).
typedef SocketStartConnectFn = Future<ConnectionTask<Socket>> Function(
  Object host,
  int port, {
  Object? sourceAddress,
});

/// Host lookup callback signature (injectable for deterministic unit tests).
typedef HostLookupFn = Future<List<InternetAddress>> Function(String host);

/// Physical IPv4 interface descriptor.
typedef PhysicalInterfaceInfo = ({String name, InternetAddress address});

/// Physical interface discovery callback (injectable for unit tests).
typedef PhysicalInterfacesFn = Future<List<PhysicalInterfaceInfo>> Function();

/// Darwin `IP_BOUND_IF` HTTP fetch callback (injectable for unit tests).
typedef DarwinBoundFetchFn = Future<DarwinRawHttpResponse> Function({
  required String ip,
  required int port,
  required String hostHeader,
  required String pathAndQuery,
  required String interfaceName,
  required Map<String, String> headers,
  Duration connectTimeout,
  Duration receiveTimeout,
});

/// Darwin `IP_BOUND_IF` HTTPS (TLS 1.3 + SNI) fetch callback (injectable for unit tests).
typedef DarwinBoundTlsFetchFn = Future<DarwinRawHttpResponse> Function({
  required String ip,
  required int port,
  required String hostHeader,
  required String tlsHost,
  required String pathAndQuery,
  required String interfaceName,
  required Map<String, String> headers,
  Duration connectTimeout,
  Duration receiveTimeout,
});

class _DohCacheEntry {
  _DohCacheEntry({
    required this.ips,
    required this.expiresAt,
  });

  final List<String> ips;
  final DateTime expiresAt;
  int cursor = 0;
}

class _WorkingBypassProfile {
  const _WorkingBypassProfile({
    required this.ip,
    required this.userAgent,
    required this.expiresAt,
    this.sourceAddress,
    this.useDarwinBoundIf = false,
    this.useSystemProxy = false,
    this.boundInterfaceName,
  });

  final String ip;
  final String userAgent;
  final DateTime expiresAt;
  final InternetAddress? sourceAddress;
  final bool useDarwinBoundIf;
  final bool useSystemProxy;
  final String? boundInterfaceName;
}

/// 3-layer zero-config DNS-over-HTTPS & physical NIC bypass resolver:
/// 1. **Layer 1 (`findProxy = DIRECT`)**: All DoH & bypass `Dio` clients ignore
///    OS HTTP proxy ports (immune to Shadowrocket/Surge/Clash HTTP sniffing),
///    resolving via `dns.alidns.com` (with `edns_client_subnet` + `doh.pub` +
///    `223.5.5.5` fallback).
/// 2. **Layer 2 (`sourceAddress` binding)**: On all platforms, binds
///    `HttpClient.connectionFactory` (`Socket.startConnect`) to an active
///    physical LAN/cellular IPv4 interface (`en0`/`pdp_ip0`/`wlan0`/`eth*`)
///    to bypass TUN routing hijacks without FFI.
/// 3. **Layer 3 (Darwin `IP_BOUND_IF = 25`)**: On iOS / macOS, if Layer 2 still
///    hits `utun` (`567`/timeout), falls back to non-blocking POSIX socket in
///    `Isolate.run` bound to `en0`/`pdp_ip0` at the XNU kernel layer and caches
///    the working profile for 10 minutes.
class DohResolver {
  DohResolver({
    Dio? directDio,
    Dio? systemDio,
    Dio? dohDio,
    HostLookupFn? lookupHost,
    PhysicalInterfacesFn? discoverInterfaces,
    DarwinBoundFetchFn? darwinBoundFetch,
    DarwinBoundTlsFetchFn? darwinBoundTlsFetch,
    SocketStartConnectFn? socketStartConnect,
    Duration? pass1Budget,
    Duration? edgeDialTimeout,
    bool? enableDarwinBoundIf,
    DateTime Function()? clock,
  })  : _hasCustomDirectDio = directDio != null,
        _hasCustomSystemDio = systemDio != null,
        _hasCustomDiscoverInterfaces = discoverInterfaces != null,
        _directDio = directDio ?? _createDirectDio(),
        _systemDio = systemDio ?? _createSystemDio(),
        _dohDio = dohDio ?? _createDohDio(),
        _lookupHost = lookupHost ??
            ((host) => InternetAddress.lookup(host)
                .timeout(const Duration(milliseconds: 1200))),
        _discoverInterfaces =
            discoverInterfaces ?? discoverPhysicalIpv4Interfaces,
        _darwinBoundFetch = darwinBoundFetch ??
            ((enableDarwinBoundIf ?? (Platform.isIOS || Platform.isMacOS))
                ? DarwinBoundHttp.fetch
                : null),
        _darwinBoundTlsFetch = darwinBoundTlsFetch ??
            ((enableDarwinBoundIf ?? (Platform.isIOS || Platform.isMacOS))
                ? DarwinBoundHttp.fetchTls
                : null),
        _socketStartConnect = socketStartConnect ?? Socket.startConnect,
        _pass1Budget = pass1Budget ?? pass1PhysicalBindBudget,
        _edgeDialTimeout = edgeDialTimeout ?? defaultEdgeDialTimeout,
        _clock = clock ?? DateTime.now;

  static const String alidnsResolveUrl = 'https://dns.alidns.com/resolve';
  static const String alidnsDirectIpUrl = 'https://223.5.5.5/resolve';
  static const String dohPubResolveUrl = 'https://doh.pub/resolve';
  static const String defaultChinaEcs = '223.5.5.0/24';

  static const String defaultUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static const String compatUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/135.0.0.0 Safari/537.36';

  static const Duration cacheTtl = Duration(minutes: 10);
  static const Duration edgeFailCooldown = Duration(seconds: 15);
  static const int maxHostCacheEntries = 128;
  static const int maxSniIpDioEntries = 32;
  static const int maxIpsToTry = 4;
  static const int maxPass1PhysicalBindIps = 2;
  static const Duration pass1PhysicalBindBudget = Duration(seconds: 5);
  static const Duration defaultEdgeDialTimeout = Duration(milliseconds: 3500);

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

  static const List<String> _domesticCloudDriveSuffixes = [
    'quark.cn',
    'uc.cn',
    'ucweb.com',
    '115.com',
    '115cdn.com',
    '115cdn.net',
    'anxia.com',
    'baidupcs.com',
    'baidu.com',
    'bdstatic.com',
    'bcebos.com',
    'aliyundrive.com',
    'alipan.com',
    'aliyuncs.com',
    'alicdn.com',
  ];

  final bool _hasCustomDirectDio;
  final bool _hasCustomSystemDio;
  final bool _hasCustomDiscoverInterfaces;
  final Dio _directDio;
  final Dio _systemDio;
  final Dio _dohDio;
  final HostLookupFn _lookupHost;
  final PhysicalInterfacesFn _discoverInterfaces;
  final DarwinBoundFetchFn? _darwinBoundFetch;
  final DarwinBoundTlsFetchFn? _darwinBoundTlsFetch;
  final SocketStartConnectFn _socketStartConnect;
  final Duration _pass1Budget;
  final Duration _edgeDialTimeout;
  final DateTime Function() _clock;

  final Map<String, _DohCacheEntry> _ipCache = {};
  final Map<String, Future<List<String>>> _inFlightDoh = {};
  final Map<String, _WorkingBypassProfile> _workingProfiles = {};
  final Map<String, int> _edgeRrCursors = {};
  final Map<String, int> _unhealthyEdgeUntilMs = {};
  final Map<String, Dio> _boundDios = {};
  final Map<String, Dio> _sniIpDios = {};
  List<PhysicalInterfaceInfo>? _cachedPhysicalIfaces;
  DateTime? _physicalIfacesExpiresAt;

  static void _putBounded<V>(Map<String, V> map, String key, V value) {
    map.remove(key);
    if (map.length >= maxHostCacheEntries) map.remove(map.keys.first);
    map[key] = value;
  }

  @visibleForTesting
  List<Iterable<String>> get debugHostCacheKeys => [
    _ipCache.keys,
    _workingProfiles.keys,
    _edgeRrCursors.keys,
    _unhealthyEdgeUntilMs.keys,
  ];

  @visibleForTesting
  void debugMarkEdgeUnhealthy(String host, String ip) =>
      _markEdgeIpUnhealthy(host, ip);

  @visibleForTesting
  Dio debugSniIpDio(String host, String ip) => _getSniIpDio(host: host, ip: ip);

  static Dio _createSystemDio() {
    return Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 3),
        receiveTimeout: const Duration(seconds: 5),
        sendTimeout: const Duration(seconds: 3),
        followRedirects: false,
        validateStatus: (_) => true,
      ),
    );
  }

  static Dio _createDirectDio({InternetAddress? sourceAddress}) {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(milliseconds: 2800),
        receiveTimeout: const Duration(seconds: 6),
        sendTimeout: const Duration(milliseconds: 2800),
        followRedirects: false,
        validateStatus: (_) => true,
      ),
    );
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        client.findProxy = (_) => 'DIRECT';
        if (sourceAddress != null) {
          client.connectionFactory = (uri, proxyHost, proxyPort) async {
            final port =
                uri.port > 0 ? uri.port : (uri.scheme == 'https' ? 443 : 80);
            final task = await Socket.startConnect(
              uri.host,
              port,
              sourceAddress: sourceAddress,
            );
            if (uri.scheme.toLowerCase() == 'https') {
              return ConnectionTask.fromSocket(
                task.socket.then(
                  (sock) => SecureSocket.secure(sock, host: uri.host),
                ),
                task.cancel,
              );
            }
            return task;
          };
        }
        return client;
      },
    );
    return dio;
  }

  /// Creates a `Dio` instance whose `HttpClient.connectionFactory` dials the
  /// DoH-resolved [ip] directly (optionally bound to physical [sourceAddress],
  /// e.g. `pdp_ip0` `100.64.x.x` or `en0`), while preserving the original
  /// `https://domain/...` TLS SNI and certificate verification via
  /// `SecureSocket.secure(..., host: uri.host)`.
  static Dio createSniIpDio({
    required String host,
    required String ip,
    InternetAddress? sourceAddress,
  }) {
    final targetHostLower = host.trim().toLowerCase();
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(milliseconds: 2800),
        receiveTimeout: const Duration(seconds: 6),
        sendTimeout: const Duration(milliseconds: 2800),
        followRedirects: false,
        validateStatus: (_) => true,
      ),
    );
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () {
        final client = HttpClient();
        client.findProxy = (_) => 'DIRECT';
        client.connectionFactory = (uri, proxyHost, proxyPort) async {
          final port =
              uri.port > 0 ? uri.port : (uri.scheme == 'https' ? 443 : 80);
          final connectTarget =
              uri.host.toLowerCase() == targetHostLower ? ip : uri.host;
          final task = await Socket.startConnect(
            connectTarget,
            port,
            sourceAddress: sourceAddress,
          );
          if (uri.scheme.toLowerCase() == 'https') {
            return ConnectionTask.fromSocket(
              task.socket.then(
                (sock) => SecureSocket.secure(sock, host: uri.host),
              ),
              task.cancel,
            );
          }
          return task;
        };
        return client;
      },
    );
    return dio;
  }

  static Dio _createDohDio() {
    final dio = Dio(
      BaseOptions(
        connectTimeout: const Duration(seconds: 3),
        receiveTimeout: const Duration(seconds: 3),
        sendTimeout: const Duration(seconds: 3),
        responseType: ResponseType.plain,
        validateStatus: (status) =>
            status != null && status >= 200 && status < 400,
      ),
    );
    dio.httpClientAdapter = IOHttpClientAdapter(
      createHttpClient: () => HttpClient()..findProxy = (_) => 'DIRECT',
    );
    return dio;
  }

  Dio _getBoundDio(InternetAddress sourceAddress) {
    return _boundDios.putIfAbsent(
      sourceAddress.address,
      () => _createDirectDio(sourceAddress: sourceAddress),
    );
  }

  Dio _getSniIpDio({
    required String host,
    required String ip,
    InternetAddress? sourceAddress,
  }) {
    final key = '${host.toLowerCase()}|$ip|${sourceAddress?.address ?? ""}';
    final existing = _sniIpDios.remove(key);
    if (existing != null) {
      _sniIpDios[key] = existing;
      return existing;
    }
    if (_sniIpDios.length >= maxSniIpDioEntries) {
      final evicted = _sniIpDios.remove(_sniIpDios.keys.first);
      evicted?.close(force: true);
    }
    final created = createSniIpDio(
      host: host,
      ip: ip,
      sourceAddress: sourceAddress,
    );
    _sniIpDios[key] = created;
    return created;
  }

  /// Returns `true` when [ip] is a valid local IPv4 address for a physical
  /// network interface (`en0`, `pdp_ip0`, `wlan0`, `eth*`).
  /// Crucially preserves `100.64.0.0/10` (RFC 6598 CGNAT) used by Chinese
  /// 4G/5G/5GA mobile carriers on `pdp_ip0`, while rejecting loopback,
  /// link-local, multicast, and VPN Fake-IP pools (`198.18.0.0/15`, `240.0.0.0/4`).
  static bool isUsablePhysicalInterfaceIp(String ip) {
    final parts = ip.trim().split('.');
    if (parts.length != 4) return false;
    final b0 = int.tryParse(parts[0]);
    final b1 = int.tryParse(parts[1]);
    final b2 = int.tryParse(parts[2]);
    final b3 = int.tryParse(parts[3]);
    if (b0 == null || b1 == null || b2 == null || b3 == null) return false;
    if (b0 < 0 ||
        b0 > 255 ||
        b1 < 0 ||
        b1 > 255 ||
        b2 < 0 ||
        b2 > 255 ||
        b3 < 0 ||
        b3 > 255) {
      return false;
    }
    if (b0 == 0 || b0 == 127) return false;
    if (b0 == 169 && b1 == 254) return false;
    if (b0 == 198 && (b1 == 18 || b1 == 19)) return false;
    if (b0 >= 224) return false;
    return true;
  }

  /// Returns `true` when [host] belongs to a domestic Chinese cloud-drive API
  /// or CDN domain (`*.quark.cn`, `*.uc.cn`, `*.baidupcs.com`, `*.baidu.com`,
  /// `*.aliyundrive.com`, `*.alicdn.com`, etc.) that must always bypass system
  /// HTTP proxies / Clash TUN and connect directly to domestic edge nodes.
  static bool isDomesticCloudDriveHost(String host) {
    final clean = host.trim().toLowerCase();
    if (clean.isEmpty) return false;
    for (final suffix in _domesticCloudDriveSuffixes) {
      if (clean == suffix || clean.endsWith('.$suffix')) {
        return true;
      }
    }
    return false;
  }

  /// Returns the `HttpClient.findProxy` directive for [uri]:
  /// - Always `'DIRECT'` when [directAll] is true, for loopback hosts, or for
  ///   domestic cloud-drive API/CDN domains (`*.quark.cn`, `*.uc.cn`,
  ///   `*.baidupcs.com`, `*.baidu.com`, `*.aliyundrive.com`, `*.alicdn.com`).
  /// - Otherwise delegates to `HttpClient.findProxyFromEnvironment(uri)`.
  static String proxyDirectiveForUri(Uri uri, {bool directAll = false}) {
    final host = uri.host.trim().toLowerCase();
    if (directAll ||
        host.isEmpty ||
        host == 'localhost' ||
        host == '127.0.0.1' ||
        host == '::1' ||
        isDomesticCloudDriveHost(host)) {
      return 'DIRECT';
    }
    return HttpClient.findProxyFromEnvironment(uri);
  }

  static bool isVirtualInterfaceName(String name) {
    final lower = name.trim().toLowerCase();
    if (lower.isEmpty) return true;
    if (_virtualIfacePrefixes.any(lower.startsWith)) return true;
    if (_virtualIfaceKeywords.any(lower.contains)) return true;
    if (RegExp(r'(?:^|[\s\-_()./])meta(?:$|[\s\-_()./])').hasMatch(lower)) {
      return true;
    }
    return false;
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
      final nameLower = entry.name.trim().toLowerCase();
      if (nameLower.isEmpty) continue;
      if (isVirtualInterfaceName(nameLower)) continue;
      if (entry.address.type != InternetAddressType.IPv4) continue;
      final ip = entry.address.address.trim();
      if (!isUsablePhysicalInterfaceIp(ip)) continue;
      candidates.add(entry);
    }
    candidates.sort(
      (a, b) => _ifaceRank(a.name).compareTo(_ifaceRank(b.name)),
    );
    return candidates;
  }

  /// Discovers active physical IPv4 interfaces (excluding VPN `utun`/`tun`/`wg`/
  /// `wintun`/`clash`/`mihomo`/`sing-box`/`meta`/`nekoray`/`v2ray`, loopback,
  /// link-local, and Fake-IP ranges, while preserving 5G/4G CGNAT `100.64.0.0/10`
  /// on `pdp_ip0`), ordered by priority
  /// (`en0` -> `pdp_ip0` -> `wlan0` -> `eth*` -> `Wi-Fi`/`以太网` -> others).
  static Future<List<PhysicalInterfaceInfo>> discoverPhysicalIpv4Interfaces() async {
    try {
      final interfaces = await NetworkInterface.list(
        type: InternetAddressType.IPv4,
        includeLoopback: false,
      );
      final flattened = <PhysicalInterfaceInfo>[];
      for (final iface in interfaces) {
        for (final addr in iface.addresses) {
          flattened.add((name: iface.name, address: addr));
        }
      }
      return filterPhysicalIpv4Interfaces(flattened);
    } catch (_) {
      return const [];
    }
  }

  /// Picks and caches (60s) the highest-priority physical LAN/cellular IPv4
  /// interface address for direct `Socket.startConnect(sourceAddress: ...)`
  /// binding across Windows, macOS, Linux, and mobile.
  Future<InternetAddress?> pickPreferredPhysicalIpv4({
    bool forceRefresh = false,
  }) async {
    final now = _clock();
    if (!forceRefresh &&
        _cachedPhysicalIfaces != null &&
        _physicalIfacesExpiresAt != null &&
        now.isBefore(_physicalIfacesExpiresAt!)) {
      return _cachedPhysicalIfaces!.isNotEmpty
          ? _cachedPhysicalIfaces!.first.address
          : null;
    }
    try {
      final list = await _discoverInterfaces();
      _cachedPhysicalIfaces = list;
      _physicalIfacesExpiresAt = now.add(const Duration(seconds: 60));
      return list.isNotEmpty ? list.first.address : null;
    } catch (_) {
      return null;
    }
  }

  /// Configures [client] so domestic cloud-drive APIs and CDN streams always
  /// bypass system HTTP proxies (`findProxy = DIRECT`), resolve authentic
  /// domestic CDN IPs via AliDoH/DNSPod (immune to Clash Fake-IP `198.18/15`),
  /// and bind to a physical LAN IPv4 `sourceAddress` when available (with
  /// seamless fallback to unbound connect).
  void configureDirectHttpClient(
    HttpClient client, {
    bool directAll = false,
  }) {
    client.findProxy = (uri) => proxyDirectiveForUri(uri, directAll: directAll);
    client.connectionFactory = (uri, proxyHost, proxyPort) {
      return _openCloudAwareConnection(
        uri,
        proxyHost: proxyHost,
        proxyPort: proxyPort,
      );
    };
  }

  Future<ConnectionTask<Socket>> _openCloudAwareConnection(
    Uri uri, {
    String? proxyHost,
    int? proxyPort,
  }) async {
    final host = uri.host.trim();
    final port = uri.port > 0 ? uri.port : (uri.scheme == 'https' ? 443 : 80);
    final isHttps = uri.scheme.toLowerCase() == 'https';

    // Respect explicit proxy forwarding for non-cloud hosts when requested.
    if (proxyHost != null && proxyHost.isNotEmpty) {
      return _socketStartConnect(proxyHost, proxyPort ?? 80);
    }

    // Fast path for loopback / non-cloud hosts: zero extra DNS/DoH overhead.
    if (!isDomesticCloudDriveHost(host)) {
      final task = await _socketStartConnect(host, port);
      if (!isHttps) return task;
      return ConnectionTask.fromSocket(
        task.socket.then((sock) => SecureSocket.secure(sock, host: host)),
        task.cancel,
      );
    }

    var cancelled = false;
    ConnectionTask<Socket>? activeTask;

    Future<Socket> dialDirect() async {
      Future<Socket> attemptDial(
        Object connectHost, {
        InternetAddress? sourceAddress,
        Duration? timeout,
      }) async {
        final effectiveTimeout = timeout ?? _edgeDialTimeout;
        if (cancelled) {
          throw const SocketException('Connection cancelled');
        }
        final task = await _socketStartConnect(
          connectHost,
          port,
          sourceAddress: sourceAddress,
        );
        activeTask = task;
        try {
          final sock = await task.socket.timeout(effectiveTimeout);
          if (cancelled) {
            sock.destroy();
            throw const SocketException('Connection cancelled');
          }
          if (!isHttps) return sock;
          final Socket tls;
          try {
            tls = await SecureSocket.secure(sock, host: host)
                .timeout(effectiveTimeout);
          } catch (_) {
            try {
              sock.destroy();
            } catch (_) {}
            rethrow;
          }
          if (cancelled) {
            tls.destroy();
            throw const SocketException('Connection cancelled');
          }
          return tls;
        } catch (_) {
          try {
            task.cancel();
          } catch (_) {}
          rethrow;
        } finally {
          if (identical(activeTask, task)) {
            activeTask = null;
          }
        }
      }

      // 1. Resolve authentic domestic CDN IP via DoH (cached 10 min, in-flight deduplicated).
      List<String> dohIps = const [];
      try {
        dohIps = await resolveA(host).timeout(
          const Duration(milliseconds: 1600),
          onTimeout: () => const [],
        );
      } catch (_) {
        dohIps = const [];
      }

      final physIpv4 = await pickPreferredPhysicalIpv4();
      final hostKey = host.toLowerCase();
      final orderedIps = nextRoundRobinIps(hostKey, dohIps);

      // 2. Distribute concurrent cloud connections across all healthy DoH edge
      // IPv4/IPv6 nodes via per-host Round-Robin (preserving single-IP behavior),
      // failing over automatically to the next edge IP on connect/TLS timeout.
      if (orderedIps.isNotEmpty) {
        final candidates = orderedIps.length > maxIpsToTry
            ? orderedIps.sublist(0, maxIpsToTry)
            : orderedIps;

        if (candidates.length == 1) {
          final onlyIp = candidates.first;
          final isIpv4 = !onlyIp.contains(':');
          if (physIpv4 != null && isIpv4) {
            try {
              return await attemptDial(onlyIp, sourceAddress: physIpv4);
            } catch (_) {
              if (cancelled) rethrow;
            }
          }
          try {
            return await attemptDial(onlyIp);
          } catch (_) {
            if (cancelled) rethrow;
            _advanceCursor(hostKey);
          }
        } else {
          // Pass 1: physical LAN IPv4 binding across at most `min(2, ipv4s)`
          // edge candidates within a strict total budget (`<= 5s`) so a broken
          // NIC route never exhausts the outer 12s connectTimeout before Pass 2.
          if (physIpv4 != null) {
            final ipv4Candidates = [
              for (final ip in candidates)
                if (!ip.contains(':')) ip,
            ];
            final pass1Ips = ipv4Candidates.length > maxPass1PhysicalBindIps
                ? ipv4Candidates.sublist(0, maxPass1PhysicalBindIps)
                : ipv4Candidates;
            final pass1DeadlineMs =
                _clock().millisecondsSinceEpoch + _pass1Budget.inMilliseconds;
            final failedPhysIps = <String>[];
            for (final edgeIp in pass1Ips) {
              final remainingMs =
                  pass1DeadlineMs - _clock().millisecondsSinceEpoch;
              if (remainingMs <= 0) break;
              final dialTimeoutMs =
                  min(_edgeDialTimeout.inMilliseconds, remainingMs);
              try {
                final sock = await attemptDial(
                  edgeIp,
                  sourceAddress: physIpv4,
                  timeout: Duration(milliseconds: dialTimeoutMs),
                );
                for (final badIp in failedPhysIps) {
                  _markEdgeIpUnhealthy(hostKey, badIp);
                }
                _clearEdgeIpUnhealthy(hostKey, edgeIp);
                return sock;
              } catch (_) {
                if (cancelled) rethrow;
                failedPhysIps.add(edgeIp);
              }
            }
          }

          // Pass 2: unbound direct dial across IPv4/IPv6 edge candidates.
          for (final edgeIp in candidates) {
            try {
              final sock = await attemptDial(edgeIp);
              _clearEdgeIpUnhealthy(hostKey, edgeIp);
              return sock;
            } catch (_) {
              if (cancelled) rethrow;
              _markEdgeIpUnhealthy(hostKey, edgeIp);
              _advanceCursor(hostKey);
            }
          }
        }
      }

      // 3. Fallback B: Hostname with physical sourceAddress (if system DNS isn't Fake-IP).
      if (physIpv4 != null) {
        final hijacked = await isHostHijackedToFakeIp(host);
        if (!hijacked && !cancelled) {
          try {
            return await attemptDial(host, sourceAddress: physIpv4);
          } catch (_) {
            if (cancelled) rethrow;
          }
        }
      }

      // 4. Final fallback: standard OS connect.
      return attemptDial(host, timeout: const Duration(seconds: 10));
    }

    return ConnectionTask.fromSocket(
      dialDirect(),
      () {
        cancelled = true;
        try {
          activeTask?.cancel();
        } catch (_) {}
      },
    );
  }

  static int _ifaceRank(String name) {
    final lower = name.trim().toLowerCase();
    if (lower == 'en0') return 0;
    if (lower == 'pdp_ip0') return 1;
    if (lower == 'wlan0') return 2;
    if (lower.startsWith('eth')) return 3;
    if (lower == 'en1') return 4;
    if (lower.contains('wi-fi') || lower.contains('wifi') || lower == 'wlan') {
      return 5;
    }
    if (lower.contains('ethernet') || lower.contains('以太网')) return 6;
    if (lower.startsWith('en')) return 7;
    if (lower.startsWith('pdp_ip')) return 8;
    return 20;
  }

  /// Returns true when [ip] falls inside common VPN/TUN Fake-IP CIDRs:
  /// - `198.18.0.0/15` (Clash / Mihomo)
  /// - `240.0.0.0/4` (Shadowrocket / Surge / Loon / Quantumult X)
  /// - `100.64.0.0/10` (CGNAT / VPN TUN)
  static bool isFakeIp(String ip) {
    final parts = ip.trim().split('.');
    if (parts.length != 4) return false;
    final b0 = int.tryParse(parts[0]);
    final b1 = int.tryParse(parts[1]);
    final b2 = int.tryParse(parts[2]);
    final b3 = int.tryParse(parts[3]);
    if (b0 == null || b1 == null || b2 == null || b3 == null) return false;
    if (b0 < 0 ||
        b0 > 255 ||
        b1 < 0 ||
        b1 > 255 ||
        b2 < 0 ||
        b2 > 255 ||
        b3 < 0 ||
        b3 > 255) {
      return false;
    }
    if (b0 == 198 && (b1 == 18 || b1 == 19)) return true;
    if (b0 >= 240) return true;
    if (b0 == 100 && b1 >= 64 && b1 <= 127) return true;
    return false;
  }

  /// Returns true for valid, globally routable IPv4 literals (rejecting
  /// Fake-IP, CGNAT, RFC1918 private, loopback, and link-local addresses).
  static bool isPublicIpv4(String ip) {
    final parts = ip.trim().split('.');
    if (parts.length != 4) return false;
    final octets = <int>[];
    for (final p in parts) {
      final v = int.tryParse(p);
      if (v == null || v < 0 || v > 255) return false;
      octets.add(v);
    }
    final a = octets[0];
    final b = octets[1];
    if (a == 0 || a == 10 || a == 127) return false;
    if (a == 100 && b >= 64 && b <= 127) return false;
    if (a == 169 && b == 254) return false;
    if (a == 172 && b >= 16 && b <= 31) return false;
    if (a == 192 && b == 168) return false;
    if (a == 198 && (b == 18 || b == 19)) return false;
    if (a >= 224) return false;
    return true;
  }

  /// Returns true for valid, globally routable IPv6 literals (rejecting
  /// loopback, link-local, multicast, unspecified, ULA `fc00::/7`, and
  /// documentation `2001:db8::/32`).
  static bool isPublicIpv6(String ip) {
    final trimmed = ip.trim();
    if (!trimmed.contains(':')) return false;
    final addr = InternetAddress.tryParse(trimmed);
    if (addr == null || addr.type != InternetAddressType.IPv6) return false;
    if (addr.isLoopback || addr.isLinkLocal || addr.isMulticast) return false;
    final raw = addr.rawAddress;
    if (raw.length != 16) return false;
    if (raw.every((b) => b == 0)) return false;
    if ((raw[0] & 0xfe) == 0xfc) return false;
    if (raw[0] == 0x20 &&
        raw[1] == 0x01 &&
        raw[2] == 0x0d &&
        raw[3] == 0xb8) {
      return false;
    }
    return true;
  }

  /// Parses AliDoH / DNSPod JSON (`{"Answer":[{"type":1|28,"data":"..."}]}`)
  /// into deduplicated public IPv4/IPv6 edge strings.
  static List<String> parseDohJson(dynamic decoded) {
    if (decoded is! Map) return const [];
    final answers = decoded['Answer'];
    if (answers is! List || answers.isEmpty) return const [];

    final ips = <String>[];
    final seen = <String>{};
    for (final item in answers) {
      if (item is! Map) continue;
      final type = item['type'];
      final isA = type == 1 || type?.toString() == '1';
      final isAaaa = type == 28 || type?.toString() == '28';
      if (!isA && !isAaaa) continue;
      final data = (item['data'] ?? '').toString().trim();
      final valid = isA ? isPublicIpv4(data) : isPublicIpv6(data);
      if (valid && seen.add(data)) {
        ips.add(data);
      }
    }
    return ips;
  }

  /// Detects any HTTP error/WAF status (`< 200` or `>= 400`, including
  /// `404`, `500`, `502`, `567`, `403`) as well as EdgeOne / `MCP_VCLOUD_LIVE`
  /// challenge bodies so drifted-DNS / WAF blocks are never cached.
  static bool isBlockedResponse({int? statusCode, String? body}) {
    if (statusCode == null || statusCode < 200 || statusCode >= 400) {
      return true;
    }
    final text = body ?? '';
    if (text.contains('MCP_VCLOUD_LIVE')) return true;
    if (text.contains('TencentEdgeOne')) return true;
    if (text.contains('EdgeOne') && text.contains('567')) return true;
    return false;
  }

  /// Returns true when [host] currently has an active DoH / physical-NIC bypass profile.
  bool isHostBypassed(String host) {
    final key = host.trim().toLowerCase();
    final profile = _workingProfiles[key];
    if (profile == null || profile.useSystemProxy) return false;
    if (_clock().isAfter(profile.expiresAt)) {
      _workingProfiles.remove(key);
      return false;
    }
    return true;
  }

  /// Checks via system DNS whether [host] currently resolves into a Fake-IP range.
  Future<bool> isHostHijackedToFakeIp(String host) async {
    final clean = host.trim();
    if (clean.isEmpty || isPublicIpv4(clean)) return false;
    if (isFakeIp(clean)) return true;
    try {
      final addrs = await _lookupHost(clean);
      for (final addr in addrs) {
        if (addr.type == InternetAddressType.IPv4 && isFakeIp(addr.address)) {
          return true;
        }
      }
    } catch (_) {
      // Ignore DNS lookup failure; caller can still fall back on request error.
    }
    return false;
  }

  /// Resolves [host] A records via AliDoH (`dns.alidns.com`, plus domestic ECS
  /// & `223.5.5.5` direct IP fallback) and `doh.pub`, caching for 10 minutes
  /// with in-flight deduplication across concurrent workers.
  Future<List<String>> resolveA(
    String host, {
    bool forceRefresh = false,
  }) async {
    final key = host.trim().toLowerCase();
    if (key.isEmpty) return const [];
    if (isPublicIpv4(key)) return [key];

    final now = _clock();
    final cached = _ipCache[key];
    if (!forceRefresh && cached != null && now.isBefore(cached.expiresAt)) {
      _putBounded(_ipCache, key, cached);
      return _rotatedIps(cached);
    }

    if (!forceRefresh) {
      final inflight = _inFlightDoh[key];
      if (inflight != null) return inflight;
    }

    final future = _doResolveA(key);
    _inFlightDoh[key] = future;
    try {
      return await future;
    } finally {
      if (identical(_inFlightDoh[key], future)) {
        _inFlightDoh.remove(key);
      }
    }
  }

  Future<List<String>> _doResolveA(String key) async {
    var ips = await _queryDohEndpoint(alidnsResolveUrl, key);
    if (ips.isEmpty) {
      ips = await _queryDohEndpoint(
        alidnsResolveUrl,
        key,
        extraParams: const {'edns_client_subnet': defaultChinaEcs},
      );
    }
    if (ips.isEmpty) {
      ips = await _queryDohEndpoint(dohPubResolveUrl, key);
    }
    if (ips.isEmpty) {
      ips = await _queryDohEndpoint(alidnsDirectIpUrl, key);
    }

    if (ips.isNotEmpty) {
      _putBounded(_ipCache, key, _DohCacheEntry(
        ips: ips,
        expiresAt: _clock().add(cacheTtl),
      ));
    }
    return ips;
  }

  Future<List<String>> _queryDohEndpoint(
    String endpoint,
    String host, {
    Map<String, String>? extraParams,
  }) async {
    try {
      final resp = await _dohDio.get<String>(
        endpoint,
        queryParameters: {
          'name': host,
          'type': 'A',
          ...?extraParams,
        },
        options: Options(responseType: ResponseType.plain),
      );
      final raw = resp.data ?? '';
      if (raw.trim().isEmpty) return const [];
      final decoded = _decodeJsonLenient(raw);
      return parseDohJson(decoded);
    } catch (_) {
      return const [];
    }
  }

  dynamic _decodeJsonLenient(String raw) {
    var s = raw.trim();
    if (s.startsWith('\uFEFF')) s = s.substring(1);
    s = JsonCommentStripper.strip(s).trim();
    if (s.isEmpty) return null;
    return jsonDecode(s);
  }

  /// Rotates [ips] using a per-host monotonically advancing Round-Robin cursor
  /// so concurrent connections spread evenly across healthy IPv4/IPv6 edge
  /// nodes instead of pinning every socket to `ips.first`.
  ///
  /// Temporarily failed edge IPs (within [edgeFailCooldown]) are placed at the
  /// tail as last-resort fallbacks; single-IP lists are returned unchanged.
  List<String> nextRoundRobinIps(String host, List<String> ips) {
    if (ips.length <= 1) return ips;
    final key = host.trim().toLowerCase();
    final nowMs = _clock().millisecondsSinceEpoch;
    final healthy = <String>[];
    final cooledDown = <String>[];
    for (final ip in ips) {
      final edge = '$key|$ip';
      final until = _unhealthyEdgeUntilMs[edge] ?? 0;
      if (until > nowMs) {
        cooledDown.add(ip);
      } else {
        if (until > 0) _unhealthyEdgeUntilMs.remove(edge);
        healthy.add(ip);
      }
    }
    final active = healthy.isNotEmpty ? healthy : ips;
    final current = _edgeRrCursors[key] ?? 0;
    final start = current % active.length;
    _putBounded(_edgeRrCursors, key, (current + 1) & 0x3FFFFFFF);
    return [
      for (var i = 0; i < active.length; i++)
        active[(start + i) % active.length],
      if (healthy.isNotEmpty) ...cooledDown,
    ];
  }

  void _markEdgeIpUnhealthy(String hostKey, String ip) {
    final until = _clock().millisecondsSinceEpoch + edgeFailCooldown.inMilliseconds;
    _putBounded(_unhealthyEdgeUntilMs, '$hostKey|$ip', until);
  }

  void _clearEdgeIpUnhealthy(String hostKey, String ip) {
    _unhealthyEdgeUntilMs.remove('$hostKey|$ip');
  }

  List<String> _rotatedIps(_DohCacheEntry entry) {
    final len = entry.ips.length;
    if (len <= 1) return entry.ips;
    final start = entry.cursor % len;
    return [
      for (var i = 0; i < len; i++) entry.ips[(start + i) % len],
    ];
  }

  void _advanceCursor(String hostKey) {
    final entry = _ipCache[hostKey];
    if (entry != null && entry.ips.isNotEmpty) {
      entry.cursor = (entry.cursor + 1) % entry.ips.length;
    }
  }

  /// Fetches UTF-8 text from [url] using 3-layer bypass (`findProxy = DIRECT`,
  /// physical `sourceAddress` binding, and Darwin `IP_BOUND_IF` fallback).
  Future<String> getTextWithBypass(
    String url, {
    Map<String, String>? headers,
    Duration? receiveTimeout,
    bool forceBypass = false,
  }) async {
    final result = await _requestWithBypass<String>(
      url,
      responseType: ResponseType.plain,
      headers: headers,
      receiveTimeout: receiveTimeout,
      forceBypass: forceBypass,
    );
    return result.data;
  }

  /// Fetches raw bytes (e.g. poster images) from [url] with 3-layer bypass.
  Future<({Uint8List bytes, String contentType, int statusCode})>
      getBytesWithBypass(
    String url, {
    Map<String, String>? headers,
    Duration? receiveTimeout,
    bool forceBypass = false,
  }) async {
    final result = await _requestWithBypass<List<int>>(
      url,
      responseType: ResponseType.bytes,
      headers: headers,
      receiveTimeout: receiveTimeout,
      forceBypass: forceBypass,
    );
    return (
      bytes: Uint8List.fromList(result.data),
      contentType: result.contentType,
      statusCode: result.statusCode,
    );
  }

  Future<({T data, String contentType, int statusCode})> _requestWithBypass<T>(
    String url, {
    required ResponseType responseType,
    Map<String, String>? headers,
    Duration? receiveTimeout,
    bool forceBypass = false,
  }) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || uri.host.isEmpty) {
      return _executeDirect<T>(
        url,
        responseType: responseType,
        headers: headers ?? const {},
        receiveTimeout: receiveTimeout,
      );
    }

    final hostKey = uri.host.toLowerCase();
    final now = _clock();
    final callerHeaders = Map<String, String>.from(headers ?? const {});

    // 1. Fast path: reuse verified working profile (system proxy, Layer 2 IP+SNI, or Layer 3 IP_BOUND_IF).
    final cachedProfile = _workingProfiles[hostKey];
    if (cachedProfile != null && now.isBefore(cachedProfile.expiresAt)) {
      _putBounded(_workingProfiles, hostKey, cachedProfile);
      try {
        final ua = callerHeaders['User-Agent'] ?? cachedProfile.userAgent;
        if (cachedProfile.useSystemProxy) {
          return await _executeDirect<T>(
            url,
            dio: _systemDio,
            responseType: responseType,
            headers: {...callerHeaders, 'User-Agent': ua},
            receiveTimeout: receiveTimeout,
          );
        }
        if (cachedProfile.useDarwinBoundIf &&
            cachedProfile.boundInterfaceName != null) {
          final isHttps = uri.scheme.toLowerCase() == 'https';
          if ((!isHttps && _darwinBoundFetch != null) ||
              (isHttps && _darwinBoundTlsFetch != null)) {
            return await _executeDarwinBoundRequest<T>(
              originalUri: uri,
              ip: cachedProfile.ip,
              interfaceName: cachedProfile.boundInterfaceName!,
              userAgent: ua,
              callerHeaders: callerHeaders,
              responseType: responseType,
              receiveTimeout: receiveTimeout,
            );
          }
        }
        return await _executeIpRequest<T>(
          originalUri: uri,
          ip: cachedProfile.ip,
          userAgent: ua,
          callerHeaders: callerHeaders,
          responseType: responseType,
          sourceAddress: cachedProfile.sourceAddress,
          receiveTimeout: receiveTimeout,
        );
      } on DohRouteNotFoundException {
        rethrow;
      } on _DohBlockedException catch (e) {
        // Cached profile already verified the host IP works; a 404/410 sub-route
        // is a genuine route miss, not WAF blocking — keep the working profile.
        if (e.statusCode == 404 || e.statusCode == 410) {
          throw DohRouteNotFoundException(statusCode: e.statusCode, url: e.url);
        }
        _workingProfiles.remove(hostKey);
        _advanceCursor(hostKey);
      } catch (_) {
        _workingProfiles.remove(hostKey);
        _advanceCursor(hostKey);
      }
    }

    // 2. Fast-try normal or system/VPN path unless `forceBypass` is set.
    final isHttps = uri.scheme.toLowerCase() == 'https';
    final hijacked = forceBypass || await isHostHijackedToFakeIp(uri.host);
    Object? directError;
    if (!hijacked) {
      try {
        return await _executeDirect<T>(
          url,
          responseType: responseType,
          headers: callerHeaders,
          receiveTimeout: receiveTimeout,
        );
      } on DohRouteNotFoundException {
        rethrow;
      } on _DohBlockedException catch (e) {
        // Raw IP hosts cannot suffer DNS drift, and un-hijacked HTTPS sites
        // that return 404/410 via TLS are genuine route misses.
        if ((e.statusCode == 404 || e.statusCode == 410) &&
            (isPublicIpv4(uri.host) || isHttps)) {
          throw DohRouteNotFoundException(statusCode: e.statusCode, url: e.url);
        }
        directError = e;
        final callerUa = (callerHeaders['User-Agent'] ?? '').trim();
        if (callerUa != compatUserAgent) {
          try {
            return await _executeDirect<T>(
              url,
              responseType: responseType,
              headers: {
                ...callerHeaders,
                'User-Agent': compatUserAgent,
              },
              receiveTimeout: receiveTimeout,
            );
          } on DohRouteNotFoundException {
            rethrow;
          } catch (e2) {
            directError = e2;
          }
        }
      } catch (e) {
        directError = e;
      }
    } else if (!forceBypass &&
        isHttps &&
        (!_hasCustomDirectDio || _hasCustomSystemDio)) {
      // Under VPN Fake-IP (e.g. 5G + Shadowrocket/Clash/Surge), many HTTPS
      // sites (including GFW-blocked APIs & Cloudflare mirrors) respond in
      // 0.8–2.5s over the user's fast system proxy/VPN channel. Fast-try it
      // once before switching to DoH + physical NIC (`pdp_ip0`/`en0`) + SNI.
      try {
        final ua = (callerHeaders['User-Agent'] ?? '').trim().isNotEmpty
            ? callerHeaders['User-Agent']!.trim()
            : compatUserAgent;
        final res = await _executeDirect<T>(
          url,
          dio: _systemDio,
          responseType: responseType,
          headers: {...callerHeaders, 'User-Agent': ua},
          receiveTimeout: receiveTimeout ?? const Duration(seconds: 5),
        );
        _putBounded(_workingProfiles, hostKey, _WorkingBypassProfile(
          ip: '',
          userAgent: ua,
          useSystemProxy: true,
          expiresAt: _clock().add(cacheTtl),
        ));
        return res;
      } on DohRouteNotFoundException {
        rethrow;
      } on _DohBlockedException catch (e) {
        if (e.statusCode == 404 || e.statusCode == 410) {
          throw DohRouteNotFoundException(statusCode: e.statusCode, url: e.url);
        }
        directError = e;
      } catch (e) {
        directError = e;
      }
    }

    // 3. DoH IP resolution + Layer 2 (physical `pdp_ip0`/`en0` + full TLS SNI)
    //    + Layer 3 (Darwin `IP_BOUND_IF = 25` for both HTTP & HTTPS).
    final hadCachedIps = _ipCache.containsKey(hostKey);
    var ips = await resolveA(uri.host);
    if (ips.isEmpty && hadCachedIps) {
      ips = await resolveA(uri.host, forceRefresh: true);
    }
    if (ips.isEmpty) {
      if (directError != null) throw directError;
      throw DioException(
        requestOptions: RequestOptions(path: url),
        message: 'DoH resolution returned no public IP for ${uri.host}',
      );
    }

    final physicalIfaces =
        (_hasCustomDirectDio && !_hasCustomDiscoverInterfaces)
            ? const <PhysicalInterfaceInfo>[]
            : await _discoverInterfaces();
    final sourceAddrs = <InternetAddress>[];
    final seenAddrs = <String>{};
    for (final p in physicalIfaces) {
      if (seenAddrs.add(p.address.address)) {
        sourceAddrs.add(p.address);
        if (sourceAddrs.length >= 2) break;
      }
    }

    Object? lastError = directError;
    final limit = min(ips.length, maxIpsToTry);
    final callerUa = (callerHeaders['User-Agent'] ?? '').trim();
    final uaCandidates = <String>[
      compatUserAgent,
      if (callerUa.isNotEmpty && callerUa != compatUserAgent)
        callerUa
      else if (callerUa.isEmpty)
        defaultUserAgent,
    ];

    // Layer 2 pass: DoH IP + physical sourceAddress (`pdp_ip0` / `en0`) with
    // full HTTPS TLS SNI, falling back to unbound direct IP if needed.
    for (var i = 0; i < limit; i++) {
      final ip = ips[i];
      for (final ua in uaCandidates) {
        for (final sourceAddr in sourceAddrs) {
          try {
            final res = await _executeIpRequest<T>(
              originalUri: uri,
              ip: ip,
              userAgent: ua,
              callerHeaders: callerHeaders,
              responseType: responseType,
              sourceAddress: sourceAddr,
              receiveTimeout: receiveTimeout,
            );
            _putBounded(_workingProfiles, hostKey, _WorkingBypassProfile(
              ip: ip,
              userAgent: ua,
              sourceAddress: sourceAddr,
              expiresAt: _clock().add(cacheTtl),
            ));
            return res;
          } on DohRouteNotFoundException {
            rethrow;
          } catch (e) {
            lastError = e;
          }
        }

        // When Step 2 already tried unbound direct on the exact same raw IPv4
        // (and failed/timed out through utun), don't burn another connect timeout
        // repeating the identical unbound socket — move straight to Layer 3 IP_BOUND_IF.
        if (!hijacked && isPublicIpv4(uri.host) && sourceAddrs.isNotEmpty) {
          continue;
        }

        try {
          final res = await _executeIpRequest<T>(
            originalUri: uri,
            ip: ip,
            userAgent: ua,
            callerHeaders: callerHeaders,
            responseType: responseType,
            receiveTimeout: receiveTimeout,
          );
          _putBounded(_workingProfiles, hostKey, _WorkingBypassProfile(
            ip: ip,
            userAgent: ua,
            expiresAt: _clock().add(cacheTtl),
          ));
          return res;
        } on DohRouteNotFoundException {
          rethrow;
        } catch (e) {
          lastError = e;
          if (e is! _DohBlockedException) break;
        }
      }
      _advanceCursor(hostKey);
    }

    // Layer 3 pass (Darwin iOS/macOS HTTP & HTTPS): kernel-level IP_BOUND_IF = 25.
    final canDarwinBound =
        isHttps ? _darwinBoundTlsFetch != null : _darwinBoundFetch != null;
    if (canDarwinBound) {
      final ifaceNames = physicalIfaces.isNotEmpty
          ? <String>{for (final p in physicalIfaces) p.name}.toList()
          : const <String>['en0', 'pdp_ip0'];

      for (final ifaceName in ifaceNames) {
        for (var i = 0; i < limit; i++) {
          final ip = ips[i];
          for (final ua in uaCandidates) {
            try {
              final res = await _executeDarwinBoundRequest<T>(
                originalUri: uri,
                ip: ip,
                interfaceName: ifaceName,
                userAgent: ua,
                callerHeaders: callerHeaders,
                responseType: responseType,
                receiveTimeout: receiveTimeout,
              );
              _putBounded(_workingProfiles, hostKey, _WorkingBypassProfile(
                ip: ip,
                userAgent: ua,
                useDarwinBoundIf: true,
                boundInterfaceName: ifaceName,
                expiresAt: _clock().add(cacheTtl),
              ));
              return res;
            } on DohRouteNotFoundException {
              rethrow;
            } catch (e) {
              lastError = e;
              if (e is! _DohBlockedException) break;
            }
          }
        }
      }
    }

    if (lastError != null) throw lastError;
    throw DioException(
      requestOptions: RequestOptions(path: url),
      message: 'All DoH & physical NIC bypass attempts failed for ${uri.host}',
    );
  }

  static const Set<int> _redirectStatusCodes = {301, 302, 303, 307, 308};

  static int effectivePort(Uri uri) {
    if (uri.hasPort && uri.port > 0) return uri.port;
    return uri.scheme.toLowerCase() == 'https' ? 443 : 80;
  }

  /// RFC 6454 origin comparison (`scheme`, case-insensitive `host`, effective
  /// `port`). Returns `false` on cross-host, port change, or HTTPS->HTTP
  /// downgrade.
  static bool isSameOrigin(Uri a, Uri b) {
    return a.scheme.toLowerCase() == b.scheme.toLowerCase() &&
        a.host.toLowerCase() == b.host.toLowerCase() &&
        effectivePort(a) == effectivePort(b);
  }

  static String _maskUrlForError(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.userInfo.isEmpty) return rawUrl;
    final info = uri.userInfo;
    final colon = info.indexOf(':');
    final masked = colon >= 0 ? '${info.substring(0, colon)}:***' : '***';
    return uri.replace(userInfo: masked).toString();
  }

  static String _encodeBasicAuthFromUserInfo(String userInfo) {
    String decodedInfo;
    try {
      decodedInfo = Uri.decodeComponent(userInfo);
    } catch (_) {
      decodedInfo = userInfo;
    }
    return 'Basic ${base64Encode(utf8.encode(decodedInfo))}';
  }

  static ({Uri cleanUri, Map<String, String> headers}) _extractInitialUriAuth(
    Uri uri,
    Map<String, String> headers,
  ) {
    final nextHeaders = Map<String, String>.from(headers);
    if (uri.userInfo.isEmpty) {
      return (cleanUri: uri, headers: nextHeaders);
    }
    final hasAuth =
        nextHeaders.keys.any((k) => k.toLowerCase() == 'authorization');
    if (!hasAuth) {
      nextHeaders['Authorization'] =
          _encodeBasicAuthFromUserInfo(uri.userInfo);
    }
    return (cleanUri: uri.replace(userInfo: ''), headers: nextHeaders);
  }

  /// Prepares the next hop URI and headers for a manual 301/302/303/307/308
  /// redirect. On any cross-origin redirect (different host, port, or scheme
  /// such as HTTPS->HTTP downgrade), strips all case-insensitive
  /// `Authorization`, `Proxy-Authorization`, and `Cookie` headers. If [nextUri]
  /// explicitly embeds its own `userInfo`, applies Basic Auth for [nextUri] and
  /// strips `userInfo` from the wire URL.
  static ({Uri nextUri, Map<String, String> headers}) prepareRedirectRequest({
    required Uri currentUri,
    required Uri nextUri,
    required Map<String, String> headers,
  }) {
    final nextHeaders = Map<String, String>.from(headers);
    if (!isSameOrigin(currentUri, nextUri)) {
      nextHeaders.removeWhere((k, _) {
        final lower = k.toLowerCase();
        return lower == 'authorization' ||
            lower == 'proxy-authorization' ||
            lower == 'cookie';
      });
    }
    var cleanNext = nextUri;
    if (nextUri.userInfo.isNotEmpty) {
      nextHeaders.removeWhere((k, _) => k.toLowerCase() == 'authorization');
      nextHeaders['Authorization'] =
          _encodeBasicAuthFromUserInfo(nextUri.userInfo);
      cleanNext = nextUri.replace(userInfo: '');
    }
    return (nextUri: cleanNext, headers: nextHeaders);
  }

  Future<({T data, String contentType, int statusCode})> _executeDirect<T>(
    String url, {
    Dio? dio,
    required ResponseType responseType,
    required Map<String, String> headers,
    Duration? receiveTimeout,
  }) async {
    final client = dio ?? _directDio;
    final initial = _extractInitialUriAuth(Uri.parse(url), headers);
    var currentUri = initial.cleanUri;
    var activeHeaders = initial.headers;
    for (var hop = 0; hop < 4; hop++) {
      final currentUrl = currentUri.toString();
      final mergedHeaders = <String, dynamic>{
        'User-Agent': defaultUserAgent,
        'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
        ...activeHeaders,
      };
      final resp = await client.get<T>(
        currentUrl,
        options: Options(
          headers: mergedHeaders,
          responseType: responseType,
          receiveTimeout: receiveTimeout,
          followRedirects: false,
          validateStatus: (_) => true,
        ),
      );
      final code = resp.statusCode ?? 0;
      if (_redirectStatusCodes.contains(code)) {
        final loc = resp.headers.value('location')?.trim() ?? '';
        if (loc.isNotEmpty) {
          final resolved = currentUri.resolve(loc);
          final prepared = prepareRedirectRequest(
            currentUri: currentUri,
            nextUri: resolved,
            headers: activeHeaders,
          );
          currentUri = prepared.nextUri;
          activeHeaders = prepared.headers;
          continue;
        }
      }
      return _validateResponse<T>(currentUrl, resp, responseType);
    }
    final safeUrl = _maskUrlForError(url);
    throw DioException(
      requestOptions: RequestOptions(path: safeUrl),
      message: 'Too many redirects for $safeUrl',
    );
  }

  Future<({T data, String contentType, int statusCode})> _executeIpRequest<T>({
    required Uri originalUri,
    required String ip,
    required String userAgent,
    required Map<String, String> callerHeaders,
    required ResponseType responseType,
    InternetAddress? sourceAddress,
    Duration? receiveTimeout,
  }) async {
    final initial = _extractInitialUriAuth(originalUri, callerHeaders);
    var targetUri = initial.cleanUri;
    var activeHeaders = initial.headers;
    for (var hop = 0; hop < 4; hop++) {
      final isHttps = targetUri.scheme.toLowerCase() == 'https';
      final path = targetUri.path.isEmpty ? '/' : targetUri.path;
      final pathAndQuery =
          targetUri.hasQuery ? '$path?${targetUri.query}' : path;
      final portPart =
          (targetUri.hasPort && targetUri.port != 80 && targetUri.port != 443)
              ? ':${targetUri.port}'
              : '';

      final Dio dio;
      final String requestUrl;
      if (isHttps) {
        // Preserve full `https://domain/...` URL so `SecureSocket.secure` sends
        // real TLS SNI & verifies certificates while dialing DoH `ip` directly.
        dio = _hasCustomDirectDio
            ? _directDio
            : _getSniIpDio(
                host: targetUri.host,
                ip: ip,
                sourceAddress: sourceAddress,
              );
        requestUrl = targetUri.toString();
      } else {
        dio = sourceAddress != null ? _getBoundDio(sourceAddress) : _directDio;
        requestUrl = 'http://$ip$portPart$pathAndQuery';
      }

      final mergedHeaders = <String, dynamic>{
        'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
        ...activeHeaders,
        'Host': targetUri.authority,
        'User-Agent': userAgent,
      };

      final resp = await dio.get<T>(
        requestUrl,
        options: Options(
          headers: mergedHeaders,
          responseType: responseType,
          receiveTimeout: receiveTimeout,
          followRedirects: false,
          validateStatus: (_) => true,
        ),
      );

      final code = resp.statusCode ?? 0;
      if (_redirectStatusCodes.contains(code)) {
        final loc = resp.headers.value('location')?.trim() ?? '';
        if (loc.isNotEmpty) {
          final next = targetUri.resolve(loc);
          if (next.host.toLowerCase() == originalUri.host.toLowerCase() ||
              next.host.isEmpty) {
            final prepared = prepareRedirectRequest(
              currentUri: targetUri,
              nextUri: next,
              headers: activeHeaders,
            );
            targetUri = prepared.nextUri;
            activeHeaders = prepared.headers;
            continue;
          }
        }
      }
      return _validateResponse<T>(requestUrl, resp, responseType);
    }
    throw DioException(
      requestOptions:
          RequestOptions(path: _maskUrlForError(originalUri.toString())),
      message: 'Too many redirects via DoH IP $ip',
    );
  }

  Future<({T data, String contentType, int statusCode})>
      _executeDarwinBoundRequest<T>({
    required Uri originalUri,
    required String ip,
    required String interfaceName,
    required String userAgent,
    required Map<String, String> callerHeaders,
    required ResponseType responseType,
    Duration? receiveTimeout,
  }) async {
    final initial = _extractInitialUriAuth(originalUri, callerHeaders);
    var targetUri = initial.cleanUri;
    var activeHeaders = initial.headers;
    for (var hop = 0; hop < 4; hop++) {
      final isHttps = targetUri.scheme.toLowerCase() == 'https';
      final path = targetUri.path.isEmpty ? '/' : targetUri.path;
      final pathAndQuery =
          targetUri.hasQuery ? '$path?${targetUri.query}' : path;
      final port = (targetUri.hasPort && targetUri.port > 0)
          ? targetUri.port
          : (isHttps ? 443 : 80);

      final mergedHeaders = <String, String>{
        'Accept': 'text/html,application/xhtml+xml,application/xml;q=0.9,*/*;q=0.8',
        'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
        ...activeHeaders,
        'Host': targetUri.authority,
        'User-Agent': userAgent,
      };

      final DarwinRawHttpResponse resp;
      if (isHttps) {
        resp = await _darwinBoundTlsFetch!(
          ip: ip,
          port: port,
          hostHeader: targetUri.authority,
          tlsHost: targetUri.host,
          pathAndQuery: pathAndQuery,
          interfaceName: interfaceName,
          headers: mergedHeaders,
          connectTimeout: const Duration(seconds: 4),
          receiveTimeout: receiveTimeout ?? const Duration(seconds: 6),
        );
      } else {
        resp = await _darwinBoundFetch!(
          ip: ip,
          port: port,
          hostHeader: targetUri.authority,
          pathAndQuery: pathAndQuery,
          interfaceName: interfaceName,
          headers: mergedHeaders,
          connectTimeout: const Duration(seconds: 4),
          receiveTimeout: receiveTimeout ?? const Duration(seconds: 6),
        );
      }

      final code = resp.statusCode;
      if (_redirectStatusCodes.contains(code) && resp.location.isNotEmpty) {
        final next = targetUri.resolve(resp.location);
        if (next.host.toLowerCase() == originalUri.host.toLowerCase() ||
            next.host.isEmpty) {
          final prepared = prepareRedirectRequest(
            currentUri: targetUri,
            nextUri: next,
            headers: activeHeaders,
          );
          targetUri = prepared.nextUri;
          activeHeaders = prepared.headers;
          continue;
        }
      }

      final schemePrefix = isHttps ? 'https' : 'http';
      if (responseType == ResponseType.plain) {
        final text = utf8.decode(resp.bodyBytes, allowMalformed: true);
        final preview = text.length > 4096 ? text.substring(0, 4096) : text;
        if (isBlockedResponse(statusCode: code, body: preview)) {
          throw _DohBlockedException(
            statusCode: code,
            url: '$schemePrefix://$ip$pathAndQuery',
          );
        }
        return (
          data: text as T,
          contentType: resp.contentType,
          statusCode: code,
        );
      } else {
        if (isBlockedResponse(statusCode: code)) {
          throw _DohBlockedException(
            statusCode: code,
            url: '$schemePrefix://$ip$pathAndQuery',
          );
        }
        return (
          data: resp.bodyBytes.toList() as T,
          contentType: resp.contentType,
          statusCode: code,
        );
      }
    }
    throw DioException(
      requestOptions: RequestOptions(path: originalUri.toString()),
      message: 'Too many redirects via Darwin IP_BOUND_IF($interfaceName) $ip',
    );
  }

  ({T data, String contentType, int statusCode}) _validateResponse<T>(
    String url,
    Response<T> resp,
    ResponseType responseType,
  ) {
    final code = resp.statusCode ?? 0;
    final data = resp.data;
    final bodyPreview = responseType == ResponseType.plain && data is String
        ? (data.length > 4096 ? data.substring(0, 4096) : data)
        : null;

    if (isBlockedResponse(statusCode: code, body: bodyPreview)) {
      throw _DohBlockedException(
        statusCode: code,
        url: url,
      );
    }
    if (code < 200 || code >= 400 || data == null) {
      throw DioException.badResponse(
        statusCode: code,
        requestOptions: resp.requestOptions,
        response: resp,
      );
    }
    final ct = resp.headers.value(HttpHeaders.contentTypeHeader) ?? '';
    return (data: data, contentType: ct, statusCode: code);
  }
}

class DohRouteNotFoundException implements Exception {
  const DohRouteNotFoundException({required this.statusCode, required this.url});

  final int statusCode;
  final String url;

  @override
  String toString() => 'Route not found HTTP $statusCode at $url';
}

class _DohBlockedException implements Exception {
  const _DohBlockedException({required this.statusCode, required this.url});

  final int statusCode;
  final String url;

  @override
  String toString() => 'Blocked HTTP $statusCode from $url';
}
