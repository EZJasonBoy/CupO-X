import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../cloud/pan_provider.dart';
import '../models/media_meta.dart';
import '../models/playback_models.dart';
import '../models/site_config.dart';
import '../models/vod_item.dart';
import '../utils/gbk_decoder.dart';

/// Cross-platform persistence and local JSON disk cache layer backed by
/// [SharedPreferences] + `path_provider` (`getApplicationSupportDirectory()`).
class StorageService {
  StorageService({
    SharedPreferences? preferences,
    Directory? supportDirectory,
  })  : _prefs = preferences,
        _supportDir = supportDirectory;

  static const int maxWatchHistory = 200;
  static const int maxSearchHistory = 30;
  static const String mediaMetaCacheFileName = 'media_meta_cache.json';
  static const String homeSnapshotFileName = 'home_snapshot.json';
  static const String pushedLivesDirName = 'pushed_lives';
  static const String localLiveUrlPrefix = 'local://pushed_lives/';

  static const String _kSubscriptionUrl = 'cupox.subscription_url';
  static const String _kMultiRepoConfigJson = 'cupox.multi_repo_config_json';
  static const String _kSitesJson = 'cupox.sites_json';
  static const String _kActiveSiteKey = 'cupox.active_site_key';
  static const String _kLiveSourcesJson = 'cupox.live_sources_json';
  static const String _kWatchHistoryJson = 'cupox.watch_history_json';
  static const _kWatchHistoryTombstonesJson = 'cupox.watch_history_tombstones_json';
  static const _kLanHistorySyncEnabled = 'cupox.lan_history_sync_enabled';
  static const _kLanSyncDeviceId = 'cupox.lan_sync_device_id';
  static const String _kFavoritesJson = 'cupox.favorites_json';
  static const String _kSearchHistory = 'cupox.search_history';
  static const String _kQuarkCookie = 'cupox.quark_cookie';
  static const String _kUcCookie = 'cupox.uc_cookie';
  static const String _kCloud115Cookie = 'cupox.cloud115_cookie';
  static const String _kBaiduCookie = 'cupox.baidu_cookie';
  static const String _kDoubanScrapeEnabled = 'cupox.douban_scrape_enabled';
  static const String _kTmdbToken = 'cupox.tmdb_token';
  static const String _kHardwareDecode = 'cupox.player.hardware_decode';
  static const String _kAndroidVideoOutputMode = 'cupox.player.android_video_output_mode';
  static const _kVodSkipSettingsJson = 'cupox.player.vod_skip_settings_json';
  static const String _kDefaultSpeed = 'cupox.player.default_speed';
  static const String _kAspectRatioMode = 'cupox.player.aspect_ratio_mode';
  static const String _kPreferredAudioLang = 'cupox.player.preferred_audio_lang';
  static const String _kPreferredSubtitleLang = 'cupox.player.preferred_subtitle_lang';
  static const String _kSubtitleScale = 'cupox.player.subtitle_scale';
  static const String _kSubtitleBottomMargin = 'cupox.player.subtitle_bottom_margin';
  static const String _kAudioChannelMode = 'cupox.player.audio_channel_mode';
  static const String _kLiveAutoPlayOnEnter = 'cupox.live.auto_play_on_enter';
  static const String _kLastLiveChannelJson = 'cupox.live.last_channel_json';

  SharedPreferences? _prefs;
  Directory? _supportDir;
  Map<String, MediaMeta>? _metaCacheDisk;
  Future<Map<String, MediaMeta>>? _metaCacheLoadFuture;
  Map<String, dynamic>? _homeSnapshotsDisk;
  Future<Map<String, dynamic>>? _homeSnapshotsLoadFuture;
  final Map<String, Future<void>> _writeLocks = {};
  int _tmpCounter = 0;

  bool get isInitialized => _prefs != null && _supportDir != null;

  Future<void> init() async {
    _prefs ??= await SharedPreferences.getInstance();
    _supportDir ??= await getApplicationSupportDirectory();
    if (!_supportDir!.existsSync()) {
      _supportDir!.createSync(recursive: true);
    }
  }

  SharedPreferences get _requirePrefs {
    final p = _prefs;
    if (p == null) {
      throw StateError('StorageService.init() must be called before use.');
    }
    return p;
  }

  Future<Directory> _ensureSupportDir() async {
    _supportDir ??= await getApplicationSupportDirectory();
    if (!_supportDir!.existsSync()) {
      _supportDir!.createSync(recursive: true);
    }
    return _supportDir!;
  }

  // ---------------------------------------------------------------------------
  // Subscription & Sites
  // ---------------------------------------------------------------------------

  String get subscriptionUrl => _requirePrefs.getString(_kSubscriptionUrl) ?? '';

  Future<void> setSubscriptionUrl(String url) async {
    await _requirePrefs.setString(_kSubscriptionUrl, url.trim());
  }

  MultiRepoConfig? getMultiRepoConfig() {
    final raw = _requirePrefs.getString(_kMultiRepoConfigJson);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final config =
          MultiRepoConfig.fromJson(Map<String, dynamic>.from(decoded));
      return config.isMultiRepo ? config : null;
    } catch (_) {
      return null;
    }
  }

  Future<void> saveMultiRepoConfig(MultiRepoConfig? config) async {
    if (config == null || !config.isMultiRepo) {
      await _requirePrefs.remove(_kMultiRepoConfigJson);
      return;
    }
    await _requirePrefs.setString(
      _kMultiRepoConfigJson,
      jsonEncode(config.toJson()),
    );
  }

  List<SiteConfig> getSites() {
    final raw = _requirePrefs.getString(_kSitesJson);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((e) => SiteConfig.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveSites(List<SiteConfig> sites) async {
    final encoded = jsonEncode(sites.map((s) => s.toJson()).toList());
    await _requirePrefs.setString(_kSitesJson, encoded);
  }

  String get activeSiteKey => _requirePrefs.getString(_kActiveSiteKey) ?? '';

  Future<void> setActiveSiteKey(String key) async {
    await _requirePrefs.setString(_kActiveSiteKey, key.trim());
  }

  List<LiveSourceConfig> getLiveSources() {
    final raw = _requirePrefs.getString(_kLiveSourcesJson);
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      return decoded
          .whereType<Map>()
          .map((e) => LiveSourceConfig.fromJson(Map<String, dynamic>.from(e)))
          .toList();
    } catch (_) {
      return const [];
    }
  }

  Future<void> saveLiveSources(List<LiveSourceConfig> sources) async {
    final encoded = jsonEncode(sources.map((s) => s.toJson()).toList());
    await _requirePrefs.setString(_kLiveSourcesJson, encoded);
  }

  /// Returns `true` when [url] references a locally persisted pushed live
  /// playlist stored under `<ApplicationSupportDirectory>/pushed_lives/`.
  static bool isLocalLiveSourceUrl(String url) =>
      url.trim().startsWith(localLiveUrlPrefix);

  /// Atomically writes a pushed M3U / TXT live playlist into persistent app
  /// storage and returns a container-UUID-independent `local://pushed_lives/...`
  /// URI. Identical normalized content maps to the same filename for clean
  /// deduplication.
  Future<String> saveLocalLivePlaylist(
    String rawContent, {
    required bool isM3u,
  }) async {
    final normalized = rawContent.trim();
    if (normalized.isEmpty) {
      throw const FormatException('直播源文本不能为空');
    }
    final dir = await _ensureSupportDir();
    final livesDir = Directory('${dir.path}${Platform.pathSeparator}$pushedLivesDirName');
    if (!livesDir.existsSync()) {
      livesDir.createSync(recursive: true);
    }
    final hash = _fnv1a64Hex(normalized);
    final ext = isM3u ? 'm3u' : 'txt';
    final fileName = 'live_$hash.$ext';
    final file = File('${livesDir.path}${Platform.pathSeparator}$fileName');
    await _atomicWriteString(file, '$normalized\n');
    return '$localLiveUrlPrefix$fileName';
  }

  /// Resolves a `local://pushed_lives/<file>` URI to its on-disk [File].
  Future<File> resolveLocalLivePlaylistFile(String localUrl) async {
    final trimmed = localUrl.trim();
    if (!trimmed.startsWith(localLiveUrlPrefix)) {
      throw FormatException('非本地直播源地址: $localUrl');
    }
    final fileName = trimmed.substring(localLiveUrlPrefix.length).trim();
    if (fileName.isEmpty ||
        fileName.contains('/') ||
        fileName.contains(r'\') ||
        fileName.contains('..')) {
      throw FormatException('非法的本地直播源文件名: $fileName');
    }
    final dir = await _ensureSupportDir();
    return File(
      '${dir.path}${Platform.pathSeparator}$pushedLivesDirName${Platform.pathSeparator}$fileName',
    );
  }

  /// Reads the contents of a persisted `local://pushed_lives/...` file with
  /// smart UTF-8 / GBK auto-decoding.
  Future<String> readLocalLivePlaylist(String localUrl) async {
    final file = await resolveLocalLivePlaylistFile(localUrl);
    if (!file.existsSync()) {
      throw FileSystemException('本地直播源文件不存在', file.path);
    }
    return CupoTextDecoder.decodeBytes(file.readAsBytesSync());
  }

  /// Removes a persisted `local://pushed_lives/...` file if it exists.
  Future<void> deleteLocalLivePlaylist(String localUrl) async {
    if (!isLocalLiveSourceUrl(localUrl)) return;
    try {
      final file = await resolveLocalLivePlaylistFile(localUrl);
      await _runSerializedWrite(file.path, () async {
        if (file.existsSync()) {
          await file.delete();
        }
      });
    } catch (_) {
      // Ignore cleanup errors for already-removed local playlist files.
    }
  }

  static String _fnv1a64Hex(String input) {
    final bytes = utf8.encode(input);
    var hash = BigInt.parse('cbf29ce484222325', radix: 16);
    final prime = BigInt.parse('100000001b3', radix: 16);
    final mask = BigInt.parse('ffffffffffffffff', radix: 16);
    for (final b in bytes) {
      hash = ((hash ^ BigInt.from(b)) * prime) & mask;
    }
    return hash.toRadixString(16).padLeft(16, '0');
  }

  // ---------------------------------------------------------------------------
  // Watch History (max 200, keyed by siteKey::vodId)
  // ---------------------------------------------------------------------------

  String? _watchHistoryCacheRaw;
  List<WatchHistoryItem>? _watchHistoryCache;

  List<WatchHistoryItem> getWatchHistory() {
    final raw = _requirePrefs.getString(_kWatchHistoryJson);
    final cached = _watchHistoryCache;
    if (cached != null && identical(raw, _watchHistoryCacheRaw)) return cached;
    _watchHistoryCacheRaw = raw;
    _watchHistoryCache = const [];
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final items = decoded
          .whereType<Map>()
          .map((e) => WatchHistoryItem.fromJson(Map<String, dynamic>.from(e)))
          .toList();
      items.sort(_newestFirst);
      return _watchHistoryCache = List<WatchHistoryItem>.unmodifiable(items);
    } catch (_) {
      return const [];
    }
  }

  WatchHistoryItem? findWatchHistory(String siteKey, String vodId) {
    final targetKey = '$siteKey::$vodId';
    for (final item in getWatchHistory()) {
      if (item.vodKey == targetKey ||
          (item.siteKey == siteKey && item.vodId == vodId)) {
        return item;
      }
    }
    return null;
  }

  final watchHistoryRevision = ValueNotifier<int>(0);
  final localWatchHistoryRevision = ValueNotifier<int>(0);

  bool get lanHistorySyncEnabled =>
      _requirePrefs.getBool(_kLanHistorySyncEnabled) ?? true;

  Future<void> setLanHistorySyncEnabled(bool value) async {
    await _requirePrefs.setBool(_kLanHistorySyncEnabled, value);
  }

  Future<String> getOrCreateLanSyncDeviceId() async {
    final existing = _requirePrefs.getString(_kLanSyncDeviceId);
    if (existing != null) return existing;
    final random = Random.secure();
    final id = List.generate(16, (_) =>
        random.nextInt(256).toRadixString(16).padLeft(2, '0')).join();
    await _requirePrefs.setString(_kLanSyncDeviceId, id);
    return id;
  }

  static const _retentionMs = 30 * Duration.millisecondsPerDay;

  Map<String, int> _readTombstones() {
    final raw = _requirePrefs.getString(_kWatchHistoryTombstonesJson);
    if (raw == null) return {};
    final data = jsonDecode(raw) as Map<String, dynamic>;
    return data.cast<String, int>();
  }

  Map<String, int> getWatchHistoryTombstones({int? nowMs}) {
    final cutoff = (nowMs ?? DateTime.now().millisecondsSinceEpoch) - _retentionMs;
    return _readTombstones()..removeWhere((_, time) => time < cutoff);
  }

  static int _newestFirst(WatchHistoryItem a, WatchHistoryItem b) {
    final order = b.updatedAt.compareTo(a.updatedAt);
    return order != 0 ? order : a.vodKey.compareTo(b.vodKey);
  }

  static int _compareProgress(WatchHistoryItem a, WatchHistoryItem b) {
    final order = a.updatedAt.compareTo(b.updatedAt);
    if (order != 0) return order;
    final progress = a.positionMs.compareTo(b.positionMs);
    if (progress != 0) return progress;
    // Equal time and position can still refer to different episodes.
    final left = a.toJson(), right = b.toJson();
    return mapEquals(left, right) ? 0 : jsonEncode(left).compareTo(jsonEncode(right));
  }

  static ({List<WatchHistoryItem> history, Map<String, int> tombstones})
      reconcileWatchHistory(
    Iterable<WatchHistoryItem> items,
    Map<String, int> localDeletes,
    Map<String, int> remoteDeletes,
    int nowMs,
  ) {
    final deleted = <String, int>{};
    for (final entry in localDeletes.entries.followedBy(remoteDeletes.entries)) {
      if (entry.value >= nowMs - _retentionMs &&
          entry.value > (deleted[entry.key] ?? 0)) {
        deleted[entry.key] = entry.value;
      }
    }
    final winners = <String, WatchHistoryItem>{};
    for (final item in items) {
      final key = item.vodKey.isEmpty ? '${item.siteKey}::${item.vodId}' : item.vodKey;
      final removed = deleted[key];
      if (removed != null && removed >= item.updatedAt) continue;
      final previous = winners[key];
      if (previous == null || _compareProgress(item, previous) > 0) {
        winners[key] = item.vodKey == key ? item : item.copyWith(vodKey: key);
      }
    }
    for (final key in winners.keys) {
      deleted.remove(key);
    }
    final sorted = winners.values.toList()..sort(_newestFirst);
    return (history: sorted.take(maxWatchHistory).toList(), tombstones: deleted);
  }

  Future<bool> mergeWatchHistory(
    List<WatchHistoryItem> remote, {
    Map<String, int> remoteTombstones = const {},
    int? nowMs,
  }) =>
      _saveHistory(getWatchHistory(), remote, remoteTombstones,
          nowMs ?? DateTime.now().millisecondsSinceEpoch, fromRemote: true);

  Future<bool> _saveHistory(
    List<WatchHistoryItem> local,
    List<WatchHistoryItem> incoming,
    Map<String, int> removals,
    int now, {
    bool fromRemote = false,
  }) async {
    final deleted = _readTombstones();
    final merged = reconcileWatchHistory(
        local.followedBy(incoming), deleted, removals, now);
    // Reconciliation keeps the original objects on ties. SharedPreferences
    // updates its memory cache synchronously, before either write is awaited.
    final writes = <Future<bool>>[];
    if (!listEquals(local, merged.history)) {
      final encoded = jsonEncode(merged.history);
      writes.add(_requirePrefs.setString(_kWatchHistoryJson, encoded));
      _watchHistoryCacheRaw = encoded;
      _watchHistoryCache = List<WatchHistoryItem>.unmodifiable(merged.history);
    }
    if (!mapEquals(deleted, merged.tombstones)) {
      writes.add(_requirePrefs.setString(
        _kWatchHistoryTombstonesJson,
        jsonEncode(merged.tombstones),
      ));
    }
    if (writes.isEmpty) return false;
    await Future.wait(writes);
    watchHistoryRevision.value++;
    if (!fromRemote) localWatchHistoryRevision.value++;
    return true;
  }

  Future<void> upsertWatchHistory(WatchHistoryItem item) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final current = item.updatedAt > 0 ? item : item.copyWith(updatedAt: now);
    await _saveHistory(getWatchHistory(), [current], const {}, now);
  }

  Future<void> updateWatchProgress({
    required String siteKey,
    required String vodId,
    required int positionMs,
    required int durationMs,
    String? episodeName,
    int? episodeIndex,
    int? routeIndex,
  }) async {
    final existing = findWatchHistory(siteKey, vodId);
    if (existing == null) return;
    await upsertWatchHistory(
      existing.copyWith(
        positionMs: positionMs,
        durationMs: durationMs,
        episodeName: episodeName ?? existing.episodeName,
        episodeIndex: episodeIndex ?? existing.episodeIndex,
        routeIndex: routeIndex ?? existing.routeIndex,
        updatedAt: DateTime.now().millisecondsSinceEpoch,
      ),
    );
  }

  Future<void> removeWatchHistory(String vodKey) => _deleteHistory(vodKey);

  Future<void> clearWatchHistory() => _deleteHistory(null);

  Future<void> _deleteHistory(String? key) async {
    final local = getWatchHistory();
    final now = DateTime.now().millisecondsSinceEpoch;
    final removals = {?key: now};
    for (final item in local) {
      if (key == null || item.vodKey == key) {
        // A peer's clock may be ahead. Explicit deletion wins even then.
        removals[item.vodKey] = max(now, item.updatedAt);
      }
    }
    await _saveHistory(local, const [], removals, now);
  }

  // ---------------------------------------------------------------------------
  // Favorites
  // ---------------------------------------------------------------------------

  String? _favoritesCacheRaw;
  List<FavoriteItem>? _favoritesCache;

  List<FavoriteItem> getFavorites() {
    final raw = _requirePrefs.getString(_kFavoritesJson);
    final cached = _favoritesCache;
    if (cached != null && identical(raw, _favoritesCacheRaw)) return cached;
    _favoritesCacheRaw = raw;
    _favoritesCache = const [];
    if (raw == null || raw.isEmpty) return const [];
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! List) return const [];
      final list = decoded
          .whereType<Map>()
          .map((e) => FavoriteItem.fromJson(Map<String, dynamic>.from(e)))
          .toList();
      list.sort((a, b) => b.addedAt.compareTo(a.addedAt));
      return _favoritesCache = List<FavoriteItem>.unmodifiable(list);
    } catch (_) {
      return const [];
    }
  }

  bool isFavorite(String siteKey, String vodId) {
    final key = '$siteKey::$vodId';
    return getFavorites().any(
      (f) => f.vodKey == key || (f.siteKey == siteKey && f.vodId == vodId),
    );
  }

  Future<void> addFavorite(FavoriteItem item) async {
    final list = getFavorites().toList()
      ..removeWhere(
        (e) =>
            e.vodKey == item.vodKey ||
            (e.siteKey == item.siteKey && e.vodId == item.vodId),
      );
    final index = list.indexWhere((entry) => entry.addedAt <= item.addedAt);
    list.insert(index < 0 ? list.length : index, item);
    await _saveFavorites(list);
  }

  Future<void> removeFavorite(String siteKey, String vodId) async {
    final key = '$siteKey::$vodId';
    final list = getFavorites().toList()
      ..removeWhere(
        (e) => e.vodKey == key || (e.siteKey == siteKey && e.vodId == vodId),
      );
    await _saveFavorites(list);
  }

  Future<void> _saveFavorites(List<FavoriteItem> list) async {
    final encoded = jsonEncode(list);
    final write = _requirePrefs.setString(_kFavoritesJson, encoded);
    _favoritesCacheRaw = encoded;
    _favoritesCache = List<FavoriteItem>.unmodifiable(list);
    await write;
  }

  Future<bool> toggleFavorite(FavoriteItem item) async {
    if (isFavorite(item.siteKey, item.vodId)) {
      await removeFavorite(item.siteKey, item.vodId);
      return false;
    } else {
      await addFavorite(item);
      return true;
    }
  }

  // ---------------------------------------------------------------------------
  // Search History (max 30)
  // ---------------------------------------------------------------------------

  List<String> getSearchHistory() {
    return List<String>.from(_requirePrefs.getStringList(_kSearchHistory) ?? const []);
  }

  Future<void> addSearchHistory(String keyword) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return;
    final list = getSearchHistory()..removeWhere((e) => e == kw);
    list.insert(0, kw);
    if (list.length > maxSearchHistory) {
      list.removeRange(maxSearchHistory, list.length);
    }
    await _requirePrefs.setStringList(_kSearchHistory, list);
  }

  Future<void> removeSearchHistory(String keyword) async {
    final list = getSearchHistory()..removeWhere((e) => e == keyword);
    await _requirePrefs.setStringList(_kSearchHistory, list);
  }

  Future<void> clearSearchHistory() async {
    await _requirePrefs.remove(_kSearchHistory);
  }

  // ---------------------------------------------------------------------------
  // Cloud Drive Credentials & Scraper / Player Settings
  // ---------------------------------------------------------------------------

  String get quarkCookie => _requirePrefs.getString(_kQuarkCookie) ?? '';

  Future<void> setQuarkCookie(String cookie) async {
    await _requirePrefs.setString(_kQuarkCookie, cookie.trim());
  }

  String get ucCookie => _requirePrefs.getString(_kUcCookie) ?? '';

  Future<void> setUcCookie(String cookie) async {
    await _requirePrefs.setString(_kUcCookie, cookie.trim());
  }

  String get cloud115Cookie => _requirePrefs.getString(_kCloud115Cookie) ?? '';

  Future<void> setCloud115Cookie(String cookie) async {
    await _requirePrefs.setString(_kCloud115Cookie, cookie.trim());
  }

  String get baiduCookie => _requirePrefs.getString(_kBaiduCookie) ?? '';

  Future<void> setBaiduCookie(String cookie) async {
    await _requirePrefs.setString(_kBaiduCookie, cookie.trim());
  }

  String panCookie(PanProvider provider) => switch (provider) {
        PanProvider.quark => quarkCookie,
        PanProvider.uc => ucCookie,
        PanProvider.baidu => baiduCookie,
        PanProvider.cloud115 => cloud115Cookie,
      };

  Future<void> setPanCookie(PanProvider provider, String cookie) =>
      switch (provider) {
        PanProvider.quark => setQuarkCookie(cookie),
        PanProvider.uc => setUcCookie(cookie),
        PanProvider.baidu => setBaiduCookie(cookie),
        PanProvider.cloud115 => setCloud115Cookie(cookie),
      };

  bool get doubanScrapeEnabled =>
      _requirePrefs.getBool(_kDoubanScrapeEnabled) ?? true;

  Future<void> setDoubanScrapeEnabled(bool enabled) async {
    await _requirePrefs.setBool(_kDoubanScrapeEnabled, enabled);
  }

  String get tmdbToken => _requirePrefs.getString(_kTmdbToken) ?? '';

  Future<void> setTmdbToken(String token) async {
    await _requirePrefs.setString(_kTmdbToken, token.trim());
  }

  bool get hardwareDecode => _requirePrefs.getBool(_kHardwareDecode) ?? true;

  Future<void> setHardwareDecode(bool enabled) async {
    await _requirePrefs.setBool(_kHardwareDecode, enabled);
  }

  static String _androidVo(Object? value) =>
      value == 'mediacodec_embed' ? 'mediacodec_embed' : 'gpu';

  String get androidVideoOutputMode => _androidVo(_requirePrefs.get(_kAndroidVideoOutputMode));

  Future<void> setAndroidVideoOutputMode(String mode) async {
    await _requirePrefs.setString(_kAndroidVideoOutputMode, _androidVo(mode));
  }

  Map<String, dynamic> _vodSkipSettings() {
    final raw = _prefs?.getString(_kVodSkipSettingsJson);
    if (raw == null) return {};
    try {
      final settings = jsonDecode(raw);
      if (settings is Map<String, dynamic>) return settings;
    } on FormatException {
      return {};
    }
    return {};
  }

  ({int introSec, int outroSec}) getVodSkipSettings(String vodKey) {
    final entry = _vodSkipSettings()[vodKey];
    return (
      introSec: (entry?['introSec'] as int?) ?? 0,
      outroSec: (entry?['outroSec'] as int?) ?? 0,
    );
  }

  Future<void> setVodSkipSettings(String vodKey, {int? introSec, int? outroSec}) async {
    final settings = _vodSkipSettings();
    final old = settings.remove(vodKey);
    final intro = (introSec ?? old?['introSec'] as int? ?? 0).clamp(0, 600);
    final outro = (outroSec ?? old?['outroSec'] as int? ?? 0).clamp(0, 600);
    if (intro != 0 || outro != 0) {
      settings[vodKey] = {'introSec': intro, 'outroSec': outro};
      if (settings.length > 120) settings.remove(settings.keys.first);
    }
    await _requirePrefs.setString(_kVodSkipSettingsJson, jsonEncode(settings));
  }

  Future<void> clearVodSkipSettings(String vodKey) =>
      setVodSkipSettings(vodKey, introSec: 0, outroSec: 0);

  double get defaultSpeed => _requirePrefs.getDouble(_kDefaultSpeed) ?? 1.0;

  Future<void> setDefaultSpeed(double speed) async {
    await _requirePrefs.setDouble(_kDefaultSpeed, speed.clamp(0.5, 4.0));
  }

  /// Supported values: `'fit'`, `'cover'`, `'fill'`, `'16:9'`, `'4:3'`.
  String get aspectRatioMode =>
      _requirePrefs.getString(_kAspectRatioMode) ?? 'fit';

  Future<void> setAspectRatioMode(String mode) async {
    await _requirePrefs.setString(_kAspectRatioMode, mode.trim());
  }

  String get preferredAudioLang =>
      _requirePrefs.getString(_kPreferredAudioLang) ?? '';

  Future<void> setPreferredAudioLang(String language) async {
    await _requirePrefs.setString(_kPreferredAudioLang, language.trim());
  }

  String get preferredSubtitleLang =>
      _requirePrefs.getString(_kPreferredSubtitleLang) ?? '';

  Future<void> setPreferredSubtitleLang(String language) async {
    await _requirePrefs.setString(_kPreferredSubtitleLang, language.trim());
  }

  double get subtitleScale =>
      (_requirePrefs.getDouble(_kSubtitleScale) ?? 1.0).clamp(0.75, 1.5).toDouble();

  Future<void> setSubtitleScale(double scale) async {
    await _requirePrefs.setDouble(_kSubtitleScale, scale.clamp(0.75, 1.5).toDouble());
  }

  double get subtitleBottomMargin =>
      (_requirePrefs.getDouble(_kSubtitleBottomMargin) ?? 36.0)
          .clamp(12.0, 120.0).toDouble();

  Future<void> setSubtitleBottomMargin(double margin) async {
    await _requirePrefs.setDouble(
      _kSubtitleBottomMargin,
      margin.clamp(12.0, 120.0).toDouble(),
    );
  }

  String get audioChannelMode {
    final mode = _requirePrefs.getString(_kAudioChannelMode);
    return mode == 'stereo' ? 'stereo' : 'auto-safe';
  }

  Future<void> setAudioChannelMode(String mode) async {
    await _requirePrefs.setString(
      _kAudioChannelMode,
      mode == 'stereo' ? 'stereo' : 'auto-safe',
    );
  }

  /// Whether entering the Live tab automatically opens playback for the last
  /// watched (or first) live channel. Defaults to `true`.
  bool get liveAutoPlayOnEnter =>
      _requirePrefs.getBool(_kLiveAutoPlayOnEnter) ?? true;

  Future<void> setLiveAutoPlayOnEnter(bool enabled) async {
    await _requirePrefs.setBool(_kLiveAutoPlayOnEnter, enabled);
  }

  ({String sourceUrl, String groupName, String channelName})?
      getLastLiveChannel() {
    final raw = _requirePrefs.getString(_kLastLiveChannelJson);
    if (raw == null || raw.isEmpty) return null;
    try {
      final decoded = jsonDecode(raw);
      if (decoded is! Map) return null;
      final channelName = (decoded['channelName'] ?? '').toString().trim();
      if (channelName.isEmpty) return null;
      return (
        sourceUrl: (decoded['sourceUrl'] ?? '').toString().trim(),
        groupName: (decoded['groupName'] ?? '').toString().trim(),
        channelName: channelName,
      );
    } catch (_) {
      return null;
    }
  }

  Future<void> setLastLiveChannel({
    required String sourceUrl,
    required String groupName,
    required String channelName,
  }) async {
    final ch = channelName.trim();
    if (ch.isEmpty) return;
    await _requirePrefs.setString(
      _kLastLiveChannelJson,
      jsonEncode({
        'sourceUrl': sourceUrl.trim(),
        'groupName': groupName.trim(),
        'channelName': ch,
      }),
    );
  }

  // ---------------------------------------------------------------------------
  // 30-day MediaMeta Disk Cache (`media_meta_cache.json`)
  // ---------------------------------------------------------------------------

  Future<Map<String, MediaMeta>> _loadMetaCacheMap() {
    if (_metaCacheDisk != null) return Future.value(_metaCacheDisk!);
    return _metaCacheLoadFuture ??= _loadMetaCacheMapInternal();
  }

  Future<Map<String, MediaMeta>> _loadMetaCacheMapInternal() async {
    final dir = await _ensureSupportDir();
    final file = File('${dir.path}${Platform.pathSeparator}$mediaMetaCacheFileName');
    final map = <String, MediaMeta>{};
    if (file.existsSync()) {
      try {
        final raw = file.readAsStringSync();
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          final now = DateTime.now().millisecondsSinceEpoch;
          decoded.forEach((key, value) {
            if (value is Map) {
              final meta = MediaMeta.fromJson(Map<String, dynamic>.from(value));
              if (!meta.isExpired(now)) {
                map[key.toString()] = meta;
              }
            }
          });
        }
      } catch (_) {
        // Ignore corrupted cache and rebuild cleanly.
      }
    }
    _metaCacheDisk = map;
    return map;
  }

  Future<void> _flushMetaCacheMap() async {
    final map = _metaCacheDisk;
    if (map == null) return;
    final dir = await _ensureSupportDir();
    final file = File('${dir.path}${Platform.pathSeparator}$mediaMetaCacheFileName');
    final payload = map.map((k, v) => MapEntry(k, v.toJson()));
    await _atomicWriteString(file, jsonEncode(payload));
  }

  Future<MediaMeta?> readMediaMeta(String cacheKey) async {
    final map = await _loadMetaCacheMap();
    final meta = map[cacheKey];
    if (meta == null) return null;
    if (meta.isExpired()) {
      map.remove(cacheKey);
      return null;
    }
    return meta;
  }

  Future<void> writeMediaMeta(String cacheKey, MediaMeta meta) async {
    if (meta.isTempFailure) return; // Never persist transient network failures.
    final map = await _loadMetaCacheMap();
    map[cacheKey] = meta;
    // Cap disk cache at 2000 entries by evicting oldest entries.
    if (map.length > 2000) {
      final entries = map.entries.toList()
        ..sort((a, b) => a.value.cachedAt.compareTo(b.value.cachedAt));
      final removeCount = map.length - 1800;
      for (var i = 0; i < removeCount; i++) {
        map.remove(entries[i].key);
      }
    }
    await _flushMetaCacheMap();
  }

  Future<int> getMediaMetaCacheCount() async {
    final map = await _loadMetaCacheMap();
    final now = DateTime.now().millisecondsSinceEpoch;
    map.removeWhere((_, v) => v.isExpired(now));
    return map.length;
  }

  Future<void> pruneExpiredMediaMeta() async {
    final map = await _loadMetaCacheMap();
    final now = DateTime.now().millisecondsSinceEpoch;
    final before = map.length;
    map.removeWhere((_, v) => v.isExpired(now));
    if (map.length != before) {
      await _flushMetaCacheMap();
    }
  }

  Future<void> clearMediaMetaCache() async {
    _metaCacheDisk = <String, MediaMeta>{};
    _metaCacheLoadFuture = null;
    final dir = await _ensureSupportDir();
    final file = File('${dir.path}${Platform.pathSeparator}$mediaMetaCacheFileName');
    await _runSerializedWrite(file.path, () async {
      if (file.existsSync()) {
        await file.delete();
      }
    });
  }

  // ---------------------------------------------------------------------------
  // Home Stale-While-Revalidate Local Snapshot (`home_snapshot.json`)
  // ---------------------------------------------------------------------------

  Future<Map<String, dynamic>> _loadHomeSnapshots() {
    if (_homeSnapshotsDisk != null) return Future.value(_homeSnapshotsDisk!);
    return _homeSnapshotsLoadFuture ??= _loadHomeSnapshotsInternal();
  }

  Future<Map<String, dynamic>> _loadHomeSnapshotsInternal() async {
    final dir = await _ensureSupportDir();
    final file = File('${dir.path}${Platform.pathSeparator}$homeSnapshotFileName');
    final map = <String, dynamic>{};
    if (file.existsSync()) {
      try {
        final raw = file.readAsStringSync();
        final decoded = jsonDecode(raw);
        if (decoded is Map) {
          decoded.forEach((k, v) => map[k.toString()] = v);
        }
      } catch (_) {
        // Ignore corrupted snapshot.
      }
    }
    _homeSnapshotsDisk = map;
    return map;
  }

  Future<HomePageData?> readHomeSnapshot(String siteKey, {String? sourceId}) async {
    if (siteKey.isEmpty) return null;
    final map = await _loadHomeSnapshots();
    final entry = map[siteKey];
    if (entry is! Map) return null;
    if (sourceId != null && entry['sourceId'] != sourceId) return null;
    final data = entry['data'];
    if (data is! Map) return null;
    try {
      return HomePageData.fromJson(Map<String, dynamic>.from(data));
    } catch (_) {
      return null;
    }
  }

  Future<void> writeHomeSnapshot(String siteKey, HomePageData data, {String? sourceId}) async {
    if (siteKey.isEmpty) return;
    final map = await _loadHomeSnapshots();
    map[siteKey] = {
      'sourceId': ?sourceId,
      'savedAt': DateTime.now().millisecondsSinceEpoch,
      'data': data.toJson(),
    };
    final dir = await _ensureSupportDir();
    final file = File('${dir.path}${Platform.pathSeparator}$homeSnapshotFileName');
    await _atomicWriteString(file, jsonEncode(map));
  }

  Future<void> clearHomeSnapshots() async {
    _homeSnapshotsDisk = <String, dynamic>{};
    _homeSnapshotsLoadFuture = null;
    final dir = await _ensureSupportDir();
    final file = File('${dir.path}${Platform.pathSeparator}$homeSnapshotFileName');
    await _runSerializedWrite(file.path, () async {
      if (file.existsSync()) {
        await file.delete();
      }
    });
  }

  Future<void> _runSerializedWrite(
    String lockKey,
    Future<void> Function() action,
  ) {
    final prev = _writeLocks[lockKey] ?? Future<void>.value();
    final next = prev.catchError((_) {}).then((_) => action());
    _writeLocks[lockKey] = next;
    return next.whenComplete(() {
      if (identical(_writeLocks[lockKey], next)) {
        _writeLocks.remove(lockKey);
      }
    });
  }

  Future<void> _atomicWriteString(File target, String content) {
    return _runSerializedWrite(target.path, () async {
      final stamp = DateTime.now().microsecondsSinceEpoch;
      final tmp = File('${target.path}.$stamp.${_tmpCounter++}.tmp');
      try {
        await tmp.writeAsString(content, flush: true);
        if (target.existsSync()) {
          await target.delete();
        }
        await tmp.rename(target.path);
      } catch (_) {
        if (tmp.existsSync()) {
          try {
            await tmp.delete();
          } catch (_) {
            // Ignore temp cleanup failure.
          }
        }
        rethrow;
      }
    });
  }
}
