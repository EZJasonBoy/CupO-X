import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint, visibleForTesting;
import 'package:flutter/services.dart';

import '../cloud/pan_resolver.dart';
import '../models/playback_models.dart';
import '../models/site_config.dart';
import '../models/vod_item.dart';
import '../utils/doh_resolver.dart';
import '../utils/gbk_decoder.dart';
import '../utils/http_client.dart' as cupo_http;
import '../utils/poster_url_sanitizer.dart';
import '../utils/title_cleaner.dart';
import 'catpaw_bundle_host.dart';
import 'catvod_dart_fallback.dart';
import 'catvod_js_prelude.dart';
import 'cms_source_engine.dart';

/// Runtime selection mode for [CatVodJsEngine].
enum CatVodJsRuntimeMode {
  /// Automatically picks the best runtime:
  /// 1. Native MethodChannel (`com.cupo.x/js_runtime` -> iOS/macOS JSC, Android WebView)
  /// 2. Desktop host JS engine (`node` / macOS `osascript` / Windows `cscript`)
  /// 3. Pure-Dart lightweight CatVod JS interpreter fallback
  auto,

  /// Force desktop host JS engine (`node` / `osascript` / `cscript`) with Dart fallback.
  hostProcess,

  /// Force the zero-dependency pure-Dart CatVod JS interpreter fallback.
  dartFallback,
}

/// Parsed return payload from a CatVod spider's `play(flag, id, flags)` call.
class CatVodPlayResult {
  const CatVodPlayResult({
    required this.url,
    this.headers = const {},
    this.variants = const [],
    this.subtitles = const [],
    this.parse = 0,
    this.jx = 0,
  });

  final String url;
  final Map<String, String> headers;
  final List<StreamVariant> variants;
  final List<SubtitleTrack> subtitles;
  final int parse;
  final int jx;

  bool get isPanShareUrl => PanResolver.isPanUrl(url);
}

/// Thrown when a spider script is a QuickJS precompiled bytecode payload
/// (e.g. `//bb...` or binary QuickJS magic) rather than plaintext JavaScript.
class CatVodUnsupportedBytecodeException implements Exception {
  const CatVodUnsupportedBytecodeException([
    this.message = '该源为 QuickJS 预编译字节码格式，当前跨平台引擎暂不支持，请使用明文 .js 猫源',
  ]);

  final String message;

  @override
  String toString() => message;
}

/// Cross-platform native CatVodOpen / TVBox `.js` Spider engine supporting all
/// 5 platforms (iOS, macOS, Android/TV, Windows, Linux/tests) with zero heavy
/// C++ FFI dependencies.
class CatVodJsEngine {
  CatVodJsEngine({
    cupo_http.HttpClient? httpClient,
    this.runtimeMode = CatVodJsRuntimeMode.auto,
    MethodChannel? channel,
    this.nodeRpcTimeout = const Duration(seconds: 30),
    CatPawBundleHost? catPawHost,
    this.maxSessions = defaultMaxSessions,
    this.maxModuleSourceCacheEntries = defaultMaxModuleSourceCacheEntries,
  })  : assert(maxSessions > 0),
        assert(maxModuleSourceCacheEntries > 0),
        _http = httpClient ?? cupo_http.HttpClient(),
        _channel = channel ?? const MethodChannel(kChannelName),
        _catPawHost = catPawHost ?? CatPawBundleHost.shared {
    _catPawHost.addOnBundleStoppedListener(_onCatPawBundleStopped);
  }

  static const String kChannelName = 'com.cupo.x/js_runtime';
  static const int maxImportDepth = 8;
  static const int maxInlinedModules = 32;
  static const int defaultMaxSessions = 32;
  static const int defaultMaxModuleSourceCacheEntries = 64;

  final int maxSessions;
  final int maxModuleSourceCacheEntries;

  @visibleForTesting
  int get activeSessionCount => _sessions.length;
  @visibleForTesting
  int get moduleSourceCacheCount => _moduleSourceCache.length;
  @visibleForTesting
  List<String> get cachedSessionKeys => List.unmodifiable(_sessions.keys);
  @visibleForTesting
  List<String> get cachedModuleSourceKeys => List.unmodifiable(_moduleSourceCache.keys);
  @visibleForTesting
  int? get fallbackContextCount {
    final driver = _driver;
    return driver is _DartFallbackDriver ? driver._contexts.length : null;
  }

  final cupo_http.HttpClient _http;
  final CatVodJsRuntimeMode runtimeMode;
  final MethodChannel _channel;
  final Duration nodeRpcTimeout;
  final CatPawBundleHost _catPawHost;
  final Map<String, int> _initializedCatPawSites = {};
  final Map<String, String> _initializedCatPawCacheKeys = {};

  Map<String, String> _moduleSourceCache = {};
  final Map<String, String> _localStore = {};
  Map<String, List<BrowseFilterGroup>> _categoryFiltersCache = {};
  final Map<String, _SpiderSession> _sessions = {};
  final Map<String, Future<_SpiderSession>> _pendingInits = {};
  final List<String> _recentErrors = [];

  _JsRuntimeDriver? _driver;
  Future<_JsRuntimeDriver>? _driverFuture;
  bool _channelHandlerBound = false;

  /// Exposed for diagnostics/tests: active backend name (`native_channel`,
  /// `node_worker`, `osascript`, `cscript`, or `dart_fallback`).
  String get activeBackendName => _driver?.backendName ?? 'uninitialized';

  /// Recent structured runtime/parsing error messages for diagnostics & tests.
  List<String> get recentErrors => List.unmodifiable(_recentErrors);

  void _onCatPawBundleStopped(String cacheKey, int instanceId) {
    final toRemove = <String>[];
    _initializedCatPawSites.forEach((initKey, boundId) {
      if (boundId == instanceId &&
          _initializedCatPawCacheKeys[initKey] == cacheKey) {
        toRemove.add(initKey);
      }
    });
    for (final k in toRemove) {
      _initializedCatPawSites.remove(k);
      _initializedCatPawCacheKeys.remove(k);
    }
  }

  void _recordError(String stage, String siteKey, Object error) {
    final safeSite = cupo_http.HttpClient.redactCredentialsInText(siteKey);
    final safeErr = cupo_http.HttpClient.redactCredentialsInText('$error');
    final entry = '[CatVodJsEngine][$safeSite][$stage] $safeErr';
    _recentErrors.add(entry);
    if (_recentErrors.length > 50) {
      _recentErrors.removeAt(0);
    }
    debugPrint(entry);
  }

  /// Exposed for tests: number of currently pending Node worker RPC calls.
  @visibleForTesting
  int get pendingNodeRpcCount =>
      _driver is _NodeWorkerDriver ? (_driver as _NodeWorkerDriver).pendingCount : 0;

  /// Exposes shared `local.get`/`local.set` KV store (also useful in tests).
  Map<String, String> get localStore => _localStore;

  /// Returns cached category filter groups emitted by the spider's `home()`.
  List<BrowseFilterGroup> getCategoryFilters(String siteKey, String typeId) {
    return _categoryFiltersCache['$siteKey::$typeId'] ?? const [];
  }

  /// Stops any running or starting CatPawNode bundle processes not referenced
  /// by [keepBundleUrls] (even when backed by [CatPawBundleHost.shared]).
  Future<void> stopUnusedCatPawBundles({
    Set<String> keepBundleUrls = const {},
  }) async {
    final keepKeys = keepBundleUrls
        .map(CatPawBundleHost.bundleCacheKey)
        .toSet();
    // Detach old instances before yielding to a new selection.
    final removed = _catPawHost.activeBundleKeys.difference(keepKeys);
    _initializedCatPawSites.removeWhere(
      (key, _) => removed.contains(_initializedCatPawCacheKeys[key]),
    );
    _initializedCatPawCacheKeys.removeWhere((_, key) => removed.contains(key));
    await Future.wait(removed.map(_catPawHost.stopBundle));
  }

  /// Clears cached JS modules, spider sessions, and stops stale CatPawNode
  /// bundle hosts (preserving only bundles listed in [keepBundleUrls]).
  Future<void> clearCache({Set<String> keepBundleUrls = const {}}) async {
    _moduleSourceCache = {};
    _categoryFiltersCache = {};
    final oldSessions = _sessions.values.toList();
    _sessions.clear();
    _pendingInits.clear();
    _initializedCatPawSites.clear();
    _initializedCatPawCacheKeys.clear();
    await stopUnusedCatPawBundles(keepBundleUrls: keepBundleUrls);
    for (final session in oldSessions) {
      await _disposeContext(session.contextId);
    }
  }

  Future<void> dispose() async {
    _catPawHost.removeOnBundleStoppedListener(_onCatPawBundleStopped);
    await clearCache();
    final drv = _driver;
    _driver = null;
    _driverFuture = null;
    if (drv != null) {
      await drv.dispose();
    }
  }

  Future<void> _ensureCatPawSiteInitialized(
    SiteConfig site,
    ({String bundleUrl, String spiderPath}) bundleSite,
  ) async {
    final cacheKey = CatPawBundleHost.bundleCacheKey(bundleSite.bundleUrl);
    final initKey = '$cacheKey|${bundleSite.spiderPath}|${site.ext}';
    final instanceId =
        await _catPawHost.ensureBundleInstanceId(bundleSite.bundleUrl);
    if (_initializedCatPawSites[initKey] == instanceId) return;
    dynamic extBody = const <String, dynamic>{};
    final trimmed = site.ext.trim();
    if (trimmed.startsWith('{') && trimmed.endsWith('}')) {
      try {
        final dec = jsonDecode(trimmed);
        if (dec is Map) extBody = Map<String, dynamic>.from(dec);
      } catch (_) {}
    }
    await _catPawHost.callSpider(
      bundleUrl: bundleSite.bundleUrl,
      spiderPath: bundleSite.spiderPath,
      action: 'init',
      body:
          extBody is Map<String, dynamic> ? extBody : const <String, dynamic>{},
    );
    final currentId = _catPawHost.getRunningInstanceId(bundleSite.bundleUrl);
    if (currentId == instanceId) {
      _initializedCatPawSites[initKey] = instanceId;
      _initializedCatPawCacheKeys[initKey] = cacheKey;
    }
  }

  Future<dynamic> _callCatPawAction(
    SiteConfig site,
    ({String bundleUrl, String spiderPath}) bundleSite, {
    required String action,
    Map<String, dynamic>? body,
  }) async {
    final generation = _moduleSourceCache;
    final url = bundleSite.bundleUrl;
    Future<dynamic> invoke() => _catPawHost.callSpider(
          bundleUrl: url,
          spiderPath: bundleSite.spiderPath,
          action: action,
          body: body,
        );

    await _ensureCatPawSiteInitialized(site, bundleSite);
    if (!identical(generation, _moduleSourceCache)) throw StateError('站源已切换');
    final instance = _catPawHost.getRunningInstanceId(url);
    try {
      return await invoke();
    } on IOException catch (error) {
      if (error is! SocketException && error is! HttpException) rethrow;
      if (!identical(generation, _moduleSourceCache)) rethrow;
      // A late socket error from an old process must never stop its replacement.
      if (instance != null && _catPawHost.getRunningInstanceId(url) == instance) {
        await _catPawHost.stopBundle(url);
      }
      if (!identical(generation, _moduleSourceCache)) rethrow;
      await _ensureCatPawSiteInitialized(site, bundleSite);
      if (!identical(generation, _moduleSourceCache)) rethrow;
      return invoke();
    }
  }

  // ---------------------------------------------------------------------------
  // 7 Standard CatVodOpen / TVBox JS Spider Lifecycle Methods
  // ---------------------------------------------------------------------------

  /// Ensures the spider script + relative ESM imports are bundled, evaluated,
  /// and `init(ext)` has completed for [site].
  Future<void> ensureInitialized(SiteConfig site) async {
    final bundleSite = CatPawBundleHost.parseBundleSiteUrl(site.apiUrl);
    if (bundleSite != null) {
      await _ensureCatPawSiteInitialized(site, bundleSite);
      return;
    }
    await _getOrInitSession(site);
  }

  /// Calls `home(true)` and automatically falls back to `homeVod()` when
  /// `home()` returns categories without an inline video list.
  Future<HomePageData> fetchHome(SiteConfig site) async {
    final filters = _categoryFiltersCache;
    final bundleSite = CatPawBundleHost.parseBundleSiteUrl(site.apiUrl);
    final dynamic rawHome;
    if (bundleSite != null) {
      rawHome = await _callCatPawAction(
        site,
        bundleSite,
        action: 'home',
        body: const {'filter': true},
      );
    } else {
      rawHome = await _callSpider(site, 'home', const [true]);
    }
    if (!identical(filters, _categoryFiltersCache)) throw StateError('站源已切换');
    final homeMap = _decodeSpiderMap(rawHome);

    final categories = <VodCategory>[];
    final filtersMap = homeMap['filters'] is Map
        ? Map<String, dynamic>.from(homeMap['filters'] as Map)
        : const <String, dynamic>{};

    final rawClasses = homeMap['class'];
    if (rawClasses is List) {
      for (final c in rawClasses) {
        if (c is! Map) continue;
        final id = (c['type_id'] ?? '').toString().trim();
        final name = (c['type_name'] ?? '').toString().trim();
        if (id.isEmpty || name.isEmpty) continue;

        final parsedGroups = _parseCatVodFilterGroups(filtersMap[id]);
        if (parsedGroups.isNotEmpty) {
          _categoryFiltersCache['${site.key}::$id'] = parsedGroups;
        }
        categories.add(
          VodCategory(
            typeId: id,
            typeName: name,
            filters: _toVodCategoryFiltersMap(parsedGroups),
          ),
        );
      }
    }

    var items = _parseVodList(homeMap['list'], site);
    if (items.isEmpty) {
      try {
        final dynamic rawHomeVod;
        if (bundleSite != null) {
          rawHomeVod = await _callCatPawAction(
            site,
            bundleSite,
            action: 'homeVod',
            body: const {},
          );
        } else {
          rawHomeVod = await _callSpider(site, 'homeVod', const []);
        }
        final homeVodMap = _decodeSpiderMap(rawHomeVod);
        items = _parseVodList(homeVodMap['list'], site);
      } catch (_) {
        // Some spiders omit homeVod(); keep categories intact.
      }
    }

    return HomePageData(categories: categories, items: items);
  }

  /// Explicitly calls `homeVod()`.
  Future<List<VodItem>> fetchHomeVod(SiteConfig site) async {
    final bundleSite = CatPawBundleHost.parseBundleSiteUrl(site.apiUrl);
    final dynamic raw;
    if (bundleSite != null) {
      raw = await _callCatPawAction(
        site,
        bundleSite,
        action: 'homeVod',
        body: const {},
      );
    } else {
      raw = await _callSpider(site, 'homeVod', const []);
    }
    final map = _decodeSpiderMap(raw);
    return _parseVodList(map['list'], site);
  }

  /// Calls `category(tid, pg, filter, extend)`.
  Future<List<VodItem>> fetchCategory(
    SiteConfig site,
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
  }) async {
    final extend = <String, String>{
      if (filters?.sortBy.isNotEmpty == true) 'by': filters!.sortBy,
      if (filters?.genreClass.isNotEmpty == true) 'class': filters!.genreClass,
      if (filters?.area.isNotEmpty == true) 'area': filters!.area,
      if (filters?.year.isNotEmpty == true) 'year': filters!.year,
    };
    final bundleSite = CatPawBundleHost.parseBundleSiteUrl(site.apiUrl);
    final dynamic raw;
    if (bundleSite != null) {
      raw = await _callCatPawAction(
        site,
        bundleSite,
        action: 'category',
        body: {
          'id': typeId,
          'page': '$page',
          'filter': extend.isNotEmpty,
          'filters': extend,
        },
      );
    } else {
      raw = await _callSpider(
        site,
        'category',
        [typeId, '$page', extend.isNotEmpty, extend],
      );
    }
    final map = _decodeSpiderMap(raw);
    return _parseVodList(map['list'], site);
  }

  /// Calls `detail(id)` and parses `vod_play_from` / `vod_play_url` (including
  /// automatic Quark / UC / Baidu / `push://` pan share detection).
  Future<VodItem?> fetchDetail(
    SiteConfig site,
    String vodId, {
    String fallbackTitle = '',
  }) async {
    if (vodId.trim().isEmpty) return null;
    try {
      final bundleSite = CatPawBundleHost.parseBundleSiteUrl(site.apiUrl);
      final dynamic raw;
      if (bundleSite != null) {
        raw = await _callCatPawAction(
          site,
          bundleSite,
          action: 'detail',
          body: {'id': vodId},
        );
      } else {
        raw = await _callSpider(site, 'detail', [vodId]);
      }
      final map = _decodeSpiderMap(raw);
      final items = _parseVodList(
        map['list'],
        site,
        allowEmptyTitle: true,
        fallbackId: vodId,
        fallbackTitle: fallbackTitle,
      );
      if (items.isNotEmpty) return items.first;
      // Some spiders return a single vod map directly instead of `{list:[...]}`.
      if (map['vod_id'] != null ||
          map['vod_name'] != null ||
          map['vod_play_from'] != null ||
          map['vod_play_url'] != null) {
        return _parseVodItem(
          map,
          site,
          allowEmptyTitle: true,
          fallbackId: vodId,
          fallbackTitle: fallbackTitle,
        );
      }
      _recordError(
        'detail',
        site.key,
        'detail($vodId) returned empty/unrecognized payload: ${_previewPayload(raw)}',
      );
      return null;
    } catch (e) {
      _recordError('detail', site.key, 'detail($vodId) threw: $e');
      rethrow;
    }
  }

  /// Calls `search(wd, quick, pg)`.
  Future<List<VodItem>> search(
    SiteConfig site,
    String keyword, {
    bool quick = false,
    int page = 1,
  }) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];
    try {
      final bundleSite = CatPawBundleHost.parseBundleSiteUrl(site.apiUrl);
      final dynamic raw;
      if (bundleSite != null) {
        raw = await _callCatPawAction(
          site,
          bundleSite,
          action: 'search',
          body: {'wd': kw, 'quick': quick, 'page': '$page'},
        );
      } else {
        raw = await _callSpider(site, 'search', [kw, quick, '$page']);
      }
      final map = _decodeSpiderMap(raw);
      return _parseVodList(map['list'], site);
    } catch (e) {
      _recordError('search', site.key, 'search("$kw") threw: $e');
      rethrow;
    }
  }

  /// Calls `play(flag, id, flags)` and returns normalized URL, headers,
  /// optional multi-quality variants, subtitles, and pan-link detection.
  Future<CatVodPlayResult> resolvePlay(
    SiteConfig site, {
    required String flag,
    required String id,
    List<String> flags = const [],
  }) async {
    try {
      final bundleSite = CatPawBundleHost.parseBundleSiteUrl(site.apiUrl);
      final dynamic raw;
      if (bundleSite != null) {
        raw = await _callCatPawAction(
          site,
          bundleSite,
          action: 'play',
          body: {'flag': flag, 'id': id, 'flags': flags},
        );
      } else {
        raw = await _callSpider(site, 'play', [flag, id, flags]);
      }
      final map = _decodeSpiderMap(raw);

      final headers = _extractHeadersMap(map['header'] ?? map['headers']);
      final parseFlag = _asInt(map['parse']);
      final jxFlag = _asInt(map['jx']);

      String normalizeCandidate(String rawCandidate) {
        final unwrapped = CmsSourceEngine.unwrapPushUrl(rawCandidate);
        if (bundleSite != null) {
          return _catPawHost.resolveLocalPlayUrl(
            bundleSite.bundleUrl,
            unwrapped,
          );
        }
        return unwrapped;
      }

      final rawUrl = map['url'];
      var primaryUrl = '';
      final variants = <StreamVariant>[];

      if (rawUrl is List) {
        // CatVodOpen multi-quality array: ["4K", "https://...", "1080P", "https://..."]
        for (var i = 0; i + 1 < rawUrl.length; i += 2) {
          final label = rawUrl[i].toString().trim();
          final candidate = normalizeCandidate(rawUrl[i + 1].toString());
          if (candidate.isEmpty) continue;
          if (primaryUrl.isEmpty) primaryUrl = candidate;
          variants.add(
            StreamVariant(
              label: label.isNotEmpty ? label : '线路${variants.length + 1}',
              url: candidate,
              headers: headers,
            ),
          );
        }
        if (primaryUrl.isEmpty && rawUrl.isNotEmpty) {
          primaryUrl = normalizeCandidate(rawUrl.first.toString());
        }
      } else if (rawUrl != null) {
        primaryUrl = normalizeCandidate(rawUrl.toString());
      }

      if (primaryUrl.isEmpty) {
        _recordError(
          'play',
          site.key,
          'play(flag="$flag", id="$id") returned empty url: ${_previewPayload(raw)}',
        );
      }

      final subtitles = <SubtitleTrack>[];
      final rawSubs = map['subs'] ?? map['subt'];
      if (rawSubs is List) {
        for (final s in rawSubs) {
          if (s is Map) {
            final subUrl = (s['url'] ?? '').toString().trim();
            if (subUrl.isEmpty) continue;
            final subtitleHeaders = <String, String>{};
            final rawHeaders = s['headers'] ?? s['header'];
            if (rawHeaders is Map) {
              rawHeaders.forEach((key, value) {
                final k = key.toString().trim();
                final v = (value ?? '').toString().trim();
                if (k.isNotEmpty && v.isNotEmpty) subtitleHeaders[k] = v;
              });
            }
            final isHttpSubtitle =
                subUrl.startsWith('http://') || subUrl.startsWith('https://');
            if (subtitleHeaders.isEmpty && isHttpSubtitle && headers.isNotEmpty) {
              subtitleHeaders.addAll(headers);
            }
            subtitles.add(
              SubtitleTrack(
                title: (s['name'] ?? s['title'] ?? '外挂字幕').toString().trim(),
                url: subUrl,
                language: (s['lang'] ?? s['language'] ?? '').toString().trim(),
                headers: subtitleHeaders,
              ),
            );
          }
        }
      } else if (rawSubs is String && rawSubs.trim().isNotEmpty) {
        final subUrl = rawSubs.trim();
        final isHttpSubtitle =
            subUrl.startsWith('http://') || subUrl.startsWith('https://');
        subtitles.add(
          SubtitleTrack(
            title: '外挂字幕',
            url: subUrl,
            headers: isHttpSubtitle && headers.isNotEmpty
                ? Map<String, String>.from(headers)
                : const {},
          ),
        );
      }

      return CatVodPlayResult(
        url: primaryUrl,
        headers: headers,
        variants: variants,
        subtitles: subtitles,
        parse: parseFlag,
        jx: jxFlag,
      );
    } catch (e) {
      _recordError('play', site.key, 'play(flag="$flag", id="$id") threw: $e');
      rethrow;
    }
  }

  static String _previewPayload(dynamic raw) {
    if (raw == null) return 'null';
    final s = raw.toString().replaceAll(RegExp(r'\s+'), ' ').trim();
    return s.length > 160 ? '${s.substring(0, 160)}...' : s;
  }

  // ---------------------------------------------------------------------------
  // ESM Bundler & Recursive Relative Import Pre-fetching
  // ---------------------------------------------------------------------------

  /// Returns `true` when [source] is a QuickJS precompiled bytecode payload
  /// (such as `//bbQ0FUT1...` or binary QuickJS magic) rather than plaintext JS.
  @visibleForTesting
  static bool isQuickJsBytecode(String source) {
    if (source.isEmpty) return false;
    var s = source;
    if (s.startsWith('\uFEFF')) s = s.substring(1);
    final trimmed = s.trimLeft();
    if (trimmed.isEmpty) return false;
    if (trimmed.startsWith('//bb')) {
      final nl = trimmed.indexOf('\n');
      final firstLine = (nl >= 0 ? trimmed.substring(0, nl) : trimmed).trim();
      if (firstLine.length >= 20 &&
          RegExp(r'^//bb[A-Za-z0-9+/=_-]{16,}$').hasMatch(firstLine)) {
        return true;
      }
    }
    // Binary QuickJS bytecode magic: contains NUL bytes or starts with BC version byte
    final probeLen = trimmed.length < 64 ? trimmed.length : 64;
    var controlCount = 0;
    for (var i = 0; i < probeLen; i++) {
      final c = trimmed.codeUnitAt(i);
      if (c == 0) return true;
      if (c < 0x09 || (c > 0x0d && c < 0x20)) controlCount++;
    }
    if (trimmed.codeUnitAt(0) == 0x02 && controlCount >= 3) {
      return true;
    }
    return false;
  }

  static bool _looksLikeHtmlErrorPage(String text) {
    final t = text.trimLeft().toLowerCase();
    return t.startsWith('<!doctype html') ||
        t.startsWith('<html') ||
        t.startsWith('<?xml');
  }

  /// Fetches [entryUrl], recursively resolves & inlines all relative/HTTP
  /// `import ... from '...'` modules (with in-memory caching, cycle guard,
  /// [maxDepth] depth cap, and [maxModules] total inlined module cap), and
  /// transforms ES Module syntax into a sandbox-ready bundle.
  Future<({String bundleCode, bool isCatVodEvalReturn, int inlinedModuleCount})>
      bundleSpiderScript(
    String entryUrl, {
    int maxDepth = maxImportDepth,
    int maxModules = maxInlinedModules,
  }) async {
    final sourceCache = _moduleSourceCache;
    final entrySource = await _fetchModuleSource(sourceCache, entryUrl);
    if (isQuickJsBytecode(entrySource)) {
      throw const CatVodUnsupportedBytecodeException();
    }
    final isCatVodEvalReturn = entrySource.contains('__jsEvalReturn');

    final orderedModules = <({String id, String body})>[];
    final visited = <String>{};
    var reservedModules = 0;

    Future<String> processModule(
      String modUrl, {
      required bool isEntry,
      required int depth,
    }) async {
      if (!isEntry) {
        if (depth > maxDepth ||
            reservedModules >= maxModules ||
            visited.contains(modUrl)) {
          return modUrl;
        }
        reservedModules++;
      }
      visited.add(modUrl);

      String raw;
      if (isEntry) {
        raw = entrySource;
      } else {
        try {
          raw = await _fetchModuleSource(sourceCache, modUrl);
        } catch (e) {
          final safeEntry = cupo_http.HttpClient.maskUserInfoForDisplay(entryUrl);
          final safeMod = cupo_http.HttpClient.maskUserInfoForDisplay(modUrl);
          final safeErr = cupo_http.HttpClient.redactCredentialsInText('$e');
          _recordError('bundle', safeEntry, 'Dependency fetch failed ($safeMod): $safeErr');
          const stub = '// unavailable external dependency degraded safely';
          _writeCachedModuleSource(sourceCache, modUrl, stub);
          orderedModules.add((id: modUrl, body: stub));
          return '';
        }
        if (isQuickJsBytecode(raw)) {
          throw const CatVodUnsupportedBytecodeException();
        }
        if (_looksLikeHtmlErrorPage(raw)) {
          final safeEntry = cupo_http.HttpClient.maskUserInfoForDisplay(entryUrl);
          final safeMod = cupo_http.HttpClient.maskUserInfoForDisplay(modUrl);
          _recordError(
            'bundle',
            safeEntry,
            'Dependency returned HTML error/WAF page ($safeMod); degraded safely',
          );
          const stub = '// HTML error page dependency degraded safely';
          _writeCachedModuleSource(sourceCache, modUrl, stub);
          orderedModules.add((id: modUrl, body: stub));
          return '';
        }
      }

      final transformed = await _transformEsmSource(
        raw,
        currentUrl: modUrl,
        onDependency: (depUrl) async {
          if (depth + 1 > maxDepth || reservedModules >= maxModules) {
            return;
          }
          await processModule(depUrl, isEntry: false, depth: depth + 1);
        },
      );

      if (!isEntry) {
        orderedModules.add((id: modUrl, body: transformed));
      }
      return transformed;
    }

    final entryBody = await processModule(entryUrl, isEntry: true, depth: 0);
    final sb = StringBuffer();

    for (final mod in orderedModules) {
      sb.writeln(
        'globalThis.__cupoModules[${jsonEncode(mod.id)}] = (function() {',
      );
      sb.writeln('  const __exports = {};');
      sb.writeln(mod.body);
      sb.writeln('  return __exports;');
      sb.writeln('})();');
    }

    sb.writeln('globalThis.__cupoEntryExports = (function() {');
    sb.writeln('  const __exports = {};');
    sb.writeln(entryBody);
    sb.writeln('  return __exports;');
    sb.writeln('})();');

    // Resolve spider instance across all CatVodOpen / CatPawOpen / drpy2 / TVBox export conventions.
    sb.writeln('''
(function() {
  const __mod = globalThis.__cupoEntryExports || {};
  let __sp = globalThis.__JS_SPIDER__;
  if (typeof __sp === 'function') __sp = __sp();
  if (!__sp && typeof __mod.__JS_SPIDER__ === 'function') {
    __sp = __mod.__JS_SPIDER__();
  } else if (!__sp && __mod.__JS_SPIDER__ && typeof __mod.__JS_SPIDER__ === 'object') {
    __sp = __mod.__JS_SPIDER__;
  } else if (!__sp && typeof __mod.__jsEvalReturn === 'function') {
    __sp = __mod.__jsEvalReturn();
  } else if (!__sp && __mod.default) {
    if (typeof __mod.default === 'object' && typeof __mod.default.api === 'function' && typeof globalThis.__cupoWrapCatPawSpider === 'function') {
      __sp = globalThis.__cupoWrapCatPawSpider(__mod.default);
    } else {
      __sp = typeof __mod.default === 'function' ? __mod.default() : __mod.default;
    }
  }
  globalThis.__JS_SPIDER__ = __sp;
})();
''');

    return (
      bundleCode: sb.toString(),
      isCatVodEvalReturn: isCatVodEvalReturn,
      inlinedModuleCount: orderedModules.length,
    );
  }

  String? _readCachedModuleSource(Map<String, String> cache, String url) {
    final content = cache.remove(url);
    if (content != null) cache[url] = content;
    return content;
  }

  void _writeCachedModuleSource(
    Map<String, String> cache,
    String url,
    String content,
  ) {
    cache.remove(url);
    cache[url] = content;
    while (cache.length > maxModuleSourceCacheEntries) {
      cache.remove(cache.keys.first);
    }
  }

  Future<String> _fetchModuleSource(Map<String, String> cache, String url) async {
    final cached = _readCachedModuleSource(cache, url);
    if (cached != null) return cached;

    final uri = Uri.tryParse(url);
    final isLoopback = uri != null &&
        (uri.host == '127.0.0.1' ||
            uri.host == 'localhost' ||
            uri.host == '::1');
    final text = isLoopback
        ? await _http.getText(url)
        : await _http.getTextWithVpnOrDirectFallback(url);
    _writeCachedModuleSource(cache, url, text);
    return text;
  }

  static bool _isIdentStart(int cu) =>
      (cu >= 0x41 && cu <= 0x5A) ||
      (cu >= 0x61 && cu <= 0x7A) ||
      cu == 0x5F ||
      cu == 0x24 ||
      cu >= 0x80;

  static bool _isIdentPart(int cu) =>
      _isIdentStart(cu) || (cu >= 0x30 && cu <= 0x39);

  static bool _isWhitespace(int cu) =>
      cu == 0x20 || cu == 0x09 || cu == 0x0A || cu == 0x0D || cu == 0x0C;

  static const Set<String> _regexPrevTokens = {
    '',
    '(',
    ',',
    '=',
    ':',
    '[',
    '!',
    '&',
    '|',
    '?',
    '{',
    '}',
    ';',
    '\n',
    '+',
    '-',
    '*',
    '%',
    '^',
    '~',
    '<',
    '>',
    'return',
    'case',
    'throw',
    'in',
    'of',
    'typeof',
    'void',
    'delete',
    'yield',
    'await',
    'else',
    'do',
    'export',
    'default',
  };

  static int _skipSpacesAndComments(String s, int pos) {
    final len = s.length;
    var i = pos;
    while (i < len) {
      final cu = s.codeUnitAt(i);
      if (_isWhitespace(cu)) {
        i++;
      } else if (cu == 0x2F && i + 1 < len && s.codeUnitAt(i + 1) == 0x2F) {
        i += 2;
        while (i < len && s.codeUnitAt(i) != 0x0A) {
          i++;
        }
      } else if (cu == 0x2F && i + 1 < len && s.codeUnitAt(i + 1) == 0x2A) {
        i += 2;
        while (i + 1 < len &&
            !(s.codeUnitAt(i) == 0x2A && s.codeUnitAt(i + 1) == 0x2F)) {
          i++;
        }
        i = i + 1 < len ? i + 2 : len;
      } else {
        break;
      }
    }
    return i;
  }

  static ({String value, int end})? _readQuotedString(String s, int pos) {
    if (pos >= s.length) return null;
    final quote = s.codeUnitAt(pos);
    if (quote != 0x27 && quote != 0x22) return null; // ' or "
    var i = pos + 1;
    final sb = StringBuffer();
    while (i < s.length) {
      final cu = s.codeUnitAt(i);
      if (cu == 0x5C && i + 1 < s.length) {
        sb.writeCharCode(s.codeUnitAt(i + 1));
        i += 2;
        continue;
      }
      if (cu == quote) {
        return (value: sb.toString(), end: i + 1);
      }
      sb.writeCharCode(cu);
      i++;
    }
    return null;
  }

  static int _skipQuotedLiteral(String s, int pos) {
    final quote = s.codeUnitAt(pos);
    var i = pos + 1;
    while (i < s.length) {
      final cu = s.codeUnitAt(i);
      if (cu == 0x5C && i + 1 < s.length) {
        i += 2;
        continue;
      }
      if (cu == quote) return i + 1;
      i++;
    }
    return s.length;
  }

  static int _skipTemplateLiteral(String s, int pos) {
    var i = pos + 1; // skip opening `
    while (i < s.length) {
      final cu = s.codeUnitAt(i);
      if (cu == 0x5C && i + 1 < s.length) {
        i += 2;
        continue;
      }
      if (cu == 0x60) return i + 1; // closing `
      if (cu == 0x24 && i + 1 < s.length && s.codeUnitAt(i + 1) == 0x7B) {
        // ${ ... }
        i += 2;
        var depth = 1;
        var prevTok = '{';
        while (i < s.length && depth > 0) {
          final c = s.codeUnitAt(i);
          if (c == 0x27 || c == 0x22) {
            i = _skipQuotedLiteral(s, i);
            prevTok = 'STR';
          } else if (c == 0x60) {
            i = _skipTemplateLiteral(s, i);
            prevTok = 'STR';
          } else if (c == 0x2F && i + 1 < s.length && s.codeUnitAt(i + 1) == 0x2F) {
            i += 2;
            while (i < s.length && s.codeUnitAt(i) != 0x0A) {
              i++;
            }
          } else if (c == 0x2F && i + 1 < s.length && s.codeUnitAt(i + 1) == 0x2A) {
            i += 2;
            while (i + 1 < s.length &&
                !(s.codeUnitAt(i) == 0x2A && s.codeUnitAt(i + 1) == 0x2F)) {
              i++;
            }
            i = i + 1 < s.length ? i + 2 : s.length;
          } else if (c == 0x2F && _regexPrevTokens.contains(prevTok)) {
            final end = _skipRegexLiteral(s, i);
            if (end > i + 1) {
              i = end;
              prevTok = 'REGEX';
            } else {
              i++;
              prevTok = '/';
            }
          } else if (_isIdentStart(c)) {
            final start = i;
            i++;
            while (i < s.length && _isIdentPart(s.codeUnitAt(i))) {
              i++;
            }
            prevTok = s.substring(start, i);
          } else if (c == 0x7B) {
            depth++;
            i++;
            prevTok = '{';
          } else if (c == 0x7D) {
            depth--;
            i++;
            prevTok = '}';
          } else {
            i++;
            if (!_isWhitespace(c)) {
              prevTok = String.fromCharCode(c);
            }
          }
        }
        continue;
      }
      i++;
    }
    return s.length;
  }

  static int _skipRegexLiteral(String s, int pos) {
    var i = pos + 1; // skip opening /
    var inClass = false;
    while (i < s.length) {
      final cu = s.codeUnitAt(i);
      if (cu == 0x5C && i + 1 < s.length) {
        i += 2;
        continue;
      }
      if (cu == 0x0A || cu == 0x0D) return pos + 1; // unterminated
      if (cu == 0x5B) {
        inClass = true;
      } else if (cu == 0x5D) {
        inClass = false;
      } else if (cu == 0x2F && !inClass) {
        i++;
        while (i < s.length && _isIdentStart(s.codeUnitAt(i))) {
          i++;
        }
        return i;
      }
      i++;
    }
    return pos + 1;
  }

  static bool _matchesKeywordAt(String s, int pos, String kw) {
    if (pos + kw.length > s.length) return false;
    if (!s.startsWith(kw, pos)) return false;
    if (pos > 0 && _isIdentPart(s.codeUnitAt(pos - 1))) return false;
    final after = pos + kw.length;
    if (after < s.length && _isIdentPart(s.codeUnitAt(after))) return false;
    return true;
  }

  Future<String> _transformEsmSource(
    String source, {
    required String currentUrl,
    required Future<void> Function(String depUrl) onDependency,
  }) async {
    var code = source;
    if (code.startsWith('\uFEFF')) {
      code = code.substring(1);
    }

    final out = StringBuffer();
    final extraExports = <String>[];
    final len = code.length;
    var i = 0;
    var braceDepth = 0;
    var parenDepth = 0;
    var bracketDepth = 0;
    var atStmtBoundary = true;
    var prevSigToken = '';
    var tempSeq = 1;

    while (i < len) {
      final cu = code.codeUnitAt(i);

      // 1. Line comment
      if (cu == 0x2F && i + 1 < len && code.codeUnitAt(i + 1) == 0x2F) {
        final start = i;
        i += 2;
        while (i < len && code.codeUnitAt(i) != 0x0A) {
          i++;
        }
        out.write(code.substring(start, i));
        continue;
      }

      // 2. Block comment
      if (cu == 0x2F && i + 1 < len && code.codeUnitAt(i + 1) == 0x2A) {
        final start = i;
        i += 2;
        while (i + 1 < len &&
            !(code.codeUnitAt(i) == 0x2A && code.codeUnitAt(i + 1) == 0x2F)) {
          i++;
        }
        i = i + 1 < len ? i + 2 : len;
        out.write(code.substring(start, i));
        continue;
      }

      // 3. String literal
      if (cu == 0x27 || cu == 0x22) {
        final end = _skipQuotedLiteral(code, i);
        out.write(code.substring(i, end));
        i = end;
        atStmtBoundary = false;
        prevSigToken = 'STR';
        continue;
      }

      // 4. Template literal
      if (cu == 0x60) {
        final end = _skipTemplateLiteral(code, i);
        out.write(code.substring(i, end));
        i = end;
        atStmtBoundary = false;
        prevSigToken = 'STR';
        continue;
      }

      // 5. Regex literal vs division
      if (cu == 0x2F && _regexPrevTokens.contains(prevSigToken)) {
        final end = _skipRegexLiteral(code, i);
        if (end > i + 1) {
          out.write(code.substring(i, end));
          i = end;
          atStmtBoundary = false;
          prevSigToken = 'REGEX';
          continue;
        }
      }

      // 6. Top-level ESM `import` / `export`
      final atTopLevel =
          braceDepth == 0 && parenDepth == 0 && bracketDepth == 0 && atStmtBoundary;

      if (atTopLevel && _matchesKeywordAt(code, i, 'import')) {
        final parsed = _tryParseImportStatement(code, i);
        if (parsed != null) {
          final modKey = await _resolveImportSpecifier(
            parsed.specifier,
            currentUrl: currentUrl,
            onDependency: onDependency,
          );
          out.write(_rewriteImportClause(parsed.clause, modKey, tempSeq++));
          i = parsed.end;
          atStmtBoundary = true;
          prevSigToken = ';';
          continue;
        }
      }

      if (atTopLevel && _matchesKeywordAt(code, i, 'export')) {
        final handled = await _tryRewriteExportStatement(
          code,
          i,
          currentUrl: currentUrl,
          onDependency: onDependency,
          extraExports: extraExports,
          tempSeq: tempSeq,
        );
        if (handled != null) {
          tempSeq = handled.nextTempSeq;
          out.write(handled.replacement);
          i = handled.end;
          atStmtBoundary = handled.endsStatement;
          prevSigToken = handled.endsStatement ? ';' : handled.prevToken;
          continue;
        }
      }

      // 7. Identifiers & keywords
      if (_isIdentStart(cu)) {
        final start = i;
        i++;
        while (i < len && _isIdentPart(code.codeUnitAt(i))) {
          i++;
        }
        final word = code.substring(start, i);
        out.write(word);
        atStmtBoundary = false;
        prevSigToken = word;
        continue;
      }

      // 8. Structural punctuation & whitespace
      out.writeCharCode(cu);
      i++;
      if (cu == 0x7B) {
        braceDepth++;
        atStmtBoundary = true;
        prevSigToken = '{';
      } else if (cu == 0x7D) {
        if (braceDepth > 0) braceDepth--;
        atStmtBoundary = true;
        prevSigToken = '}';
      } else if (cu == 0x28) {
        parenDepth++;
        atStmtBoundary = false;
        prevSigToken = '(';
      } else if (cu == 0x29) {
        if (parenDepth > 0) parenDepth--;
        atStmtBoundary = false;
        prevSigToken = ')';
      } else if (cu == 0x5B) {
        bracketDepth++;
        atStmtBoundary = false;
        prevSigToken = '[';
      } else if (cu == 0x5D) {
        if (bracketDepth > 0) bracketDepth--;
        atStmtBoundary = false;
        prevSigToken = ']';
      } else if (cu == 0x3B) {
        atStmtBoundary = true;
        prevSigToken = ';';
      } else if (cu == 0x0A || cu == 0x0D) {
        atStmtBoundary = true;
      } else if (!_isWhitespace(cu)) {
        atStmtBoundary = false;
        prevSigToken = String.fromCharCode(cu);
      }
    }

    var result = out.toString();
    if (extraExports.isNotEmpty) {
      result = '$result\n${extraExports.join('\n')}\n';
    }
    return result;
  }

  /// Parses an ESM `import` statement starting at [start] (which points at `i` of `import`).
  /// Supports minified/obfuscated forms:
  /// - `import"spec";`
  /// - `import *as ns from'spec';` / `import*as ns from"spec";`
  /// - `import{a,b as c}from"spec";`
  /// - `import def,{a,b}from"spec";`
  /// - `import 模板 from"spec";`
  static ({String clause, String specifier, int end})? _tryParseImportStatement(
    String code,
    int start,
  ) {
    final len = code.length;
    var p = _skipSpacesAndComments(code, start + 6); // after 'import'
    if (p >= len) return null;

    final nextCu = code.codeUnitAt(p);
    // Dynamic `import(...)` or `import.meta` -> not an ESM import declaration.
    if (nextCu == 0x28 || nextCu == 0x2E) return null;

    // Side-effect import: `import "spec"` / `import'spec'`
    if (nextCu == 0x27 || nextCu == 0x22) {
      final str = _readQuotedString(code, p);
      if (str == null) return null;
      var end = str.end;
      final afterWs = _skipSpacesAndComments(code, end);
      if (afterWs < len && code.codeUnitAt(afterWs) == 0x3B) {
        end = afterWs + 1;
      }
      return (clause: '', specifier: str.value, end: end);
    }

    // Clause + `from` + quoted specifier
    final clauseStart = p;
    var brace = 0;
    while (p < len) {
      final cu = code.codeUnitAt(p);
      if (cu == 0x7B) {
        brace++;
        p++;
      } else if (cu == 0x7D) {
        if (brace > 0) brace--;
        p++;
      } else if (brace == 0 && _matchesKeywordAt(code, p, 'from')) {
        final clause = code.substring(clauseStart, p).trim();
        final afterFrom = _skipSpacesAndComments(code, p + 4);
        final str = _readQuotedString(code, afterFrom);
        if (str != null) {
          var end = str.end;
          final afterSpec = _skipSpacesAndComments(code, end);
          if (afterSpec < len && code.codeUnitAt(afterSpec) == 0x3B) {
            end = afterSpec + 1;
          }
          return (clause: clause, specifier: str.value, end: end);
        }
        return null;
      } else if (cu == 0x3B && brace == 0) {
        return null;
      } else {
        p++;
      }
    }
    return null;
  }

  Future<({String replacement, int end, bool endsStatement, String prevToken, int nextTempSeq})?>
      _tryRewriteExportStatement(
    String code,
    int start, {
    required String currentUrl,
    required Future<void> Function(String depUrl) onDependency,
    required List<String> extraExports,
    required int tempSeq,
  }) async {
    final len = code.length;
    var p = _skipSpacesAndComments(code, start + 6); // after 'export'
    if (p >= len) return null;

    final nextCu = code.codeUnitAt(p);
    if (nextCu == 0x2E || nextCu == 0x3A || nextCu == 0x3D) return null;

    // 1. `export default ...` (including minified `export default{...}`)
    if (_matchesKeywordAt(code, p, 'default')) {
      final afterDef = _skipSpacesAndComments(code, p + 7);
      return (
        replacement: '__exports.default = ',
        end: afterDef,
        endsStatement: false,
        prevToken: '=',
        nextTempSeq: tempSeq,
      );
    }

    // 2. `export * [as ns] from "spec"`
    if (nextCu == 0x2A) {
      var q = _skipSpacesAndComments(code, p + 1);
      String? nsName;
      if (_matchesKeywordAt(code, q, 'as')) {
        q = _skipSpacesAndComments(code, q + 2);
        final idStart = q;
        while (q < len && _isIdentPart(code.codeUnitAt(q))) {
          q++;
        }
        if (q > idStart) nsName = code.substring(idStart, q);
        q = _skipSpacesAndComments(code, q);
      }
      if (_matchesKeywordAt(code, q, 'from')) {
        final afterFrom = _skipSpacesAndComments(code, q + 4);
        final str = _readQuotedString(code, afterFrom);
        if (str != null) {
          var end = str.end;
          final afterSpec = _skipSpacesAndComments(code, end);
          if (afterSpec < len && code.codeUnitAt(afterSpec) == 0x3B) {
            end = afterSpec + 1;
          }
          final modKey = await _resolveImportSpecifier(
            str.value,
            currentUrl: currentUrl,
            onDependency: onDependency,
          );
          final reqCall = '__cupoRequire(${jsonEncode(modKey)})';
          final rep = nsName != null
              ? '__exports.$nsName = $reqCall;'
              : 'Object.assign(__exports, $reqCall);';
          return (
            replacement: rep,
            end: end,
            endsStatement: true,
            prevToken: ';',
            nextTempSeq: tempSeq,
          );
        }
      }
      return null;
    }

    // 3. `export { a, b as c } [from "spec"]`
    if (nextCu == 0x7B) {
      final closeBrace = code.indexOf('}', p + 1);
      if (closeBrace < 0) return null;
      final body = code.substring(p + 1, closeBrace);
      var end = closeBrace + 1;
      final afterBrace = _skipSpacesAndComments(code, end);

      if (_matchesKeywordAt(code, afterBrace, 'from')) {
        final afterFrom = _skipSpacesAndComments(code, afterBrace + 4);
        final str = _readQuotedString(code, afterFrom);
        if (str != null) {
          end = str.end;
          final afterSpec = _skipSpacesAndComments(code, end);
          if (afterSpec < len && code.codeUnitAt(afterSpec) == 0x3B) {
            end = afterSpec + 1;
          }
          final modKey = await _resolveImportSpecifier(
            str.value,
            currentUrl: currentUrl,
            onDependency: onDependency,
          );
          final tmp = '__re_$tempSeq';
          final assigns = <String>['const $tmp = __cupoRequire(${jsonEncode(modKey)});'];
          for (final part in body.split(',')) {
            final t = part.trim();
            if (t.isEmpty) continue;
            final asMatch = RegExp(
              r'^([^\s]+)\s+as\s+([^\s]+)$',
              unicode: true,
            ).firstMatch(t);
            if (asMatch != null) {
              assigns.add('__exports.${asMatch.group(2)} = $tmp.${asMatch.group(1)};');
            } else {
              assigns.add('__exports.$t = $tmp.$t;');
            }
          }
          return (
            replacement: assigns.join(' '),
            end: end,
            endsStatement: true,
            prevToken: ';',
            nextTempSeq: tempSeq + 1,
          );
        }
      }

      if (afterBrace < len && code.codeUnitAt(afterBrace) == 0x3B) {
        end = afterBrace + 1;
      }
      final assigns = <String>[];
      for (final part in body.split(',')) {
        final t = part.trim();
        if (t.isEmpty) continue;
        final asMatch = RegExp(
          r'^([^\s]+)\s+as\s+([^\s]+)$',
          unicode: true,
        ).firstMatch(t);
        if (asMatch != null) {
          assigns.add('__exports.${asMatch.group(2)} = ${asMatch.group(1)};');
        } else {
          assigns.add('__exports.$t = $t;');
        }
      }
      return (
        replacement: assigns.join(' '),
        end: end,
        endsStatement: true,
        prevToken: ';',
        nextTempSeq: tempSeq,
      );
    }

    // 4. `export [async] function name(...)`
    var q = p;
    var isAsync = false;
    if (_matchesKeywordAt(code, q, 'async')) {
      isAsync = true;
      q = _skipSpacesAndComments(code, q + 5);
    }
    if (_matchesKeywordAt(code, q, 'function')) {
      var fnPos = _skipSpacesAndComments(code, q + 8);
      if (fnPos < len && code.codeUnitAt(fnPos) == 0x2A) {
        fnPos = _skipSpacesAndComments(code, fnPos + 1);
      }
      final idStart = fnPos;
      if (fnPos < len && _isIdentStart(code.codeUnitAt(fnPos))) {
        fnPos++;
        while (fnPos < len && _isIdentPart(code.codeUnitAt(fnPos))) {
          fnPos++;
        }
        final fnName = code.substring(idStart, fnPos);
        extraExports.add('__exports.$fnName = $fnName;');
        return (
          replacement: code.substring(p, fnPos),
          end: fnPos,
          endsStatement: false,
          prevToken: fnName,
          nextTempSeq: tempSeq,
        );
      }
      if (isAsync) return null;
    }

    // 5. `export class Name`
    if (_matchesKeywordAt(code, p, 'class')) {
      var clsPos = _skipSpacesAndComments(code, p + 5);
      final idStart = clsPos;
      if (clsPos < len && _isIdentStart(code.codeUnitAt(clsPos))) {
        clsPos++;
        while (clsPos < len && _isIdentPart(code.codeUnitAt(clsPos))) {
          clsPos++;
        }
        final clsName = code.substring(idStart, clsPos);
        extraExports.add('__exports.$clsName = $clsName;');
        return (
          replacement: code.substring(p, clsPos),
          end: clsPos,
          endsStatement: false,
          prevToken: clsName,
          nextTempSeq: tempSeq,
        );
      }
    }

    // 6. `export const|let|var ...` (single, multi-declarator `a = 1, b = 2`,
    //    and object/array destructuring `{a, b: c} = obj` / `[x, ...rest] = arr`)
    for (final declKw in const ['const', 'let', 'var']) {
      if (_matchesKeywordAt(code, p, declKw)) {
        final afterKw = p + declKw.length;
        final names = _extractExportedDeclNames(code, afterKw);
        if (names.isNotEmpty) {
          for (final varName in names) {
            extraExports.add('__exports.$varName = $varName;');
          }
          return (
            replacement: declKw,
            end: afterKw,
            endsStatement: false,
            prevToken: declKw,
            nextTempSeq: tempSeq,
          );
        }
      }
    }

    return null;
  }

  /// Extracts all binding identifier names declared in a `const`/`let`/`var`
  /// statement starting immediately after the keyword, supporting:
  /// - `export const a = 1`
  /// - `export const a = 1, b = foo(1, 2)`
  /// - `export const { a, b: aliasB, c = 3, nested: { d }, ...rest } = obj`
  /// - `export const [x, , y = 1, ...rest] = arr`
  static List<String> _extractExportedDeclNames(String code, int start) {
    final len = code.length;
    final names = <String>[];

    int skipBalanced(int pos, int openCu, int closeCu) {
      var i = pos + 1;
      var depth = 1;
      var prev = String.fromCharCode(openCu);
      while (i < len && depth > 0) {
        final cu = code.codeUnitAt(i);
        if (cu == 0x27 || cu == 0x22) {
          i = _skipQuotedLiteral(code, i);
          prev = 'STR';
        } else if (cu == 0x60) {
          i = _skipTemplateLiteral(code, i);
          prev = 'STR';
        } else if (cu == 0x2F && i + 1 < len && code.codeUnitAt(i + 1) == 0x2F) {
          i += 2;
          while (i < len && code.codeUnitAt(i) != 0x0A) {
            i++;
          }
        } else if (cu == 0x2F && i + 1 < len && code.codeUnitAt(i + 1) == 0x2A) {
          i += 2;
          while (i + 1 < len &&
              !(code.codeUnitAt(i) == 0x2A && code.codeUnitAt(i + 1) == 0x2F)) {
            i++;
          }
          i = i + 1 < len ? i + 2 : len;
        } else if (cu == 0x2F && _regexPrevTokens.contains(prev)) {
          final end = _skipRegexLiteral(code, i);
          if (end > i + 1) {
            i = end;
            prev = 'REGEX';
          } else {
            i++;
            prev = '/';
          }
        } else if (_isIdentStart(cu)) {
          final s = i;
          i++;
          while (i < len && _isIdentPart(code.codeUnitAt(i))) {
            i++;
          }
          prev = code.substring(s, i);
        } else {
          if (cu == openCu) {
            depth++;
          } else if (cu == closeCu) {
            depth--;
          }
          i++;
          if (!_isWhitespace(cu)) prev = String.fromCharCode(cu);
        }
      }
      return i;
    }

    int skipExprUntil(int pos, Set<int> stopCodes) {
      var i = pos;
      var paren = 0;
      var brace = 0;
      var bracket = 0;
      var prev = '=';
      while (i < len) {
        final cu = code.codeUnitAt(i);
        if (cu == 0x27 || cu == 0x22) {
          i = _skipQuotedLiteral(code, i);
          prev = 'STR';
          continue;
        }
        if (cu == 0x60) {
          i = _skipTemplateLiteral(code, i);
          prev = 'STR';
          continue;
        }
        if (cu == 0x2F && i + 1 < len && code.codeUnitAt(i + 1) == 0x2F) {
          i += 2;
          while (i < len && code.codeUnitAt(i) != 0x0A) {
            i++;
          }
          continue;
        }
        if (cu == 0x2F && i + 1 < len && code.codeUnitAt(i + 1) == 0x2A) {
          i += 2;
          while (i + 1 < len &&
              !(code.codeUnitAt(i) == 0x2A && code.codeUnitAt(i + 1) == 0x2F)) {
            i++;
          }
          i = i + 1 < len ? i + 2 : len;
          continue;
        }
        if (cu == 0x2F && _regexPrevTokens.contains(prev)) {
          final end = _skipRegexLiteral(code, i);
          if (end > i + 1) {
            i = end;
            prev = 'REGEX';
            continue;
          }
        }
        if (paren == 0 && brace == 0 && bracket == 0 && stopCodes.contains(cu)) {
          return i;
        }
        if (paren == 0 &&
            brace == 0 &&
            bracket == 0 &&
            (cu == 0x0A || cu == 0x0D)) {
          // Stop on newline if statement didn't end with an operator expecting continuation
          final nextNonWs = _skipSpacesAndComments(code, i + 1);
          if (nextNonWs >= len) return i;
          final ncu = code.codeUnitAt(nextNonWs);
          if (!_regexPrevTokens.contains(prev) &&
              ncu != 0x2C && // ,
              ncu != 0x2E && // .
              ncu != 0x3F && // ?
              ncu != 0x3A) {
            return i;
          }
        }
        if (_isIdentStart(cu)) {
          final s = i;
          i++;
          while (i < len && _isIdentPart(code.codeUnitAt(i))) {
            i++;
          }
          prev = code.substring(s, i);
          continue;
        }
        if (cu == 0x28) {
          paren++;
        } else if (cu == 0x29 && paren > 0) {
          paren--;
        } else if (cu == 0x7B) {
          brace++;
        } else if (cu == 0x7D && brace > 0) {
          brace--;
        } else if (cu == 0x5B) {
          bracket++;
        } else if (cu == 0x5D && bracket > 0) {
          bracket--;
        }
        if (!_isWhitespace(cu)) prev = String.fromCharCode(cu);
        i++;
      }
      return i;
    }

    int parsePattern(int pos) {
      var p = _skipSpacesAndComments(code, pos);
      if (p >= len) return p;
      final cu = code.codeUnitAt(p);

      // Object destructuring: `{ a, b: aliasB, c = 1, [k]: v, ...rest }`
      if (cu == 0x7B) {
        p++;
        while (p < len) {
          p = _skipSpacesAndComments(code, p);
          if (p >= len) break;
          if (code.codeUnitAt(p) == 0x7D) return p + 1;
          if (code.codeUnitAt(p) == 0x2C) {
            p++;
            continue;
          }
          if (code.startsWith('...', p)) {
            p = parsePattern(p + 3);
            continue;
          }
          // Property key (ident, string, number, or computed `[expr]`)
          String? keyIdent;
          final kcu = code.codeUnitAt(p);
          if (kcu == 0x5B) {
            p = skipBalanced(p, 0x5B, 0x5D);
          } else if (kcu == 0x27 || kcu == 0x22) {
            p = _skipQuotedLiteral(code, p);
          } else if (_isIdentStart(kcu)) {
            final s = p;
            p++;
            while (p < len && _isIdentPart(code.codeUnitAt(p))) {
              p++;
            }
            keyIdent = code.substring(s, p);
          } else {
            while (p < len && code.codeUnitAt(p) != 0x2C && code.codeUnitAt(p) != 0x7D && code.codeUnitAt(p) != 0x3A) {
              p++;
            }
          }
          p = _skipSpacesAndComments(code, p);
          if (p < len && code.codeUnitAt(p) == 0x3A) {
            // `prop: targetPattern`
            p = parsePattern(p + 1);
          } else if (keyIdent != null) {
            names.add(keyIdent);
          }
          p = _skipSpacesAndComments(code, p);
          if (p < len && code.codeUnitAt(p) == 0x3D) {
            // default value `= expr`
            p = skipExprUntil(p + 1, const {0x2C, 0x7D});
          }
        }
        return p;
      }

      // Array destructuring: `[a, , b = 1, { c }, ...rest]`
      if (cu == 0x5B) {
        p++;
        while (p < len) {
          p = _skipSpacesAndComments(code, p);
          if (p >= len) break;
          if (code.codeUnitAt(p) == 0x5D) return p + 1;
          if (code.codeUnitAt(p) == 0x2C) {
            p++;
            continue;
          }
          if (code.startsWith('...', p)) {
            p = parsePattern(p + 3);
          } else {
            p = parsePattern(p);
          }
          p = _skipSpacesAndComments(code, p);
          if (p < len && code.codeUnitAt(p) == 0x3D) {
            p = skipExprUntil(p + 1, const {0x2C, 0x5D});
          }
        }
        return p;
      }

      // Simple identifier
      if (_isIdentStart(cu)) {
        final s = p;
        p++;
        while (p < len && _isIdentPart(code.codeUnitAt(p))) {
          p++;
        }
        names.add(code.substring(s, p));
      }
      return p;
    }

    var p = _skipSpacesAndComments(code, start);
    while (p < len) {
      final before = p;
      p = parsePattern(p);
      if (p == before) break;
      p = _skipSpacesAndComments(code, p);
      if (p < len && code.codeUnitAt(p) == 0x3D) {
        p = skipExprUntil(p + 1, const {0x2C, 0x3B});
      }
      p = _skipSpacesAndComments(code, p);
      if (p < len && code.codeUnitAt(p) == 0x2C) {
        p = _skipSpacesAndComments(code, p + 1);
        continue;
      }
      break;
    }
    return names;
  }

  /// Resolves an ESM import specifier to either a built-in virtual module key
  /// (`cat`, `cheerio`, `crypto-js`, `lodash`, `dayjs`, `uri`, `jinja2`,
  /// `axios`, `qs`, `http`, `https`, `node-rsa`, `hls-parser`, `gbk`, etc.)
  /// or an HTTP dependency URL to inline. Never resolves bare npm specifiers
  /// or `assets://` paths into HTTP 404 URLs.
  Future<String> _resolveImportSpecifier(
    String specifier, {
    required String currentUrl,
    required Future<void> Function(String depUrl) onDependency,
  }) async {
    final trimmed = specifier.trim();
    final lower = trimmed.toLowerCase();

    // 1. Known virtual & CatVodOpen `assets://js/lib/*` + bare npm packages
    final builtin = _mapBuiltinSpecifier(lower);
    if (builtin != null) return builtin;

    // 2. Any other `assets://` virtual module (never HTTP-fetch)
    if (lower.startsWith('assets://')) {
      return '__virtual__:$trimmed';
    }

    // 3. Relative or absolute HTTP(S) URLs
    final isRelativeOrUrl = trimmed.startsWith('./') ||
        trimmed.startsWith('../') ||
        trimmed.startsWith('/') ||
        lower.startsWith('http://') ||
        lower.startsWith('https://');

    if (!isRelativeOrUrl) {
      // Unrecognized bare npm package -> safe empty virtual stub, never 404 URL!
      return '__bare__:$trimmed';
    }

    final resolved = Uri.parse(currentUrl).resolve(trimmed).toString();
    if (resolved.startsWith('http://') || resolved.startsWith('https://')) {
      await onDependency(resolved);
      return resolved;
    }
    return trimmed;
  }

  static String? _mapBuiltinSpecifier(String lower) {
    // Strip query/hash for filename checks
    final clean = lower.split('?').first.split('#').first;
    final lastSeg = clean.contains('/') ? clean.substring(clean.lastIndexOf('/') + 1) : clean;

    if (clean == 'cat' || lastSeg == 'cat.js' || lastSeg == 'cat.min.js') {
      return 'cat';
    }
    if (clean == 'crypto-js' ||
        clean == 'crypto' ||
        clean == 'node:crypto' ||
        lastSeg.startsWith('crypto-js')) {
      return 'crypto-js';
    }
    if (clean == 'cheerio' || lastSeg.startsWith('cheerio')) {
      return 'cheerio';
    }
    if (clean == 'lodash' ||
        clean == 'lodash-es' ||
        clean == 'underscore' ||
        lastSeg.startsWith('lodash')) {
      return 'lodash';
    }
    if (clean == 'dayjs' || lastSeg.startsWith('dayjs')) {
      return 'dayjs';
    }
    if (clean == 'urijs' ||
        clean == 'jsuri' ||
        clean == 'uri' ||
        lastSeg == 'uri.js' ||
        lastSeg == 'uri.min.js') {
      return 'uri';
    }
    if (clean == 'jinja2' || lastSeg.startsWith('jinja2')) {
      return 'jinja2';
    }
    if (clean == 'axios' || lastSeg.startsWith('axios')) {
      return 'axios';
    }
    if (clean == 'qs' ||
        clean == 'querystring' ||
        clean == 'node:querystring' ||
        lastSeg == 'qs.js' ||
        lastSeg == 'qs.min.js') {
      return 'qs';
    }
    if (clean == 'http' || clean == 'node:http') {
      return 'http';
    }
    if (clean == 'https' || clean == 'node:https') {
      return 'https';
    }
    if (clean == 'node-rsa' ||
        clean == 'jsencrypt' ||
        lastSeg.startsWith('jsencrypt') ||
        lastSeg.startsWith('node-rsa')) {
      return 'node-rsa';
    }
    if (clean == 'hls-parser' || lastSeg.startsWith('hls-parser')) {
      return 'hls-parser';
    }
    if (clean == 'gbk' ||
        clean == 'iconv-lite' ||
        lastSeg == 'gbk.js' ||
        lastSeg == 'gbk.min.js') {
      return 'gbk';
    }
    if (clean == 'url' || clean == 'node:url') {
      return 'url';
    }
    if (clean == 'buffer' || clean == 'node:buffer') {
      return 'buffer';
    }
    return null;
  }

  String _rewriteImportClause(String clause, String modKey, int seq) {
    final reqCall = '__cupoRequire(${jsonEncode(modKey)})';
    final c = clause.trim();
    if (c.isEmpty) {
      return '$reqCall;';
    }
    // `import * as ns from '...'` OR obfuscated `import *as ns from '...'`
    final starMatch = RegExp(
      r'^\*\s*as\s+([^\s,;]+)$',
      unicode: true,
    ).firstMatch(c);
    if (starMatch != null) {
      return 'const ${starMatch.group(1)} = $reqCall;';
    }
    // `import def, * as ns from '...'`
    final defStarMatch = RegExp(
      r'^([^\s,{}*]+)\s*,\s*\*\s*as\s+([^\s,;]+)$',
      unicode: true,
    ).firstMatch(c);
    if (defStarMatch != null) {
      final defName = defStarMatch.group(1)!;
      final nsName = defStarMatch.group(2)!;
      final tmp = '__m_$seq';
      return 'const $tmp = $reqCall; const $defName = $tmp.default !== undefined ? $tmp.default : $tmp; const $nsName = $tmp;';
    }
    // `import def, { a, b as c } from '...'`
    final mixedMatch = RegExp(
      r'^([^\s,{}*]+)\s*,\s*\{([\s\S]*)\}$',
      unicode: true,
    ).firstMatch(c);
    if (mixedMatch != null) {
      final defName = mixedMatch.group(1)!;
      final named = _formatDestructure(mixedMatch.group(2)!);
      final tmp = '__m_$seq';
      return 'const $tmp = $reqCall; const $defName = $tmp.default !== undefined ? $tmp.default : $tmp; const {$named} = $tmp;';
    }
    // `import { a, b as c } from '...'`
    final namedMatch = RegExp(r'^\{([\s\S]*)\}$').firstMatch(c);
    if (namedMatch != null) {
      final named = _formatDestructure(namedMatch.group(1)!);
      return 'const {$named} = $reqCall;';
    }
    // `import def from '...'` (supports Unicode identifiers like `模板`)
    final tmp = '__m_$seq';
    return 'const $tmp = $reqCall; const $c = $tmp.default !== undefined ? $tmp.default : $tmp;';
  }

  String _formatDestructure(String insideBraces) {
    return insideBraces
        .split(',')
        .map((part) {
          final p = part.trim();
          if (p.isEmpty) return '';
          final asMatch = RegExp(
            r'^([^\s]+)\s+as\s+([^\s]+)$',
            unicode: true,
          ).firstMatch(p);
          if (asMatch != null) {
            return '${asMatch.group(1)}: ${asMatch.group(2)}';
          }
          return p;
        })
        .where((s) => s.isNotEmpty)
        .join(', ');
  }

  // ---------------------------------------------------------------------------
  // Session Lifecycle & Runtime Dispatch
  // ---------------------------------------------------------------------------

  static String _sessionCacheKey(SiteConfig site) =>
      '${site.key}|${site.apiUrl}|${site.ext}';

  static bool _isNoContextError(Object error) {
    if (error is PlatformException && error.code == 'NO_CONTEXT') return true;
    final msg = error.toString();
    return msg.contains('NO_CONTEXT') || msg.contains('Context not found');
  }

  Future<void> _disposeContext(String contextId) async {
    try {
      await _driver?.disposeContext(contextId);
    } catch (_) {
      // The worker may already have discarded this context.
    }
  }

  Future<void> _evictExcessSessions({String? protectedKey}) async {
    while (_sessions.length > maxSessions) {
      final oldest = _sessions.entries.where((entry) =>
          entry.key != protectedKey &&
          entry.value.activeCalls == 0).firstOrNull;
      if (oldest == null) return;
      _sessions.remove(oldest.key);
      await _disposeContext(oldest.value.contextId);
    }
  }

  Future<_SpiderSession> _getOrInitSession(
    SiteConfig site, {
    bool forCall = false,
  }) async {
    final cacheKey = _sessionCacheKey(site);
    final existing = _sessions.remove(cacheKey);
    if (existing != null) {
      // Reserve before yielding so another site's init cannot evict this call.
      if (forCall) existing.activeCalls++;
      _sessions[cacheKey] = existing;
      return existing;
    }

    final pending = _pendingInits[cacheKey];
    if (pending != null) {
      final session = await pending;
      if (!identical(_sessions[cacheKey], session)) throw StateError('站源已切换');
      if (forCall) session.activeCalls++;
      return session;
    }

    final future = _createAndInitSession(site);
    _pendingInits[cacheKey] = future;
    try {
      final session = await future;
      if (!identical(_pendingInits[cacheKey], future)) {
        await _disposeContext(session.contextId);
        throw StateError('站源已切换');
      }
      if (forCall) session.activeCalls++;
      _sessions[cacheKey] = session;
      await _evictExcessSessions(protectedKey: cacheKey);
      return session;
    } finally {
      if (identical(_pendingInits[cacheKey], future)) {
        _pendingInits.remove(cacheKey);
      }
    }
  }

  Future<_SpiderSession> _createAndInitSession(
    SiteConfig site, {
    bool allowRetry = true,
  }) async {
    final driver = await _getDriver();
    final bundled = await bundleSpiderScript(site.apiUrl);
    final contextId =
        'ctx_${site.key}_${DateTime.now().microsecondsSinceEpoch}';

    try {
      await driver.createContext(
        contextId: contextId,
        prelude: kCatVodJsPrelude,
        initialLocal: Map<String, String>.from(_localStore),
      );
      await driver.evalModule(contextId: contextId, code: bundled.bundleCode);

      final initArg = _buildInitArg(site, bundled.isCatVodEvalReturn);
      await driver.callSpiderMethod(
        contextId: contextId,
        method: 'init',
        args: [initArg],
        localStore: _localStore,
      );
      return _SpiderSession(contextId);
    } catch (e) {
      await _disposeContext(contextId);
      if (allowRetry && _isNoContextError(e)) {
        return _createAndInitSession(site, allowRetry: false);
      }
      rethrow;
    }
  }

  dynamic _buildInitArg(SiteConfig site, bool isCatVodEvalReturn) {
    dynamic parsedExt = site.ext;
    final trimmedExt = site.ext.trim();
    if (trimmedExt.startsWith('{') && trimmedExt.endsWith('}')) {
      try {
        parsedExt = jsonDecode(trimmedExt);
      } catch (_) {}
    }
    if (isCatVodEvalReturn) {
      return {
        'stype': 3,
        'skey': site.key,
        'ext': parsedExt,
      };
    }
    return parsedExt;
  }

  Future<dynamic> _callSpider(
    SiteConfig site,
    String method,
    List<dynamic> args, {
    bool allowRebuild = true,
  }) async {
    final session = await _getOrInitSession(site, forCall: true);
    try {
      final driver = await _getDriver();
      return await driver.callSpiderMethod(
        contextId: session.contextId,
        method: method,
        args: args,
        localStore: _localStore,
      );
    } catch (e) {
      if (allowRebuild && _isNoContextError(e)) {
        final cacheKey = _sessionCacheKey(site);
        if (!identical(_sessions[cacheKey], session)) rethrow;
        _sessions.remove(cacheKey);
        return _callSpider(site, method, args, allowRebuild: false);
      }
      rethrow;
    } finally {
      session.activeCalls--;
      if (session.activeCalls == 0 && _sessions.length > maxSessions) {
        await _evictExcessSessions();
      }
    }
  }

  Future<_JsRuntimeDriver> _getDriver() {
    if (_driver != null) return Future.value(_driver!);
    return _driverFuture ??= _initDriver();
  }

  Future<_JsRuntimeDriver> _initDriver() async {
    if (runtimeMode == CatVodJsRuntimeMode.dartFallback) {
      _driver = _DartFallbackDriver(onHostReq: _executeHostReq);
      return _driver!;
    }

    if (runtimeMode == CatVodJsRuntimeMode.auto) {
      // 1. Try native MethodChannel (iOS/macOS JavaScriptCore, Android WebView)
      if (!_channelHandlerBound) {
        _channelHandlerBound = true;
        _channel.setMethodCallHandler(_handleNativeCallback);
      }
      try {
        final ok = await _channel.invokeMethod<bool>('isAvailable');
        if (ok == true) {
          _driver = _MethodChannelDriver(channel: _channel);
          return _driver!;
        }
      } on MissingPluginException {
        // Expected in `flutter test` and Windows/Linux desktop.
      } on PlatformException {
        // Fall through to desktop host JS executor.
      } catch (_) {
        // Fall through safely.
      }
    }

    // 2. Try desktop host JS process (`node` persistent worker, then `osascript`/`cscript`)
    final nodeBin = await _findExecutable(['node', 'node.exe']);
    if (nodeBin != null) {
      try {
        final worker = _NodeWorkerDriver(
          nodeExecutable: nodeBin,
          onHostReq: _executeHostReq,
          rpcTimeout: nodeRpcTimeout,
        );
        await worker.start();
        _driver = worker;
        return _driver!;
      } catch (_) {
        // Fall through if node fails to spawn in sandboxed environments.
      }
    }

    if (Platform.isMacOS) {
      final osa = File('/usr/bin/osascript');
      if (osa.existsSync()) {
        try {
          final jxa = _OsascriptDriver(onHostReq: _executeHostReq);
          await jxa.start();
          _driver = jxa;
          return _driver!;
        } catch (_) {}
      }
    }

    // 3. Guaranteed zero-dependency Pure-Dart CatVod JS interpreter fallback
    _driver = _DartFallbackDriver(onHostReq: _executeHostReq);
    return _driver!;
  }

  Future<dynamic> _handleNativeCallback(MethodCall call) async {
    if (call.method == 'hostReq') {
      final args = call.arguments is Map
          ? Map<String, dynamic>.from(call.arguments as Map)
          : const <String, dynamic>{};
      final url = (args['url'] ?? '').toString();
      final optsRaw = (args['optionsJson'] ?? '{}').toString();
      Map<String, dynamic> opts = const {};
      try {
        final dec = jsonDecode(optsRaw);
        if (dec is Map) opts = Map<String, dynamic>.from(dec);
      } catch (_) {}
      final res = await _executeHostReq(url, opts);
      return jsonEncode(res);
    }
    return null;
  }

  static Future<String?> _findExecutable(List<String> names) async {
    if (names.any((n) => n == 'node' || n == 'node.exe')) {
      final nodePath = await CatPawBundleHost.findNodeExecutable();
      if (nodePath != null) return nodePath;
    }
    final candidates = <String>[
      ...names,
    ];
    for (final bin in candidates) {
      try {
        if (bin.contains('/') || bin.contains('\\')) {
          if (File(bin).existsSync()) return bin;
          continue;
        }
        final res = await Process.run(
          Platform.isWindows ? 'where' : 'which',
          [bin],
        );
        if (res.exitCode == 0) {
          final path = res.stdout.toString().split(RegExp(r'\r?\n')).first.trim();
          if (path.isNotEmpty) return path;
        }
      } catch (_) {}
    }
    return null;
  }

  // ---------------------------------------------------------------------------
  // Host `req(url, options)` backed by Dart Dio + DohResolver
  // ---------------------------------------------------------------------------

  Future<Map<String, dynamic>> _executeHostReq(
    String rawUrl,
    Map<String, dynamic> options,
  ) async {
    final url = rawUrl.trim();
    if (url.isEmpty) {
      return const {'code': 0, 'content': '', 'headers': <String, dynamic>{}};
    }

    var method = (options['method'] ?? 'GET').toString().trim().toUpperCase();
    if (method == 'HEADER') method = 'HEAD';
    final rawHeaders = options['headers'] ?? options['header'];
    final headers = _extractHeadersMap(rawHeaders);
    final postType =
        (options['postType'] ?? '').toString().trim().toLowerCase();
    final rawData = options.containsKey('data') ? options['data'] : options['body'];
    final redirectVal = options['redirect'];
    final followRedirects = !(redirectVal == false ||
        redirectVal == 0 ||
        redirectVal?.toString() == '0' ||
        redirectVal?.toString().toLowerCase() == 'false');
    final bufferMode = _asInt(options['buffer']);
    final rawTimeout = _asInt(options['timeout']);
    final timeout = rawTimeout > 0
        ? Duration(milliseconds: rawTimeout > 1000 ? rawTimeout : rawTimeout * 1000)
        : const Duration(seconds: 15);

    dynamic requestBody;
    String? contentType;
    if (method != 'GET' && method != 'HEAD' && rawData != null) {
      if (postType == 'form') {
        contentType = Headers.formUrlEncodedContentType;
        if (rawData is Map) {
          requestBody = rawData.map((k, v) => MapEntry(k.toString(), v?.toString() ?? ''));
        } else {
          requestBody = rawData.toString();
        }
      } else if (postType == 'json') {
        contentType = Headers.jsonContentType;
        requestBody = rawData is String ? rawData : jsonEncode(rawData);
      } else if (postType == 'form-data' && rawData is Map) {
        requestBody = FormData.fromMap(
          rawData.map((k, v) => MapEntry(k.toString(), v)),
        );
      } else if (rawData is Map || rawData is List) {
        contentType = Headers.jsonContentType;
        requestBody = jsonEncode(rawData);
      } else {
        requestBody = rawData.toString();
      }
    }

    try {
      final response = await _http.dio.request<List<int>>(
        url,
        data: requestBody,
        options: Options(
          method: method,
          headers: headers.isEmpty ? null : headers,
          contentType: contentType,
          responseType: ResponseType.bytes,
          followRedirects: followRedirects,
          receiveTimeout: timeout,
          sendTimeout: timeout,
          validateStatus: (status) => status != null && status >= 100 && status < 600,
        ),
      );

      final statusCode = response.statusCode ?? 200;
      final bytes = response.data ?? const <int>[];
      final resHeaders = <String, dynamic>{};
      response.headers.forEach((name, values) {
        final key = name.toLowerCase();
        if (key == 'set-cookie') {
          if (values.isNotEmpty) {
            resHeaders[key] = List<String>.from(values);
          }
        } else if (values.length == 1) {
          resHeaders[key] = values.first;
        } else if (values.length > 1) {
          resHeaders[key] = List<String>.from(values);
        }
      });

      final dynamic content;
      if (bufferMode == 1) {
        content = bytes.map((b) => b & 0xff).toList();
      } else if (bufferMode == 2) {
        content = base64Encode(bytes);
      } else {
        content = CupoTextDecoder.decodeBytes(bytes);
      }

      if (method == 'GET' &&
          bufferMode == 0 &&
          followRedirects &&
          content is String &&
          DohResolver.isBlockedResponse(statusCode: statusCode, body: content)) {
        try {
          final bypassed = await _http.getTextWithDohBypass(
            url,
            headers: headers.isEmpty ? null : headers,
            receiveTimeout: timeout,
            forceBypass: true,
          );
          if (bypassed.isNotEmpty) {
            return {
              'code': 200,
              'content': bypassed,
              'headers': resHeaders,
            };
          }
        } catch (_) {}
      }

      return {
        'code': statusCode,
        'content': content,
        'headers': resHeaders,
      };
    } catch (_) {
      // Automatic DoH domestic direct bypass failover on GET failures.
      if (method == 'GET' && bufferMode == 0 && followRedirects) {
        try {
          final bypassed = await _http.getTextWithDohBypass(
            url,
            headers: headers.isEmpty ? null : headers,
            receiveTimeout: timeout,
            forceBypass: true,
          );
          return {
            'code': 200,
            'content': bypassed,
            'headers': <String, dynamic>{},
          };
        } catch (_) {}
      }
      return const {'code': 0, 'content': '', 'headers': <String, dynamic>{}};
    }
  }

  // ---------------------------------------------------------------------------
  // Payload Normalizers
  // ---------------------------------------------------------------------------

  static Map<String, dynamic> _decodeSpiderMap(dynamic raw) {
    if (raw == null) return const {};
    if (raw is Map) return Map<String, dynamic>.from(raw);
    if (raw is String) {
      final trimmed = raw.trim();
      if (trimmed.isEmpty) return const {};
      try {
        final decoded = cupo_http.HttpClient.decodeLenientJson(trimmed);
        if (decoded is Map) return Map<String, dynamic>.from(decoded);
      } catch (_) {}
    }
    return const {};
  }

  static List<VodItem> _parseVodList(
    dynamic rawList,
    SiteConfig site, {
    bool allowEmptyTitle = false,
    String fallbackId = '',
    String fallbackTitle = '',
  }) {
    if (rawList is! List) return const [];
    final out = <VodItem>[];
    for (final entry in rawList) {
      if (entry is! Map) continue;
      final item = _parseVodItem(
        Map<String, dynamic>.from(entry),
        site,
        allowEmptyTitle: allowEmptyTitle,
        fallbackId: fallbackId,
        fallbackTitle: fallbackTitle,
      );
      if (item != null) out.add(item);
    }
    return out;
  }

  static VodItem? _parseVodItem(
    Map<String, dynamic> map,
    SiteConfig site, {
    bool allowEmptyTitle = false,
    String fallbackId = '',
    String fallbackTitle = '',
  }) {
    final rawId = (map['vod_id'] ?? '').toString().trim();
    final id = rawId.isNotEmpty ? rawId : fallbackId.trim();
    final rawTitle = (map['vod_name'] ?? '').toString().trim();
    final playFrom = (map['vod_play_from'] ?? '').toString();
    final playUrl = (map['vod_play_url'] ?? '').toString();
    final hasPlayData = playFrom.trim().isNotEmpty || playUrl.trim().isNotEmpty;

    if (id.isEmpty && !hasPlayData) return null;
    final effectiveId = id.isNotEmpty ? id : 'vod_${playUrl.hashCode.abs()}';

    var title = rawTitle;
    if (title.isEmpty) {
      if (allowEmptyTitle && (hasPlayData || effectiveId.isNotEmpty)) {
        title = fallbackTitle.trim().isNotEmpty
            ? fallbackTitle.trim()
            : (site.name.trim().isNotEmpty
                ? '${site.name.trim()} · $effectiveId'
                : effectiveId);
      } else {
        return null;
      }
    }

    final poster = PosterUrlSanitizer.sanitize(
      (map['vod_pic'] ?? '').toString(),
      baseUrl: site.apiUrl,
    );
    final rawRemarks = (map['vod_remarks'] ?? '').toString();
    final year = (map['vod_year'] ?? '').toString().trim();
    final area = (map['vod_area'] ?? '').toString().trim();
    final typeName = (map['type_name'] ?? '').toString().trim();
    final actor = (map['vod_actor'] ?? '').toString().trim();
    final director = (map['vod_director'] ?? '').toString().trim();
    final content = (map['vod_content'] ?? '')
        .toString()
        .replaceAll(RegExp(r'<[^>]*>'), ' ')
        .replaceAll(RegExp(r'\s+'), ' ')
        .trim();
    final rawScore =
        (map['vod_douban_score'] ?? map['vod_score'] ?? '').toString();
    final scoreVal = TitleCleaner.extractScore(rawScore);

    final playSources = CmsSourceEngine.parsePlaySources(
      playFrom,
      playUrl,
      siteKey: site.key,
    );

    return VodItem(
      id: effectiveId,
      siteKey: site.key,
      siteName: site.name,
      title: title,
      posterUrl: poster,
      remarks: TitleCleaner.cleanRemarks(rawRemarks),
      year: year,
      area: area,
      typeName: typeName,
      score: scoreVal != null ? scoreVal.toStringAsFixed(1) : '',
      actor: actor,
      director: director,
      content: content,
      playSources: playSources,
    );
  }

  static List<BrowseFilterGroup> _parseCatVodFilterGroups(dynamic raw) {
    if (raw is! List) return const [];
    final groups = <BrowseFilterGroup>[];
    for (final entry in raw) {
      if (entry is! Map) continue;
      final key = (entry['key'] ?? '').toString().trim();
      final label = (entry['name'] ?? key).toString().trim();
      final rawValues = entry['value'];
      if (key.isEmpty || rawValues is! List) continue;

      final options = <BrowseFilterOption>[];
      for (final v in rawValues) {
        if (v is! Map) continue;
        final optLabel = (v['n'] ?? v['name'] ?? '').toString().trim();
        final optVal = (v['v'] ?? v['value'] ?? '').toString().trim();
        if (optLabel.isNotEmpty) {
          options.add(BrowseFilterOption(label: optLabel, value: optVal));
        }
      }
      if (options.isNotEmpty) {
        groups.add(
          BrowseFilterGroup(key: key, label: label, options: options),
        );
      }
    }
    return groups;
  }

  static Map<String, List<Map<String, String>>> _toVodCategoryFiltersMap(
    List<BrowseFilterGroup> groups,
  ) {
    if (groups.isEmpty) return const {};
    return {
      for (final g in groups)
        g.key: [
          for (final o in g.options) {'n': o.label, 'v': o.value},
        ],
    };
  }

  static Map<String, String> _extractHeadersMap(dynamic raw) {
    if (raw == null) return const {};
    dynamic source = raw;
    if (source is String) {
      final trimmed = source.trim();
      if (trimmed.isEmpty) return const {};
      try {
        source = jsonDecode(trimmed);
      } catch (_) {
        return const {};
      }
    }
    if (source is! Map) return const {};
    final out = <String, String>{};
    source.forEach((k, v) {
      final key = k.toString().trim();
      if (key.isNotEmpty && v != null) {
        out[key] = v.toString();
      }
    });
    return out;
  }

  static int _asInt(dynamic v) {
    if (v is num) return v.toInt();
    return int.tryParse(v?.toString() ?? '') ?? 0;
  }
}

class _SpiderSession {
  _SpiderSession(this.contextId);

  final String contextId;
  int activeCalls = 0;
}

// =============================================================================
// Runtime Driver Abstraction (Native Channel / Node / Osascript / Pure Dart)
// =============================================================================

abstract class _JsRuntimeDriver {
  String get backendName;

  Future<void> createContext({
    required String contextId,
    required String prelude,
    required Map<String, String> initialLocal,
  });

  Future<void> evalModule({
    required String contextId,
    required String code,
  });

  Future<dynamic> callSpiderMethod({
    required String contextId,
    required String method,
    required List<dynamic> args,
    required Map<String, String> localStore,
  });

  Future<void> disposeContext(String contextId);

  Future<void> dispose();
}

/// Tier 1: Native MethodChannel (`com.cupo.x/js_runtime`) ->
/// Apple `JavaScriptCore` on iOS/macOS, offscreen `WebView` on Android.
class _MethodChannelDriver implements _JsRuntimeDriver {
  _MethodChannelDriver({required this.channel});

  final MethodChannel channel;

  @override
  String get backendName => 'native_channel';

  @override
  Future<void> createContext({
    required String contextId,
    required String prelude,
    required Map<String, String> initialLocal,
  }) async {
    await channel.invokeMethod<bool>('createContext', {
      'contextId': contextId,
      'prelude': prelude,
      'initialLocalJson': jsonEncode(initialLocal),
    });
  }

  @override
  Future<void> evalModule({
    required String contextId,
    required String code,
  }) async {
    final res = await channel.invokeMethod<String>('evalAsync', {
      'contextId': contextId,
      'script': code,
      'timeoutMs': 15000,
    });
    _unwrapEnvelope(res, null);
  }

  @override
  Future<dynamic> callSpiderMethod({
    required String contextId,
    required String method,
    required List<dynamic> args,
    required Map<String, String> localStore,
  }) async {
    final script = '''
return (async function() {
  const sp = globalThis.__JS_SPIDER__;
  if (!sp || typeof sp[${jsonEncode(method)}] !== 'function') return null;
  return await sp[${jsonEncode(method)}].apply(sp, ${jsonEncode(args)});
})();
''';
    final res = await channel.invokeMethod<String>('evalAsync', {
      'contextId': contextId,
      'script': script,
      'timeoutMs': 25000,
    });
    return _unwrapEnvelope(res, localStore);
  }

  @override
  Future<void> disposeContext(String contextId) async {
    await channel.invokeMethod<void>('disposeContext', {
      'contextId': contextId,
    });
  }

  @override
  Future<void> dispose() async {}

  static dynamic _unwrapEnvelope(
    String? rawJson,
    Map<String, String>? localStore,
  ) {
    if (rawJson == null || rawJson.isEmpty) return null;
    final decoded = jsonDecode(rawJson);
    if (decoded is! Map) return decoded;
    if (localStore != null && decoded['localDirty'] is Map) {
      (decoded['localDirty'] as Map).forEach((k, v) {
        if (v == null) {
          localStore.remove(k.toString());
        } else {
          localStore[k.toString()] = v.toString();
        }
      });
    }
    if (decoded['ok'] == false) {
      throw StateError('CatVod JS error: ${decoded['error'] ?? 'unknown'}');
    }
    return decoded['value'];
  }
}

class _LoopbackHostReqBridge {
  _LoopbackHostReqBridge(this.onHostReq);

  final CatVodHostReqFn onHostReq;
  HttpServer? _server;
  bool _closed = false;
  late final String token;
  int get port => _server!.port;

  Future<void> start() async {
    final random = Random.secure();
    token = List.generate(16, (_) =>
        random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    if (_closed) {
      // Disposal raced the asynchronous bind.
      await server.close(force: true);
      throw StateError('Host request bridge closed during startup');
    }
    _server = server;
    server.listen(_handleBridgeHttp);
  }

  Future<void> _handleBridgeHttp(HttpRequest request) async {
    var status = HttpStatus.forbidden;
    var payload = '{"code":0,"content":"","headers":{}}';
    try {
      if (request.method == 'POST' &&
          request.uri.path == '/__cupo_req' &&
          request.headers.value('x-cupo-bridge-token') == token) {
        final rawBody = await utf8.decoder.bind(request).join();
        final body = jsonDecode(rawBody) as Map<String, dynamic>;
        final url = (body['url'] ?? '').toString();
        final opts = body['options'] is Map
            ? Map<String, dynamic>.from(body['options'] as Map)
            : const <String, dynamic>{};
        final result = await onHostReq(url, opts);
        payload = jsonEncode(result);
        status = HttpStatus.ok;
      }
    } catch (_) {
      status = HttpStatus.internalServerError;
    }
    try {
      final response = request.response;
      response.statusCode = status;
      response.headers.contentType = ContentType.json;
      response.write(payload);
      await response.close();
    } on IOException {
      // The worker can disconnect while its host request is in flight.
    }
  }

  Future<void> close() async {
    _closed = true;
    final server = _server;
    _server = null;
    await server?.close(force: true);
  }
}

/// Tier 2A: Persistent zero-dependency Node.js worker process communicating via
/// NDJSON over stdin/stdout + ephemeral loopback HTTP bridge for `req()`.
class _NodeWorkerDriver implements _JsRuntimeDriver {
  _NodeWorkerDriver({
    required this.nodeExecutable,
    required this.onHostReq,
    this.rpcTimeout = const Duration(seconds: 30),
  });

  final String nodeExecutable;
  final CatVodHostReqFn onHostReq;
  final Duration rpcTimeout;

  late final _bridge = _LoopbackHostReqBridge(onHostReq);
  Process? _process;
  int _seq = 1;
  final Map<int, Completer<Map<String, dynamic>>> _pending = {};

  int get pendingCount => _pending.length;

  @override
  String get backendName => 'node_worker';

  Future<void> start() async {
    try {
      await _bridge.start();
      final workerScript = _buildNodeWorkerScript(_bridge.port, _bridge.token);
      _process = await Process.start(
        nodeExecutable,
        ['-e', workerScript],
        runInShell: false,
      );
      if (_bridge._closed) {
        throw StateError('Node worker disposed during startup');
      }
      _listenToWorker();
    } catch (_) {
      await dispose();
      rethrow;
    }
  }

  void _listenToWorker() {
    _process!.stdout
        .transform(utf8.decoder)
        .transform(const LineSplitter())
        .listen(
      (line) {
        if (!line.startsWith('__CUPO_RPC__')) return;
        final payload = line.substring('__CUPO_RPC__'.length);
        try {
          final msg = jsonDecode(payload) as Map<String, dynamic>;
          final id = msg['id'];
          if (id is int) {
            final c = _pending.remove(id);
            if (c != null && !c.isCompleted) c.complete(msg);
          }
        } catch (_) {}
      },
      onDone: () {
        for (final c in _pending.values) {
          if (!c.isCompleted) {
            c.completeError(StateError('Node JS worker exited unexpectedly'));
          }
        }
        _pending.clear();
      },
    );
    // Drain stderr silently so OS pipe buffer never fills up.
    _process!.stderr.drain<void>();
  }

  Future<Map<String, dynamic>> _rpc(Map<String, dynamic> req) async {
    final proc = _process;
    if (proc == null) throw StateError('Node JS worker is not running');
    final id = _seq++;
    final completer = Completer<Map<String, dynamic>>();
    _pending[id] = completer;
    req['id'] = id;
    try {
      proc.stdin.writeln(jsonEncode(req));
      return await completer.future.timeout(rpcTimeout);
    } finally {
      _pending.remove(id);
    }
  }

  @override
  Future<void> createContext({
    required String contextId,
    required String prelude,
    required Map<String, String> initialLocal,
  }) async {
    final res = await _rpc({
      'cmd': 'create',
      'contextId': contextId,
      'prelude': prelude,
      'initialLocal': initialLocal,
    });
    if (res['ok'] != true) {
      throw StateError('Node createContext failed: ${res['error']}');
    }
  }

  @override
  Future<void> evalModule({
    required String contextId,
    required String code,
  }) async {
    final res = await _rpc({
      'cmd': 'eval',
      'contextId': contextId,
      'code': code,
    });
    if (res['ok'] != true) {
      throw StateError('Node evalModule failed: ${res['error']}');
    }
  }

  @override
  Future<dynamic> callSpiderMethod({
    required String contextId,
    required String method,
    required List<dynamic> args,
    required Map<String, String> localStore,
  }) async {
    final res = await _rpc({
      'cmd': 'call',
      'contextId': contextId,
      'method': method,
      'args': args,
    });
    if (res['localDirty'] is Map) {
      (res['localDirty'] as Map).forEach((k, v) {
        if (v == null) {
          localStore.remove(k.toString());
        } else {
          localStore[k.toString()] = v.toString();
        }
      });
    }
    if (res['ok'] != true) {
      throw StateError('CatVod JS ($method) failed: ${res['error']}');
    }
    return res['value'];
  }

  @override
  Future<void> disposeContext(String contextId) async {
    if (_process == null) return;
    try {
      await _rpc({'cmd': 'dispose', 'contextId': contextId});
    } catch (_) {}
  }

  @override
  Future<void> dispose() async {
    final proc = _process;
    _process = null;
    if (proc != null) {
      try {
        proc.stdin.close();
        proc.kill();
      } catch (_) {}
    }
    await _bridge.close();
  }

  static String _buildNodeWorkerScript(int bridgePort, String token) {
    return '''
const vm = require('vm');
const http = require('http');
const readline = require('readline');

const contexts = new Map();

function hostReqHttp(url, optionsJson) {
  return new Promise((resolve) => {
    let options = {};
    try { options = JSON.parse(optionsJson || '{}'); } catch (_) {}
    const payload = Buffer.from(JSON.stringify({ url, options }), 'utf8');
    const r = http.request({
      hostname: '127.0.0.1',
      port: $bridgePort,
      path: '/__cupo_req',
      method: 'POST',
      headers: {
        'Content-Type': 'application/json',
        'Content-Length': payload.length,
        'X-Cupo-Bridge-Token': ${jsonEncode(token)}
      }
    }, (res) => {
      const chunks = [];
      res.on('data', (c) => chunks.push(c));
      res.on('end', () => resolve(Buffer.concat(chunks).toString('utf8')));
    });
    r.on('error', () => resolve('{"code":0,"content":"","headers":{}}'));
    r.write(payload);
    r.end();
  });
}

function send(obj) {
  process.stdout.write('__CUPO_RPC__' + JSON.stringify(obj) + '\\n');
}

const rl = readline.createInterface({ input: process.stdin, crlfDelay: Infinity });
rl.on('close', () => process.exit(0));
process.stdin.on('end', () => process.exit(0));
rl.on('line', async (line) => {
  if (!line.trim()) return;
  let msg;
  try { msg = JSON.parse(line); } catch (_) { return; }
  const id = msg.id;
  try {
    if (msg.cmd === 'create') {
      const sandbox = {
        console: { log() {}, info() {}, debug() {}, warn() {}, error() {} },
        setTimeout, clearTimeout,
        URL, URLSearchParams,
        __cupoLocal: Object.assign({}, msg.initialLocal || {})
      };
      sandbox.globalThis = sandbox;
      sandbox.window = sandbox;
      sandbox.self = sandbox;
      const ctx = vm.createContext(sandbox);
      sandbox.__cupoNativeReq = (reqId, url, optsJson) => {
        hostReqHttp(url, optsJson).then((respJson) => {
          if (typeof sandbox.__cupoResolveReq === 'function') {
            sandbox.__cupoResolveReq(reqId, respJson);
          }
        });
      };
      vm.runInContext(msg.prelude, ctx, { timeout: 12000 });
      contexts.set(msg.contextId, { ctx, sandbox });
      send({ id, ok: true });
    } else if (msg.cmd === 'eval') {
      const entry = contexts.get(msg.contextId);
      if (!entry) throw new Error('Context not found');
      vm.runInContext(msg.code, entry.ctx, { timeout: 12000 });
      send({ id, ok: true });
    } else if (msg.cmd === 'call') {
      const entry = contexts.get(msg.contextId);
      if (!entry) throw new Error('Context not found');
      const sp = entry.sandbox.__JS_SPIDER__;
      if (!sp || typeof sp[msg.method] !== 'function') {
        send({ id, ok: true, value: null, localDirty: {} });
        return;
      }
      const trackId = typeof entry.sandbox.__cupoBeginLocalTrack === 'function'
        ? entry.sandbox.__cupoBeginLocalTrack()
        : null;
      try {
        const val = await sp[msg.method].apply(sp, msg.args || []);
        const dirty = trackId != null && typeof entry.sandbox.__cupoEndLocalTrack === 'function'
          ? entry.sandbox.__cupoEndLocalTrack(trackId)
          : Object.assign({}, entry.sandbox.__cupoLocalDirty || {});
        send({ id, ok: true, value: val === undefined ? null : val, localDirty: dirty });
      } catch (callErr) {
        if (trackId != null && typeof entry.sandbox.__cupoEndLocalTrack === 'function') {
          entry.sandbox.__cupoEndLocalTrack(trackId);
        }
        throw callErr;
      }
    } else if (msg.cmd === 'dispose') {
      contexts.delete(msg.contextId);
      send({ id, ok: true });
    }
  } catch (err) {
    send({ id, ok: false, error: err && err.stack ? String(err.stack) : String(err) });
  }
});
''';
  }
}

/// Tier 2B: macOS system JXA (`/usr/bin/osascript -l JavaScript`) fallback
/// when neither Flutter MethodChannel nor `node` is installed.
class _OsascriptDriver implements _JsRuntimeDriver {
  _OsascriptDriver({required this.onHostReq});

  final CatVodHostReqFn onHostReq;
  final Map<String, ({String prelude, String code, List<List<dynamic>> initCalls})>
      _contexts = {};
  late final _bridge = _LoopbackHostReqBridge(onHostReq);

  @override
  String get backendName => 'osascript';

  Future<void> start() => _bridge.start();

  @override
  Future<void> createContext({
    required String contextId,
    required String prelude,
    required Map<String, String> initialLocal,
  }) async {
    _contexts[contextId] = (prelude: prelude, code: '', initCalls: []);
  }

  @override
  Future<void> evalModule({
    required String contextId,
    required String code,
  }) async {
    final cur = _contexts[contextId];
    if (cur != null) {
      _contexts[contextId] = (
        prelude: cur.prelude,
        code: '${cur.code}\n$code',
        initCalls: cur.initCalls,
      );
    }
  }

  @override
  Future<dynamic> callSpiderMethod({
    required String contextId,
    required String method,
    required List<dynamic> args,
    required Map<String, String> localStore,
  }) async {
    final ctx = _contexts[contextId];
    if (ctx == null) throw StateError('JXA context missing');
    if (method == 'init') {
      ctx.initCalls.add(args);
    }

    final port = _bridge.port;
    final script = '''
ObjC.import('Foundation');
const globalThis = this;
globalThis.__cupoLocal = ${jsonEncode(localStore)};
globalThis.__cupoNativeReq = function(reqId, url, optsJson) {
  let options = {};
  try { options = JSON.parse(optsJson || '{}'); } catch (_) {}
  const bodyStr = JSON.stringify({ url, options });
  const nsUrl = \$.NSURL.URLWithString('http://127.0.0.1:$port/__cupo_req');
  const req = \$.NSMutableURLRequest.requestWithURL(nsUrl);
  req.HTTPMethod = 'POST';
  req.setValueForHTTPHeaderField('application/json', 'Content-Type');
  req.setValueForHTTPHeaderField(${jsonEncode(_bridge.token)}, 'X-Cupo-Bridge-Token');
  req.HTTPBody = \$(bodyStr).dataUsingEncoding(\$.NSUTF8StringEncoding);
  const data = \$.NSURLConnection.sendSynchronousRequestReturningResponseError(req, null, null);
  const respText = data ? ObjC.unwrap(\$.NSString.alloc.initWithDataEncoding(data, \$.NSUTF8StringEncoding)) : '{"code":0,"content":"","headers":{}}';
  globalThis.__cupoResolveReq(reqId, respText);
};
${ctx.prelude}
${ctx.code}
let __done = false;
let __out = null;
(async function() {
  const __tid = typeof globalThis.__cupoBeginLocalTrack === 'function'
    ? globalThis.__cupoBeginLocalTrack()
    : null;
  try {
    const sp = globalThis.__JS_SPIDER__;
    for (const initArgs of ${jsonEncode(method == 'init' ? const [] : ctx.initCalls)}) {
      if (sp && typeof sp.init === 'function') await sp.init.apply(sp, initArgs);
    }
    const val = (sp && typeof sp[${jsonEncode(method)}] === 'function')
      ? await sp[${jsonEncode(method)}].apply(sp, ${jsonEncode(args)})
      : null;
    const __dirty = __tid != null && typeof globalThis.__cupoEndLocalTrack === 'function'
      ? globalThis.__cupoEndLocalTrack(__tid)
      : (globalThis.__cupoLocalDirty || {});
    __out = JSON.stringify({ ok: true, value: val === undefined ? null : val, localDirty: __dirty });
  } catch (e) {
    const __dirty = __tid != null && typeof globalThis.__cupoEndLocalTrack === 'function'
      ? globalThis.__cupoEndLocalTrack(__tid)
      : (globalThis.__cupoLocalDirty || {});
    __out = JSON.stringify({ ok: false, error: e && e.stack ? String(e.stack) : String(e), localDirty: __dirty });
  } finally {
    __done = true;
  }
})();
const __deadline = Date.now() + 20000;
while (!__done && Date.now() < __deadline) {
  \$.NSRunLoop.currentRunLoop.runUntilDate(\$.NSDate.dateWithTimeIntervalSinceNow(0.02));
}
__out || '{"ok":false,"error":"JXA async execution timed out","localDirty":{}}';
''';

    final proc = await Process.start(
      '/usr/bin/osascript',
      ['-l', 'JavaScript', '-e', script],
      runInShell: false,
    );
    final stdoutFuture =
        const Utf8Decoder(allowMalformed: true).bind(proc.stdout).join();
    final stderrFuture =
        const Utf8Decoder(allowMalformed: true).bind(proc.stderr).join();
    final int exitCode;
    try {
      exitCode = await proc.exitCode.timeout(const Duration(seconds: 25));
    } on TimeoutException {
      proc.kill(ProcessSignal.sigkill);
      throw TimeoutException('osascript execution timed out');
    }
    final stdoutText = await stdoutFuture;
    final stderrText = await stderrFuture;
    if (exitCode != 0) {
      throw StateError('osascript error: $stderrText');
    }
    return _MethodChannelDriver._unwrapEnvelope(
      stdoutText.trim(),
      localStore,
    );
  }

  @override
  Future<void> disposeContext(String contextId) async {
    _contexts.remove(contextId);
  }

  @override
  Future<void> dispose() async {
    _contexts.clear();
    await _bridge.close();
  }
}

/// Tier 3: Zero-dependency Pure-Dart CatVod JS interpreter fallback.
class _DartFallbackDriver implements _JsRuntimeDriver {
  _DartFallbackDriver({required this.onHostReq});

  final CatVodHostReqFn onHostReq;
  final Map<String, CatVodDartJsFallback> _contexts = {};

  @override
  String get backendName => 'dart_fallback';

  @override
  Future<void> createContext({
    required String contextId,
    required String prelude,
    required Map<String, String> initialLocal,
  }) async {
    _contexts[contextId] = CatVodDartJsFallback(
      onHostReq: onHostReq,
      localStore: Map<String, String>.from(initialLocal),
    );
  }

  @override
  Future<void> evalModule({
    required String contextId,
    required String code,
  }) async {
    final vm = _contexts[contextId];
    if (vm == null) throw StateError('Dart fallback context not found');
    await vm.evalScript(code);
  }

  @override
  Future<dynamic> callSpiderMethod({
    required String contextId,
    required String method,
    required List<dynamic> args,
    required Map<String, String> localStore,
  }) async {
    final vm = _contexts[contextId];
    if (vm == null) throw StateError('Dart fallback context not found');
    // Sync incoming local store
    vm.localStore.addAll(localStore);
    final result = await vm.callSpiderMethod(method, args);
    // Sync mutations back
    localStore
      ..clear()
      ..addAll(vm.localStore);
    return result;
  }

  @override
  Future<void> disposeContext(String contextId) async {
    _contexts.remove(contextId);
  }

  @override
  Future<void> dispose() async {
    _contexts.clear();
  }
}
