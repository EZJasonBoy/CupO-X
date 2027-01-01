import 'dart:convert';
import 'dart:io' show Platform;
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../models/site_config.dart';
import '../utils/http_client.dart';
import '../utils/json_comment_stripper.dart';
import '../utils/title_cleaner.dart';
import 'catpaw_bundle_host.dart';
import 'catvod_dart_fallback.dart' show CatVodCrypto;
import 'jar_compat_extractor.dart';

/// Result of inspecting a single `storeHouse` warehouse entry before committing
/// a route switch: either it expands into selectable `routes` (`urls`), or it
/// points directly to a single-repo subscription (`directResult`).
class StoreHouseInspectionResult {
  const StoreHouseInspectionResult({
    required this.storeHouse,
    this.routes = const [],
    this.directResult,
    this.warnings = const [],
  });

  final StoreHouseItem storeHouse;
  final List<RepoRouteItem> routes;
  final SubscriptionImportResult? directResult;
  final List<String> warnings;

  bool get hasRoutes => routes.isNotEmpty;
}

/// Parses user-supplied TVBox JSON subscriptions (single-repo, 1-level `urls`
/// multi-repo, and 2-level `storeHouse` multi-repo), CatVodNode / CatPawOpen
/// `*.js.md5` & `index.js` aggregate server bundles, single `.js` spiders,
/// single Apple CMS API URLs, or custom pan-directory HTML sites.
/// Extracts portable site definitions from Android spider configurations.
class SubscriptionLoader {
  SubscriptionLoader({
    HttpClient? httpClient,
    CatPawBundleHost? catPawHost,
    bool? isMobilePlatform,
  })  : _http = httpClient ?? HttpClient(),
        _catPawHost = catPawHost ?? CatPawBundleHost.shared,
        _isMobilePlatform =
            isMobilePlatform ?? (Platform.isIOS || Platform.isAndroid);

  static const String kJarCompatAppliedMessage =
      SubscriptionImportResult.kJarCompatNotice;

  /// Friendly cross-platform hint shown whenever a selected route contains
  /// exclusively Android-only `.jar` spiders and zero cross-platform sites.
  static const String kAndroidJarOnlyMessage =
      '当前线路仅含安卓 .jar 源，跨平台暂不支持，已保留原有点播列表，可切换其他线路或使用原生安卓版 CupO';

  /// Threshold above which an unknown `*.js.md5` / `index.js` target on a
  /// mobile device without local Node runtime is assumed to be a multi-MB
  /// CatVodNode aggregate bundle rather than a single-site spider.
  static const int _kMobileLargeBundleHeadBytes = 256 * 1024;

  final HttpClient _http;
  final CatPawBundleHost _catPawHost;
  final bool _isMobilePlatform;

  Future<SubscriptionImportResult> loadFromUrl(
    String rawUrl, {
    int depth = 0,
    Set<String>? visited,
    JarExtBudget? extBudget,
    String? preferredStoreHouseUrl,
    String? preferredStoreHouseName,
    String? preferredRouteUrl,
    String? preferredRouteName,
  }) async {
    final url = HttpClient.normalizeUrl(rawUrl);
    if (url.isEmpty) {
      throw ArgumentError('订阅地址不能为空');
    }
    if (depth > 3) {
      throw const FormatException('多仓订阅嵌套层级超过上限（最多 3 层）');
    }

    final seen = visited ?? <String>{};
    if (!seen.add(url)) {
      throw FormatException(
        '检测到多仓订阅循环引用: ${HttpClient.maskUserInfoForDisplay(url)}',
      );
    }

    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw FormatException(
        '无效的订阅或站源地址: ${HttpClient.maskUserInfoForDisplay(url)}',
      );
    }

    // CatVodNode / CatPawOpen `*.js.md5` community bundle manifest:
    // fetch MD5 hash (verifying Basic Auth if present), map to sibling `.js`,
    // and enumerate all `/config` sites automatically.
    if (CatPawBundleHost.isJsMd5Url(url)) {
      return _loadJsMd5Bundle(url);
    }

    // Direct CatVodOpen / TVBox `.js` spider or `index.js` aggregate bundle URL.
    final lowerUrl = url.toLowerCase();
    if (_isJsPath(url)) {
      if (CatPawBundleHost.isLikelyBundleEntryFilename(url)) {
        final maybeBundle = await _tryLoadJsAggregateBundle(url);
        if (maybeBundle != null) return maybeBundle;
      }
      final seg = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : uri.host;
      final cleanName = TitleCleaner.cleanSiteName(
        seg.replaceFirst(RegExp(r'\.m?js$', caseSensitive: false), ''),
      );
      final site = SiteConfig(
        key: _makeSiteKey(cleanName.isNotEmpty ? cleanName : uri.host, 0),
        name: cleanName.isNotEmpty ? cleanName : uri.host,
        type: SiteType.catvodJs,
        apiUrl: url,
      );
      return SubscriptionImportResult(sites: [site]);
    }

    if (uri.path.toLowerCase().endsWith('.py')) {
      return const SubscriptionImportResult(
          skippedPythonCount: 1, warnings: ['不支持 Python 爬虫']);
    }
    // Direct Apple CMS API heuristic.
    if (lowerUrl.contains('/provide/vod')) {
      final isXml = lowerUrl.contains('/at/xml') ||
          lowerUrl.contains('at=xml') ||
          lowerUrl.endsWith('.xml');
      final site = SiteConfig(
        key: _makeSiteKey(uri.host, 0),
        name: uri.host,
        type: isXml ? SiteType.cmsXml : SiteType.cmsJson,
        apiUrl: url,
      );
      return SubscriptionImportResult(sites: [site]);
    }

    final body = await _fetch(url);
    return _loadBody(body.text,
        url: body.url,
        depth: depth,
        seen: seen,
        extBudget: extBudget ?? JarExtBudget(),
        preferredStoreHouseUrl: preferredStoreHouseUrl,
        preferredStoreHouseName: preferredStoreHouseName,
        preferredRouteUrl: preferredRouteUrl,
        preferredRouteName: preferredRouteName);
  }

  Future<({String text, String url})> _fetch(String url) async {
    try {
      final response = await _http
          .getBytesResponse(url, headers: const {'User-Agent': 'okhttp/3.15'});
      final data = response.data ?? const <int>[];
      final bytes = data is Uint8List ? data : Uint8List.fromList(data);
      final finalUrl = response.requestOptions.uri;
      final original = Uri.parse(url);
      return (
        text: _decodeBody(bytes),
        url: finalUrl.origin == original.origin
            ? finalUrl.replace(userInfo: original.userInfo).toString()
            : finalUrl.toString()
      );
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        throw const FormatException('订阅认证失败（HTTP 401），请检查链接中的用户名与密码');
      }
      rethrow;
    }
  }

  static String _decodeBody(Uint8List bytes) {
    // Keep comments and strings intact. The text decoder already validates
    // Base64 wrappers. Only skip a binary prefix when it prevents UTF-8 decoding.
    try {
      return utf8.decode(bytes);
    } on FormatException {
      final marker = bytes.lastIndexOf(0x2a);
      if (marker < 1 || bytes[marker - 1] != 0x2a) rethrow;
      return utf8.decode(Uint8List.sublistView(bytes, marker - 1));
    }
  }

  static Object? _decodeJson(String raw) {
    final text = raw.trim();
    if (!text.startsWith('2423')) {
      final cleaned = JsonCommentStripper.decodeSubscriptionPayload(text);
      return cleaned.isEmpty ? null : HttpClient.decodeLenientJson(cleaned);
    }
    const failure = FormatException('该线路使用了加密配置，解密失败');
    if (text.length.isOdd || text.contains(RegExp('[^0-9a-fA-F]'))) {
      throw failure;
    }
    final bytes = CatVodCrypto.hexToBytes(text);
    var end = 3;
    while (
        end + 1 < bytes.length && !(bytes[end] == 35 && bytes[end + 1] == 36)) {
      end++;
    }
    final offset = end + 2;
    final ivSize = (bytes.length - offset) % 16 == 13 ? 13 : 16;
    final ivStart = bytes.length - ivSize;
    if (end > 18 || ivStart <= offset || (ivStart - offset) % 16 != 0) {
      throw failure;
    }
    final key = Uint8List.sublistView(bytes, 2, end);
    final iv = Uint8List.sublistView(bytes, ivStart);
    final cipher = Uint8List.sublistView(bytes, offset, ivStart);
    // Publishers pad short fields with either zero bytes or the digit '0'.
    // CatVodCrypto already zero-extends the binary form.
    List<int> padded(Uint8List field) =>
        [...field, ...List.filled(16 - field.length, 0x30)];
    for (final digit in [false, if (key.length < 16 || iv.length < 16) true]) {
      final plain = CatVodCrypto.aesDecrypt(
        cipher, digit ? padded(key) : key, iv: digit ? padded(iv) : iv,
      );
      if (plain.length == cipher.length) continue; // invalid PKCS7
      try {
        final decoded = jsonDecode(JsonCommentStripper.strip(utf8.decode(plain)));
        if (decoded is Map) return decoded;
      } on FormatException {
        // Invalid plaintext for this padding convention.
        continue;
      }
    }
    throw failure;
  }

  SubscriptionImportResult? _webFeed(String rawText, String url, int depth) {
    final trimmed = rawText.trimLeft();
    if (!trimmed.startsWith('<')) return null;
    final uri = Uri.parse(url);
    if (uri.host.isEmpty) throw const FormatException('网页或 XML 站源需要有效的地址');
    // If the URL returned an XML CMS feed directly.
    if (trimmed.startsWith('<?xml') || trimmed.startsWith('<rss')) {
      final site = SiteConfig(
        key: _makeSiteKey(uri.host, 0),
        name: uri.host,
        type: SiteType.cmsXml,
        apiUrl: url,
      );
      return SubscriptionImportResult(sites: [site]);
    }

    if (trimmed.toLowerCase().startsWith('<!doctype html') ||
        trimmed.toLowerCase().startsWith('<html')) {
      if (depth > 0 ||
          !RegExp(
            r'(?:pan\.[\w.-]+/s/|/(?:voddetail|vodshow|vodtype|detail|vod/detail/id|vod/show/id)/\d+|/s/[a-z0-9_-]{6,}|module-poster-item|stui-vodlist__box)',
            caseSensitive: false,
          ).hasMatch(rawText)) {
        throw const FormatException('该线路返回了普通网页，未找到有效订阅');
      }
      final titleMatch = RegExp(
        r'<title[^>]*>([^<]+)</title>',
        caseSensitive: false,
      ).firstMatch(rawText);
      final rawTitle = titleMatch?.group(1)?.trim() ?? uri.host;
      final cleanName = TitleCleaner.cleanSiteName(rawTitle);
      final origin = '${uri.scheme}://${uri.authority}';
      final site = SiteConfig(
        key: _makeSiteKey(uri.host, 0),
        name: cleanName.isNotEmpty ? cleanName : uri.host,
        type: SiteType.panHtml,
        apiUrl: origin,
      );
      return SubscriptionImportResult(sites: [site]);
    }

    throw const FormatException('未识别的网页内容');
  }

  Future<SubscriptionImportResult> _loadBody(
    String rawText, {
    required String url,
    required int depth,
    required Set<String> seen,
    required JarExtBudget extBudget,
    String? preferredStoreHouseUrl,
    String? preferredStoreHouseName,
    String? preferredRouteUrl,
    String? preferredRouteName,
  }) async {
    final feed = _webFeed(rawText, url, depth);
    if (feed != null) return feed;
    final decoded = _decodeJson(rawText);
    if (decoded is Map) {
      final hasVideoSites = decoded['video'] is Map &&
          (decoded['video'] as Map)['sites'] is List;
      final hasRootSites = decoded['sites'] is List || hasVideoSites;
      if (!hasRootSites) {
        final rawStoreHouses = decoded['storeHouse'] ?? decoded['storehouse'];
        if (rawStoreHouses is List) {
          return _loadStoreHouseManifest(
            decoded,
            rootUrl: url,
            depth: depth,
            visited: seen,
            extBudget: extBudget,
            preferredStoreHouseUrl: preferredStoreHouseUrl,
            preferredStoreHouseName: preferredStoreHouseName,
            preferredRouteUrl: preferredRouteUrl,
            preferredRouteName: preferredRouteName,
          );
        }
        if (decoded['urls'] is List) {
          return _loadUrlsManifest(
            decoded,
            rootUrl: url,
            depth: depth,
            visited: seen,
            extBudget: extBudget,
            preferredRouteUrl: preferredRouteUrl,
            preferredRouteName: preferredRouteName,
          );
        }
      }
    }

    return _loadRoot(decoded, url, extBudget);
  }

  /// Loads subscription content from pasted/pushed raw text. Automatically
  /// handles both single-repo JSON and multi-repo `urls`/`storeHouse` JSON!
  Future<SubscriptionImportResult> loadFromText(
    String rawText, {
    String? baseUrl,
    String? preferredStoreHouseUrl,
    String? preferredStoreHouseName,
    String? preferredRouteUrl,
    String? preferredRouteName,
  }) async {
    final url = HttpClient.normalizeUrl(baseUrl ?? '');
    return _loadBody(rawText,
        url: url,
        depth: 0,
        seen: {if (url.isNotEmpty) url},
        extBudget: JarExtBudget(),
        preferredStoreHouseUrl: preferredStoreHouseUrl,
        preferredStoreHouseName: preferredStoreHouseName,
        preferredRouteUrl: preferredRouteUrl,
        preferredRouteName: preferredRouteName);
  }

  /// Pure offline helper that detects a 1-level `urls` or 2-level `storeHouse`
  /// manifest from raw JSON text without performing any network calls.
  static MultiRepoConfig? tryParseMultiRepoManifest(
    String rawText, {
    String? baseUrl,
  }) {
    final decoded = _decodeJson(rawText);
    if (decoded is! Map) return null;
    final hasVideoSites = decoded['video'] is Map &&
        (decoded['video'] as Map)['sites'] is List;
    if (decoded['sites'] is List || hasVideoSites) return null;

    final storeHouses = parseStoreHouses(decoded, baseUrl: baseUrl);
    if (storeHouses.isNotEmpty) {
      return MultiRepoConfig(
        rootUrl: HttpClient.normalizeUrl(baseUrl ?? ''),
        storeHouses: storeHouses,
      );
    }
    final routes = parseRepoRoutes(decoded, baseUrl: baseUrl);
    if (routes.isNotEmpty) {
      return MultiRepoConfig(
        rootUrl: HttpClient.normalizeUrl(baseUrl ?? ''),
        routes: routes,
      );
    }
    return null;
  }

  /// Extracts and deduplicates 2-level `storeHouse` warehouse entries, resolving
  /// relative URLs against [baseUrl] and masking Basic Auth in fallback names.
  static List<StoreHouseItem> parseStoreHouses(
    Map<dynamic, dynamic> decoded, {
    String? baseUrl,
  }) {
    final rawList = decoded['storeHouse'] ?? decoded['storehouse'];
    if (rawList is! List) return const [];
    final out = <StoreHouseItem>[];
    final seenUrls = <String>{};
    for (final entry in rawList) {
      if (entry is! Map) continue;
      final rawUrl = (entry['sourceUrl'] ?? entry['url'] ?? '').toString().trim();
      if (rawUrl.isEmpty) continue;
      final resolved = _resolveRelativeUrl(baseUrl, rawUrl);
      if (!(resolved.startsWith('http://') ||
          resolved.startsWith('https://'))) {
        continue;
      }
      if (!seenUrls.add(resolved)) continue;
      final rawName =
          (entry['sourceName'] ?? entry['name'] ?? '').toString().trim();
      final name = rawName.isNotEmpty
          ? rawName
          : HttpClient.maskUserInfoForDisplay(resolved);
      out.add(StoreHouseItem(name: name, url: resolved));
    }
    return out;
  }

  /// Extracts and deduplicates 1-level `urls` route entries, resolving relative
  /// URLs against [baseUrl] and masking Basic Auth in fallback names.
  static List<RepoRouteItem> parseRepoRoutes(
    Map<dynamic, dynamic> decoded, {
    String? baseUrl,
    String storeHouseName = '',
  }) {
    final rawList = decoded['urls'];
    if (rawList is! List) return const [];
    final out = <RepoRouteItem>[];
    final seenUrls = <String>{};
    for (final entry in rawList) {
      if (entry is! Map) continue;
      final rawUrl = (entry['url'] ?? entry['sourceUrl'] ?? '').toString().trim();
      if (rawUrl.isEmpty) continue;
      final resolved = _resolveRelativeUrl(baseUrl, rawUrl);
      if (!(resolved.startsWith('http://') ||
          resolved.startsWith('https://'))) {
        continue;
      }
      if (!seenUrls.add(resolved)) continue;
      final rawName =
          (entry['name'] ?? entry['sourceName'] ?? '').toString().trim();
      final name = rawName.isNotEmpty
          ? rawName
          : HttpClient.maskUserInfoForDisplay(resolved);
      out.add(
        RepoRouteItem(
          name: name,
          url: resolved,
          storeHouseName: storeHouseName,
        ),
      );
    }
    return out;
  }

  /// Inspects a single [StoreHouseItem]: fetches its URL and either returns its
  /// expanded `urls` route list (for 2-level selection in the UI) or a direct
  /// [SubscriptionImportResult] when the warehouse points directly to a
  /// single-repo subscription.
  Future<StoreHouseInspectionResult> inspectStoreHouse(
    StoreHouseItem storeHouse,
  ) async {
    final url = HttpClient.normalizeUrl(storeHouse.url);
    if (url.isEmpty) {
      throw ArgumentError('仓库地址不能为空');
    }
    final uri = Uri.tryParse(url);
    if (uri == null || !(uri.scheme == 'http' || uri.scheme == 'https')) {
      throw FormatException(
        '无效的仓库地址: ${HttpClient.maskUserInfoForDisplay(url)}',
      );
    }

    if (CatPawBundleHost.isJsMd5Url(url) ||
        _isJsPath(url) ||
        uri.path.toLowerCase().endsWith('.py') ||
        url.toLowerCase().contains('/provide/vod')) {
      final direct = await loadFromUrl(url, depth: 1);
      return StoreHouseInspectionResult(
        storeHouse: storeHouse,
        directResult: direct,
        warnings: direct.warnings,
      );
    }

    final body = await _fetch(url);
    final feed = _webFeed(body.text, body.url, 1);
    final decoded = feed == null ? _decodeJson(body.text) : null;
    if (decoded is Map) {
      final hasVideoSites = decoded['video'] is Map &&
          (decoded['video'] as Map)['sites'] is List;
      final hasRootSites = decoded['sites'] is List || hasVideoSites;
      if (!hasRootSites && decoded['urls'] is List) {
        final routes = parseRepoRoutes(
          decoded,
          baseUrl: body.url,
          storeHouseName: storeHouse.name,
        );
        return StoreHouseInspectionResult(
          storeHouse: storeHouse,
          routes: routes,
          warnings: routes.isEmpty ? const ['该仓库未包含有效线路'] : const [],
        );
      }
    }

    final parsed = feed ?? await _loadRoot(decoded, body.url, JarExtBudget());
    return StoreHouseInspectionResult(
      storeHouse: storeHouse,
      directResult: parsed,
      warnings: parsed.warnings,
    );
  }

  static int? _matchStoreHouseIndex(
    List<StoreHouseItem> storeHouses, {
    String? preferredUrl,
    String? preferredName,
  }) {
    final targetUrl = (preferredUrl ?? '').trim();
    if (targetUrl.isNotEmpty) {
      final idx = storeHouses.indexWhere((e) => e.url == targetUrl);
      if (idx >= 0) return idx;
    }
    final targetName = (preferredName ?? '').trim();
    if (targetName.isNotEmpty) {
      final idx = storeHouses.indexWhere((e) => e.name.trim() == targetName);
      if (idx >= 0) return idx;
    }
    return null;
  }

  static int? _matchRouteIndex(
    List<RepoRouteItem> routes, {
    String? preferredUrl,
    String? preferredName,
  }) {
    final targetUrl = (preferredUrl ?? '').trim();
    if (targetUrl.isNotEmpty) {
      final idx = routes.indexWhere((e) => e.url == targetUrl);
      if (idx >= 0) return idx;
    }
    final targetName = (preferredName ?? '').trim();
    if (targetName.isNotEmpty) {
      final idx = routes.indexWhere((e) => e.name.trim() == targetName);
      if (idx >= 0) return idx;
    }
    return null;
  }

  Future<SubscriptionImportResult> _loadStoreHouseManifest(
    Map<dynamic, dynamic> decoded, {
    required String rootUrl,
    required int depth,
    required Set<String> visited,
    required JarExtBudget extBudget,
    String? preferredStoreHouseUrl,
    String? preferredStoreHouseName,
    String? preferredRouteUrl,
    String? preferredRouteName,
  }) async {
    final storeHouses = parseStoreHouses(decoded, baseUrl: rootUrl);
    if (storeHouses.isEmpty) {
      return const SubscriptionImportResult(
        warnings: ['多仓仓库列表 (storeHouse) 为空或无有效地址'],
      );
    }

    final matchedIdx = _matchStoreHouseIndex(
      storeHouses,
      preferredUrl: preferredStoreHouseUrl,
      preferredName: preferredStoreHouseName,
    );
    final candidateIndices = matchedIdx != null
        ? <int>[matchedIdx]
        : List<int>.generate(storeHouses.length, (i) => i);

    final failedWarnings = <String>[];
    int fallbackSkippedJar = 0;
    var skippedPython = 0;
    MultiRepoConfig? fallbackNestedRepo;

    for (final idx in candidateIndices) {
      final sh = storeHouses[idx];
      try {
        final nested = await loadFromUrl(
          sh.url,
          depth: depth + 1,
          visited: Set<String>.from(visited),
          extBudget: extBudget,
          preferredRouteUrl: idx == matchedIdx ? preferredRouteUrl : null,
          preferredRouteName: idx == matchedIdx ? preferredRouteName : null,
        );
        final nestedRoutes = nested.multiRepo?.routes
                .map((r) => r.copyWith(storeHouseName: sh.name))
                .toList() ??
            const <RepoRouteItem>[];
        final mergedMulti = MultiRepoConfig(
          rootUrl: rootUrl,
          storeHouses: storeHouses,
          activeStoreHouseIndex: idx,
          activeStoreHouseName: sh.name,
          activeStoreHouseUrl: sh.url,
          routes: nestedRoutes,
          activeRouteIndex: nested.multiRepo?.activeRouteIndex ?? -1,
          activeRouteName: nested.multiRepo?.activeRouteName ?? '',
          activeRouteUrl: nested.multiRepo?.activeRouteUrl ?? '',
        );

        skippedPython += nested.skippedPythonCount;
        if (nested.usable) {
          final label = mergedMulti.displayLabel;
          return SubscriptionImportResult(
            sites: nested.sites,
            lives: nested.lives,
            skippedJarCount: nested.skippedJarCount,
            adaptedJarCount: nested.adaptedJarCount,
            skippedPythonCount: skippedPython,
            multiRepo: mergedMulti,
            warnings: [
              '检测到多仓订阅，已加载：$label',
              ...failedWarnings,
              ...nested.warnings,
            ],
          );
        }

        if (fallbackNestedRepo == null ||
            (fallbackNestedRepo.routes.isEmpty && mergedMulti.routes.isNotEmpty)) {
          fallbackNestedRepo = mergedMulti;
          fallbackSkippedJar = nested.skippedJarCount;
        }
        if (nested.skippedJarCount > 0) {
          failedWarnings.add(
            '仓库「${sh.name}」仅含 ${nested.skippedJarCount} 个安卓 .jar 源',
          );
        } else if (nested.warnings.isNotEmpty) {
          failedWarnings.addAll(nested.warnings);
        } else {
          failedWarnings.add('仓库「${sh.name}」未包含可用的跨平台站源');
        }
      } catch (e) {
        failedWarnings.add(
          '仓库「${sh.name}」加载失败：${HttpClient.redactCredentialsInText('$e')}',
        );
      }
    }

    final preservedMulti = MultiRepoConfig(
        rootUrl: rootUrl,
        storeHouses: storeHouses,
        routes: fallbackNestedRepo?.routes ?? const []);
    return SubscriptionImportResult(
      skippedJarCount: fallbackSkippedJar,
      skippedPythonCount: skippedPython,
      multiRepo: preservedMulti,
      warnings: [
        if (fallbackSkippedJar > 0) kAndroidJarOnlyMessage,
        ...failedWarnings,
      ],
    );
  }

  Future<SubscriptionImportResult> _loadUrlsManifest(
    Map<dynamic, dynamic> decoded, {
    required String rootUrl,
    required int depth,
    required Set<String> visited,
    required JarExtBudget extBudget,
    String? preferredRouteUrl,
    String? preferredRouteName,
  }) async {
    final routes = parseRepoRoutes(decoded, baseUrl: rootUrl);
    if (routes.isEmpty) {
      return const SubscriptionImportResult(
        warnings: ['多仓线路列表 (urls) 为空或无有效地址'],
      );
    }

    final matchedIdx = _matchRouteIndex(
      routes,
      preferredUrl: preferredRouteUrl,
      preferredName: preferredRouteName,
    );
    final candidateIndices = matchedIdx != null
        ? <int>[matchedIdx]
        : List<int>.generate(routes.length, (i) => i);

    final failedWarnings = <String>[];
    int fallbackSkippedJar = 0;
    var skippedPython = 0;

    for (final idx in candidateIndices) {
      final route = routes[idx];
      try {
        final nested = await loadFromUrl(
          route.url,
          depth: depth + 1,
          visited: Set<String>.from(visited),
          extBudget: extBudget,
        );
        final multi = MultiRepoConfig(
          rootUrl: rootUrl,
          routes: routes,
          activeRouteIndex: idx,
          activeRouteName: route.name,
          activeRouteUrl: route.url,
        );
        skippedPython += nested.skippedPythonCount;
        if (nested.usable) {
          return SubscriptionImportResult(
            sites: nested.sites,
            lives: nested.lives,
            skippedJarCount: nested.skippedJarCount,
            adaptedJarCount: nested.adaptedJarCount,
            skippedPythonCount: skippedPython,
            multiRepo: multi,
            warnings: [
              '检测到多仓订阅，已自动加载线路：${route.name}',
              ...failedWarnings,
              ...nested.warnings,
            ],
          );
        }

        if (nested.skippedJarCount > 0) {
          if (fallbackSkippedJar == 0) {
            fallbackSkippedJar = nested.skippedJarCount;
          }
          failedWarnings.add(
            '线路「${route.name}」仅含 ${nested.skippedJarCount} 个安卓 .jar 源',
          );
        } else if (nested.warnings.isNotEmpty) {
          failedWarnings.addAll(nested.warnings);
        } else {
          failedWarnings.add('线路「${route.name}」未包含可用的跨平台站源');
        }
      } catch (e) {
        failedWarnings.add(
          '备选仓「${route.name}」加载失败：${HttpClient.redactCredentialsInText('$e')}',
        );
      }
    }

    // Never drop the multi-repo route list even if the default/all routes fail
    // or are Android `.jar`-only — preserve full `routes` so the user can switch.
    return SubscriptionImportResult(
      skippedJarCount: fallbackSkippedJar,
      skippedPythonCount: skippedPython,
      multiRepo: MultiRepoConfig(
        rootUrl: rootUrl,
        routes: routes,
      ),
      warnings: [
        if (fallbackSkippedJar > 0) kAndroidJarOnlyMessage,
        ...failedWarnings,
      ],
    );
  }

  Future<void> _guardMobileLargeBundleBeforeDownload(
    String jsUrl, {
    required bool fromMd5Manifest,
  }) async {
    if (!_isMobilePlatform) return;
    if (await _catPawHost.hasNodeRuntime()) return;

    // On mobile (iOS / Android) without a local Node.js runtime, a conventional
    // `index.js.md5` / `bundle.js.md5` / `server.js.md5` manifest is a
    // CatVodNode aggregate server bundle — fail fast before downloading 10MB+.
    if (fromMd5Manifest && CatPawBundleHost.isLikelyBundleEntryFilename(jsUrl)) {
      throw const CatPawNodeRuntimeUnavailableException();
    }

    // For custom-named `*.js.md5` or direct `index.js` URLs on mobile, perform
    // a lightweight HEAD probe to detect multi-MB bundles without wasting
    // mobile bandwidth, while letting small single-site `.js` spiders through.
    try {
      final head = await _http.headResponse(
        jsUrl,
        headers: const {'User-Agent': 'okhttp/3.15'},
        receiveTimeout: const Duration(seconds: 8),
      );
      final rawLen = head.headers.value('content-length')?.trim() ?? '';
      final contentLength = int.tryParse(rawLen) ?? 0;
      if (contentLength >= _kMobileLargeBundleHeadBytes) {
        throw const CatPawNodeRuntimeUnavailableException();
      }
    } on CatPawNodeRuntimeUnavailableException {
      rethrow;
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        throw const FormatException('订阅认证失败（HTTP 401），请检查链接中的用户名与密码');
      }
      // If HEAD is unsupported/blocked, fall through to GET probe.
    } catch (_) {
      // Fall through cleanly.
    }
  }

  Future<SubscriptionImportResult> _loadJsMd5Bundle(String md5Url) async {
    String md5Text = '';
    try {
      md5Text = (await _http.getText(
        md5Url,
        headers: const {'User-Agent': 'okhttp/3.15'},
        receiveTimeout: const Duration(seconds: 15),
      ))
          .trim();
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        throw const FormatException('订阅认证失败（HTTP 401），请检查链接中的用户名与密码');
      }
      // Some mirrors omit/block `.md5` while serving `.js`; still attempt sibling `.js`.
    } catch (_) {
      // Fall through to sibling `.js`.
    }

    final jsUrl = CatPawBundleHost.stripMd5Suffix(md5Url);
    final expectedMd5 = RegExp(r'^[0-9a-fA-F]{16,64}$').hasMatch(md5Text)
        ? md5Text.toLowerCase()
        : '';

    await _guardMobileLargeBundleBeforeDownload(jsUrl, fromMd5Manifest: true);

    final String jsSource;
    try {
      jsSource = await _http.getText(
        jsUrl,
        headers: const {'User-Agent': 'okhttp/3.15'},
        receiveTimeout: const Duration(seconds: 60),
      );
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        throw const FormatException('订阅认证失败（HTTP 401），请检查链接中的用户名与密码');
      }
      rethrow;
    }

    if (CatPawBundleHost.looksLikeCatPawNodeBundle(jsSource)) {
      final configJson = await _catPawHost.fetchConfigJson(
        jsUrl,
        expectedMd5: expectedMd5,
        prefetchedJsSource: jsSource,
      );
      final parsed = parseSubscriptionText(
        configJson,
        baseUrl: jsUrl,
        catPawBundleUrl: jsUrl,
      );
      return SubscriptionImportResult(
        sites: parsed.sites,
        lives: parsed.lives,
        skippedJarCount: parsed.skippedJarCount,
        adaptedJarCount: parsed.adaptedJarCount,
        skippedPythonCount: parsed.skippedPythonCount,
        warnings: [
          '已识别 CatVodNode 聚合包（${HttpClient.maskUserInfoForDisplay(jsUrl)}），加载 ${parsed.sites.length} 个站源',
          ...parsed.warnings,
        ],
      );
    }

    // Fallback: `.js.md5` points to a single CatVodOpen `.js` spider.
    final uri = Uri.parse(jsUrl);
    final seg = uri.pathSegments.isNotEmpty ? uri.pathSegments.last : uri.host;
    final cleanName = TitleCleaner.cleanSiteName(
      seg.replaceFirst(RegExp(r'\.m?js$', caseSensitive: false), ''),
    );
    return SubscriptionImportResult(
      sites: [
        SiteConfig(
          key: _makeSiteKey(cleanName.isNotEmpty ? cleanName : uri.host, 0),
          name: cleanName.isNotEmpty ? cleanName : uri.host,
          type: SiteType.catvodJs,
          apiUrl: jsUrl,
        ),
      ],
    );
  }

  Future<SubscriptionImportResult?> _tryLoadJsAggregateBundle(
    String jsUrl,
  ) async {
    await _guardMobileLargeBundleBeforeDownload(jsUrl, fromMd5Manifest: false);
    String jsSource;
    try {
      jsSource = await _http.getText(
        jsUrl,
        headers: const {'User-Agent': 'okhttp/3.15'},
        receiveTimeout: const Duration(seconds: 45),
      );
    } on DioException catch (e) {
      if (e.response?.statusCode == 401) {
        throw const FormatException('订阅认证失败（HTTP 401），请检查链接中的用户名与密码');
      }
      return null;
    } catch (_) {
      return null;
    }

    if (!CatPawBundleHost.looksLikeCatPawNodeBundle(jsSource)) {
      return null;
    }

    final configJson = await _catPawHost.fetchConfigJson(
      jsUrl,
      prefetchedJsSource: jsSource,
    );
    return parseSubscriptionText(
      configJson,
      baseUrl: jsUrl,
      catPawBundleUrl: jsUrl,
    );
  }

  /// Pure offline parser for TVBox / CupO-X subscription text (handles comments,
  /// BOM, Base64 wrapping, `.jar` filtering, CatPawNode `/spider/*` routing,
  /// and `lives` extraction).
  SubscriptionImportResult parseSubscriptionText(
    String rawText, {
    String? baseUrl,
    String? catPawBundleUrl,
  }) {
    final url = HttpClient.normalizeUrl(baseUrl ?? '');
    return _webFeed(rawText, url, 0) ??
        _parseRoot(_decodeJson(rawText),
            baseUrl: url, catPawBundleUrl: catPawBundleUrl).finish();
  }

  Future<SubscriptionImportResult> _loadRoot(
      Object? root, String url, JarExtBudget budget) async {
    final parsed = _parseRoot(root, baseUrl: url);
    if (parsed.jars.pendingRemoteExts.isNotEmpty) {
      await parsed.extractor.resolveRemoteExts(parsed.jars, _http, budget);
    }
    return parsed.finish();
  }

  _ParsedRoot _parseRoot(
    Object? root, {
    String? baseUrl,
    String? catPawBundleUrl,
  }) {
    if (root == null) {
      return _ParsedRoot(warnings: ['订阅内容为空']);
    }
    if (root is! Map) {
      return _ParsedRoot(
        warnings: ['订阅根节点不是有效的 JSON 对象'],
      );
    }

    // Check if the payload is actually a single Apple CMS JSON response rather
    // than a TVBox / CatVodOpen subscription file.
    final videoNode = root['video'] is Map ? root['video'] as Map : null;
    final hasRootSites = root['sites'] is List || videoNode?['sites'] is List;
    if (!hasRootSites &&
        (root['class'] is List || root['list'] is List) &&
        baseUrl != null &&
        baseUrl.isNotEmpty) {
      final uri = Uri.tryParse(baseUrl);
      final host = uri?.host ?? 'cms_site';
      return _ParsedRoot(
        sites: [
          SiteConfig(
            key: _makeSiteKey(host, 0),
            name: host,
            type: SiteType.cmsJson,
            apiUrl: baseUrl,
          ),
        ],
      );
    }

    final sites = <SiteConfig>[];
    final lives = <LiveSourceConfig>[];
    final warnings = <String>[];
    final jars = <JarSiteInput>[];
    var skippedPythonCount = 0;

    final rawSitesList = <dynamic>[
      if (root['sites'] is List) ...(root['sites'] as List),
      if (videoNode?['sites'] is List) ...(videoNode!['sites'] as List),
    ];
    if (rawSitesList.isNotEmpty) {
      final usedKeys = <String>{};
      for (var i = 0; i < rawSitesList.length; i++) {
        final item = rawSitesList[i];
        if (item is! Map) continue;

        final rawKey = (item['key'] ?? '').toString().trim();
        final rawName = (item['name'] ?? rawKey).toString().trim();
        final cleanName = TitleCleaner.cleanSiteName(rawName);
        final api = (item['api'] ?? item['apiUrl'] ?? '').toString().trim();
        final rawType = item['type'];
        var ext = _stringifyExt(item['ext']);
        final jarField = (item['jar'] ?? '').toString().trim();

        final spider = api.split(RegExp('[?#]')).first.toLowerCase();
        final isCsp = spider.startsWith('csp_');
        if (spider.endsWith('.py') ||
            (rawType.toString() == '3' &&
                (const {'py', 'python', 'csp_python'}.contains(spider) ||
                    (!isCsp &&
                        ext.split(RegExp('[?#]')).first.toLowerCase().endsWith('.py'))))) {
          skippedPythonCount++;
          continue;
        }
        final isCatPawRoute = catPawBundleUrl != null &&
            catPawBundleUrl.isNotEmpty &&
            api.startsWith('/spider/');

        final isJsSite = isCatPawRoute || _isCatvodJsSite(rawType, api, ext);
        final keySeed = rawKey.isNotEmpty ? rawKey : _makeSiteKey(cleanName, i);
        final searchable = _toBool(item['searchable'], defaultValue: true);
        final quickSearch = _toBool(item['quickSearch'], defaultValue: true);
        final enabled = _toBool(item['enabled'], defaultValue: true);
        if (!isJsSite && JarCompatExtractor.isJarSite(rawType, spider, jarField)) {
          jars.add(JarSiteInput(
            rawIndex: i,
            rawKey: keySeed,
            cleanName: cleanName,
            api: spider,
            rawExt: item['ext'],
            extString: ext,
            searchable: searchable,
            quickSearch: quickSearch,
            enabled: enabled,
          ));
          continue;
        }

        final siteType = isJsSite
            ? SiteType.catvodJs
            : _detectSiteType(rawType, api);
        if (siteType == null) {
          continue;
        }

        String resolvedApi;
        if (isCatPawRoute) {
          resolvedApi =
              CatPawBundleHost.buildBundleSiteUrl(catPawBundleUrl, api);
        } else if (siteType == SiteType.catvodJs) {
          if (_isJsPath(api)) {
            resolvedApi = _resolveRelativeUrl(baseUrl, api);
            if (_isJsPath(ext) || _looksLikeRelativePath(ext)) {
              ext = _resolveRelativeUrl(baseUrl, ext);
            }
          } else if (_isJsPath(ext)) {
            // TVBox config where `ext` points directly to the `.js` spider script
            // (e.g. `type: 3, api: "drpy" / "js", ext: "./js/demo.js"`).
            resolvedApi = _resolveRelativeUrl(baseUrl, ext);
          } else {
            resolvedApi = _resolveRelativeUrl(baseUrl, api);
          }
        } else {
          resolvedApi = _resolveRelativeUrl(baseUrl, api);
        }

        if (!(resolvedApi.startsWith('http://') ||
            resolvedApi.startsWith('https://'))) {
          continue;
        }

        var key = keySeed;
        while (!usedKeys.add(key)) {
          key = '${key}_$i';
        }

        sites.add(
          SiteConfig(
            key: key,
            name: cleanName.isNotEmpty ? cleanName : key,
            type: siteType,
            apiUrl: resolvedApi,
            searchable: searchable,
            quickSearch: quickSearch,
            ext: ext,
            order: i,
            enabled: enabled,
          ),
        );
      }
    }

    final rawLivesList = <dynamic>[
      if (root['lives'] is List) ...(root['lives'] as List),
      if (videoNode?['lives'] is List) ...(videoNode!['lives'] as List),
    ];
    for (final entry in rawLivesList) {
      if (entry is! Map) continue;
      _extractLiveSources(entry, baseUrl, lives);
    }

    if (skippedPythonCount > 0) {
      warnings.add('已跳过 $skippedPythonCount 个不支持的 Python 爬虫');
    }
    return _ParsedRoot(
      sites: sites,
      lives: lives,
      baseUrl: baseUrl,
      inputs: jars,
      skippedPythonCount: skippedPythonCount,
      warnings: warnings,
    );
  }

  /// Convenience helper to construct a single custom site (CMS or Pan HTML).
  SiteConfig buildCustomSite({
    required String name,
    required String apiUrl,
    required SiteType type,
    String? key,
  }) {
    final trimmedUrl = HttpClient.normalizeUrl(apiUrl);
    final cleanName = TitleCleaner.cleanSiteName(name);
    return SiteConfig(
      key: (key != null && key.trim().isNotEmpty)
          ? key.trim()
          : _makeSiteKey(cleanName.isNotEmpty ? cleanName : trimmedUrl, 0),
      name: cleanName.isNotEmpty ? cleanName : trimmedUrl,
      type: type,
      apiUrl: trimmedUrl,
    );
  }

  /// Returns `true` when [raw] looks like a `.js` / `.mjs` script path or URL.
  static bool isJsPath(String raw) => _isJsPath(raw);

  static bool _isJsPath(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return false;
    // Ignore JSON objects/arrays in `ext`.
    if (trimmed.startsWith('{') || trimmed.startsWith('[')) return false;
    final clean = trimmed.split('#').first.split('?').first.trim().toLowerCase();
    return clean.endsWith('.js') || clean.endsWith('.mjs');
  }

  static bool _looksLikeRelativePath(String raw) {
    final t = raw.trim();
    return t.startsWith('./') || t.startsWith('../');
  }

  static bool _isCatvodJsSite(dynamic rawType, String api, String ext) {
    if (rawType is String && rawType.trim() == 'catvodJs') {
      return true;
    }
    if (_isJsPath(api)) return true;
    if (!_isJsPath(ext)) return false;
    final lowerApi = api.toLowerCase();
    final jsSpider = lowerApi.contains('drpy') || lowerApi.contains('js');
    if (lowerApi.startsWith('csp_')) return jsSpider;
    final typeInt = rawType is num
        ? rawType.toInt()
        : int.tryParse((rawType ?? '').toString());
    return jsSpider || typeInt == 3 || typeInt == null || api.isEmpty;
  }

  static SiteType? _detectSiteType(dynamic rawType, String api) {
    final lowerApi = api.toLowerCase();
    if (rawType is String) {
      switch (rawType.trim()) {
        case 'cmsJson':
          return SiteType.cmsJson;
        case 'cmsXml':
          return SiteType.cmsXml;
        case 'panHtml':
          return SiteType.panHtml;
        case 'appYsV2':
          return SiteType.appYsV2;
        case 'xbpq':
          return SiteType.xbpq;
        case 'catvodJs':
          return SiteType.catvodJs;
      }
    }
    if (_isJsPath(api)) return SiteType.catvodJs;

    final typeInt = rawType is num
        ? rawType.toInt()
        : int.tryParse((rawType ?? '').toString());

    if (typeInt == 0) return SiteType.cmsXml;
    if (typeInt == 1 || typeInt == 4) return SiteType.cmsJson;
    if (typeInt == 2) return SiteType.panHtml;

    if (lowerApi.contains('/provide/vod')) {
      if (lowerApi.contains('/at/xml') || lowerApi.contains('at=xml')) {
        return SiteType.cmsXml;
      }
      return SiteType.cmsJson;
    }

    if (lowerApi.startsWith('http://') || lowerApi.startsWith('https://')) {
      if (lowerApi.endsWith('.xml')) return SiteType.cmsXml;
      if (lowerApi.endsWith('.json')) return SiteType.cmsJson;
      return SiteType.panHtml;
    }
    return null;
  }

  static void _extractLiveSources(
    Map<dynamic, dynamic> entry,
    String? baseUrl,
    List<LiveSourceConfig> out,
  ) {
    final directUrl = (entry['url'] ?? '').toString().trim();
    if (directUrl.isNotEmpty) {
      final resolved = _resolveRelativeUrl(baseUrl, directUrl);
      if (resolved.startsWith('http://') || resolved.startsWith('https://')) {
        final name = (entry['name'] ?? entry['group'] ?? '直播源')
            .toString()
            .trim();
        out.add(LiveSourceConfig(name: name.isEmpty ? '直播源' : name, url: resolved));
      }
      return;
    }

    // Legacy TVBox format: `{group: "redirect", channels: [{name: ..., urls: ["proxy://...&ext=<base64>"]}]}'
    final channels = entry['channels'];
    if (channels is List) {
      for (final ch in channels) {
        if (ch is! Map) continue;
        final chName = (ch['name'] ?? '直播源').toString().trim();
        final urls = ch['urls'];
        if (urls is! List) continue;
        for (final raw in urls) {
          final s = raw.toString().trim();
          if (s.startsWith('http://') || s.startsWith('https://')) {
            out.add(LiveSourceConfig(
                name: chName, url: HttpClient.normalizeUrl(s)));
          } else if (s.contains('ext=')) {
            final idx = s.indexOf('ext=');
            final b64 = s.substring(idx + 4).split('&').first;
            try {
              final decoded = utf8.decode(base64Decode(b64)).trim();
              final resolved = _resolveRelativeUrl(baseUrl, decoded);
              if (resolved.startsWith('http://') ||
                  resolved.startsWith('https://')) {
                out.add(LiveSourceConfig(name: chName, url: resolved));
              }
            } catch (_) {
              // Ignore invalid base64 ext.
            }
          }
        }
      }
    }
  }

  static String _resolveRelativeUrl(String? baseUrl, String target) {
    final t = target.trim();
    if (t.isEmpty) return '';
    if (t.startsWith('http://') || t.startsWith('https://')) {
      return HttpClient.normalizeUrl(t);
    }
    if (baseUrl == null || baseUrl.isEmpty) return t;
    try {
      return HttpClient.normalizeUrl(Uri.parse(baseUrl).resolve(t).toString());
    } catch (_) {
      return t;
    }
  }

  static String _stringifyExt(dynamic ext) {
    if (ext == null) return '';
    if (ext is String) return ext;
    try {
      return jsonEncode(ext);
    } catch (_) {
      return ext.toString();
    }
  }

  static bool _toBool(dynamic value, {required bool defaultValue}) {
    if (value is bool) return value;
    if (value is num) return value != 0;
    if (value is String) {
      final l = value.trim().toLowerCase();
      if (l == '1' || l == 'true') return true;
      if (l == '0' || l == 'false') return false;
    }
    return defaultValue;
  }

  static String _makeSiteKey(String seed, int index) {
    final normalized = seed
        .toLowerCase()
        .replaceAll(RegExp(r'[^a-z0-9\u4e00-\u9fff]+'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    if (normalized.isEmpty) return 'site_$index';
    return normalized;
  }
}

class _ParsedRoot {
  _ParsedRoot({
    this.sites = const [],
    this.lives = const [],
    this.warnings = const [],
    this.skippedPythonCount = 0,
    String? baseUrl,
    List<JarSiteInput> inputs = const [],
  }) : extractor = JarCompatExtractor(
          baseUrl: baseUrl, nativeSites: inputs.isEmpty ? const [] : sites) {
    jars = extractor.extractSync(inputs);
  }

  final List<SiteConfig> sites;
  final List<LiveSourceConfig> lives;
  final List<String> warnings;
  final int skippedPythonCount;
  final JarCompatExtractor extractor;
  late final JarSyncExtractResult jars;

  SubscriptionImportResult finish() {
    final skipped = jars.skippedCount + jars.pendingRemoteExts.length;
    final additions = jars.sites;
    additions.sort((a, b) => a.rawIndex == b.rawIndex
        ? a.site.order.compareTo(b.site.order)
        : a.rawIndex.compareTo(b.rawIndex));
    final used = additions.isEmpty ? <String>{} : sites.map((s) => s.key).toSet();
    final merged = <SiteConfig>[];
    var index = 0;
    void insertBefore(int? limit) {
      while (index < additions.length &&
          (limit == null || additions[index].rawIndex < limit)) {
        final entry = additions[index++];
        var key = entry.site.key;
        while (!used.add(key)) {
          key = '${key}_${entry.rawIndex}';
        }
        merged.add(entry.site.copyWith(key: key, order: merged.length));
      }
    }

    for (final site in sites) {
      insertBefore(site.order);
      merged.add(site.order == merged.length ? site : site.copyWith(order: merged.length));
    }
    insertBefore(null);
    return SubscriptionImportResult(
      sites: merged,
      lives: lives,
      skippedJarCount: skipped,
      adaptedJarCount: jars.adaptedEntryCount,
      skippedPythonCount: skippedPythonCount,
      warnings: [
        ...warnings,
        if (merged.isNotEmpty && (jars.adaptedEntryCount > 0 || skipped > 0))
          SubscriptionLoader.kJarCompatAppliedMessage
        else if (skipped > 0)
          lives.isEmpty ? SubscriptionLoader.kAndroidJarOnlyMessage : '已跳过 $skipped 个安卓 .jar 源，当前线路仅提供直播',
      ],
    );
  }
}
