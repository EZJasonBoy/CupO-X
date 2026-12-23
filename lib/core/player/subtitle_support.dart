import 'dart:convert';
import 'dart:typed_data';

import '../utils/gbk_decoder.dart';

/// Active subtitle rendering pipeline for the Hybrid Subtitle Render Router.
///
/// `mpvNativeBitmap` and `flutterOverlay` are strictly mutually exclusive so
/// bitmap subtitles (PGS/VobSub/DVB) render natively through libmpv while text
/// subtitles (SRT/ASS/VTT/TX3G) render through Flutter's system CJK font stack
/// (preventing Android tofu boxes and eliminating double-layer ghosting).
enum SubtitleRenderMode { off, flutterOverlay, mpvNativeBitmap }

class ParsedManualSubtitleInput {
  const ParsedManualSubtitleInput({
    required this.path,
    required this.title,
    this.error = '',
    this.uri,
  });
  final String path;
  final String title;
  final String error;
  final Uri? uri;
  bool get isValid => error.isEmpty;
}

class SubtitleTrackDescriptor {
  const SubtitleTrackDescriptor({
    this.id = '',
    this.title = '',
    this.language = '',
    this.codec = '',
    this.decoder = '',
    this.isDefault = false,
    this.isImage = false,
    this.isExternal = false,
    this.sourceUrl = '',
  });

  final String id;
  final String title;
  final String language;
  final String codec;
  final String decoder;
  final bool isDefault;
  final bool isImage;
  final bool isExternal;
  final String sourceUrl;
}

/// Deterministic render-routing decision produced by
/// [SubtitleSupport.decideRenderMode].
class SubtitleRenderDecision {
  const SubtitleRenderDecision({
    required this.mode,
    required this.mpvSubVisibility,
    required this.mpvSubAss,
    required this.flutterSubtitleVisible,
    this.isPgs = false,
    this.isUnsupportedPgs = false,
  });

  final SubtitleRenderMode mode;
  final String mpvSubVisibility;
  final String mpvSubAss;
  final bool flutterSubtitleVisible;
  final bool isPgs;
  final bool isUnsupportedPgs;
}

/// Subtitle file candidate discovered while enumerating a cloud drive share.
class ShareSubtitleCandidate {
  const ShareSubtitleCandidate({
    this.fid = '',
    required this.fileName,
    this.parentDir = '',
    this.shareFidToken = '',
    this.path = '',
    this.size = 0,
  });

  final String fid;
  final String fileName;
  final String parentDir;
  final String shareFidToken;
  final String path;
  final int size;
}

/// Pure-Dart subtitle classification, hybrid render routing, PGS decoder
/// capability detection, Chinese-first track selection, cloud sibling matching,
/// and external payload normalization.
abstract final class SubtitleSupport {
  static final RegExp _subtitleExtRegex = RegExp(
    r'\.(srt|ass|ssa|vtt|sup|idx|sub|lrc)$',
    caseSensitive: false,
  );

  static final RegExp _explicitTextCodecRegex = RegExp(
    r'(?:hdmv_text_subtitle|subrip|webvtt|mov_text|tx3g|srt|vtt|text|utf-?8|(?<![a-z])ass(?![a-z])|(?<![a-z])ssa(?![a-z]))',
    caseSensitive: false,
  );

  static final RegExp _pgsTokenRegex = RegExp(
    r'(?:hdmv_pgs_subtitle|pgssub|s_hdmv/pgs|(?<![a-z])pgs(?![a-z])|\.sup(?:$|[?#]))',
    caseSensitive: false,
  );

  static final RegExp _bitmapTokenRegex = RegExp(
    r'(?:hdmv_pgs_subtitle|pgssub|s_hdmv/pgs|(?<![a-z])pgs(?![a-z])|dvd_subtitle|dvdsub|vobsub|s_vobsub|dvb_subtitle|dvbsub|xsub|bitmap|\.(?:sup|idx)(?:$|[?#]))',
    caseSensitive: false,
  );

  static final RegExp _simplifiedZhRegex = RegExp(
    r'(?:(?<![a-z0-9])(?:zh[-_.]?hans|zh[-_.]?cn|chs|sc|gb|simplified)(?![a-z0-9])|简体|简中|简英|简双|国语)',
    caseSensitive: false,
  );

  static final RegExp _traditionalZhRegex = RegExp(
    r'(?:(?<![a-z0-9])(?:zh[-_.]?hant|zh[-_.]?tw|zh[-_.]?hk|cht|tc|big5|traditional)(?![a-z0-9])|繁体|繁中|繁英|繁双|繁體|正体|正體)',
    caseSensitive: false,
  );

  static final RegExp _generalZhRegex = RegExp(
    r'(?:(?<![a-z0-9])(?:chi|zho|zh|cmn|chinese)(?![a-z0-9])|中文|中字|双语|雙語|中英|特效)',
    caseSensitive: false,
  );

  static final RegExp _englishRegex = RegExp(
    r'(?:(?<![a-z0-9])(?:eng|en|english)(?![a-z0-9])|英文|英语|英語)',
    caseSensitive: false,
  );

  static final RegExp _japaneseRegex = RegExp(
    r'(?:(?<![a-z0-9])(?:jpn|ja|japanese)(?![a-z0-9])|日语|日文|日本語)',
    caseSensitive: false,
  );

  static final RegExp _koreanRegex = RegExp(
    r'(?:(?<![a-z0-9])(?:kor|ko|korean)(?![a-z0-9])|韩语|韩文|韓語|한국어)',
    caseSensitive: false,
  );

  static final RegExp _bilingualRegex = RegExp(
    r'(?:双语|雙語|中英|简英|繁英|简双|繁双|(?<![a-z])bilingual(?![a-z]))',
    caseSensitive: false,
  );

  static final RegExp _commentaryRegex = RegExp(
    r'(?:(?<![a-z])(?:commentary|director)(?![a-z])|评论|評論|解说|解說|导演|導演)',
    caseSensitive: false,
  );

  static final RegExp _forcedOrSdhRegex = RegExp(
    r'(?:(?<![a-z])(?:forced|signs|songs|sdh)(?![a-z])|强制|強制)',
    caseSensitive: false,
  );

  static final RegExp _subsDirSegmentRegex = RegExp(
    r'^(?:subs|subtitles|subtitle|字幕)$',
    caseSensitive: false,
  );

  static final RegExp _episodeSeasonRegex = RegExp(
    r'(?<![a-z0-9])s(\d{1,2})[\s._-]*e(\d{1,3})(?![a-z0-9])',
    caseSensitive: false,
  );

  static final RegExp _episodeNumRegex = RegExp(
    r'(?:第\s*(\d{1,3})\s*[集话話期]|(?<![a-z0-9])(?:ep?|episode)[\s._-]*(\d{1,3})(?![a-z0-9]))',
    caseSensitive: false,
  );

  static final RegExp _trailingSubTagRegex = RegExp(
    r'[\s._-]+(?:zh[-_.]?hans|zh[-_.]?hant|zh[-_.]?cn|zh[-_.]?tw|zh[-_.]?hk|chs(?:[&+._-]?eng)?|cht(?:[&+._-]?eng)?|sc|tc|gb|big5|chi|zho|zh|cmn|eng|en|jpn|ja|kor|ko|default|forced|sdh|bilingual|简体|简中|简英|繁体|繁中|繁英|中文|中字|双语|中英|特效)$',
    caseSensitive: false,
  );

  static bool isPgsSubtitle({String? codec, String? title, String? sourceUrl}) {
    final codecLower = (codec ?? '').trim().toLowerCase();
    if (codecLower.isNotEmpty && _explicitTextCodecRegex.hasMatch(codecLower)) {
      return false;
    }
    final combined = '${codec ?? ''} ${title ?? ''} ${sourceUrl ?? ''}';
    return _pgsTokenRegex.hasMatch(combined);
  }

  static bool isBitmapSubtitle({
    String? codec,
    String? decoder,
    bool? isImage,
    String? title,
    String? sourceUrl,
  }) {
    if (isImage == true) return true;

    final codecAndDecoder = '${codec ?? ''} ${decoder ?? ''}'.trim();
    if (codecAndDecoder.isNotEmpty &&
        _explicitTextCodecRegex.hasMatch(codecAndDecoder)) {
      return false;
    }

    final urlLower = (sourceUrl ?? '').trim().toLowerCase();
    if (RegExp(r'\.(?:srt|ass|ssa|vtt|lrc)(?:$|[?#])').hasMatch(urlLower)) {
      return false;
    }

    final combined =
        '${codec ?? ''} ${decoder ?? ''} ${title ?? ''} ${sourceUrl ?? ''}';
    return _bitmapTokenRegex.hasMatch(combined);
  }

  static SubtitleRenderDecision decideRenderMode({
    required bool isOff,
    required bool isBitmap,
    bool isPgs = false,
    bool supportsPgsDecoder = true,
  }) {
    if (isOff) {
      return const SubtitleRenderDecision(
        mode: SubtitleRenderMode.off,
        mpvSubVisibility: 'no',
        mpvSubAss: 'no',
        flutterSubtitleVisible: false,
      );
    }
    if (isBitmap) {
      return SubtitleRenderDecision(
        mode: SubtitleRenderMode.mpvNativeBitmap,
        mpvSubVisibility: 'yes',
        mpvSubAss: 'no',
        flutterSubtitleVisible: false,
        isPgs: isPgs,
        isUnsupportedPgs: isPgs && !supportsPgsDecoder,
      );
    }
    return const SubtitleRenderDecision(
      mode: SubtitleRenderMode.flutterOverlay,
      mpvSubVisibility: 'no',
      mpvSubAss: 'no',
      flutterSubtitleVisible: true,
    );
  }

  /// Parses `mpv` `getProperty('decoder-list')` output (JSON list or plain
  /// text list). Returns `false` only when the list is non-empty, valid, and
  /// clearly omits `pgssub` / `hdmv_pgs_subtitle`. Empty or malformed input
  /// conservatively returns `true`.
  static bool hasPgsDecoderInList(String rawDecoderList) {
    final trimmed = rawDecoderList.trim();
    if (trimmed.isEmpty) return true;

    if (trimmed.startsWith('[') || trimmed.startsWith('{')) {
      try {
        final decoded = jsonDecode(trimmed);
        if (decoded is List) {
          if (decoded.isEmpty) return true;
          for (final item in decoded) {
            if (item is Map) {
              final joined =
                  '${item['codec'] ?? ''} ${item['driver'] ?? ''} ${item['name'] ?? ''} ${item['description'] ?? ''}'
                      .toLowerCase();
              if (joined.contains('pgssub') ||
                  joined.contains('hdmv_pgs_subtitle')) {
                return true;
              }
            } else if (item != null) {
              final s = item.toString().toLowerCase();
              if (s.contains('pgssub') || s.contains('hdmv_pgs_subtitle')) {
                return true;
              }
            }
          }
          return false;
        }
        if (decoded is Map) {
          final joined = decoded.values
              .map((v) => '$v')
              .join(' ')
              .toLowerCase();
          if (joined.isEmpty) return true;
          return joined.contains('pgssub') ||
              joined.contains('hdmv_pgs_subtitle');
        }
        return true;
      } on FormatException {
        return true;
      }
    }

    final lower = trimmed.toLowerCase();
    if (lower.contains('pgssub') || lower.contains('hdmv_pgs_subtitle')) {
      return true;
    }
    // Only treat plain text as a valid decoder list when it contains recognizable
    // decoder names or list delimiters; otherwise stay conservative.
    if (lower.contains('dvdsub') ||
        lower.contains('dvbsub') ||
        lower.contains('subrip') ||
        lower.contains('webvtt') ||
        lower.contains('h264') ||
        lower.contains('hevc') ||
        lower.contains(',') ||
        lower.contains('\n')) {
      return false;
    }
    return true;
  }

  /// Picks the preferred subtitle track index using deterministic Chinese-first
  /// scoring and runtime PGS decoder awareness. Returns `-1` for empty lists.
  static int pickPreferredSubtitleIndex(
    List<SubtitleTrackDescriptor> tracks, {
    bool supportsPgsDecoder = true,
    String preferredLanguage = '',
  }) {
    if (tracks.isEmpty) return -1;
    final preferred = canonicalLanguageTag(language: preferredLanguage);

    var bestIndex = 0;
    var bestScore = _scoreTrack(
      tracks[0],
      supportsPgsDecoder: supportsPgsDecoder,
      preferredLanguage: preferred,
    );

    for (var i = 1; i < tracks.length; i++) {
      final candidateScore = _scoreTrack(
        tracks[i],
        supportsPgsDecoder: supportsPgsDecoder,
        preferredLanguage: preferred,
      );
      if (candidateScore > bestScore) {
        bestScore = candidateScore;
        bestIndex = i;
      }
    }
    return bestIndex;
  }

  static int _scoreTrack(
    SubtitleTrackDescriptor track, {
    required bool supportsPgsDecoder,
    String preferredLanguage = '',
  }) {
    final text = '${track.language} ${track.title}'.trim();
    var score = _languagePriorityScore(text);
    final preferred = preferredLanguage;
    if (preferred.isNotEmpty) {
      final actual = canonicalLanguageTag(
        language: track.language,
        title: track.title,
      );
      if (actual == preferred) {
        score += 1000;
      } else if (preferred == 'zh' && actual.startsWith('zh-')) {
        score += 700;
      }
    }

    final isPgs = isPgsSubtitle(
      codec: track.codec,
      title: track.title,
      sourceUrl: track.sourceUrl,
    );
    if (!supportsPgsDecoder && isPgs) {
      score -= 10000;
    }

    if (track.isExternal) score += 25;
    if (track.isDefault) score += 15;
    if (_bilingualRegex.hasMatch(text)) score += 10;
    if (_commentaryRegex.hasMatch(text)) score -= 80;
    if (_forcedOrSdhRegex.hasMatch(text)) score -= 30;
    return score;
  }

  static String canonicalLanguageTag({String? language, String? title}) {
    final raw = '${language ?? ''} ${title ?? ''}'.trim();
    final lower = raw.toLowerCase();
    final languageLower = (language ?? '').trim().toLowerCase();
    if (lower.isEmpty || RegExp(r'^(und|unknown|auto)\b').hasMatch(languageLower)) {
      return '';
    }
    if (lower.contains('粤') ||
        lower.contains('廣東') ||
        lower.contains('广东') ||
        lower.contains('cantonese') ||
        lower.contains('yue')) {
      return 'yue';
    }
    if (_simplifiedZhRegex.hasMatch(raw) ||
        lower.contains('mandarin') ||
        lower.contains('國語')) {
      return 'zh-Hans';
    }
    if (_traditionalZhRegex.hasMatch(raw)) {
      return 'zh-Hant';
    }
    if (_generalZhRegex.hasMatch(raw)) {
      return 'zh';
    }
    if (_englishRegex.hasMatch(raw)) {
      return 'en';
    }
    if (_japaneseRegex.hasMatch(raw)) {
      return 'ja';
    }
    if (_koreanRegex.hasMatch(raw)) {
      return 'ko';
    }
    return RegExp(r'^([a-z]{2,3})(?:[-_][a-z]{2,4})?$')
            .firstMatch(languageLower)
            ?.group(1) ??
        '';
  }

  static int pickPreferredAudioIndex(
    List<({String id, String title, String language})> tracks, {
    required String preferredLanguage,
  }) {
    final preferred = canonicalLanguageTag(language: preferredLanguage);
    if (preferred.isEmpty) return -1;
    for (var i = 0; i < tracks.length; i++) {
      final actual = canonicalLanguageTag(
        language: tracks[i].language,
        title: tracks[i].title,
      );
      if (actual == preferred ||
          (preferred == 'zh' && actual.startsWith('zh'))) {
        return i;
      }
    }
    return -1;
  }

  static double clampPlaybackVolume(double v) => v.clamp(0.0, 130.0).toDouble();
  static double clampSubtitleScale(double s) =>
      ((s * 100).round() / 100.0).clamp(0.75, 1.5).toDouble();
  static double clampSubtitleBottomMargin(double px) =>
      px.clamp(12.0, 120.0).toDouble();
  static int subtitleBottomMarginToMpvSubPos(double px) {
    final margin = clampSubtitleBottomMargin(px);
    return (98 - ((margin - 12) * 23 / 108)).round().clamp(70, 100);
  }

  static double clampSubtitleDelay(double sec) =>
      ((sec * 10).round() / 10.0).clamp(-30.0, 30.0).toDouble();
  static double clampAudioDelay(double sec) =>
      ((sec * 10).round() / 10.0).clamp(-10.0, 10.0).toDouble();

  static ParsedManualSubtitleInput parseManualSubtitleInput(String raw) {
    final input = raw.trim();
    if (input.isEmpty) {
      return const ParsedManualSubtitleInput(
        path: '',
        title: '',
        error: '请输入字幕链接或本地路径',
      );
    }
    if (input.startsWith('/') || RegExp(r'^[A-Za-z]:[\\/]').hasMatch(input)) {
      final name = input.split(RegExp(r'[/\\]')).last;
      return ParsedManualSubtitleInput(
        path: input,
        title: name.isEmpty ? '外挂字幕' : name,
      );
    }
    final uri = Uri.tryParse(input);
    if (uri == null ||
        !switch (uri.scheme) {
          'https' || 'http' => uri.host.isNotEmpty,
          'file' => uri.path.length > 1 && uri.path.startsWith('/'),
          _ => false,
        }) {
      return const ParsedManualSubtitleInput(
        path: '',
        title: '',
        error: '仅支持 http(s)、file 或绝对路径',
      );
    }
    final name = uri.pathSegments.lastOrNull ?? '';
    return ParsedManualSubtitleInput(
      path: uri.toString(),
      uri: uri,
      title: name.isEmpty ? '外挂字幕' : name,
    );
  }

  static int _languagePriorityScore(String text) {
    if (_simplifiedZhRegex.hasMatch(text)) return 500;
    if (_traditionalZhRegex.hasMatch(text)) return 360;
    if (_generalZhRegex.hasMatch(text)) return 420;
    if (_englishRegex.hasMatch(text)) return 120;
    return 40;
  }

  /// Formats a human-readable track label combining title, normalized language,
  /// codec badge (`PGS`, `VobSub`, `DVB`, `ASS`, `SRT`, `VTT`, `TX3G`),
  /// unsupported PGS note, and external subtitle badge without duplication.
  static String formatTrackLabel(
    SubtitleTrackDescriptor track, {
    bool supportsPgsDecoder = true,
  }) {
    final title = track.title.trim();
    final langLabel = _normalizeLanguageLabel(track.language);
    final isPgs = isPgsSubtitle(
      codec: track.codec,
      title: title,
      sourceUrl: track.sourceUrl,
    );
    final codecBadge = _codecBadge(
      track,
      isPgs: isPgs,
      supportsPgsDecoder: supportsPgsDecoder,
    );

    final parts = <String>[];
    if (title.isNotEmpty) {
      parts.add(title);
    }

    if (langLabel.isNotEmpty &&
        !_titleAlreadyExpressesLanguage(title, langLabel)) {
      parts.add(langLabel);
    }

    if (parts.isEmpty) {
      parts.add(track.id.trim().isNotEmpty ? '字幕 ${track.id.trim()}' : '字幕');
    }

    if (codecBadge.isNotEmpty) {
      final joinedLower = parts.join(' ').toLowerCase();
      final badgeLower = codecBadge.toLowerCase();
      final alreadyHasBadge = isPgs && !supportsPgsDecoder
          ? joinedLower.contains('内核不支持')
          : RegExp(
              '(?<![a-z])${RegExp.escape(badgeLower)}(?![a-z])',
              caseSensitive: false,
            ).hasMatch(joinedLower);
      if (!alreadyHasBadge) {
        parts.add(codecBadge);
      }
    }

    if (track.isExternal && !parts.any((p) => p.contains('外挂'))) {
      parts.add('外挂');
    }

    return parts.join(' · ');
  }

  static bool _titleAlreadyExpressesLanguage(String title, String langLabel) {
    if (title.isEmpty) return false;
    if (title.contains(langLabel)) return true;
    if (langLabel == '中文' &&
        (title.contains('简体') ||
            title.contains('简中') ||
            title.contains('繁体') ||
            title.contains('繁中') ||
            title.contains('中字') ||
            title.contains('中英') ||
            title.contains('双语') ||
            title.contains('国语'))) {
      return true;
    }
    if (langLabel == '简体中文' &&
        (title.contains('简体') ||
            title.contains('简中') ||
            title.contains('简英'))) {
      return true;
    }
    if (langLabel == '繁体中文' &&
        (title.contains('繁体') ||
            title.contains('繁中') ||
            title.contains('繁英') ||
            title.contains('繁體'))) {
      return true;
    }
    if (langLabel == '英文' &&
        (title.contains('英语') || title.toLowerCase().contains('english'))) {
      return true;
    }
    return false;
  }

  static String _normalizeLanguageLabel(String raw) {
    final trimmed = raw.trim();
    if (trimmed.isEmpty) return '';
    final lower = trimmed.toLowerCase();
    if (lower == 'und' || lower == 'unknown' || lower == 'auto') return '';
    if (_simplifiedZhRegex.hasMatch(trimmed)) return '简体中文';
    if (_traditionalZhRegex.hasMatch(trimmed)) return '繁体中文';
    if (_generalZhRegex.hasMatch(trimmed)) return '中文';
    if (_englishRegex.hasMatch(trimmed)) return '英文';
    if (_japaneseRegex.hasMatch(trimmed)) return '日语';
    if (_koreanRegex.hasMatch(trimmed)) return '韩语';
    if (RegExp(r'^(?:fre|fra|fr|french)$').hasMatch(lower)) return '法语';
    if (RegExp(r'^(?:ger|deu|de|german)$').hasMatch(lower)) return '德语';
    if (RegExp(r'^(?:spa|es|spanish)$').hasMatch(lower)) return '西班牙语';
    if (RegExp(r'^(?:rus|ru|russian)$').hasMatch(lower)) return '俄语';
    if (RegExp(r'^(?:ita|it|italian)$').hasMatch(lower)) return '意大利语';
    if (RegExp(r'^(?:por|pt|portuguese)$').hasMatch(lower)) return '葡萄牙语';
    if (RegExp(r'^(?:ara|ar|arabic)$').hasMatch(lower)) return '阿拉伯语';
    return trimmed;
  }

  static String _codecBadge(
    SubtitleTrackDescriptor track, {
    required bool isPgs,
    required bool supportsPgsDecoder,
  }) {
    if (isPgs) {
      return supportsPgsDecoder ? 'PGS' : 'PGS(内核不支持)';
    }
    final probe = '${track.codec} ${track.decoder} ${track.sourceUrl}'
        .toLowerCase();
    if (probe.contains('dvd_subtitle') ||
        probe.contains('dvdsub') ||
        probe.contains('vobsub') ||
        probe.contains('s_vobsub') ||
        probe.contains('.idx')) {
      return 'VobSub';
    }
    if (probe.contains('dvb_subtitle') || probe.contains('dvbsub')) {
      return 'DVB';
    }
    if (probe.contains('xsub')) return 'XSUB';
    if (RegExp(r'(?:(?<![a-z])(?:ass|ssa)(?![a-z])|\.(?:ass|ssa)(?:$|[?#]))')
        .hasMatch(probe)) {
      return 'ASS';
    }
    if (probe.contains('webvtt') ||
        RegExp(r'(?:(?<![a-z])vtt(?![a-z])|\.vtt(?:$|[?#]))').hasMatch(probe)) {
      return 'VTT';
    }
    if (probe.contains('mov_text') || probe.contains('tx3g')) return 'TX3G';
    if (probe.contains('subrip') ||
        RegExp(r'(?:(?<![a-z])srt(?![a-z])|\.srt(?:$|[?#]))').hasMatch(probe)) {
      return 'SRT';
    }
    return '';
  }

  static bool isSubtitleFileName(String fileName) {
    return _subtitleExtRegex.hasMatch(fileName.trim());
  }

  static String inferLanguageFromFileName(String fileName) {
    final trimmed = fileName.trim();
    if (trimmed.isEmpty) return '';
    if (_simplifiedZhRegex.hasMatch(trimmed)) return 'zh-Hans';
    if (_traditionalZhRegex.hasMatch(trimmed)) return 'zh-Hant';
    if (_generalZhRegex.hasMatch(trimmed)) return 'zh';
    if (_englishRegex.hasMatch(trimmed)) return 'en';
    if (_japaneseRegex.hasMatch(trimmed)) return 'ja';
    if (_koreanRegex.hasMatch(trimmed)) return 'ko';
    return '';
  }

  /// Extracts parent directory path (normalized without trailing slash) from a
  /// cloud file path such as `/Oppenheimer/Subs/zh.srt` -> `/Oppenheimer/Subs`.
  static String parentDirOfPath(String path) {
    final normalized = _normalizeDirPath(path);
    if (normalized.isEmpty) return '';
    final idx = normalized.lastIndexOf('/');
    if (idx <= 0) return '';
    return normalized.substring(0, idx);
  }

  static List<ShareSubtitleCandidate> matchSiblingSubtitles({
    required String videoFileName,
    required String videoParentDir,
    required int totalVideoCountInDir,
    required int totalVideoCountInShare,
    required List<ShareSubtitleCandidate> subtitles,
    int maxResults = 6,
  }) {
    if (subtitles.isEmpty || maxResults <= 0) return const [];

    final videoDir = _normalizeDirPath(videoParentDir);
    final videoStem = _stripExtension(videoFileName).toLowerCase();
    final videoEp = _extractEpisodeKey(videoStem);
    final isSingleVideoDir = totalVideoCountInDir <= 1;
    final isSingleVideoShare = totalVideoCountInShare <= 1;

    final matched = <({ShareSubtitleCandidate candidate, int rank})>[];

    for (final sub in subtitles) {
      if (!isSubtitleFileName(sub.fileName)) continue;
      final subDir = _normalizeDirPath(
        sub.parentDir.isNotEmpty ? sub.parentDir : parentDirOfPath(sub.path),
      );

      final isSameDir = subDir == videoDir;
      final isUnderVideoSubs = _isSubsSubdirOf(subDir, videoDir);
      final inScope = isSameDir || isUnderVideoSubs || isSingleVideoShare;
      if (!inScope) continue;

      final subStem = _stripExtension(sub.fileName).toLowerCase();
      final subCleanBase = _stripTrailingSubTags(subStem);
      final subEp = _extractEpisodeKey(subStem);

      // Reject explicit episode number mismatch (e.g., S01E02 subtitle for S01E01).
      if (videoEp != null && subEp != null && videoEp != subEp) {
        continue;
      }

      final exactOrPrefixStemMatch =
          videoStem.isNotEmpty &&
          subCleanBase.isNotEmpty &&
          (subCleanBase == videoStem ||
              subStem.startsWith(videoStem) ||
              (subCleanBase.length >= 2 && videoStem.startsWith(subCleanBase)));
      final episodeMatch = videoEp != null && subEp != null && videoEp == subEp;
      final singleMovieFallback =
          (isSingleVideoDir && (isSameDir || isUnderVideoSubs)) ||
          isSingleVideoShare;

      if (!exactOrPrefixStemMatch && !episodeMatch && !singleMovieFallback) {
        continue;
      }

      final inferredLang = inferLanguageFromFileName(sub.fileName);
      final desc = SubtitleTrackDescriptor(
        title: sub.fileName,
        language: inferredLang,
        isExternal: true,
        sourceUrl: sub.fileName,
      );
      var rank = _scoreTrack(desc, supportsPgsDecoder: true);
      if (exactOrPrefixStemMatch) rank += 80;
      if (episodeMatch) rank += 60;
      if (isSameDir) rank += 20;
      matched.add((candidate: sub, rank: rank));
    }

    matched.sort((a, b) {
      final cmp = b.rank.compareTo(a.rank);
      if (cmp != 0) return cmp;
      return a.candidate.fileName.compareTo(b.candidate.fileName);
    });

    return matched.take(maxResults).map((e) => e.candidate).toList();
  }

  static String _normalizeDirPath(String dir) {
    var normalized = dir.trim().replaceAll('\\', '/');
    while (normalized.startsWith('/')) {
      normalized = normalized.substring(1);
    }
    while (normalized.endsWith('/')) {
      normalized = normalized.substring(0, normalized.length - 1);
    }
    return normalized.toLowerCase();
  }

  static bool _isSubsSubdirOf(String subDir, String videoDir) {
    if (subDir.isEmpty) return false;
    final String relative;
    if (videoDir.isEmpty) {
      relative = subDir;
    } else if (subDir.startsWith('$videoDir/')) {
      relative = subDir.substring(videoDir.length + 1);
    } else {
      return false;
    }
    if (relative.isEmpty) return false;
    final segments = relative.split('/').where((s) => s.isNotEmpty).toList();
    return segments.isNotEmpty && _subsDirSegmentRegex.hasMatch(segments.first);
  }

  static String _stripExtension(String fileName) {
    final trimmed = fileName.trim();
    final dot = trimmed.lastIndexOf('.');
    return dot > 0 ? trimmed.substring(0, dot) : trimmed;
  }

  static String _stripTrailingSubTags(String stem) {
    var current = stem.trim();
    for (var i = 0; i < 4; i++) {
      final next = current.replaceFirst(_trailingSubTagRegex, '').trim();
      if (next == current || next.isEmpty) break;
      current = next;
    }
    return current;
  }

  static String? _extractEpisodeKey(String stem) {
    final se = _episodeSeasonRegex.firstMatch(stem);
    if (se != null) {
      final s = int.tryParse(se.group(1) ?? '');
      final e = int.tryParse(se.group(2) ?? '');
      if (s != null && e != null) return 's${s}e$e';
    }
    final ep = _episodeNumRegex.firstMatch(stem);
    if (ep != null) {
      final numStr = ep.group(1) ?? ep.group(2) ?? '';
      final e = int.tryParse(numStr);
      if (e != null) return 'e$e';
    }
    return null;
  }

  static bool isBinarySubtitlePayload({
    String? fileName,
    required List<int> bytes,
  }) {
    final lowerName = (fileName ?? '').trim().toLowerCase();
    if (lowerName.endsWith('.sup') || lowerName.endsWith('.idx')) {
      return true;
    }

    // Valid UTF-16 LE / BE BOM is text, never binary (even though ASCII bytes
    // in UTF-16 contain 50% NUL bytes).
    if (bytes.length >= 2 &&
        ((bytes[0] == 0xFF && bytes[1] == 0xFE) ||
            (bytes[0] == 0xFE && bytes[1] == 0xFF))) {
      return false;
    }

    // PGS (.sup) magic 'PG' (0x50 0x47)
    final isKnownTextExt =
        lowerName.endsWith('.srt') ||
        lowerName.endsWith('.ass') ||
        lowerName.endsWith('.ssa') ||
        lowerName.endsWith('.vtt') ||
        lowerName.endsWith('.lrc');
    if (!isKnownTextExt &&
        bytes.length >= 2 &&
        bytes[0] == 0x50 &&
        bytes[1] == 0x47) {
      return true;
    }

    // MPEG-PS / VobSub pack header 0x00 0x00 0x01
    if (bytes.length >= 3 &&
        bytes[0] == 0x00 &&
        bytes[1] == 0x00 &&
        bytes[2] == 0x01) {
      return true;
    }

    if (bytes.isEmpty) return false;
    final sampleLen = bytes.length < 4096 ? bytes.length : 4096;
    var nulCount = 0;
    for (var i = 0; i < sampleLen; i++) {
      if (bytes[i] == 0) nulCount++;
    }
    return nulCount * 10 > sampleLen;
  }

  static bool looksLikeHtmlOrJsonErrorPayload(List<int> bytes) {
    if (bytes.isEmpty) return false;
    final sample = bytes.length > 1024 ? bytes.sublist(0, 1024) : bytes;
    final text = utf8
        .decode(sample, allowMalformed: true)
        .trimLeft()
        .toLowerCase();
    if (text.startsWith('<!doctype html') ||
        text.startsWith('<html') ||
        text.startsWith('<head') ||
        text.startsWith('<body') ||
        text.startsWith('<title>') ||
        text.startsWith('<script')) {
      return true;
    }
    if (text.startsWith('{') &&
        (text.contains('"code"') ||
            text.contains('"errno"') ||
            text.contains('"error"') ||
            text.contains('"errcode"') ||
            text.contains('"message"') ||
            text.contains('"msg"') ||
            text.contains('"status"'))) {
      return true;
    }
    return false;
  }

  static ({Uint8List bytes, String contentType, bool isBinary})
  normalizeExternalSubtitlePayload({
    String? fileName,
    required List<int> bytes,
  }) {
    final binary = isBinarySubtitlePayload(fileName: fileName, bytes: bytes);
    if (binary) {
      return (
        bytes: Uint8List.fromList(bytes),
        contentType: 'application/octet-stream',
        isBinary: true,
      );
    }
    final decodedText = CupoTextDecoder.decodeBytes(bytes);
    final isVtt =
        (fileName ?? '').trim().toLowerCase().endsWith('.vtt') ||
        decodedText.trimLeft().startsWith('WEBVTT');
    return (
      bytes: Uint8List.fromList(utf8.encode(decodedText)),
      contentType: isVtt
          ? 'text/vtt; charset=utf-8'
          : 'text/plain; charset=utf-8',
      isBinary: false,
    );
  }
}
