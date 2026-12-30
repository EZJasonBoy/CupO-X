import 'package:dio/dio.dart';

import '../models/playback_models.dart';
import '../models/vod_item.dart';
import '../player/subtitle_support.dart';
import '../storage/storage_service.dart';
import '../utils/doh_resolver.dart';
import '../utils/http_client.dart';
import '../utils/season_matcher.dart';
import '../utils/title_cleaner.dart';
import 'baidu_drive.dart';
import 'cloud115_drive.dart';
import 'local_stream_proxy.dart';
import 'quark_drive.dart';
import 'uc_drive.dart';

enum PanProvider {
  quark,
  uc,
  baidu,
  cloud115;

  String get id => name;

  String get displayName => switch (this) {
        PanProvider.quark => '夸克网盘',
        PanProvider.uc => 'UC 网盘',
        PanProvider.baidu => '百度网盘',
        PanProvider.cloud115 => '115 网盘',
      };
}

class ParsedPanLink {
  const ParsedPanLink({
    required this.provider,
    required this.pwdId,
    required this.canonicalUrl,
    this.passcode = '',
  });

  final PanProvider provider;
  final String pwdId;
  final String canonicalUrl;
  final String passcode;
}

class PanAuthRequiredException implements Exception {
  const PanAuthRequiredException({
    required this.provider,
    required this.message,
  });

  final PanProvider provider;
  final String message;

  @override
  String toString() => message;
}

class PreparedPlaybackStream {
  const PreparedPlaybackStream({
    required this.url,
    required this.headers,
    required this.qualityLabel,
    this.proxyToken,
    this.isProxied = false,
  });

  final String url;
  final Map<String, String> headers;
  final String qualityLabel;
  final String? proxyToken;
  final bool isProxied;
}

/// Unified cloud-drive share link recognizer, episode expander, and direct
/// stream resolver for Quark (`pan.quark.cn`), UC (`drive.uc.cn`), and
/// Baidu (`pan.baidu.com` / `yun.baidu.com`).
class PanResolver {
  PanResolver({
    required this.storage,
    HttpClient? httpClient,
    QuarkDriveEngine? quarkDrive,
    UcDriveEngine? ucDrive,
    BaiduDriveEngine? baiduDrive,
    Cloud115DriveEngine? cloud115Drive,
    LocalStreamProxy? streamProxy,
  })  : quark = quarkDrive ?? QuarkDriveEngine(httpClient: httpClient),
        uc = ucDrive ?? UcDriveEngine(httpClient: httpClient),
        cloud115 = cloud115Drive ?? Cloud115DriveEngine(httpClient: httpClient),
        baidu = baiduDrive ?? BaiduDriveEngine(httpClient: httpClient),
        streamProxy = streamProxy ??
            LocalStreamProxy(dohResolver: httpClient?.dohResolver);

  final StorageService storage;
  final QuarkDriveEngine quark;
  final UcDriveEngine uc;
  final BaiduDriveEngine baidu;
  final Cloud115DriveEngine cloud115;
  final LocalStreamProxy streamProxy;

  static final RegExp _anyPanUrlRegex = RegExp(
    r'''(?:https?://|//|(?<![A-Za-z0-9.-]))(?:(?:pan\.quark\.cn|drive\.uc\.cn|(?:www\.)?(?:115\.com|115cdn\.com|anxia\.com))/s/[A-Za-z0-9]+|(?:pan|yun)\.baidu\.com/(?:s/[A-Za-z0-9_-]+|share/init\?[^\s"'<>)\]\uff09,\uff0c\u4e00-\u9fff\\]*))(?:\?[^\s"'<>)\]\uff09,\uff0c\u4e00-\u9fff\\]*)?(?:#[^\s"'<>)\]\uff09,\uff0c\u4e00-\u9fff\\]*)?''',
    caseSensitive: false,
  );
  static final RegExp _nearbyPasscodeRegex = RegExp(
    r'''(?:(?:提取码|访问码|密码)\s*[:：=]?\s*|(?:pwd|code)["']?\s*[:：=]\s*["']?)([A-Za-z0-9]{4,8})''',
    caseSensitive: false,
  );

  /// Unescapes common JSON/JS string escapes and HTML entity escapes emitted by
  /// MacCMS templates (`\/`, `\u002f`, `\u0026`, `&amp;`, etc.).
  static String normalizeEscapedUrls(String raw) {
    if (raw.isEmpty) return raw;
    return raw
        .replaceAll(r'\/', '/')
        .replaceAll(r'\u002f', '/')
        .replaceAll(r'\u002F', '/')
        .replaceAll('&#x2F;', '/')
        .replaceAll('&#x2f;', '/')
        .replaceAll('&#47;', '/')
        .replaceAll(r'\u0026', '&')
        .replaceAll('&amp;', '&')
        .replaceAll(r'\u003f', '?')
        .replaceAll(r'\u003F', '?')
        .replaceAll(r'\u003d', '=')
        .replaceAll(r'\u003D', '=')
        .replaceAll('%3A', ':')
        .replaceAll('%3a', ':')
        .replaceAll('%2F', '/')
        .replaceAll('%2f', '/')
        .replaceAll('%3F', '?')
        .replaceAll('%3f', '?')
        .replaceAll('%3D', '=')
        .replaceAll('%3d', '=')
        .replaceAll('%26', '&');
  }

  static PanProvider? detectProvider(String url) {
    final lower = normalizeEscapedUrls(url).toLowerCase();
    if (lower.contains('pan.quark.cn/s/')) return PanProvider.quark;
    if (lower.contains('drive.uc.cn/s/')) return PanProvider.uc;
    if (lower.contains('pan.baidu.com/s/') ||
        lower.contains('yun.baidu.com/s/') ||
        lower.contains('pan.baidu.com/share/init') ||
        lower.contains('yun.baidu.com/share/init')) {
      return PanProvider.baidu;
    }
    if (Cloud115DriveEngine.parseShareUrl(lower) != null) {
      return PanProvider.cloud115;
    }
    return null;
  }

  static bool isPanUrl(String url) => detectProvider(url) != null;

  static ParsedPanLink? parsePanUrl(String url, {String fallbackPasscode = ''}) {
    var normalized = normalizeEscapedUrls(url).trim();
    final share = Cloud115DriveEngine.parseShareUrl(normalized);
    if (share != null) {
      return ParsedPanLink(
        provider: PanProvider.cloud115,
        pwdId: share.shareCode,
        canonicalUrl: 'https://115cdn.com/s/${share.shareCode}',
        passcode: share.passcode.isEmpty ? fallbackPasscode : share.passcode,
      );
    }
    if (normalized.startsWith('//')) {
      normalized = 'https:$normalized';
    } else if (!normalized.startsWith('http://') &&
        !normalized.startsWith('https://')) {
      normalized = 'https://$normalized';
    }

    final quarkParsed = QuarkDriveEngine.parseShareUrl(normalized);
    if (quarkParsed != null) {
      final pwd = quarkParsed.passcode.isNotEmpty
          ? quarkParsed.passcode
          : fallbackPasscode;
      return ParsedPanLink(
        provider: PanProvider.quark,
        pwdId: quarkParsed.pwdId,
        canonicalUrl: 'https://pan.quark.cn/s/${quarkParsed.pwdId}',
        passcode: pwd,
      );
    }

    final ucParsed = UcDriveEngine.parseShareUrl(normalized);
    if (ucParsed != null) {
      final pwd =
          ucParsed.passcode.isNotEmpty ? ucParsed.passcode : fallbackPasscode;
      return ParsedPanLink(
        provider: PanProvider.uc,
        pwdId: ucParsed.pwdId,
        canonicalUrl: 'https://drive.uc.cn/s/${ucParsed.pwdId}',
        passcode: pwd,
      );
    }

    final baiduParsed = BaiduDriveEngine.parseShareUrl(normalized);
    if (baiduParsed != null) {
      final pwd = baiduParsed.passcode.isNotEmpty
          ? baiduParsed.passcode
          : fallbackPasscode;
      return ParsedPanLink(
        provider: PanProvider.baidu,
        pwdId: baiduParsed.surl,
        canonicalUrl: 'https://pan.baidu.com/s/${baiduParsed.surl}',
        passcode: pwd,
      );
    }
    return null;
  }

  /// Extracts all Quark/UC/Baidu share links along with nearby passcodes from
  /// raw HTML/text/JS snippets (deduplicated by `provider + pwdId`, merging passcodes).
  static List<ParsedPanLink> extractPanLinksFromText(String text) {
    final normalizedText = normalizeEscapedUrls(text);
    final results = <ParsedPanLink>[];
    final indexByKey = <String, int>{};

    for (final match in _anyPanUrlRegex.allMatches(normalizedText)) {
      final rawUrl = match.group(0) ?? '';
      var parsed = parsePanUrl(rawUrl);
      if (parsed == null) continue;

      if (parsed.passcode.isEmpty) {
        final windowStart = match.end;
        final windowEnd = (match.end + 100) > normalizedText.length
            ? normalizedText.length
            : (match.end + 100);
        final trailing = normalizedText.substring(windowStart, windowEnd);
        final pwdMatch = _nearbyPasscodeRegex.firstMatch(
          trailing.split(_anyPanUrlRegex).first,
        );
        if (pwdMatch != null) {
          parsed = ParsedPanLink(
            provider: parsed.provider,
            pwdId: parsed.pwdId,
            canonicalUrl: parsed.canonicalUrl,
            passcode: pwdMatch.group(1) ?? '',
          );
        }
      }

      final key = '${parsed.provider.id}:${parsed.pwdId}';
      final existingIdx = indexByKey[key];
      if (existingIdx == null) {
        indexByKey[key] = results.length;
        results.add(parsed);
      } else if (results[existingIdx].passcode.isEmpty &&
          parsed.passcode.isNotEmpty) {
        results[existingIdx] = ParsedPanLink(
          provider: parsed.provider,
          pwdId: parsed.pwdId,
          canonicalUrl: parsed.canonicalUrl,
          passcode: parsed.passcode,
        );
      }
    }
    return results;
  }

  /// Sorts a list of [PlayEpisode]s using natural numeric episode order.
  static List<PlayEpisode> sortEpisodesNaturally(List<PlayEpisode> episodes) {
    final sorted = List<PlayEpisode>.from(episodes);
    sorted.sort((a, b) => TitleCleaner.naturalEpisodeCompare(a.name, b.name));
    return sorted;
  }

  /// Narrows expanded cloud-drive files to the season named by the detail title.
  ///
  /// A share labelled “第五季” can still contain earlier seasons in nested
  /// folders. When [season] is known and at least one expanded file carries
  /// that season marker (file name or parent directory), drop files that
  /// explicitly belong to other seasons. Files without any season marker stay
  /// as a fallback; if no file names [season], the original list is returned
  /// untouched so plain, unmarked shares keep their previous behaviour.
  static List<PlayEpisode> filterEpisodesBySeason(
    List<PlayEpisode> episodes,
    int? season,
  ) {
    if (season == null || episodes.isEmpty) return episodes;
    final matched = <PlayEpisode>[];
    final unmarked = <PlayEpisode>[];
    for (final episode in episodes) {
      final episodeSeason = SeasonMatcher.seasonOfPath(episode.panPath);
      if (episodeSeason == season) {
        matched.add(episode);
      } else if (episodeSeason == null) {
        unmarked.add(episode);
      }
    }
    if (matched.isEmpty) return episodes;
    return [...matched, ...unmarked];
  }

  /// Expands a single cloud-drive share link episode into its full episode list
  /// by recursively enumerating video files in the share.
  Future<List<PlayEpisode>> expandShareEpisodes(
    PlayEpisode shareEpisode,
  ) async {
    final parsed = parsePanUrl(
      shareEpisode.url,
      fallbackPasscode: shareEpisode.passcode,
    );
    if (parsed == null) return [shareEpisode];

    if (parsed.provider == PanProvider.baidu) {
      final res = await baidu.listShareVideos(
        parsed.pwdId,
        passcode: parsed.passcode,
        cookie: storage.baiduCookie,
        onCookieUpdated: (updated) => storage.setBaiduCookie(updated),
      );
      if (res.files.isEmpty) return [shareEpisode];
      final metaToken = '${res.shareId}|${res.uk}|${res.sekey}';
      final dirCounts = <String, int>{};
      for (final f in res.files) {
        final dir = SubtitleSupport.parentDirOfPath(f.path);
        dirCounts[dir] = (dirCounts[dir] ?? 0) + 1;
      }
      final subCandidates = res.subtitles
          .map(
            (s) => ShareSubtitleCandidate(
              fid: s.fsId,
              fileName: s.fileName,
              parentDir: SubtitleSupport.parentDirOfPath(s.path),
              path: s.path,
              size: s.size,
            ),
          )
          .toList();
      return res.files.map((f) {
        final videoDir = SubtitleSupport.parentDirOfPath(f.path);
        final matchedSubs = SubtitleSupport.matchSiblingSubtitles(
          videoFileName: f.fileName,
          videoParentDir: videoDir,
          totalVideoCountInDir: dirCounts[videoDir] ?? 1,
          totalVideoCountInShare: res.files.length,
          subtitles: subCandidates,
        );
        return PlayEpisode(
          name: _stripVideoExtension(f.fileName),
          url: parsed.canonicalUrl,
          passcode: parsed.passcode,
          panProvider: parsed.provider.id,
          panFid: f.fsId,
          panFileToken: res.shareCookie,
          panFileName: f.fileName,
          panStoken: metaToken,
          panPath: f.path,
          panSubtitles: matchedSubs
              .map(
                (s) => PanSubtitleRef(
                  fid: s.fid,
                  fileName: s.fileName,
                  path: s.path,
                ),
              )
              .toList(),
        );
      }).toList();
    }

    final List<CloudShareFile> files;
    final List<CloudShareFile> shareSubtitles;
    final String stoken;
    if (parsed.provider == PanProvider.cloud115) {
      final media = await cloud115.listShareMedia(
        parsed.pwdId,
        passcode: parsed.passcode,
        cookie: storage.cloud115Cookie,
      );
      files = media.videos;
      shareSubtitles = media.subtitles;
      stoken = '';
    } else if (parsed.provider == PanProvider.quark) {
      final cookie = storage.quarkCookie;
      stoken = await quark.getShareStoken(
        parsed.pwdId,
        passcode: parsed.passcode,
        cookie: cookie,
      );
      final media = await quark.listShareMedia(
        parsed.pwdId,
        stoken,
        cookie: cookie,
      );
      files = media.videos;
      shareSubtitles = media.subtitles;
    } else {
      final cookie = storage.ucCookie;
      stoken = await uc.getShareStoken(
        parsed.pwdId,
        passcode: parsed.passcode,
        cookie: cookie,
      );
      final media = await uc.listShareMedia(
        parsed.pwdId,
        stoken,
        cookie: cookie,
      );
      files = media.videos;
      shareSubtitles = media.subtitles;
    }

    if (files.isEmpty) return [shareEpisode];

    final dirCounts = <String, int>{};
    for (final f in files) {
      final dir = f.parentDir.trim().toLowerCase();
      dirCounts[dir] = (dirCounts[dir] ?? 0) + 1;
    }
    final subCandidates = shareSubtitles
        .map(
          (s) => ShareSubtitleCandidate(
            fid: s.fid,
            fileName: s.fileName,
            parentDir: s.parentDir,
            shareFidToken: s.shareFidToken,
            size: s.size,
          ),
        )
        .toList();

    return files.map((f) {
      final dirKey = f.parentDir.trim().toLowerCase();
      final matchedSubs = SubtitleSupport.matchSiblingSubtitles(
        videoFileName: f.fileName,
        videoParentDir: f.parentDir,
        totalVideoCountInDir: dirCounts[dirKey] ?? 1,
        totalVideoCountInShare: files.length,
        subtitles: subCandidates,
      );
      return PlayEpisode(
        name: _stripVideoExtension(f.fileName),
        url: parsed.canonicalUrl,
        passcode: parsed.passcode,
        panProvider: parsed.provider.id,
        panFid: f.fid,
        panFileToken: f.shareFidToken,
        panFileName: f.fileName,
        panStoken: stoken,
        panPath: f.parentDir.trim().isEmpty
            ? f.fileName
            : '${f.parentDir}/${f.fileName}',
        panSubtitles: matchedSubs
            .map(
              (s) => PanSubtitleRef(
                fid: s.fid,
                fileName: s.fileName,
                shareFidToken: s.shareFidToken,
                path: s.path,
              ),
            )
            .toList(),
      );
    }).toList();
  }

  /// Resolves any [PlayEpisode] into a [PlayableStream] ready for `media_kit`.
  /// Throws [PanAuthRequiredException] with clear Chinese instructions if the
  /// corresponding cloud drive cookie has not been configured yet.
  Future<PlayableStream> resolvePlayableStream(
    PlayEpisode episode, {
    bool forceRefresh = false,
  }) async {
    final parsed = parsePanUrl(
      episode.url,
      fallbackPasscode: episode.passcode,
    );
    if (parsed == null) {
      return PlayableStream(
        url: episode.url,
        title: episode.name,
      );
    }

    final cookie = _requireCookie(parsed.provider);

    var targetEpisode = episode;
    if (!episode.isExpandedPanFile) {
      final expanded = await expandShareEpisodes(episode);
      if (expanded.isEmpty || !expanded.first.isExpandedPanFile) {
        throw QuarkDriveException(
          '${parsed.provider.displayName}分享链接内未找到可播放视频文件',
        );
      }
      targetEpisode = expanded.first;
    }

    final targetFileName = targetEpisode.panFileName.isNotEmpty
        ? targetEpisode.panFileName
        : targetEpisode.name;

    if (parsed.provider == PanProvider.quark) {
      final siblingSubtitles = targetEpisode.panSubtitles
          .map(
            (s) => CloudShareFile(
              fid: s.fid,
              fileName: s.fileName,
              shareFidToken: s.shareFidToken,
            ),
          )
          .toList();
      if (siblingSubtitles.isEmpty) {
        return quark.resolveDirectStream(
          pwdId: parsed.pwdId,
          passcode: parsed.passcode,
          fid: targetEpisode.panFid,
          shareFidToken: targetEpisode.panFileToken,
          fileName: targetFileName,
          cookie: cookie,
          stoken: forceRefresh ? '' : targetEpisode.panStoken,
          onCookieUpdated: (updated) => storage.setQuarkCookie(updated),
        );
      }
      return quark.resolveDirectStreamWithSubtitles(
        pwdId: parsed.pwdId,
        passcode: parsed.passcode,
        fid: targetEpisode.panFid,
        shareFidToken: targetEpisode.panFileToken,
        fileName: targetFileName,
        cookie: cookie,
        stoken: forceRefresh ? '' : targetEpisode.panStoken,
        siblingSubtitles: siblingSubtitles,
        onCookieUpdated: (updated) => storage.setQuarkCookie(updated),
      );
    }

    if (parsed.provider == PanProvider.baidu) {
      final parts = targetEpisode.panStoken.split('|');
      final shareId = forceRefresh ? '' : (parts.isNotEmpty ? parts[0] : '');
      final uk = forceRefresh ? '' : (parts.length > 1 ? parts[1] : '');
      final sekey = forceRefresh ? '' : (parts.length > 2 ? parts.sublist(2).join('|') : '');
      final siblingSubtitles = targetEpisode.panSubtitles
          .map(
            (s) => BaiduShareFile(
              fsId: s.fid,
              fileName: s.fileName,
              path: s.path,
            ),
          )
          .toList();
      return baidu.resolveDirectStream(
        surl: parsed.pwdId,
        passcode: parsed.passcode,
        fsId: targetEpisode.panFid,
        fileName: targetFileName,
        cookie: cookie,
        shareId: shareId,
        uk: uk,
        seriesTitle: targetEpisode.name,
        initialShareCookie: forceRefresh ? '' : targetEpisode.panFileToken,
        initialSekey: sekey,
        siblingSubtitles: siblingSubtitles,
        onCookieUpdated: (updated) => storage.setBaiduCookie(updated),
      );
    }

    if (parsed.provider == PanProvider.cloud115) {
      return cloud115.resolveDirectStream(
        shareCode: parsed.pwdId,
        passcode: parsed.passcode,
        fid: targetEpisode.panFid,
        fileName: targetFileName,
        cookie: cookie,
        forceRefresh: forceRefresh,
        siblingSubtitles: [
          for (final sub in targetEpisode.panSubtitles)
            Cloud115ShareFile(fid: sub.fid, fileName: sub.fileName),
        ],
        onCookieUpdated: (updated) async {
          if (storage.cloud115Cookie.trim() == cookie) {
            await storage.setCloud115Cookie(updated);
          }
        },
      );
    }

    final ucSiblingSubtitles = targetEpisode.panSubtitles
        .map(
          (s) => CloudShareFile(
            fid: s.fid,
            fileName: s.fileName,
            shareFidToken: s.shareFidToken,
          ),
        )
        .toList();
    return uc.resolveDirectStream(
      pwdId: parsed.pwdId,
      passcode: parsed.passcode,
      fid: targetEpisode.panFid,
      shareFidToken: targetEpisode.panFileToken,
      fileName: targetFileName,
      cookie: cookie,
      stoken: forceRefresh ? '' : targetEpisode.panStoken,
      siblingSubtitles: ucSiblingSubtitles,
      onCookieUpdated: (updated) => storage.setUcCookie(updated),
    );
  }

  /// Prepares a resolved [PlayableStream] (or selected [StreamVariant]) for
  /// `libmpv` / Apple `AVPlayer`:
  /// - When [useLocalProxy] is true for binary direct links, routes through the
  ///   8-way concurrent [LocalStreamProxy] (`/s/<token>/media.<ext>`).
  /// - When [useLocalProxy] is true for authenticated HLS playlists (such as
  ///   Baidu `/api/streaming?...&type=M3U8_AUTO_1080`), routes through
  ///   `/hls.m3u8?token=<token>` + `/hls/seg` with Cookie/UA/Referer forwarding.
  Future<PreparedPlaybackStream> prepareStreamForPlayback({
    required String url,
    required Map<String, String> headers,
    required String qualityLabel,
    required bool useLocalProxy,
    String? fileName,
    List<String> mirrorUrls = const [],
    bool? isVip,
  }) async {
    final lowerUrl = url.toLowerCase();
    final isHls = LocalStreamProxy.isHlsPlaylistUrl(url);
    final isDash = LocalStreamProxy.isDashManifestUrl(url);
    final host = Uri.tryParse(url)?.host ?? '';
    final hasCookieHeader =
        headers.keys.any((k) => k.toLowerCase() == 'cookie');
    final isCloudAuthHls = isHls &&
        (lowerUrl.contains('/api/streaming') ||
            lowerUrl.contains('baidu.com') ||
            DohResolver.isDomesticCloudDriveHost(host) ||
            hasCookieHeader);
    if (!useLocalProxy || (isDash && !hasCookieHeader) || (isHls && !isCloudAuthHls)) {
      return PreparedPlaybackStream(
        url: url,
        headers: headers,
        qualityLabel: qualityLabel,
      );
    }

    try {
      final proxyUri = await streamProxy.registerStream(
        upstreamUrl: url,
        headers: headers,
        fileName: fileName,
        mirrorUrls: mirrorUrls,
        isVip: isVip,
      );
      final token = LocalStreamProxy.tokenFromUrl(proxyUri.toString());
      return PreparedPlaybackStream(
        url: proxyUri.toString(),
        headers: const {},
        qualityLabel: qualityLabel,
        proxyToken: token,
        isProxied: true,
      );
    } catch (_) {
      // Fallback safely to direct URL if loopback binding fails in restricted tests.
      return PreparedPlaybackStream(
        url: url,
        headers: headers,
        qualityLabel: qualityLabel,
      );
    }
  }

  Future<void> releaseProxyStream(String? token) => streamProxy.unregister(token);

  Future<Uri> registerSubtitleProxy({
    required String upstreamUrl,
    Map<String, String> headers = const {},
    String? fileName,
    String? companionSubUrl,
    Map<String, String> companionSubHeaders = const {},
  }) =>
      streamProxy.registerSubtitle(
        upstreamUrl: upstreamUrl,
        headers: headers,
        fileName: fileName,
        companionSubUrl: companionSubUrl,
        companionSubHeaders: companionSubHeaders,
      );

  Future<void> unregisterSubtitleProxy(String? token) => streamProxy.unregisterSubtitle(token);

  Future<ProxyStreamStats> probeProxyStats(String? token) =>
      streamProxy.probeStream(token);

  String? buildMp4ProxyUrl(String? token) =>
      streamProxy.buildMp4StreamUrl(token);

  ProxyStreamStats getProxyStats(String? token) => streamProxy.getStats(token);

  /// Translates raw [DioException] or cloud exceptions into concise, readable
  /// Chinese messages so the player UI never dumps raw English HTTP traces.
  static String formatErrorMessage(
    Object error, {
    String providerName = '网盘',
  }) {
    if (error is PanAuthRequiredException) return error.message;
    if (error is QuarkDriveException) return error.message;
    if (error is UcDriveException) return error.message;
    if (error is Cloud115DriveException) return error.message;
    if (error is BaiduDriveException) return error.message;

    if (error is DioException) {
      if (error.type == DioExceptionType.connectionTimeout ||
          error.type == DioExceptionType.receiveTimeout ||
          error.type == DioExceptionType.sendTimeout) {
        return '连接$providerName超时，请检查网络或代理后重试';
      }
      if (error.type == DioExceptionType.connectionError) {
        return '网络连接失败，无法访问$providerName服务器';
      }

      final status = error.response?.statusCode ?? 0;
      var serverCode = 0;
      var serverMsg = '';
      final rawData = error.response?.data;
      if (rawData != null) {
        try {
          final parsed = rawData is Map
              ? rawData
              : HttpClient.decodeLenientJson(rawData.toString());
          if (parsed is Map) {
            final c = parsed['code'];
            serverCode = c is num ? c.toInt() : int.tryParse('$c') ?? 0;
            serverMsg = (parsed['message'] ?? parsed['msg'] ?? '')
                .toString()
                .trim();
          }
        } catch (_) {
          // Ignore non-JSON error payloads.
        }
      }

      if (status == 401 || serverCode == 41001 || serverCode == 31001) {
        return '$providerName登录已失效，请前往「设置 → 网盘绑定」重新扫码登录';
      }
      if (serverCode == 41020) {
        return '$providerName分享校验令牌已刷新，请点击重试或返回详情页重新进入';
      }
      if (status == 404 ||
          serverCode == 41004 ||
          serverCode == 41008 ||
          serverCode == 41010 ||
          serverCode == 41011) {
        return '该分享链接已失效、被取消或提取码错误';
      }
      if (status == 403) {
        if (serverMsg.isNotEmpty) {
          return '$providerName拒绝访问 (403)：$serverMsg';
        }
        return '$providerName触发风控或权限限制 (403)，请确认登录状态或切换其他片源';
      }
      if (status == 429) {
        return '请求过于频繁 (429)，请稍等几秒后点击重试';
      }
      if (serverMsg.isNotEmpty) {
        return '$providerName解析失败：$serverMsg';
      }
      if (status > 0) {
        return '$providerName服务返回异常 (HTTP $status)，请稍后重试或切换线路';
      }
      return '$providerName网络请求异常，请检查网络后重试';
    }

    return error.toString();
  }

  String _requireCookie(PanProvider provider) {
    if (provider == PanProvider.cloud115) {
      final cookie = storage.cloud115Cookie.trim();
      if (!Cloud115DriveEngine.hasRequiredCookies(cookie)) {
        throw const PanAuthRequiredException(
          provider: PanProvider.cloud115,
          message: '请先前往「设置 → 网盘绑定」扫码登录 115 网盘或粘贴 Cookie。',
        );
      }
      return cookie;
    }
    if (provider == PanProvider.quark) {
      final cookie = storage.quarkCookie.trim();
      if (cookie.isEmpty) {
        throw const PanAuthRequiredException(
          provider: PanProvider.quark,
          message: '请先前往「设置 → 网盘绑定」扫码登录夸克网盘（或粘贴 Cookie）后再播放 4K 原画资源。',
        );
      }
      return cookie;
    }

    if (provider == PanProvider.baidu) {
      final cookie = storage.baiduCookie.trim();
      if (cookie.isEmpty) {
        throw const PanAuthRequiredException(
          provider: PanProvider.baidu,
          message: '请先前往「设置 → 网盘绑定」扫码登录百度网盘（或粘贴 BDUSS Cookie）后再播放百度网盘资源。',
        );
      }
      return cookie;
    }

    final cookie = storage.ucCookie.trim();
    if (cookie.isEmpty) {
      throw const PanAuthRequiredException(
        provider: PanProvider.uc,
        message: '请先前往「设置 → 网盘绑定」配置 UC 网盘 Cookie 后再播放 UC 网盘资源。',
      );
    }
    return cookie;
  }

  static String _stripVideoExtension(String name) {
    return name.replaceFirst(
      RegExp(r'\.(mkv|mp4|ts|mov|avi|flv|m4v)$', caseSensitive: false),
      '',
    );
  }
}
