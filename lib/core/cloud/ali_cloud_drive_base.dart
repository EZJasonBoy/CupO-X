import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint, protected;

import '../models/playback_models.dart';
import '../player/subtitle_support.dart';
import '../utils/http_client.dart';
import '../utils/title_cleaner.dart';

class CloudShareFile {
  const CloudShareFile({
    required this.fid,
    required this.fileName,
    required this.shareFidToken,
    this.size = 0,
    this.isDir = false,
    this.parentDir = '',
  });

  final String fid;
  final String fileName;
  final String shareFidToken;
  final int size;
  final bool isDir;
  final String parentDir;
}

class CloudAccountInfo {
  const CloudAccountInfo({
    required this.nickname,
    this.totalBytes = 0,
    this.usedBytes = 0,
    this.isVip = false,
    this.vipType = 0,
    this.vipResolved = false,
  });

  final String nickname;
  final int totalBytes;
  final int usedBytes;
  final bool isVip;
  final int vipType;
  final bool vipResolved;
}

class AliCloudDriveProfile {
  const AliCloudDriveProfile({
    required this.apiBaseHost,
    required this.prParam,
    required this.referer,
    required this.pcUserAgent,
    required this.shareUrlRegex,
    required this.logTag,
    required this.badTokenResponse,
    required this.invalidShare,
    required this.notBound,
    required this.noStream,
    required this.createFailed,
    required this.badSaveResponse,
    required this.saveFailed,
    required this.taskFailed,
    required this.taskTimeout,
    required this.downloadEndpoints,
    required this.buildException,
  });

  final String apiBaseHost;
  final String prParam;
  final String referer;
  final String pcUserAgent;
  final String shareUrlRegex;
  final String logTag;
  final String badTokenResponse;
  final String invalidShare;
  final String notBound;
  final String noStream;
  final String createFailed;
  final String badSaveResponse;
  final String saveFailed;
  final String taskFailed;
  final String taskTimeout;
  final List<String> downloadEndpoints;
  final Exception Function(String) buildException;

  String api(String path) => 'https://$apiBaseHost/1/clouddrive/$path?pr=$prParam&fr=pc';

  Map<String, String> shareHeaders(String cookie) => {
    'Referer': referer,
    'User-Agent': pcUserAgent,
    if (cookie.trim().isNotEmpty) 'Cookie': cookie.trim(),
  };

  Map<String, String> playbackHeadersFor(String cookie) => {
    'Cookie': cookie,
    'Referer': referer,
    'User-Agent': pcUserAgent,
  };
}

typedef _UpdateCookie = Future<String> Function(List<String>? setCookies);

abstract class AliCloudDriveBase {
  AliCloudDriveBase(
    this.profile, {
    HttpClient? httpClient,
    this.transcodeRetryDelay = const Duration(milliseconds: 600),
  }) : http = httpClient ?? HttpClient();

  @protected
  final HttpClient http;
  final AliCloudDriveProfile profile;
  final Duration transcodeRetryDelay;
  static const String tempFolderName = 'CupO-X_Temp';
  static const int _maxTempFiles = 8;
  static const int _maxDirDepth = 6;
  static const int _maxVisitedDirs = 40;
  static final RegExp _pwdQueryRegex = RegExp(
    r'[?&](?:pwd|passcode)=([A-Za-z0-9]{4,8})',
    caseSensitive: false,
  );
  static final RegExp _videoExtRegex = RegExp(
    r'\.(mkv|mp4|ts|mov|avi|flv|m4v)$',
    caseSensitive: false,
  );

  static const Duration _vipCacheTtl = Duration(minutes: 30);

  final Map<String, ({bool isVip, DateTime expiresAt})> _vipCache = {};

  Future<CloudAccountInfo?> verifyCookie(String cookie);

  @protected
  void cacheVipStatus(String cookie, bool isVip) {
    _vipCache[vipCacheKeyFor(cookie)] = (isVip: isVip, expiresAt: DateTime.now().add(_vipCacheTtl));
  }

  /// Normalizes a cookie string into a stable cache key so refreshing
  /// ephemeral session tokens like `__puus` does not bust the VIP cache when
  /// a non-empty primary account identifier (`__pus`, `b-user-id`, `ctoken`)
  /// is present, while preserving full normalized cookies (including `__puus`)
  /// when no primary key exists so distinct accounts never collide.
  static String vipCacheKeyFor(String cookie) {
    final trimmed = cookie.trim();
    if (trimmed.isEmpty) return '';
    final normalizedPairs = <String>[];
    final identityPairs = <String, String>{};
    for (final rawPart in trimmed.split(';')) {
      final part = rawPart.trim();
      if (part.isEmpty) continue;
      final eq = part.indexOf('=');
      if (eq <= 0) {
        normalizedPairs.add(part);
        continue;
      }
      final key = part.substring(0, eq).trim().toLowerCase();
      final value = part.substring(eq + 1).trim();
      if (key.isEmpty || value.isEmpty) continue;
      normalizedPairs.add('$key=$value');
      if (key == '__pus' || key == 'b-user-id' || key == 'ctoken') {
        identityPairs[key] = value;
      }
    }
    for (final primaryKey in const ['__pus', 'b-user-id', 'ctoken']) {
      final v = identityPairs[primaryKey];
      if (v != null && v.isNotEmpty) {
        return '$primaryKey=$v';
      }
    }
    if (normalizedPairs.isEmpty) return trimmed;
    normalizedPairs.sort();
    return 'full:${normalizedPairs.join('; ')}';
  }

  /// Resolves tri-state membership status from Quark / UC `/1/clouddrive/member`
  /// `data` payload:
  /// - `true`: confirmed active VIP/SVIP/88VIP/trial (any VIP `member_type` with
  ///   a valid future expiry `exp_at > now` is always `true`, never vetoed by
  ///   `member_status` `UNPAID`/`FREE`/`TRIAL`).
  /// - `false`: confirmed non-VIP (`NORMAL`/free, explicit expired timestamp
  ///   `0 < exp_at <= now`, or all statuses explicitly `EXPIRED`/`INVALID`).
  /// - `null`: missing/ambiguous payload (must NOT be cached or used to demote
  ///   original 4K playback).
  static bool? resolveVipMemberStatus(Map<dynamic, dynamic> data, {DateTime? now}) {
    final memberType = (data['member_type'] ?? '').toString().trim().toUpperCase();
    final topStatus = (data['vip_status'] ?? data['status'] ?? '').toString().trim().toUpperCase();

    final normalizedMap = <String, String>{};
    if (data['member_status'] is Map) {
      final statusMap = data['member_status'] as Map;
      statusMap.forEach((k, v) {
        final key = k.toString().trim().toUpperCase();
        final val = (v ?? '').toString().trim().toUpperCase();
        if (key.isNotEmpty && val.isNotEmpty) {
          normalizedMap[key] = val;
        }
      });
    }

    const expiryKeys = <String>[
      'vip_expired_at',
      'member_expired_at',
      'member_exp_at',
      'svip_exp_at',
      'super_vip_exp_at',
      'svip_expired_at',
      'vip_exp_at',
      'exp_at',
      'expired_at',
    ];
    final nowMs = (now ?? DateTime.now()).millisecondsSinceEpoch;
    var hasExpiryField = false;
    var maxExpiryMs = 0;
    for (final key in expiryKeys) {
      if (!data.containsKey(key)) continue;
      final rawVal = toInt(data[key]);
      if (rawVal <= 0) continue;
      hasExpiryField = true;
      // Normalize 10-digit Unix seconds (< 1e11) to milliseconds.
      final expMs = rawVal < 100000000000 ? rawVal * 1000 : rawVal;
      if (expMs > maxExpiryMs) {
        maxExpiryMs = expMs;
      }
    }

    // Empty/anomalous payload with no identity fields at all -> unknown (`null`).
    if (memberType.isEmpty && !hasExpiryField && normalizedMap.isEmpty && topStatus.isEmpty) {
      return null;
    }

    if (memberType == 'NORMAL' ||
        memberType == 'FREE' ||
        memberType == 'NONE' ||
        memberType.startsWith('EXPIRED') ||
        memberType.contains('UNPAID')) {
      return false;
    }

    final isRecognizedVipType = memberType.contains('VIP') || memberType.contains('SVIP');

    // Explicit expiry timestamp takes priority over `member_status`
    // `UNPAID`/`FREE`/`TRIAL` so 88VIP and active trial SVIPs (`EXP_SVIP`) are
    // never falsely demoted.
    if (hasExpiryField) {
      if (maxExpiryMs > nowMs) {
        return isRecognizedVipType || memberType.isEmpty ? true : false;
      }
      return false;
    }

    if (memberType.isNotEmpty && !isRecognizedVipType) {
      return false;
    }

    if (topStatus == 'EXPIRED' || topStatus == 'INVALID') {
      return false;
    }

    if (normalizedMap.isNotEmpty) {
      final directStatus = memberType.isNotEmpty ? normalizedMap[memberType] : null;
      if (directStatus == 'EXPIRED' || directStatus == 'INVALID') {
        return false;
      }
      final vipEntries = normalizedMap.entries
          .where((e) => e.key.contains('VIP') || e.key.contains('SVIP'))
          .toList();
      if (vipEntries.isNotEmpty) {
        final anyPaid = vipEntries.any(
          (e) =>
              e.value == 'PAID' ||
              e.value == 'ACTIVE' ||
              e.value == 'VALID' ||
              e.value == '1' ||
              e.value == 'TRUE',
        );
        if (anyPaid) return true;
        final allExpired = vipEntries.every((e) => e.value == 'EXPIRED' || e.value == 'INVALID');
        if (allExpired) return false;
        // `UNPAID` / `FREE` / `TRIAL` without an expiry timestamp is ambiguous
        // (e.g. 88VIP / bundled trial): return `null` rather than risking false demotion.
        return null;
      }
    }

    // `EXP_SVIP` without any expiry timestamp or explicit status is ambiguous.
    if (memberType == 'EXP_SVIP' || memberType.isEmpty) {
      return null;
    }

    return true;
  }

  /// Boolean convenience wrapper around [resolveVipMemberStatus].
  static bool isVipMemberData(Map<dynamic, dynamic> data, {DateTime? now}) =>
      resolveVipMemberStatus(data, now: now) == true;

  /// Pure dual-channel stream builder for Quark & UC Drive:
  /// - Always places lossless `4K 原画` at index 0 for VIP, unconfirmed, AND
  ///   confirmed non-VIP accounts so non-VIP users enjoy PG's `32/16 × 64 KB`
  ///   micro-chunk original-quality playback by default.
  /// - Keeps all `v2/play` / `v2/play/project` rate-limit-free transcoded
  ///   variants behind index 0 (`isTranscoded: true`) so
  ///   [AccountThrottleAutoSwitchGuard] seamlessly falls back if an account hits
  ///   a hard UID global speed wall (>= 6s cumulative throttling / HTTP 429).
  static PlayableStream buildDualChannelStream({
    required String title,
    required bool? isVip,
    required PlayableStream? direct,
    required List<StreamVariant> transcodedVariants,
    required String emptyErrorMessage,
    List<SubtitleTrack> subtitles = const [],
    Exception Function(String) exceptionFactory = Exception.new,
  }) {
    final enrichedTranscoded = transcodedVariants
        .map(
          (v) => v.copyWith(
            isVip: isVip,
            isTranscoded: true,
            isOriginalDownload: false,
            useLocalProxy: true,
          ),
        )
        .toList();

    if (direct != null) {
      final origLabel = direct.qualityLabel.isNotEmpty ? direct.qualityLabel : '4K 原画';
      final variants = <StreamVariant>[
        StreamVariant(
          label: origLabel,
          url: direct.url,
          headers: direct.headers,
          useLocalProxy: true,
          mirrorUrls: direct.mirrorUrls,
          isVip: isVip,
          isTranscoded: false,
          isOriginalDownload: true,
        ),
        ...enrichedTranscoded,
      ];
      return direct.copyWith(
        qualityLabel: origLabel,
        useLocalProxy: true,
        variants: variants,
        subtitles: subtitles.isNotEmpty ? subtitles : direct.subtitles,
        isVip: isVip,
      );
    }

    if (enrichedTranscoded.isNotEmpty) {
      final primary = enrichedTranscoded.first;
      return PlayableStream(
        url: primary.url,
        headers: primary.headers,
        title: title,
        qualityLabel: primary.label,
        subtitles: subtitles,
        variants: enrichedTranscoded,
        useLocalProxy: primary.useLocalProxy,
        isVip: isVip,
      );
    }

    throw exceptionFactory(emptyErrorMessage);
  }

  static ({String pwdId, String passcode})? parseShareUrlWithRegex(
    String url,
    RegExp shareUrlRegex,
  ) {
    final match = shareUrlRegex.firstMatch(url);
    if (match == null) return null;
    final pwdId = match.group(1) ?? '';
    if (pwdId.isEmpty) return null;
    final pwdMatch = _pwdQueryRegex.firstMatch(url);
    final passcode = pwdMatch?.group(1) ?? '';
    return (pwdId: pwdId, passcode: passcode);
  }

  static bool isVideoFileName(String fileName) {
    return _videoExtRegex.hasMatch(fileName.trim());
  }

  static bool matchesFileName(String candidate, String target) {
    final c = candidate.trim();
    final t = target.trim();
    if (c.isEmpty || t.isEmpty) return false;
    if (c == t) return true;
    final cBase = c.replaceFirst(_videoExtRegex, '');
    final tBase = t.replaceFirst(_videoExtRegex, '');
    return cBase.isNotEmpty && cBase == tBase;
  }

  static bool isApiOk(Map<dynamic, dynamic> json) {
    final status = toInt(json['status']);
    final code = toInt(json['code']);
    return status == 200 || (status == 0 && code == 0);
  }

  /// Resolves and caches (30 min) whether the account for [cookie] is
  /// VIP/SVIP. Returns `null` when membership status cannot be confirmed
  /// (network error/timeout) so VIP accounts are never mistakenly demoted.
  Future<bool?> _resolveIsVipCached(String cookie) async {
    final trimmed = cookie.trim();
    if (trimmed.isEmpty) return null;
    final key = vipCacheKeyFor(trimmed);
    final now = DateTime.now();
    final cached = _vipCache[key];
    if (cached != null && now.isBefore(cached.expiresAt)) {
      return cached.isVip;
    }
    try {
      final info = await verifyCookie(trimmed)
          .timeout(const Duration(seconds: 4), onTimeout: () => null);
      if (info != null && info.vipResolved) {
        return info.isVip;
      }
    } catch (_) {}
    return null;
  }

  // ---------------------------------------------------------------------------
  // 2. Share Link Token & Recursive Video Listing
  // ---------------------------------------------------------------------------

  Future<String> getShareStoken(String pwdId, {String passcode = '', String cookie = ''}) async {
    final headers = profile.shareHeaders(cookie);
    final json = await http.postJson(
      profile.api('share/sharepage/token'),
      headers: headers,
      data: {'pwd_id': pwdId, 'passcode': passcode},
    );
    if (json is! Map) {
      throw profile.buildException(profile.badTokenResponse);
    }
    final stoken = readNestedString(json, ['data', 'stoken']);
    if (stoken.isEmpty) {
      final msg = (json['message'] ?? profile.invalidShare).toString();
      throw profile.buildException(msg);
    }
    return stoken;
  }

  final Map<String, List<CloudShareFile>> _recentShareSubtitles = {};

  Future<({List<CloudShareFile> videos, List<CloudShareFile> subtitles})> listShareMedia(
    String pwdId,
    String stoken, {
    String cookie = '',
  }) async {
    final key = '$pwdId\n$stoken';
    _recentShareSubtitles.remove(key);
    final videos = await listShareVideos(pwdId, stoken, cookie: cookie);
    final subtitles = _recentShareSubtitles.remove(key) ?? const <CloudShareFile>[];
    return (videos: videos, subtitles: subtitles);
  }

  Future<List<CloudShareFile>> listShareVideos(
    String pwdId,
    String stoken, {
    String cookie = '',
  }) async {
    final videos = <CloudShareFile>[];
    final subtitles = <CloudShareFile>[];
    final visitedFids = <String>{};
    await _listShareDirRecursive(
      pwdId: pwdId,
      stoken: stoken,
      pdirFid: '0',
      dirPath: '',
      cookie: cookie,
      depth: 0,
      visitedFids: visitedFids,
      out: videos,
      subtitlesOut: subtitles,
    );
    videos.sort((a, b) => TitleCleaner.naturalEpisodeCompare(a.fileName, b.fileName));
    if (_recentShareSubtitles.length >= 16) {
      _recentShareSubtitles.remove(_recentShareSubtitles.keys.first);
    }
    _recentShareSubtitles['$pwdId\n$stoken'] = subtitles;
    return videos;
  }

  Future<void> _listShareDirRecursive({
    required String pwdId,
    required String stoken,
    required String pdirFid,
    required String dirPath,
    required String cookie,
    required int depth,
    required Set<String> visitedFids,
    required List<CloudShareFile> out,
    required List<CloudShareFile> subtitlesOut,
  }) async {
    if (depth > _maxDirDepth || visitedFids.length >= _maxVisitedDirs) return;
    if (!visitedFids.add(pdirFid)) return;
    final headers = profile.shareHeaders(cookie);

    var page = 1;
    const pageSize = 100;
    while (page <= 10) {
      final url =
          '${profile.api('share/sharepage/detail')}&pwd_id=${Uri.encodeQueryComponent(pwdId)}'
          '&stoken=${Uri.encodeQueryComponent(stoken)}'
          '&pdir_fid=${Uri.encodeQueryComponent(pdirFid)}'
          '&force=0&_page=$page&_size=$pageSize&_fetch_banner=0'
          '&_fetch_share=0&_fetch_total=1&_sort=file_type:asc,updated_at:desc';
      final json = await http.getJson(url, headers: headers);
      if (json is! Map) break;
      final data = json['data'];
      if (data is! Map) break;
      final list = data['list'];
      if (list is! List || list.isEmpty) break;

      final subDirs = <({String fid, String path})>[];
      for (final item in list) {
        if (item is! Map) continue;
        final fid = (item['fid'] ?? '').toString().trim();
        final fileName = (item['file_name'] ?? '').toString().trim();
        final token = (item['share_fid_token'] ?? '').toString().trim();
        final size = toInt(item['size']);
        final isDir = item['dir'] == true || toInt(item['file_type']) == 0;
        if (fid.isEmpty) continue;

        if (isDir) {
          final nextPath = dirPath.isEmpty ? fileName : '$dirPath/$fileName';
          subDirs.add((fid: fid, path: nextPath));
          continue;
        }
        final isVideo = isVideoFileName(fileName);
        if (!isVideo && !SubtitleSupport.isSubtitleFileName(fileName)) continue;
        (isVideo ? out : subtitlesOut).add(
          CloudShareFile(
            fid: fid,
            fileName: fileName,
            shareFidToken: token,
            size: size,
            parentDir: dirPath,
          ),
        );
      }

      for (final subDir in subDirs) {
        if (visitedFids.length >= _maxVisitedDirs) break;
        await _listShareDirRecursive(
          pwdId: pwdId,
          stoken: stoken,
          pdirFid: subDir.fid,
          dirPath: subDir.path,
          cookie: cookie,
          depth: depth + 1,
          visitedFids: visitedFids,
          out: out,
          subtitlesOut: subtitlesOut,
        );
      }

      final total = toInt((json['metadata'] is Map) ? (json['metadata'] as Map)['_total'] : 0);
      if (list.length < pageSize || (total > 0 && page * pageSize >= total)) {
        break;
      }
      page++;
    }
  }

  // ---------------------------------------------------------------------------
  // 3. `/CupO-X_Temp` Management, Save Task & 4K Direct Stream Resolution
  // ---------------------------------------------------------------------------

  @protected
  Future<PlayableStream> resolveDirectStreamCore({
    required String pwdId,
    required String passcode,
    required String fid,
    required String shareFidToken,
    required String fileName,
    required String cookie,
    String stoken = '',
    List<CloudShareFile> siblingSubtitles = const [],
    Future<void> Function(String updatedCookie)? onCookieUpdated,
  }) async {
    var activeCookie = cookie.trim();
    if (activeCookie.isEmpty) {
      throw profile.buildException(profile.notBound);
    }

    Future<String> absorbSetCookies(List<String>? setCookies) async {
      if (setCookies == null || setCookies.isEmpty) return activeCookie;
      final merged = HttpClient.mergeSetCookieHeaders(setCookies, existingCookie: activeCookie);
      if (merged.isNotEmpty && merged != activeCookie) {
        activeCookie = merged;
        if (onCookieUpdated != null) {
          await onCookieUpdated(activeCookie);
        }
      }
      return activeCookie;
    }

    var effectiveStoken = stoken.trim();
    var effectiveFid = fid.trim();
    var effectiveFidToken = shareFidToken.trim();

    Future<void> refreshTokens() async {
      effectiveStoken = await getShareStoken(pwdId, passcode: passcode, cookie: activeCookie);
      final refreshedFiles = await listShareVideos(pwdId, effectiveStoken, cookie: activeCookie);
      final matched = _matchShareFile(refreshedFiles, effectiveFid, fileName);
      if (matched != null) {
        effectiveFid = matched.fid;
        effectiveFidToken = matched.shareFidToken;
      }
    }

    if (effectiveStoken.isEmpty || effectiveFidToken.isEmpty) {
      await refreshTokens();
    }
    final tempDirFid = await _ensureTempDirAndCleanup(activeCookie);
    var savedFid = await _findFileInDir(tempDirFid, fileName, activeCookie);
    if (savedFid.isEmpty) {
      Future<String> save() => _saveShareFileToTemp(
        pwdId: pwdId,
        stoken: effectiveStoken,
        fid: effectiveFid,
        shareFidToken: effectiveFidToken,
        toPdirFid: tempDirFid,
        cookie: activeCookie,
        onSetCookies: absorbSetCookies,
      );
      try {
        savedFid = await save();
      } on DioException catch (e) {
        // Refresh the two linked tokens together and retry only once.
        if (!_isTokenMismatchError(e)) rethrow;
        await refreshTokens();
        savedFid = await save();
      }
    }

    // Resolve cached VIP tier concurrently, while strictly serializing
    // `file/download` BEFORE `v2/play` so rolling `Set-Cookie: __puus` from
    // `file/download` is absorbed into `activeCookie` and locked onto
    // `direct.headers` before `v2/play` runs (eliminating concurrent __puus
    // overwrite races).
    final vipFuture = _resolveIsVipCached(activeCookie);
    final direct = await _fetchDownloadUrl(
      savedFid: savedFid,
      title: fileName,
      cookie: activeCookie,
      onSetCookies: absorbSetCookies,
    );
    final isVip = await vipFuture;
    final transcodedVariants = await _fetchPlayVariants(
      savedFid: savedFid,
      cookie: activeCookie,
      onSetCookies: absorbSetCookies,
      hasOriginalDirect: direct != null,
      isVip: isVip,
    );

    final resolvedSubtitles = siblingSubtitles.isEmpty
        ? const <SubtitleTrack>[]
        : await _resolveSiblingSubtitles(
            pwdId: pwdId,
            stoken: effectiveStoken,
            tempDirFid: tempDirFid,
            siblingSubtitles: siblingSubtitles,
            cookie: activeCookie,
            onSetCookies: absorbSetCookies,
          );

    return buildDualChannelStream(
      title: fileName,
      isVip: isVip,
      direct: direct,
      transcodedVariants: transcodedVariants,
      subtitles: resolvedSubtitles,
      exceptionFactory: profile.buildException,
      emptyErrorMessage: profile.noStream,
    );
  }

  Future<List<SubtitleTrack>> _resolveSiblingSubtitles({
    required String pwdId,
    required String stoken,
    required String tempDirFid,
    required List<CloudShareFile> siblingSubtitles,
    required String cookie,
    required _UpdateCookie onSetCookies,
  }) async {
    if (siblingSubtitles.isEmpty) return const [];
    try {
      var activeCookie = cookie;
      final existingByName = await _listTempDirFileMap(tempDirFid, activeCookie);

      final savedByName = <String, String>{};
      final missing = <CloudShareFile>[];
      for (final sub in siblingSubtitles.take(6)) {
        final key = sub.fileName.trim().toLowerCase();
        if (key.isEmpty) continue;
        final existingFid = existingByName[key];
        if (existingFid != null && existingFid.isNotEmpty) {
          savedByName[key] = existingFid;
        } else if (sub.fid.trim().isNotEmpty && sub.shareFidToken.trim().isNotEmpty) {
          missing.add(sub);
        }
      }

      if (missing.isNotEmpty && stoken.trim().isNotEmpty) {
        final newlySavedFids = await _saveShareFilesBatchToTemp(
          pwdId: pwdId,
          stoken: stoken,
          files: missing,
          toPdirFid: tempDirFid,
          cookie: activeCookie,
          onSetCookies: (updates) async => activeCookie = await onSetCookies(updates),
        );
        if (newlySavedFids.length == missing.length) {
          for (var i = 0; i < missing.length; i++) {
            final key = missing[i].fileName.trim().toLowerCase();
            if (newlySavedFids[i].isNotEmpty) {
              savedByName[key] = newlySavedFids[i];
            }
          }
        } else {
          final refreshed = await _listTempDirFileMap(tempDirFid, activeCookie);
          for (final sub in missing) {
            final key = sub.fileName.trim().toLowerCase();
            final fid = refreshed[key];
            if (fid != null && fid.isNotEmpty) {
              savedByName[key] = fid;
            }
          }
        }
      }

      final orderedSubs = <({CloudShareFile sub, String savedFid})>[];
      for (final sub in siblingSubtitles.take(6)) {
        final savedFid = savedByName[sub.fileName.trim().toLowerCase()];
        if (savedFid != null && savedFid.isNotEmpty) {
          orderedSubs.add((sub: sub, savedFid: savedFid));
        }
      }
      if (orderedSubs.isEmpty) return const [];

      await for (final (rawList, headers) in _downloadFiles(
        orderedSubs.map((e) => e.savedFid).toList(),
        activeCookie,
        onSetCookies,
      )) {
        final urlByFid = <String, String>{};
        final urlByName = <String, String>{};
        for (var i = 0; i < rawList.length; i++) {
          final item = rawList[i];
          if (item is! Map) continue;
          final dlUrl = (item['download_url'] ?? '').toString().trim();
          if (dlUrl.isEmpty) continue;
          final itemFid = (item['fid'] ?? '').toString().trim();
          final itemName = (item['file_name'] ?? '').toString().trim().toLowerCase();
          if (itemFid.isNotEmpty) urlByFid[itemFid] = dlUrl;
          if (itemName.isNotEmpty) urlByName[itemName] = dlUrl;
          if (itemFid.isEmpty && i < orderedSubs.length) {
            urlByFid[orderedSubs[i].savedFid] = dlUrl;
          }
        }

        final tracks = <SubtitleTrack>[];
        for (final entry in orderedSubs) {
          final dlUrl =
              urlByFid[entry.savedFid] ?? urlByName[entry.sub.fileName.trim().toLowerCase()];
          if (dlUrl == null || dlUrl.isEmpty) continue;
          tracks.add(
            SubtitleTrack(
              title: entry.sub.fileName,
              url: dlUrl,
              language: SubtitleSupport.inferLanguageFromFileName(entry.sub.fileName),
              headers: headers,
            ),
          );
        }

        if (tracks.isNotEmpty) return tracks;
      }
      return const [];
    } catch (e) {
      debugPrint('[${profile.logTag}] sibling subtitle resolution failed: $e');
      return const [];
    }
  }

  Future<Map<String, String>> _listTempDirFileMap(String dirFid, String cookie) async {
    final map = <String, String>{};
    try {
      final listJson = await http.getJson(
        '${profile.api('file/sort')}&pdir_fid=${Uri.encodeQueryComponent(dirFid)}'
        '&_page=1&_size=100&_sort=updated_at:desc',
        headers: profile.playbackHeadersFor(cookie),
      );
      if (listJson is Map && listJson['data'] is Map) {
        final list = (listJson['data'] as Map)['list'];
        if (list is List) {
          for (final item in list) {
            if (item is Map && item['dir'] != true) {
              final name = (item['file_name'] ?? '').toString().trim().toLowerCase();
              final fid = (item['fid'] ?? '').toString().trim();
              if (name.isNotEmpty && fid.isNotEmpty) {
                map.putIfAbsent(name, () => fid);
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('[${profile.logTag}] temp dir subtitle lookup failed: $e');
    }
    return map;
  }

  Future<List<String>> _saveShareFilesBatchToTemp({
    required String pwdId,
    required String stoken,
    required List<CloudShareFile> files,
    required String toPdirFid,
    required String cookie,
    required _UpdateCookie onSetCookies,
  }) async {
    if (files.isEmpty) return const [];
    final headers = profile.playbackHeadersFor(cookie);
    final saveRes = await http.postResponse(
      '${profile.api('share/sharepage/save')}&uc_param_str=',
      headers: headers,
      data: {
        'fid_list': files.map((f) => f.fid).toList(),
        'fid_token_list': files.map((f) => f.shareFidToken).toList(),
        'to_pdir_fid': toPdirFid,
        'pwd_id': pwdId,
        'stoken': stoken,
        'pdir_fid': '0',
        'scene': 'link',
      },
    );
    await onSetCookies(saveRes.headers['set-cookie']);
    final saveJson = HttpClient.decodeLenientJson(saveRes.data ?? '');
    if (saveJson is! Map) return const [];
    final taskId = readNestedString(saveJson, ['data', 'task_id']);
    if (taskId.isEmpty) return const [];

    for (var retry = 0; retry < 10; retry++) {
      if (retry > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }
      final taskJson = await http.getJson(
        '${profile.api('task')}&task_id=${Uri.encodeQueryComponent(taskId)}'
        '&retry_index=$retry',
        headers: headers,
      );
      if (taskJson is! Map || taskJson['data'] is! Map) continue;
      final data = taskJson['data'] as Map;
      final status = toInt(data['status']);
      if (status == 2) {
        final saveAs = data['save_as'];
        if (saveAs is Map && saveAs['save_as_top_fids'] is List) {
          return (saveAs['save_as_top_fids'] as List)
              .map((e) => e.toString().trim())
              .where((e) => e.isNotEmpty)
              .toList();
        }
        return const [];
      }
      if (status == 3) return const [];
    }
    return const [];
  }

  static CloudShareFile? _matchShareFile(
    List<CloudShareFile> files,
    String targetFid,
    String targetFileName,
  ) {
    if (files.isEmpty) return null;
    for (final f in files) {
      if (targetFid.isNotEmpty && f.fid == targetFid) return f;
    }
    for (final f in files) {
      if (matchesFileName(f.fileName, targetFileName)) return f;
    }
    return files.first;
  }

  static bool _isTokenMismatchError(DioException e) {
    final status = e.response?.statusCode ?? 0;
    if (status == 403) return true;
    final raw = (e.response?.data ?? '').toString();
    return raw.contains('41020') || raw.contains('token');
  }

  /// Deletes all files currently stored inside `/CupO-X_Temp` and returns how
  /// many entries were cleaned.
  Future<int> clearTempFolder(String cookie) async {
    final trimmed = cookie.trim();
    if (trimmed.isEmpty) {
      throw profile.buildException(profile.notBound);
    }
    final tempFid = await _findTempDir(trimmed);
    return _cleanupOldTempFiles(tempFid, trimmed, keep: 0);
  }

  Future<String> _findTempDir(String cookie) async {
    final json = await http.getJson(
      '${profile.api('file/sort')}&pdir_fid=0&_page=1&_size=100&_sort=file_type:asc,updated_at:desc',
      headers: profile.playbackHeadersFor(cookie),
    );
    if (json case {'data': {'list': List items}}) {
      for (final item in items) {
        if (item is Map && item['dir'] == true && item['file_name'] == tempFolderName) {
          return (item['fid'] ?? '').toString();
        }
      }
    }
    return '';
  }

  Future<String> _ensureTempDirAndCleanup(String cookie) async {
    var tempFid = await _findTempDir(cookie);
    if (tempFid.isEmpty) {
      final createJson = await http.postJson(
        profile.api('file'),
        headers: profile.playbackHeadersFor(cookie),
        data: {
          'pdir_fid': '0',
          'file_name': tempFolderName,
          'dir_path': '',
          'dir_init_lock': false,
        },
      );
      if (createJson is Map) {
        tempFid = readNestedString(createJson, ['data', 'fid']);
      }
      if (tempFid.isEmpty) {
        throw profile.buildException(profile.createFailed);
      }
      return tempFid;
    }

    // Best-effort cleanup of stale temp files to prevent quota exhaustion.
    try {
      await _cleanupOldTempFiles(tempFid, cookie);
    } catch (_) {
      // Ignore cleanup errors.
    }
    return tempFid;
  }

  Future<int> _cleanupOldTempFiles(
    String tempDirFid,
    String cookie, {
    int keep = _maxTempFiles,
  }) async {
    if (tempDirFid.isEmpty || tempDirFid == '0') return 0;
    final headers = profile.playbackHeadersFor(cookie);
    final listJson = await http.getJson(
      '${profile.api('file/sort')}&pdir_fid=${Uri.encodeQueryComponent(tempDirFid)}'
      '&_page=1&_size=100&_sort=updated_at:desc',
      headers: headers,
    );
    if (listJson is! Map || !isApiOk(listJson) || listJson['data'] is! Map) {
      return 0;
    }
    final list = (listJson['data'] as Map)['list'];
    if (list is! List || list.length <= keep) return 0;

    final toDelete = <String>[];
    for (var i = keep; i < list.length; i++) {
      final item = list[i];
      if (item is Map) {
        final fid = (item['fid'] ?? '').toString().trim();
        final pdir = (item['pdir_fid'] ?? '').toString().trim();
        if (fid.isNotEmpty && fid != tempDirFid && (pdir.isEmpty || pdir == tempDirFid)) {
          toDelete.add(fid);
        }
      }
    }
    if (toDelete.isEmpty) return 0;

    await http.postJson(
      profile.api('file/delete'),
      headers: headers,
      data: {'action_type': 2, 'filelist': toDelete, 'exclude_fids': const <String>[]},
    );
    return toDelete.length;
  }

  Future<String> _findFileInDir(String dirFid, String fileName, String cookie) async {
    if (fileName.trim().isEmpty) return '';
    try {
      final listJson = await http.getJson(
        '${profile.api('file/sort')}&pdir_fid=${Uri.encodeQueryComponent(dirFid)}'
        '&_page=1&_size=50&_sort=updated_at:desc',
        headers: profile.playbackHeadersFor(cookie),
      );
      if (listJson is Map && listJson['data'] is Map) {
        final list = (listJson['data'] as Map)['list'];
        if (list is List) {
          for (final item in list) {
            if (item is Map &&
                item['dir'] != true &&
                matchesFileName((item['file_name'] ?? '').toString(), fileName)) {
              return (item['fid'] ?? '').toString();
            }
          }
        }
      }
    } catch (_) {
      // Ignore lookup errors and proceed to save.
    }
    return '';
  }

  Future<String> _saveShareFileToTemp({
    required String pwdId,
    required String stoken,
    required String fid,
    required String shareFidToken,
    required String toPdirFid,
    required String cookie,
    required _UpdateCookie onSetCookies,
  }) async {
    final headers = profile.playbackHeadersFor(cookie);
    final saveRes = await http.postResponse(
      '${profile.api('share/sharepage/save')}&uc_param_str=',
      headers: headers,
      data: {
        'fid_list': [fid],
        'fid_token_list': [shareFidToken],
        'to_pdir_fid': toPdirFid,
        'pwd_id': pwdId,
        'stoken': stoken,
        'pdir_fid': '0',
        'scene': 'link',
      },
    );
    await onSetCookies(saveRes.headers['set-cookie']);
    final saveJson = HttpClient.decodeLenientJson(saveRes.data ?? '');
    if (saveJson is! Map) {
      throw profile.buildException(profile.badSaveResponse);
    }
    final taskId = readNestedString(saveJson, ['data', 'task_id']);
    if (taskId.isEmpty) {
      final msg = (saveJson['message'] ?? profile.saveFailed).toString();
      throw profile.buildException(msg);
    }

    for (var retry = 0; retry < 15; retry++) {
      if (retry > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      final taskJson = await http.getJson(
        '${profile.api('task')}&task_id=${Uri.encodeQueryComponent(taskId)}'
        '&retry_index=$retry',
        headers: headers,
      );
      if (taskJson is! Map || taskJson['data'] is! Map) continue;
      final data = taskJson['data'] as Map;
      final status = toInt(data['status']);
      if (status == 2) {
        final saveAs = data['save_as'];
        if (saveAs is Map && saveAs['save_as_top_fids'] is List) {
          final fids = saveAs['save_as_top_fids'] as List;
          if (fids.isNotEmpty) {
            return fids.first.toString();
          }
        }
        break;
      }
      if (status == 3) {
        final msg = (data['message'] ?? profile.taskFailed).toString();
        throw profile.buildException(msg);
      }
    }

    throw profile.buildException(profile.taskTimeout);
  }

  // Both video and batch subtitles must carry each endpoint's refreshed
  // session into the next attempt, even on an empty or failed response.
  Stream<(List, Map<String, String>)> _downloadFiles(
    List<String> fids,
    String cookie,
    _UpdateCookie onSetCookies,
  ) async* {
    var activeCookie = cookie;
    for (final endpoint in profile.downloadEndpoints) {
      Response<String> res;
      try {
        res = await http.postResponse(
          endpoint,
          headers: profile.playbackHeadersFor(activeCookie),
          data: {'fids': fids},
        );
      } on DioException catch (e) {
        activeCookie = await onSetCookies(e.response?.headers['set-cookie']);
        continue;
      }
      activeCookie = await onSetCookies(res.headers['set-cookie']);
      try {
        final json = HttpClient.decodeLenientJson(res.data ?? '');
        if (json is Map && json['data'] is List) {
          yield (json['data'] as List, profile.playbackHeadersFor(activeCookie));
        }
      } on FormatException {
        continue;
      }
    }
  }

  Future<PlayableStream?> _fetchDownloadUrl({
    required String savedFid,
    required String title,
    required String cookie,
    required _UpdateCookie onSetCookies,
  }) async {
    await for (final (items, headers) in _downloadFiles([savedFid], cookie, onSetCookies)) {
      if (items.isEmpty || items.first is! Map) continue;
      final url = (items.first['download_url'] ?? '').toString().trim();
      if (url.isNotEmpty) {
        return PlayableStream(url: url, headers: headers, title: title, qualityLabel: '4K 原画');
      }
    }
    return null;
  }

  Future<List<StreamVariant>> _fetchPlayVariants({
    required String savedFid,
    required String cookie,
    required _UpdateCookie onSetCookies,
    bool hasOriginalDirect = false,
    bool? isVip,
  }) async {
    var activeCookie = cookie;

    Future<({List<StreamVariant> variants, bool shouldRetry, bool isTranscodingInit})> requestOnce({
      required String endpoint,
      required String supports,
    }) async {
      try {
        final res = await http.postResponse(
          endpoint,
          headers: profile.playbackHeadersFor(activeCookie),
          data: {
            'fid': savedFid,
            'resolutions': 'normal,low,high,super,2k,4k',
            'supports': supports,
          },
        );
        activeCookie = await onSetCookies(res.headers['set-cookie']);
        final json = HttpClient.decodeLenientJson(res.data ?? '');
        if (json is! Map) {
          return (variants: const <StreamVariant>[], shouldRetry: false, isTranscodingInit: false);
        }
        final code = toInt(json['code']);
        final msg = (json['message'] ?? '').toString().toLowerCase();
        final isTranscodingInit = code == 21002 || msg.contains('transcod') || msg.contains('转码');
        final data = json['data'];
        final videoList = data is Map ? data['video_list'] : null;
        if (videoList is! List || videoList.isEmpty) {
          return (
            variants: const <StreamVariant>[],
            shouldRetry: isTranscodingInit || isApiOk(json),
            isTranscodingInit: isTranscodingInit,
          );
        }

        const order = ['4k', '2k', 'super', 'high', 'normal', 'low'];
        const labels = {
          '4k': '4K 流畅',
          '2k': '2K',
          'super': '超清',
          'high': '高清',
          'normal': '标清',
          'low': '流畅',
        };

        final variants = <StreamVariant>[];
        final seenUrls = <String>{};
        final headers = profile.playbackHeadersFor(activeCookie);

        for (final target in order) {
          for (final entry in videoList) {
            if (entry is! Map) continue;
            final resTag = (entry['resolution'] ?? '').toString().toLowerCase();
            final videoInfo = entry['video_info'];
            final url = videoInfo is Map ? (videoInfo['url'] ?? '').toString().trim() : '';
            if (resTag == target && url.isNotEmpty && seenUrls.add(url)) {
              variants.add(
                StreamVariant(
                  label: labels[target] ?? target.toUpperCase(),
                  url: url,
                  headers: headers,
                  useLocalProxy: true,
                  isTranscoded: true,
                ),
              );
              break;
            }
          }
        }
        return (
          variants: variants,
          shouldRetry: variants.isEmpty && (isTranscodingInit || isApiOk(json)),
          isTranscodingInit: isTranscodingInit,
        );
      } catch (_) {
        return (variants: const <StreamVariant>[], shouldRetry: false, isTranscodingInit: false);
      }
    }

    final playUrl = '${profile.api('file/v2/play')}&uc_param_str=';
    final projectUrl = '${profile.api('file/v2/play/project')}&uc_param_str=';

    // Fast path when lossless original URL is already resolved:
    // - True VIP (`isVip == true`): single shot, 0 retry & 0 sleep on 21002/empty
    //   for instant 4K time-to-first-frame.
    // - Non-VIP / unconfirmed: at most 1 short retry (<= 500ms) on 21002, then
    //   immediately fall back to `v2/play/project` instead of blocking 2-4s.
    if (hasOriginalDirect) {
      final first = await requestOnce(endpoint: playUrl, supports: 'fmp4,m3u8');
      if (first.variants.isNotEmpty || isVip == true) {
        return first.variants;
      }
      if (first.isTranscodingInit) {
        if (transcodeRetryDelay > Duration.zero) {
          final shortDelayMs = min(transcodeRetryDelay.inMilliseconds, 500);
          await Future<void>.delayed(Duration(milliseconds: shortDelayMs));
        }
        final retry = await requestOnce(endpoint: playUrl, supports: 'fmp4,m3u8');
        if (retry.variants.isNotEmpty) return retry.variants;
      }
      final projectRes = await requestOnce(
        endpoint: projectUrl,
        supports: 'fmp4_av,m3u8,dolby_vision',
      );
      return projectRes.variants;
    }

    // Full retry path when no original direct URL is available.
    for (var attempt = 0; attempt < 3; attempt++) {
      if (attempt > 0 && transcodeRetryDelay > Duration.zero) {
        final delayMs = transcodeRetryDelay.inMilliseconds + (attempt - 1) * 200;
        await Future<void>.delayed(Duration(milliseconds: delayMs));
      }
      final res = await requestOnce(endpoint: playUrl, supports: 'fmp4,m3u8');
      if (res.variants.isNotEmpty) return res.variants;
      if (!res.shouldRetry) break;
    }

    // Fallback to TV/projection transcode endpoint if standard `v2/play`
    // returned no playable URLs.
    final projectRes = await requestOnce(
      endpoint: projectUrl,
      supports: 'fmp4_av,m3u8,dolby_vision',
    );
    return projectRes.variants;
  }

  static String readNestedString(Map<dynamic, dynamic> root, List<String> path) {
    dynamic cur = root;
    for (final key in path) {
      if (cur is Map && cur.containsKey(key)) {
        cur = cur[key];
      } else {
        return '';
      }
    }
    return (cur ?? '').toString().trim();
  }

  static int toInt(dynamic value) {
    if (value is num) return value.toInt();
    return int.tryParse((value ?? '').toString()) ?? 0;
  }
}
