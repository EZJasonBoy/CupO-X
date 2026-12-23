import 'dart:math';

import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;

import '../models/playback_models.dart';
import '../player/subtitle_support.dart';
import '../utils/http_client.dart';
import '../utils/title_cleaner.dart';
import 'quark_drive.dart';

class UcDriveException implements Exception {
  const UcDriveException(this.message);
  final String message;

  @override
  String toString() => 'UcDriveException: $message';
}

/// UC Cloud Drive (`drive.uc.cn` / `pc-api.uc.cn`) Cookie verification,
/// recursive share video enumeration, `/CupO-X_Temp` auto-cleanup & save,
/// and 4K lossless direct stream engine.
class UcDriveEngine {
  UcDriveEngine({
    HttpClient? httpClient,
    this.transcodeRetryDelay = const Duration(milliseconds: 600),
  }) : _http = httpClient ?? HttpClient();

  static const String tempFolderName = 'CupO-X_Temp';
  static const int _maxTempFiles = 8;
  static const int _maxDirDepth = 6;
  static const int _maxVisitedDirs = 40;
  static const String _referer = 'https://drive.uc.cn/';
  static const String _pcUserAgent =
      'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
      '(KHTML, like Gecko) uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 '
      'Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch';

  static final RegExp _shareUrlRegex = RegExp(
    r'https?://drive\.uc\.cn/s/([A-Za-z0-9]+)',
    caseSensitive: false,
  );
  static final RegExp _pwdQueryRegex = RegExp(
    r'[?&](?:pwd|passcode)=([A-Za-z0-9]{4,8})',
    caseSensitive: false,
  );

  static const Duration _vipCacheTtl = Duration(minutes: 30);

  final HttpClient _http;
  final Duration transcodeRetryDelay;
  final Map<String, ({bool isVip, DateTime expiresAt})> _vipCache = {};

  static ({String pwdId, String passcode})? parseShareUrl(String url) {
    final match = _shareUrlRegex.firstMatch(url);
    if (match == null) return null;
    final pwdId = match.group(1) ?? '';
    if (pwdId.isEmpty) return null;
    final pwdMatch = _pwdQueryRegex.firstMatch(url);
    final passcode = pwdMatch?.group(1) ?? '';
    return (pwdId: pwdId, passcode: passcode);
  }

  static Map<String, String> playbackHeadersFor(String cookie) => {
        'Cookie': cookie,
        'Referer': _referer,
        'User-Agent': _pcUserAgent,
      };

  // ---------------------------------------------------------------------------
  // 1. Cookie Verification
  // ---------------------------------------------------------------------------

  static bool _isApiOk(Map<dynamic, dynamic> json) {
    final status = _toInt(json['status']);
    final code = _toInt(json['code']);
    return status == 200 || (status == 0 && code == 0);
  }

  /// Pure parser for UC member / account JSON responses so 401/expired
  /// payloads never produce a false-positive account info.
  static CloudAccountInfo? parseVerifyResponse({
    Map<dynamic, dynamic>? infoJson,
    Map<dynamic, dynamic>? memberJson,
  }) {
    var realNick = '';
    if (infoJson != null &&
        (infoJson['success'] == true || _isApiOk(infoJson))) {
      realNick = _readNestedString(infoJson, ['data', 'nickname']);
    }

    if (memberJson == null || !_isApiOk(memberJson) || memberJson['data'] is! Map) {
      return realNick.isNotEmpty ? CloudAccountInfo(nickname: realNick) : null;
    }

    final data = memberJson['data'] as Map;
    final totalBytes = _toInt(data['total_capacity']);
    final usedBytes = _toInt(data['use_capacity']);
    final resolvedVip = QuarkDriveEngine.resolveVipMemberStatus(data);
    if (realNick.isEmpty) {
      realNick = (data['nickname'] ?? '').toString().trim();
    }

    if (totalBytes <= 0 && realNick.isEmpty) return null;

    return CloudAccountInfo(
      nickname: realNick.isNotEmpty ? realNick : 'UC 网盘用户',
      totalBytes: totalBytes,
      usedBytes: usedBytes,
      isVip: resolvedVip ?? false,
      vipResolved: resolvedVip != null,
    );
  }

  Future<CloudAccountInfo?> verifyCookie(String cookie) async {
    final trimmed = cookie.trim();
    if (trimmed.isEmpty) return null;
    try {
      Map<dynamic, dynamic>? infoJson;
      try {
        final rawInfo = await _http.getJson(
          'https://drive.uc.cn/account/info?fr=pc&platform=pc',
          headers: playbackHeadersFor(trimmed),
        );
        if (rawInfo is Map) infoJson = rawInfo;
      } catch (_) {
        // Fallback to member API below.
      }

      Map<dynamic, dynamic>? memberJson;
      try {
        final rawMember = await _http.getJson(
          'https://pc-api.uc.cn/1/clouddrive/member'
          '?pr=UCBrowser&fr=pc&fetch_subscribe=true&__ch=0&fetch_identity=true',
          headers: playbackHeadersFor(trimmed),
        );
        if (rawMember is Map) memberJson = rawMember;
      } catch (_) {
        // Handled by parseVerifyResponse.
      }

      final parsed = parseVerifyResponse(infoJson: infoJson, memberJson: memberJson);
      if (parsed != null && parsed.vipResolved) {
        _vipCache[QuarkDriveEngine.vipCacheKeyFor(trimmed)] = (
          isVip: parsed.isVip,
          expiresAt: DateTime.now().add(_vipCacheTtl),
        );
      }
      return parsed;
    } catch (_) {
      return null;
    }
  }

  /// Resolves and caches (30 min) whether the UC Drive account for [cookie] is
  /// VIP/SVIP. Returns `null` on error/timeout so VIP accounts stay on 4K.
  Future<bool?> _resolveIsVipCached(String cookie) async {
    final trimmed = cookie.trim();
    if (trimmed.isEmpty) return null;
    final key = QuarkDriveEngine.vipCacheKeyFor(trimmed);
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
  // 2. Share Token & Recursive Video Enumeration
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
      'https://pc-api.uc.cn/1/clouddrive/share/sharepage/token?pr=UCBrowser&fr=pc',
      headers: headers,
      data: {
        'pwd_id': pwdId,
        'passcode': passcode,
      },
    );
    if (json is! Map) {
      throw const UcDriveException('获取 UC 分享 stoken 响应格式异常');
    }
    final stoken = _readNestedString(json, ['data', 'stoken']);
    if (stoken.isEmpty) {
      final msg = (json['message'] ?? 'UC 分享链接已失效或提取码错误').toString();
      throw UcDriveException(msg);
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
          'https://pc-api.uc.cn/1/clouddrive/share/sharepage/detail'
          '?pr=UCBrowser&fr=pc&pwd_id=${Uri.encodeQueryComponent(pwdId)}'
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
        } else if (QuarkDriveEngine.isVideoFileName(fileName)) {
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
  // 3. `/CupO-X_Temp` Management, Save & 4K Direct Stream
  // ---------------------------------------------------------------------------

  Future<PlayableStream> resolveDirectStream({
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
      throw const UcDriveException('未绑定 UC 网盘 Cookie');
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
        final status = e.response?.statusCode ?? 0;
        final raw = (e.response?.data ?? '').toString();
        if (status == 403 || raw.contains('41020') || raw.contains('token')) {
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

    // Strictly serialize `file/download` before `v2/play` so rolling
    // `Set-Cookie: __puus` is absorbed and locked onto `direct.headers` before
    // `v2/play` runs (no concurrent __puus overwrite race).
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

    try {
      return QuarkDriveEngine.buildDualChannelStream(
        title: fileName,
        isVip: isVip,
        direct: direct,
        transcodedVariants: transcodedVariants,
        subtitles: resolvedSubtitles,
        emptyErrorMessage: 'UC 网盘未能获取有效直链，请检查 Cookie 是否过期',
      );
    } on QuarkDriveException catch (e) {
      throw UcDriveException(e.message);
    }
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

      const endpoints = [
        'https://pc-api.uc.cn/1/clouddrive/file/download?pr=UCBrowser&fr=pc&uc_param_str=&entry=ft',
        'https://pc-api.uc.cn/1/clouddrive/file/download?pr=UCBrowser&fr=pc&uc_param_str=',
        'https://pc-api.uc.cn/1/clouddrive/file/v2/download?pr=UCBrowser&fr=pc&uc_param_str=',
      ];

      for (final endpoint in endpoints) {
        try {
          final res = await _http.postResponse(
            endpoint,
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
          if (json is! Map || json['data'] is! List) continue;

          final urlByFid = <String, String>{};
          final urlByName = <String, String>{};
          final rawList = json['data'] as List;
          for (var i = 0; i < rawList.length; i++) {
            final item = rawList[i];
            if (item is! Map) continue;
            final dlUrl = (item['download_url'] ?? '').toString().trim();
            if (dlUrl.isEmpty) continue;
            final itemFid = (item['fid'] ?? '').toString().trim();
            final itemName =
                (item['file_name'] ?? '').toString().trim().toLowerCase();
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
          if (tracks.isNotEmpty) return tracks;
        } catch (e) {
          debugPrint('[UcDrive] subtitle download endpoint failed: $e');
        }
      }
      return const [];
    } catch (e) {
      debugPrint('[UcDrive] sibling subtitle resolution failed: $e');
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
        'https://pc-api.uc.cn/1/clouddrive/file/sort'
        '?pr=UCBrowser&fr=pc&pdir_fid=${Uri.encodeQueryComponent(dirFid)}'
        '&_page=1&_size=100&_sort=updated_at:desc',
        headers: playbackHeadersFor(cookie),
      );
      if (listJson is Map && listJson['data'] is Map) {
        final list = (listJson['data'] as Map)['list'];
        if (list is List) {
          for (final item in list) {
            if (item is Map && item['dir'] != true) {
              final name =
                  (item['file_name'] ?? '').toString().trim().toLowerCase();
              final fid = (item['fid'] ?? '').toString().trim();
              if (name.isNotEmpty && fid.isNotEmpty) {
                map.putIfAbsent(name, () => fid);
              }
            }
          }
        }
      }
    } catch (e) {
      debugPrint('[UcDrive] temp dir subtitle lookup failed: $e');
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
      'https://pc-api.uc.cn/1/clouddrive/share/sharepage/save?pr=UCBrowser&fr=pc&uc_param_str=',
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
        'https://pc-api.uc.cn/1/clouddrive/task'
        '?pr=UCBrowser&fr=pc&task_id=${Uri.encodeQueryComponent(taskId)}'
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
      if (QuarkDriveEngine.matchesFileName(f.fileName, targetFileName)) {
        return f;
      }
    }
    return files.first;
  }

  /// Deletes all files inside `/CupO-X_Temp` and returns the deleted count.
  Future<int> clearTempFolder(String cookie) async {
    final trimmed = cookie.trim();
    if (trimmed.isEmpty) {
      throw const UcDriveException('未绑定 UC 网盘 Cookie');
    }
    final headers = playbackHeadersFor(trimmed);
    final sortJson = await _http.getJson(
      'https://pc-api.uc.cn/1/clouddrive/file/sort'
      '?pr=UCBrowser&fr=pc&pdir_fid=0&_page=1&_size=100&_sort=file_type:asc,updated_at:desc',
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
      'https://pc-api.uc.cn/1/clouddrive/file/sort'
      '?pr=UCBrowser&fr=pc&pdir_fid=${Uri.encodeQueryComponent(tempFid)}'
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
      'https://pc-api.uc.cn/1/clouddrive/file/delete?pr=UCBrowser&fr=pc',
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
      'https://pc-api.uc.cn/1/clouddrive/file/sort'
      '?pr=UCBrowser&fr=pc&pdir_fid=0&_page=1&_size=100&_sort=file_type:asc,updated_at:desc',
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
        'https://pc-api.uc.cn/1/clouddrive/file?pr=UCBrowser&fr=pc',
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
        throw const UcDriveException('创建 UC 临时转存目录 /CupO-X_Temp 失败');
      }
      return tempFid;
    }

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
      'https://pc-api.uc.cn/1/clouddrive/file/sort'
      '?pr=UCBrowser&fr=pc&pdir_fid=${Uri.encodeQueryComponent(tempDirFid)}'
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
      'https://pc-api.uc.cn/1/clouddrive/file/delete?pr=UCBrowser&fr=pc',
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
        'https://pc-api.uc.cn/1/clouddrive/file/sort'
        '?pr=UCBrowser&fr=pc&pdir_fid=${Uri.encodeQueryComponent(dirFid)}'
        '&_page=1&_size=50&_sort=updated_at:desc',
        headers: playbackHeadersFor(cookie),
      );
      if (listJson is Map && listJson['data'] is Map) {
        final list = (listJson['data'] as Map)['list'];
        if (list is List) {
          for (final item in list) {
            if (item is Map &&
                item['dir'] != true &&
                QuarkDriveEngine.matchesFileName(
                  (item['file_name'] ?? '').toString(),
                  fileName,
                )) {
              return (item['fid'] ?? '').toString();
            }
          }
        }
      }
    } catch (_) {
      // Proceed to save.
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
      'https://pc-api.uc.cn/1/clouddrive/share/sharepage/save?pr=UCBrowser&fr=pc&uc_param_str=',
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
      throw const UcDriveException('UC 网盘转存响应格式异常');
    }
    final taskId = _readNestedString(saveJson, ['data', 'task_id']);
    if (taskId.isEmpty) {
      final msg = (saveJson['message'] ?? 'UC 网盘转存失败，请检查容量或重新绑定').toString();
      throw UcDriveException(msg);
    }

    for (var retry = 0; retry < 15; retry++) {
      if (retry > 0) {
        await Future<void>.delayed(const Duration(milliseconds: 500));
      }
      final taskJson = await _http.getJson(
        'https://pc-api.uc.cn/1/clouddrive/task'
        '?pr=UCBrowser&fr=pc&task_id=${Uri.encodeQueryComponent(taskId)}'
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
        final msg = (data['message'] ?? 'UC 网盘转存任务失败').toString();
        throw UcDriveException(msg);
      }
    }

    throw const UcDriveException('等待 UC 网盘转存任务超时');
  }

  Future<PlayableStream?> _fetchDownloadUrl({
    required String savedFid,
    required String title,
    required String cookie,
    Future<void> Function(List<String>? setCookies)? onSetCookies,
  }) async {
    const endpoints = [
      'https://pc-api.uc.cn/1/clouddrive/file/download?pr=UCBrowser&fr=pc&uc_param_str=&entry=ft',
      'https://pc-api.uc.cn/1/clouddrive/file/download?pr=UCBrowser&fr=pc&uc_param_str=',
      'https://pc-api.uc.cn/1/clouddrive/file/v2/download?pr=UCBrowser&fr=pc&uc_param_str=',
    ];
    for (final endpoint in endpoints) {
      try {
        final res = await _http.postResponse(
          endpoint,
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
        if (json is! Map) continue;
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
        // Try next download endpoint or fallback to transcoded stream.
      }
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
        'https://pc-api.uc.cn/1/clouddrive/file/v2/play?pr=UCBrowser&fr=pc&uc_param_str=';
    const projectUrl =
        'https://pc-api.uc.cn/1/clouddrive/file/v2/play/project?pr=UCBrowser&fr=pc&uc_param_str=';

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

    final projectRes = await requestOnce(
      endpoint: projectUrl,
      supports: 'fmp4_av,m3u8,dolby_vision',
    );
    return projectRes.variants;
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
