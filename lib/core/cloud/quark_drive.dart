import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;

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

class QuarkQrSession {
  const QuarkQrSession({
    required this.token,
    required this.qrUrl,
  });

  final String token;
  final String qrUrl;
}

enum QuarkQrStatus {
  pending,
  scanned,
  confirmed,
  expired,
  error,
}

class QuarkQrPollResult {
  const QuarkQrPollResult({
    required this.status,
    this.cookie = '',
    this.message = '',
  });

  final QuarkQrStatus status;
  final String cookie;
  final String message;
}

class QuarkDriveException implements Exception {
  const QuarkDriveException(this.message);
  final String message;

  @override
  String toString() => 'QuarkDriveException: $message';
}

/// Official Quark Cloud Drive QR login, Cookie verification, recursive share
/// video enumeration, `/CupO-X_Temp` auto-managed save, and 4K lossless direct
/// stream engine.
class QuarkDriveEngine {
  QuarkDriveEngine({
    HttpClient? httpClient,
    this.transcodeRetryDelay = const Duration(milliseconds: 600),
  }) : _http = httpClient ?? HttpClient();

  static const String tempFolderName = 'CupO-X_Temp';
  static const int _maxTempFiles = 8;
  static const int _maxDirDepth = 6;
  static const int _maxVisitedDirs = 40;
  static const String _referer = 'https://pan.quark.cn/';
  static const String _pcUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 '
      'Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch';

  static final RegExp _shareUrlRegex = RegExp(
    r'https?://pan\.quark\.cn/s/([A-Za-z0-9]+)',
    caseSensitive: false,
  );
  static final RegExp _pwdQueryRegex = RegExp(
    r'[?&](?:pwd|passcode)=([A-Za-z0-9]{4,8})',
    caseSensitive: false,
  );
  static final RegExp _videoExtRegex = RegExp(
    r'\.(mkv|mp4|ts|mov|avi|flv|m4v)$',
    caseSensitive: false,
  );

  static const Duration _vipCacheTtl = Duration(minutes: 30);

  final HttpClient _http;
  final Duration transcodeRetryDelay;
  final Random _random = Random();
  final Map<String, ({bool isVip, DateTime expiresAt})> _vipCache = {};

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
  static bool? resolveVipMemberStatus(
    Map<dynamic, dynamic> data, {
    DateTime? now,
  }) {
    final memberType =
        (data['member_type'] ?? '').toString().trim().toUpperCase();
    final topStatus = (data['vip_status'] ?? data['status'] ?? '')
        .toString()
        .trim()
        .toUpperCase();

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
      final rawVal = _toInt(data[key]);
      if (rawVal <= 0) continue;
      hasExpiryField = true;
      // Normalize 10-digit Unix seconds (< 1e11) to milliseconds.
      final expMs = rawVal < 100000000000 ? rawVal * 1000 : rawVal;
      if (expMs > maxExpiryMs) {
        maxExpiryMs = expMs;
      }
    }

    // Empty/anomalous payload with no identity fields at all -> unknown (`null`).
    if (memberType.isEmpty &&
        !hasExpiryField &&
        normalizedMap.isEmpty &&
        topStatus.isEmpty) {
      return null;
    }

    if (memberType == 'NORMAL' ||
        memberType == 'FREE' ||
        memberType == 'NONE' ||
        memberType.startsWith('EXPIRED') ||
        memberType.contains('UNPAID')) {
      return false;
    }

    final isRecognizedVipType =
        memberType.contains('VIP') || memberType.contains('SVIP');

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
        final allExpired = vipEntries.every(
          (e) => e.value == 'EXPIRED' || e.value == 'INVALID',
        );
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
      final origLabel =
          direct.qualityLabel.isNotEmpty ? direct.qualityLabel : '4K 原画';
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

    throw QuarkDriveException(emptyErrorMessage);
  }

  static ({String pwdId, String passcode})? parseShareUrl(String url) {
    final match = _shareUrlRegex.firstMatch(url);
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

  static bool _isApiOk(Map<dynamic, dynamic> json) {
    final status = _toInt(json['status']);
    final code = _toInt(json['code']);
    return status == 200 || (status == 0 && code == 0);
  }

  static Map<String, String> playbackHeadersFor(String cookie) => {
        'Cookie': cookie,
        'Referer': _referer,
        'User-Agent': _pcUserAgent,
      };

  // ---------------------------------------------------------------------------
  // 1. Official QR Login & Cookie Verification
  // ---------------------------------------------------------------------------

  Future<QuarkQrSession> createQrLoginSession() async {
    final requestId = _genRequestId();
    final url =
        'https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin'
        '?client_id=532&v=1.2&request_id=$requestId';
    final json = await _http.getJson(
      url,
      headers: const {'Referer': 'https://pan.quark.cn/'},
    );
    if (json is! Map) {
      throw const QuarkDriveException('夸克登录二维码接口返回格式异常');
    }
    final status = _toInt(json['status']);
    final token = _readNestedString(json, ['data', 'members', 'token']);
    if (status != 2000000 || token.isEmpty) {
      final msg = (json['message'] ?? '获取夸克登录二维码失败').toString();
      throw QuarkDriveException(msg);
    }

    final qrUrl =
        'https://su.quark.cn/4_eMHBJ?token=${Uri.encodeQueryComponent(token)}'
        '&client_id=532&ssb=weblogin&uc_param_str='
        '&uc_biz_str=S%3Acustom%7COPT%3ASAREA%400%7COPT%3AIMMERSIVE%401'
        '%7COPT%3ABACK_BTN_STYLE%400';
    return QuarkQrSession(token: token, qrUrl: qrUrl);
  }

  Future<QuarkQrPollResult> pollQrLogin(String token) async {
    final requestId = _genRequestId();
    final url =
        'https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken'
        '?client_id=532&v=1.2&token=${Uri.encodeQueryComponent(token)}'
        '&request_id=$requestId';
    try {
      final json = await _http.getJson(
        url,
        headers: const {'Referer': 'https://pan.quark.cn/'},
      );
      if (json is! Map) {
        return const QuarkQrPollResult(
          status: QuarkQrStatus.error,
          message: '二维码状态响应格式异常',
        );
      }

      final status = _toInt(json['status']);
      if (status == 50004001) {
        return const QuarkQrPollResult(
          status: QuarkQrStatus.pending,
          message: '请使用夸克 App 扫描二维码',
        );
      }
      if (status == 50004003) {
        return const QuarkQrPollResult(
          status: QuarkQrStatus.scanned,
          message: '已扫码，请在手机端确认登录',
        );
      }
      if (status == 50004002) {
        return const QuarkQrPollResult(
          status: QuarkQrStatus.expired,
          message: '二维码已过期，请刷新重试',
        );
      }
      if (status == 2000000) {
        final st =
            _readNestedString(json, ['data', 'members', 'service_ticket']);
        if (st.isEmpty) {
          return const QuarkQrPollResult(
            status: QuarkQrStatus.error,
            message: '登录成功但未返回 service_ticket',
          );
        }
        final cookie = await _exchangeServiceTicketForCookie(st);
        if (cookie.isEmpty) {
          return const QuarkQrPollResult(
            status: QuarkQrStatus.error,
            message: '换取夸克登录 Cookie 失败',
          );
        }
        return QuarkQrPollResult(
          status: QuarkQrStatus.confirmed,
          cookie: cookie,
          message: '夸克网盘扫码登录成功',
        );
      }

      return QuarkQrPollResult(
        status: QuarkQrStatus.error,
        message: (json['message'] ?? '扫码状态未知 ($status)').toString(),
      );
    } catch (e) {
      return QuarkQrPollResult(
        status: QuarkQrStatus.error,
        message: '轮询夸克登录状态失败: $e',
      );
    }
  }

  Future<String> _exchangeServiceTicketForCookie(String serviceTicket) async {
    final accountRes = await _http.getResponse(
      'https://pan.quark.cn/account/info'
      '?st=${Uri.encodeQueryComponent(serviceTicket)}&lw=scan',
      headers: const {
        'Referer': _referer,
        'User-Agent': _pcUserAgent,
      },
    );
    var cookie = HttpClient.mergeSetCookieHeaders(
      accountRes.headers['set-cookie'],
    );

    // Fetch drive-pc config once to capture `__puus` session cookie if issued.
    if (cookie.isNotEmpty) {
      try {
        final configRes = await _http.getResponse(
          'https://drive-pc.quark.cn/1/clouddrive/config?pr=ucpro&fr=pc&uc_param_str=',
          headers: playbackHeadersFor(cookie),
        );
        cookie = HttpClient.mergeSetCookieHeaders(
          configRes.headers['set-cookie'],
          existingCookie: cookie,
        );
      } catch (_) {
        // Keep cookies gathered from pan.quark.cn/account/info.
      }
    }
    return cookie;
  }

  Future<CloudAccountInfo?> verifyCookie(String cookie) async {
    final trimmed = cookie.trim();
    if (trimmed.isEmpty) return null;
    try {
      final infoJson = await _http.getJson(
        'https://pan.quark.cn/account/info?fr=pc&platform=pc',
        headers: playbackHeadersFor(trimmed),
      );
      if (infoJson is! Map) return null;
      final success = infoJson['success'] == true ||
          _toInt(infoJson['status']) == 200 ||
          infoJson['data'] is Map;
      if (!success) return null;
      final nickname = _readNestedString(infoJson, ['data', 'nickname']);
      if (nickname.isEmpty) return null;

      var totalBytes = 0;
      var usedBytes = 0;
      var isVip = false;
      var vipResolved = false;
      try {
        final memberJson = await _http.getJson(
          'https://drive-pc.quark.cn/1/clouddrive/member'
          '?pr=ucpro&fr=pc&fetch_subscribe=true&__ch=0&fetch_identity=true',
          headers: playbackHeadersFor(trimmed),
        );
        if (memberJson is Map &&
            _isApiOk(memberJson) &&
            memberJson['data'] is Map) {
          final data = memberJson['data'] as Map;
          totalBytes = _toInt(data['total_capacity']);
          usedBytes = _toInt(data['use_capacity']);
          final resolvedVip = resolveVipMemberStatus(data);
          if (resolvedVip != null) {
            isVip = resolvedVip;
            vipResolved = true;
          }
        }
      } catch (_) {
        // Quota fetch is best-effort.
      }

      if (vipResolved) {
        _vipCache[vipCacheKeyFor(trimmed)] = (
          isVip: isVip,
          expiresAt: DateTime.now().add(_vipCacheTtl),
        );
      }

      return CloudAccountInfo(
        nickname: nickname,
        totalBytes: totalBytes,
        usedBytes: usedBytes,
        isVip: isVip,
        vipResolved: vipResolved,
      );
    } catch (_) {
      return null;
    }
  }

  /// Resolves and caches (30 min) whether the Quark account for [cookie] is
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
      final info = await verifyCookie(trimmed).timeout(
        const Duration(seconds: 4),
        onTimeout: () => null,
      );
      if (info != null && info.vipResolved) {
        return info.isVip;
      }
    } catch (_) {}
    return null;
  }

  // ---------------------------------------------------------------------------
  // 2. Share Link Token & Recursive Video Listing
  // ---------------------------------------------------------------------------

  Future<String> getShareStoken(
    String pwdId, {
    String passcode = '',
    String cookie = '',
  }) async {
    final headers = <String, String>{
      'Referer': _referer,
      'User-Agent': _pcUserAgent,
      if (cookie.trim().isNotEmpty) 'Cookie': cookie.trim(),
    };
    final json = await _http.postJson(
      'https://drive-pc.quark.cn/1/clouddrive/share/sharepage/token?pr=ucpro&fr=pc',
      headers: headers,
      data: {
        'pwd_id': pwdId,
        'passcode': passcode,
      },
    );
    if (json is! Map) {
      throw const QuarkDriveException('获取夸克分享 stoken 响应格式异常');
    }
    final stoken = _readNestedString(json, ['data', 'stoken']);
    if (stoken.isEmpty) {
      final msg = (json['message'] ?? '分享链接已失效或提取码错误').toString();
      throw QuarkDriveException(msg);
    }
    return stoken;
  }

  final Map<String, List<CloudShareFile>> _recentShareSubtitles = {};

  Future<({List<CloudShareFile> videos, List<CloudShareFile> subtitles})>
      listShareMedia(
    String pwdId,
    String stoken, {
    String cookie = '',
  }) async {
    final key = '$pwdId\n$stoken';
    _recentShareSubtitles.remove(key);
    final videos = await listShareVideos(pwdId, stoken, cookie: cookie);
    final subtitles =
        _recentShareSubtitles.remove(key) ?? const <CloudShareFile>[];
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
    videos.sort(
      (a, b) => TitleCleaner.naturalEpisodeCompare(a.fileName, b.fileName),
    );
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
    final headers = <String, String>{
      'Referer': _referer,
      'User-Agent': _pcUserAgent,
      if (cookie.trim().isNotEmpty) 'Cookie': cookie.trim(),
    };

    var page = 1;
    const pageSize = 100;
    while (page <= 10) {
      final url =
          'https://drive-pc.quark.cn/1/clouddrive/share/sharepage/detail'
          '?pr=ucpro&fr=pc&pwd_id=${Uri.encodeQueryComponent(pwdId)}'
          '&stoken=${Uri.encodeQueryComponent(stoken)}'
          '&pdir_fid=${Uri.encodeQueryComponent(pdirFid)}'
          '&force=0&_page=$page&_size=$pageSize&_fetch_banner=0'
          '&_fetch_share=0&_fetch_total=1&_sort=file_type:asc,updated_at:desc';
      final json = await _http.getJson(url, headers: headers);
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
        final size = _toInt(item['size']);
        final isDir = item['dir'] == true || _toInt(item['file_type']) == 0;
        if (fid.isEmpty) continue;

        if (isDir) {
          final nextPath = dirPath.isEmpty ? fileName : '$dirPath/$fileName';
          subDirs.add((fid: fid, path: nextPath));
        } else if (isVideoFileName(fileName)) {
          out.add(
            CloudShareFile(
              fid: fid,
              fileName: fileName,
              shareFidToken: token,
              size: size,
              parentDir: dirPath,
            ),
          );
        } else if (SubtitleSupport.isSubtitleFileName(fileName)) {
          subtitlesOut.add(
            CloudShareFile(
              fid: fid,
              fileName: fileName,
              shareFidToken: token,
              size: size,
              parentDir: dirPath,
            ),
          );
        }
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

      final total = _toInt(
        (json['metadata'] is Map) ? (json['metadata'] as Map)['_total'] : 0,
      );
      if (list.length < pageSize || (total > 0 && page * pageSize >= total)) {
        break;
      }
      page++;
    }
  }

  // ---------------------------------------------------------------------------
  // 3. `/CupO-X_Temp` Management, Save Task & 4K Direct Stream Resolution
  // ---------------------------------------------------------------------------

  Future<PlayableStream> resolveDirectStream({
    required String pwdId,
    required String passcode,
    required String fid,
    required String shareFidToken,
    required String fileName,
    required String cookie,
    String stoken = '',
    Future<void> Function(String updatedCookie)? onCookieUpdated,
  }) =>
      _resolveDirectStreamInternal(
        pwdId: pwdId,
        passcode: passcode,
        fid: fid,
        shareFidToken: shareFidToken,
        fileName: fileName,
        cookie: cookie,
        stoken: stoken,
        siblingSubtitles: const [],
        onCookieUpdated: onCookieUpdated,
      );

  Future<PlayableStream> resolveDirectStreamWithSubtitles({
    required String pwdId,
    required String passcode,
    required String fid,
    required String shareFidToken,
    required String fileName,
    required String cookie,
    String stoken = '',
    List<CloudShareFile> siblingSubtitles = const [],
    Future<void> Function(String updatedCookie)? onCookieUpdated,
  }) {
    if (siblingSubtitles.isEmpty) {
      return resolveDirectStream(
        pwdId: pwdId,
        passcode: passcode,
        fid: fid,
        shareFidToken: shareFidToken,
        fileName: fileName,
        cookie: cookie,
        stoken: stoken,
        onCookieUpdated: onCookieUpdated,
      );
    }
    return _resolveDirectStreamInternal(
      pwdId: pwdId,
      passcode: passcode,
      fid: fid,
      shareFidToken: shareFidToken,
      fileName: fileName,
      cookie: cookie,
      stoken: stoken,
      siblingSubtitles: siblingSubtitles,
      onCookieUpdated: onCookieUpdated,
    );
  }

  Future<PlayableStream> _resolveDirectStreamInternal({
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
      throw const QuarkDriveException('未绑定夸克网盘 Cookie');
    }

    Future<void> absorbSetCookies(List<String>? setCookies) async {
      if (setCookies == null || setCookies.isEmpty) return;
      final merged = HttpClient.mergeSetCookieHeaders(
        setCookies,
        existingCookie: activeCookie,
      );
      if (merged.isNotEmpty && merged != activeCookie) {
        activeCookie = merged;
        if (onCookieUpdated != null) {
          await onCookieUpdated(activeCookie);
        }
      }
    }

    var effectiveStoken = stoken.trim();
    var effectiveFid = fid.trim();
    var effectiveFidToken = shareFidToken.trim();

    if (effectiveStoken.isEmpty || effectiveFidToken.isEmpty) {
      effectiveStoken = await getShareStoken(
        pwdId,
        passcode: passcode,
        cookie: activeCookie,
      );
      final refreshedFiles = await listShareVideos(
        pwdId,
        effectiveStoken,
        cookie: activeCookie,
      );
      final matched = _matchShareFile(refreshedFiles, effectiveFid, fileName);
      if (matched != null) {
        effectiveFid = matched.fid;
        effectiveFidToken = matched.shareFidToken;
      }
    }

    final tempDirFid = await _ensureTempDirAndCleanup(activeCookie);

    // Reuse an already saved copy in `/CupO-X_Temp` when present.
    var savedFid = await _findFileInDir(tempDirFid, fileName, activeCookie);
    if (savedFid.isEmpty) {
      try {
        savedFid = await _saveShareFileToTemp(
          pwdId: pwdId,
          stoken: effectiveStoken,
          fid: effectiveFid,
          shareFidToken: effectiveFidToken,
          toPdirFid: tempDirFid,
          cookie: activeCookie,
          onSetCookies: absorbSetCookies,
        );
      } on DioException catch (e) {
        // HTTP 403 / code 41020 occurs when `share_fid_token` does not match
        // `stoken` (e.g. stale DetailPage token). Refresh stoken + share_fid_token
        // together and retry save once transparently.
        if (_isTokenMismatchError(e)) {
          effectiveStoken = await getShareStoken(
            pwdId,
            passcode: passcode,
            cookie: activeCookie,
          );
          final refreshedFiles = await listShareVideos(
            pwdId,
            effectiveStoken,
            cookie: activeCookie,
          );
          final matched =
              _matchShareFile(refreshedFiles, effectiveFid, fileName);
          if (matched != null) {
            effectiveFid = matched.fid;
            effectiveFidToken = matched.shareFidToken;
          }
          savedFid = await _saveShareFileToTemp(
            pwdId: pwdId,
            stoken: effectiveStoken,
            fid: effectiveFid,
            shareFidToken: effectiveFidToken,
            toPdirFid: tempDirFid,
            cookie: activeCookie,
            onSetCookies: absorbSetCookies,
          );
        } else {
          rethrow;
        }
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
      emptyErrorMessage: '夸克网盘未能获取有效直链，请检查登录状态或文件权限',
    );
  }

  Future<List<SubtitleTrack>> _resolveSiblingSubtitles({
    required String pwdId,
    required String stoken,
    required String tempDirFid,
    required List<CloudShareFile> siblingSubtitles,
    required String cookie,
    required Future<void> Function(List<String>? setCookies) onSetCookies,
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
        } else if (sub.fid.trim().isNotEmpty &&
            sub.shareFidToken.trim().isNotEmpty) {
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
          onSetCookies: (setCookies) async {
            await onSetCookies(setCookies);
            final merged = HttpClient.mergeSetCookieHeaders(
              setCookies,
              existingCookie: activeCookie,
            );
            if (merged.isNotEmpty) activeCookie = merged;
          },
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

      final res = await _http.postResponse(
        'https://drive-pc.quark.cn/1/clouddrive/file/download?pr=ucpro&fr=pc&uc_param_str=',
        headers: playbackHeadersFor(activeCookie),
        data: {
          'fids': orderedSubs.map((e) => e.savedFid).toList(),
        },
      );
      await onSetCookies(res.headers['set-cookie']);
      final mergedCookie = HttpClient.mergeSetCookieHeaders(
        res.headers['set-cookie'],
        existingCookie: activeCookie,
      );
      final json = HttpClient.decodeLenientJson(res.data ?? '');
      if (json is! Map || json['data'] is! List) return const [];

      final urlByFid = <String, String>{};
      final urlByName = <String, String>{};
      final rawList = json['data'] as List;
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

      final headers = playbackHeadersFor(
        mergedCookie.isNotEmpty ? mergedCookie : activeCookie,
      );
      final tracks = <SubtitleTrack>[];
      for (final entry in orderedSubs) {
        final dlUrl = urlByFid[entry.savedFid] ??
            urlByName[entry.sub.fileName.trim().toLowerCase()];
        if (dlUrl == null || dlUrl.isEmpty) continue;
        tracks.add(
          SubtitleTrack(
            title: entry.sub.fileName,
            url: dlUrl,
            language: SubtitleSupport.inferLanguageFromFileName(
              entry.sub.fileName,
            ),
            headers: headers,
          ),
        );
      }
      return tracks;
    } catch (e) {
      debugPrint('[QuarkDrive] sibling subtitle resolution failed: $e');
      return const [];
    }
  }

  Future<Map<String, String>> _listTempDirFileMap(
    String dirFid,
    String cookie,
  ) async {
    final map = <String, String>{};
    try {
      final listJson = await _http.getJson(
        'https://drive-pc.quark.cn/1/clouddrive/file/sort'
        '?pr=ucpro&fr=pc&pdir_fid=${Uri.encodeQueryComponent(dirFid)}'
        '&_page=1&_size=100&_sort=updated_at:desc',
        headers: playbackHeadersFor(cookie),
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
      debugPrint('[QuarkDrive] temp dir subtitle lookup failed: $e');
    }
    return map;
  }

  Future<List<String>> _saveShareFilesBatchToTemp({
    required String pwdId,
    required String stoken,
    required List<CloudShareFile> files,
    required String toPdirFid,
    required String cookie,
    Future<void> Function(List<String>? setCookies)? onSetCookies,
  }) async {
    if (files.isEmpty) return const [];
    final headers = playbackHeadersFor(cookie);
    final saveRes = await _http.postResponse(
      'https://drive-pc.quark.cn/1/clouddrive/share/sharepage/save?pr=ucpro&fr=pc&uc_param_str=',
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
    if (onSetCookies != null) {
      await onSetCookies(saveRes.headers['set-cookie']);
    }
    final saveJson = HttpClient.decodeLenientJson(saveRes.data ?? '');
    if (saveJson is! Map) return const [];
    final taskId = _readNestedString(saveJson, ['data', 'task_id']);
    if (taskId.isEmpty) return const [];

    for (var retry = 0; retry < 10; retry++) {
      if (retry > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 350));
      }
      final taskJson = await _http.getJson(
        'https://drive-pc.quark.cn/1/clouddrive/task'
        '?pr=ucpro&fr=pc&task_id=${Uri.encodeQueryComponent(taskId)}'
        '&retry_index=$retry',
        headers: headers,
      );
      if (taskJson is! Map || taskJson['data'] is! Map) continue;
      final data = taskJson['data'] as Map;
      final status = _toInt(data['status']);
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
      throw const QuarkDriveException('未绑定夸克网盘 Cookie');
    }
    final headers = playbackHeadersFor(trimmed);
    final sortJson = await _http.getJson(
      'https://drive-pc.quark.cn/1/clouddrive/file/sort'
      '?pr=ucpro&fr=pc&pdir_fid=0&_page=1&_size=100&_sort=file_type:asc,updated_at:desc',
      headers: headers,
    );
    var tempFid = '';
    if (sortJson is Map && sortJson['data'] is Map) {
      final list = (sortJson['data'] as Map)['list'];
      if (list is List) {
        for (final item in list) {
          if (item is Map &&
              item['dir'] == true &&
              (item['file_name'] ?? '').toString() == tempFolderName) {
            tempFid = (item['fid'] ?? '').toString();
            break;
          }
        }
      }
    }
    if (tempFid.isEmpty || tempFid == '0') return 0;

    final listJson = await _http.getJson(
      'https://drive-pc.quark.cn/1/clouddrive/file/sort'
      '?pr=ucpro&fr=pc&pdir_fid=${Uri.encodeQueryComponent(tempFid)}'
      '&_page=1&_size=100&_sort=updated_at:desc',
      headers: headers,
    );
    if (listJson is! Map || !_isApiOk(listJson) || listJson['data'] is! Map) {
      return 0;
    }
    final list = (listJson['data'] as Map)['list'];
    if (list is! List || list.isEmpty) return 0;

    final fids = <String>[];
    for (final item in list) {
      if (item is Map) {
        final fid = (item['fid'] ?? '').toString().trim();
        final pdir = (item['pdir_fid'] ?? '').toString().trim();
        if (fid.isNotEmpty &&
            fid != tempFid &&
            (pdir.isEmpty || pdir == tempFid)) {
          fids.add(fid);
        }
      }
    }
    if (fids.isEmpty) return 0;

    await _http.postJson(
      'https://drive-pc.quark.cn/1/clouddrive/file/delete?pr=ucpro&fr=pc',
      headers: headers,
      data: {
        'action_type': 2,
        'filelist': fids,
        'exclude_fids': const <String>[],
      },
    );
    return fids.length;
  }

  Future<String> _ensureTempDirAndCleanup(String cookie) async {
    final headers = playbackHeadersFor(cookie);
    final sortJson = await _http.getJson(
      'https://drive-pc.quark.cn/1/clouddrive/file/sort'
      '?pr=ucpro&fr=pc&pdir_fid=0&_page=1&_size=100&_sort=file_type:asc,updated_at:desc',
      headers: headers,
    );

    var tempFid = '';
    if (sortJson is Map && sortJson['data'] is Map) {
      final list = (sortJson['data'] as Map)['list'];
      if (list is List) {
        for (final item in list) {
          if (item is Map &&
              item['dir'] == true &&
              (item['file_name'] ?? '').toString() == tempFolderName) {
            tempFid = (item['fid'] ?? '').toString();
            break;
          }
        }
      }
    }

    if (tempFid.isEmpty) {
      final createJson = await _http.postJson(
        'https://drive-pc.quark.cn/1/clouddrive/file?pr=ucpro&fr=pc',
        headers: headers,
        data: {
          'pdir_fid': '0',
          'file_name': tempFolderName,
          'dir_path': '',
          'dir_init_lock': false,
        },
      );
      if (createJson is Map) {
        tempFid = _readNestedString(createJson, ['data', 'fid']);
      }
      if (tempFid.isEmpty) {
        throw const QuarkDriveException('创建夸克临时转存目录 /CupO-X_Temp 失败');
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

  Future<void> _cleanupOldTempFiles(String tempDirFid, String cookie) async {
    if (tempDirFid.isEmpty || tempDirFid == '0') return;
    final headers = playbackHeadersFor(cookie);
    final listJson = await _http.getJson(
      'https://drive-pc.quark.cn/1/clouddrive/file/sort'
      '?pr=ucpro&fr=pc&pdir_fid=${Uri.encodeQueryComponent(tempDirFid)}'
      '&_page=1&_size=100&_sort=updated_at:desc',
      headers: headers,
    );
    if (listJson is! Map || !_isApiOk(listJson) || listJson['data'] is! Map) {
      return;
    }
    final list = (listJson['data'] as Map)['list'];
    if (list is! List || list.length <= _maxTempFiles) return;

    final toDelete = <String>[];
    for (var i = _maxTempFiles; i < list.length; i++) {
      final item = list[i];
      if (item is Map) {
        final fid = (item['fid'] ?? '').toString().trim();
        final pdir = (item['pdir_fid'] ?? '').toString().trim();
        if (fid.isNotEmpty &&
            fid != tempDirFid &&
            (pdir.isEmpty || pdir == tempDirFid)) {
          toDelete.add(fid);
        }
      }
    }
    if (toDelete.isEmpty) return;

    await _http.postJson(
      'https://drive-pc.quark.cn/1/clouddrive/file/delete?pr=ucpro&fr=pc',
      headers: headers,
      data: {
        'action_type': 2,
        'filelist': toDelete,
        'exclude_fids': const <String>[],
      },
    );
  }

  Future<String> _findFileInDir(
    String dirFid,
    String fileName,
    String cookie,
  ) async {
    if (fileName.trim().isEmpty) return '';
    try {
      final listJson = await _http.getJson(
        'https://drive-pc.quark.cn/1/clouddrive/file/sort'
        '?pr=ucpro&fr=pc&pdir_fid=${Uri.encodeQueryComponent(dirFid)}'
        '&_page=1&_size=50&_sort=updated_at:desc',
        headers: playbackHeadersFor(cookie),
      );
      if (listJson is Map && listJson['data'] is Map) {
        final list = (listJson['data'] as Map)['list'];
        if (list is List) {
          for (final item in list) {
            if (item is Map &&
                item['dir'] != true &&
                matchesFileName(
                  (item['file_name'] ?? '').toString(),
                  fileName,
                )) {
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
    Future<void> Function(List<String>? setCookies)? onSetCookies,
  }) async {
    final headers = playbackHeadersFor(cookie);
    final saveRes = await _http.postResponse(
      'https://drive-pc.quark.cn/1/clouddrive/share/sharepage/save?pr=ucpro&fr=pc&uc_param_str=',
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
    if (onSetCookies != null) {
      await onSetCookies(saveRes.headers['set-cookie']);
    }
    final saveJson = HttpClient.decodeLenientJson(saveRes.data ?? '');
    if (saveJson is! Map) {
      throw const QuarkDriveException('夸克转存响应格式异常');
    }
    final taskId = _readNestedString(saveJson, ['data', 'task_id']);
    if (taskId.isEmpty) {
      final msg = (saveJson['message'] ?? '夸克转存失败，请检查网盘容量或重新登录').toString();
      throw QuarkDriveException(msg);
    }

    for (var retry = 0; retry < 15; retry++) {
      if (retry > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      final taskJson = await _http.getJson(
        'https://drive-pc.quark.cn/1/clouddrive/task'
        '?pr=ucpro&fr=pc&task_id=${Uri.encodeQueryComponent(taskId)}'
        '&retry_index=$retry',
        headers: headers,
      );
      if (taskJson is! Map || taskJson['data'] is! Map) continue;
      final data = taskJson['data'] as Map;
      final status = _toInt(data['status']);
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
        final msg = (data['message'] ?? '夸克转存任务失败').toString();
        throw QuarkDriveException(msg);
      }
    }

    throw const QuarkDriveException('等待夸克转存任务超时');
  }

  Future<PlayableStream?> _fetchDownloadUrl({
    required String savedFid,
    required String title,
    required String cookie,
    Future<void> Function(List<String>? setCookies)? onSetCookies,
  }) async {
    try {
      final res = await _http.postResponse(
        'https://drive-pc.quark.cn/1/clouddrive/file/download?pr=ucpro&fr=pc&uc_param_str=',
        headers: playbackHeadersFor(cookie),
        data: {
          'fids': [savedFid],
        },
      );
      if (onSetCookies != null) {
        await onSetCookies(res.headers['set-cookie']);
      }
      final mergedCookie = HttpClient.mergeSetCookieHeaders(
        res.headers['set-cookie'],
        existingCookie: cookie,
      );
      final json = HttpClient.decodeLenientJson(res.data ?? '');
      if (json is! Map) return null;
      final data = json['data'];
      if (data is List && data.isNotEmpty && data.first is Map) {
        final item = data.first as Map;
        final downloadUrl = (item['download_url'] ?? '').toString().trim();
        if (downloadUrl.isNotEmpty) {
          return PlayableStream(
            url: downloadUrl,
            headers: playbackHeadersFor(mergedCookie),
            title: title,
            qualityLabel: '4K 原画',
          );
        }
      }
    } catch (_) {
      // Fallback to transcoded stream.
    }
    return null;
  }

  Future<List<StreamVariant>> _fetchPlayVariants({
    required String savedFid,
    required String cookie,
    Future<void> Function(List<String>? setCookies)? onSetCookies,
    bool hasOriginalDirect = false,
    bool? isVip,
  }) async {
    var activeCookie = cookie;

    Future<({List<StreamVariant> variants, bool shouldRetry, bool isTranscodingInit})>
        requestOnce({
      required String endpoint,
      required String supports,
    }) async {
      try {
        final res = await _http.postResponse(
          endpoint,
          headers: playbackHeadersFor(activeCookie),
          data: {
            'fid': savedFid,
            'resolutions': 'normal,low,high,super,2k,4k',
            'supports': supports,
          },
        );
        if (onSetCookies != null) {
          await onSetCookies(res.headers['set-cookie']);
        }
        final mergedCookie = HttpClient.mergeSetCookieHeaders(
          res.headers['set-cookie'],
          existingCookie: activeCookie,
        );
        if (mergedCookie.isNotEmpty) {
          activeCookie = mergedCookie;
        }
        final json = HttpClient.decodeLenientJson(res.data ?? '');
        if (json is! Map) {
          return (
            variants: const <StreamVariant>[],
            shouldRetry: false,
            isTranscodingInit: false,
          );
        }
        final code = _toInt(json['code']);
        final msg = (json['message'] ?? '').toString().toLowerCase();
        final isTranscodingInit =
            code == 21002 || msg.contains('transcod') || msg.contains('转码');
        final data = json['data'];
        final videoList = data is Map ? data['video_list'] : null;
        if (videoList is! List || videoList.isEmpty) {
          return (
            variants: const <StreamVariant>[],
            shouldRetry: isTranscodingInit || _isApiOk(json),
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
        final headers = playbackHeadersFor(activeCookie);

        for (final target in order) {
          for (final entry in videoList) {
            if (entry is! Map) continue;
            final resTag = (entry['resolution'] ?? '').toString().toLowerCase();
            final videoInfo = entry['video_info'];
            final url = videoInfo is Map
                ? (videoInfo['url'] ?? '').toString().trim()
                : '';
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
          shouldRetry: variants.isEmpty && (isTranscodingInit || _isApiOk(json)),
          isTranscodingInit: isTranscodingInit,
        );
      } catch (_) {
        return (
          variants: const <StreamVariant>[],
          shouldRetry: false,
          isTranscodingInit: false,
        );
      }
    }

    const playUrl =
        'https://drive-pc.quark.cn/1/clouddrive/file/v2/play?pr=ucpro&fr=pc&uc_param_str=';
    const projectUrl =
        'https://drive-pc.quark.cn/1/clouddrive/file/v2/play/project?pr=ucpro&fr=pc&uc_param_str=';

    // Fast path when lossless original URL is already resolved:
    // - True VIP (`isVip == true`): single shot, 0 retry & 0 sleep on 21002/empty
    //   for instant 4K time-to-first-frame.
    // - Non-VIP / unconfirmed: at most 1 short retry (<= 500ms) on 21002, then
    //   immediately fall back to `v2/play/project` instead of blocking 2-4s.
    if (hasOriginalDirect) {
      final first = await requestOnce(
        endpoint: playUrl,
        supports: 'fmp4,m3u8',
      );
      if (first.variants.isNotEmpty || isVip == true) {
        return first.variants;
      }
      if (first.isTranscodingInit) {
        if (transcodeRetryDelay > Duration.zero) {
          final shortDelayMs = min(transcodeRetryDelay.inMilliseconds, 500);
          await Future<void>.delayed(Duration(milliseconds: shortDelayMs));
        }
        final retry = await requestOnce(
          endpoint: playUrl,
          supports: 'fmp4,m3u8',
        );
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
      final res = await requestOnce(
        endpoint: playUrl,
        supports: 'fmp4,m3u8',
      );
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

  String _genRequestId() {
    String hex(int len) => List.generate(
          len,
          (_) => _random.nextInt(16).toRadixString(16),
        ).join();
    return '${hex(8)}-${hex(4)}-${hex(4)}-${hex(4)}-${hex(12)}';
  }

  static String _readNestedString(Map<dynamic, dynamic> root, List<String> path) {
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

  static int _toInt(dynamic value) {
    if (value is num) return value.toInt();
    return int.tryParse((value ?? '').toString()) ?? 0;
  }
}
