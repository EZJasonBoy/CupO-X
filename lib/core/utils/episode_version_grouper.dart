import '../models/vod_item.dart';
import 'season_matcher.dart';

/// Splits a flat list of expanded cloud-share files into one [PlaySource] per
/// quality tier (4K 2160P / 1080P / 720P / 480P / MP4 …).
///
/// A share can contain several releases of the same episode (4K, 1080P and
/// MP4 side by side). Leaving them in one flat list makes consecutive playback
/// jump from `S05E01 2160p` to `S05E01 1080p` instead of `S05E02`. This class
/// only groups when duplicate episode numbers are actually present, so normal
/// single-release sources are returned untouched.
class EpisodeVersionGrouper {
  EpisodeVersionGrouper._();

  static final RegExp _pathSeparator = RegExp(r'[\\/]+');
  static const _numberEnd = r'(?!\d|[pi](?![a-z0-9]))';
  static final RegExp _seasonEpisodePattern = RegExp(
    r'(?<![a-z0-9])S\s*\d{1,2}[._\s-]*E\s*(\d{1,4})'
    '$_numberEnd',
    caseSensitive: false,
  );
  static final RegExp _chineseEpisodePattern = RegExp(
    r'第\s*0*(\d{1,4})\s*[集话話期]',
  );
  static final RegExp _episodePrefixPattern = RegExp(
    r'(?<![a-z0-9])(?:EP([._\s-]*)0*(\d{1,4})'
    r'|(?<![a-z]-)E(?:0*(\d{1,4})|[_\s-]+0*(\d{1,3})))'
    '$_numberEnd',
    caseSensitive: false,
  );
  static final RegExp _bareNumberPattern = RegExp(
    r'^0*(\d{1,4})(?!\d|[pi](?![a-z0-9])|k\b)',
    caseSensitive: false,
  );
  static final RegExp _episodeRangeDirPattern = RegExp(
    r'(?:S\d{1,2}\s*[._-]?\s*)?EP?\s*[._-]?\s*\d{1,4}\s*[-~～—–至到]\s*(?:EP?)?\s*\d{1,4}'
    r'|第\s*\d{1,4}\s*[集话話期]?\s*[-~～—–至到]\s*第?\s*\d{1,4}\s*[集话話期]'
    r'|全\s*\d{1,4}\s*[集话話期]'
    r'|(?<!\d)\d{1,4}\s*[-~～—–至到]\s*\d{1,4}(?!\d)',
    caseSensitive: false,
  );

  static const String _uhdLabel = '4K 2160P';
  static const String _p1080Label = '1080P';
  static const String _p720Label = '720P';
  static const String _p480Label = '480P';
  static const String _mp4Label = 'MP4';
  static const String _mkvLabel = 'MKV';
  static const String _otherLabel = '原画';

  static final RegExp _uhdToken = RegExp(r'(?<![a-z0-9])4k(?![a-z0-9])');
  static final RegExp _token2160 = RegExp(r'(?<![0-9])2160(?:[pi])?(?![0-9])');
  static final RegExp _token1080 = RegExp(r'(?<![0-9])1080(?:[pi])?(?![0-9])');
  static final RegExp _token720 = RegExp(r'(?<![0-9])720(?:[pi])?(?![0-9])');
  static final RegExp _token480 = RegExp(r'(?<![0-9])480(?:[pi])?(?![0-9])');
  static final RegExp _fileExtension = RegExp(r'\.([A-Za-z0-9]{1,5})$');

  /// Returns the human-facing version label used for the quality category.
  ///
  /// The file's own name takes precedence over parent directories so a 1080P
  /// file in a `4K专区` folder is not mislabelled as 4K. HDR/Atmos tags are
  /// deliberately ignored: the same 4K release can have those tags on only
  /// part of its episodes.
  static String versionLabelFor(PlayEpisode episode) {
    final ownText = _ownText(episode);
    final fromOwn = _resolutionLabel(ownText);
    if (fromOwn != null) return fromOwn;

    final fromPath = _resolutionLabel(episode.panPath.toLowerCase());
    if (fromPath != null) return fromPath;

    final fileName = episode.panFileName.isNotEmpty
        ? episode.panFileName
        : episode.name;
    final match = _fileExtension.firstMatch(fileName.trim());
    final ext = match == null ? '' : match.group(1)!.toLowerCase();
    if (ext == 'mp4' || ext == 'm4v') return _mp4Label;
    if (ext == 'mkv') return _mkvLabel;
    return _otherLabel;
  }

  static String _basename(String name) =>
      name.split(_pathSeparator).last.trim();

  static bool _isYear(int number) => number >= 1900 && number <= 2099;

  static Iterable<int> _explicitNumbers(String text) sync* {
    for (final match in _seasonEpisodePattern.allMatches(text)) {
      yield int.parse(match[1]!);
    }
    for (final match in _chineseEpisodePattern.allMatches(text)) {
      yield int.parse(match[1]!);
    }
    for (final match in _episodePrefixPattern.allMatches(text)) {
      final number = int.parse(match[2] ?? match[3] ?? match[4]!);
      if (match[1]?.isNotEmpty == true && _isYear(number)) continue;
      yield number;
    }
  }

  /// A numbered file always wins over the collection or episode enclosing it.
  static int? episodeNumberFor(PlayEpisode episode) {
    for (final name in {
      _basename(episode.panFileName),
      _basename(episode.name),
    }) {
      if (name.isEmpty) continue;
      final explicit = _explicitNumbers(name).firstOrNull;
      if (explicit != null) return explicit;
      final stem = name.replaceFirst(_fileExtension, '').trim();
      final bare = _bareNumberPattern.firstMatch(stem);
      if (bare != null) {
        final number = int.parse(bare[1]!);
        if (!_isYear(number)) return number;
      }
    }

    final segments = episode.panPath.split(_pathSeparator);
    for (var i = segments.length - 2; i >= 0; i--) {
      final dir = segments[i];
      if (_episodeRangeDirPattern.hasMatch(dir)) continue;
      final numbers = _explicitNumbers(dir).toSet();
      if (numbers.length == 1) return numbers.single;
    }
    return null;
  }

  static final RegExp _partPattern = RegExp(
    r'[(（\[【]\s*([上中下])\s*[)）\]】]|([上中下])[集期部]'
    r'|(?:第\s*\d+\s*[集话話期]|EP?[._\s-]*\d+)[._\s-]*([上中下])(?=$|[\s._\-（(【\[])'
    r'|(?<![a-z0-9])(?:part|pt)\.?\s*([1-9]\d?|[ab])(?![a-z0-9])',
    caseSensitive: false,
  );
  static final RegExp _extraPattern = RegExp(
    r'加更|特别[篇版]|纯享|花絮|番外|特辑|先导|超前企划|抢先看|未播|彩蛋|幕后|直拍',
  );

  static String _partTagFor(String text) {
    final match = _partPattern.firstMatch(text);
    final part = switch (match?[4]) {
      null => match?[1] ?? match?[2] ?? match?[3] ?? '',
      'a' => 'part1',
      'b' => 'part2',
      final n => 'part$n',
    };
    final extra = _extraPattern.firstMatch(text)?[0];
    if (extra == null) return part;
    return (extra == '特别版' ? '特别篇' : extra) + part;
  }

  static int _partRank(String part) => switch (part) {
    '' => 0,
    '上' => 1,
    '中' => 2,
    '下' => 3,
    _ when part.startsWith('part') => 3 + int.parse(part.substring(4)),
    _ => 103,
  };

  static String _ownText(PlayEpisode episode) {
    final file = _basename(episode.panFileName);
    final name = _basename(episode.name);
    return (file == name ? file : '$file $name').toLowerCase();
  }

  /// Splits [source] by quality tier when it contains duplicate episodes from
  /// different releases. Returns `[source]` unchanged when no duplicates exist.
  static List<PlaySource> groupSource(PlaySource source) {
    if (source is _GroupedSource || source.episodes.length < 2) return [source];

    final candidates = <_Candidate>[];
    final misc = <PlayEpisode>[];
    final seenKeys = <String>{};
    var hasDuplicate = false;

    for (var i = 0; i < source.episodes.length; i++) {
      final episode = source.episodes[i];
      if (!episode.isExpandedPanFile) {
        misc.add(episode);
        continue;
      }
      final number = episodeNumberFor(episode);
      if (number == null) {
        misc.add(episode);
        continue;
      }
      final season = _seasonOf(episode);
      final own = _ownText(episode);
      final candidate = _Candidate(
        episode: episode,
        season: season,
        number: number,
        ownText: own,
        part: _partTagFor(own),
        order: i,
      );
      if (!seenKeys.add(candidate.episodeKey)) hasDuplicate = true;
      candidates.add(candidate);
    }

    if (!hasDuplicate) return [source];

    final buckets = <String, List<_Candidate>>{};
    for (final candidate in candidates) {
      final version = versionLabelFor(candidate.episode);
      buckets.putIfAbsent(version, () => []).add(candidate);
    }
    final versionNames = buckets.keys.toList()
      ..sort((a, b) {
        final rank = _versionRank(a).compareTo(_versionRank(b));
        return rank != 0 ? rank : a.compareTo(b);
      });

    final baseName = source.name.trim().isEmpty ? '播放源' : source.name.trim();
    final result = <PlaySource>[];
    for (final version in versionNames) {
      final chosen = _chooseOnePerEpisode(buckets[version]!);
      if (buckets.length == 1 &&
          misc.isEmpty &&
          chosen.length == source.episodes.length) {
        return [source];
      }
      result.add(_GroupedSource('$baseName · $version', chosen));
    }
    if (misc.isNotEmpty) result.add(_GroupedSource('$baseName · 其他', misc));
    return result;
  }

  static final RegExp _videoExtension = RegExp(
    r'\.(?:mkv|mp4|m4v|ts|avi|mov|flv|webm)$',
  );
  static final RegExp _spaces = RegExp(r'\s+');

  static String _normalizedName(String name) => name
      .trim()
      .toLowerCase()
      .replaceFirst(_videoExtension, '')
      .replaceAll(_spaces, ' ')
      .trim();

  /// Try the saved route first. A quality split can move the target elsewhere.
  static ({int routeIndex, int episodeIndex})? locateEpisode(
    VodItem vod,
    String episodeName, {
    int? preferredRouteIndex,
    String? episodeUrl,
  }) {
    final wanted = episodeName.trim();
    final url = episodeUrl?.trim() ?? '';
    if (wanted.isEmpty && url.isEmpty) return null;
    final routes = vod.playSources;
    final normalized = _normalizedName(wanted);
    final preferred = preferredRouteIndex;
    for (final r in [
      if (preferred != null && preferred >= 0 && preferred < routes.length)
        preferred,
      for (var i = 0; i < routes.length; i++)
        if (i != preferred) i,
    ]) {
      final index = _findEpisodeInRoute(routes[r], wanted, normalized, url);
      if (index >= 0) return (routeIndex: r, episodeIndex: index);
    }
    return null;
  }

  static int _findEpisodeInRoute(
    PlaySource source,
    String wanted,
    String normalized,
    String url,
  ) {
    final episodes = source.episodes;
    bool matchesName(PlayEpisode ep) =>
        normalized.isNotEmpty &&
        (_normalizedName(ep.name) == normalized ||
            _normalizedName(ep.panFileName) == normalized);

    if (url.isNotEmpty) {
      // All files from the same expanded share have the same URL.
      final index = episodes.indexWhere(
        (ep) =>
            ep.url.trim() == url && (!ep.isExpandedPanFile || matchesName(ep)),
      );
      if (index >= 0) return index;
    }
    if (wanted.isEmpty) return -1;
    final nameIndex = episodes.indexWhere((ep) => ep.name.trim() == wanted);
    if (nameIndex >= 0) return nameIndex;
    final fileIndex = episodes.indexWhere(
      (ep) => ep.panFileName.trim() == wanted,
    );
    return fileIndex >= 0 ? fileIndex : episodes.indexWhere(matchesName);
  }

  static int? _seasonOf(PlayEpisode episode) {
    final path = episode.panPath.trim().isNotEmpty
        ? episode.panPath
        : episode.panFileName;
    return SeasonMatcher.seasonOfPath(path);
  }

  static String? _resolutionLabel(String text) {
    if (_uhdToken.hasMatch(text) || _token2160.hasMatch(text)) {
      return _uhdLabel;
    }
    if (_token1080.hasMatch(text)) return _p1080Label;
    if (_token720.hasMatch(text)) return _p720Label;
    if (_token480.hasMatch(text)) return _p480Label;
    return null;
  }

  static int _versionRank(String version) => switch (version) {
    _uhdLabel => 0,
    _p1080Label => 1,
    _p720Label => 2,
    _p480Label => 3,
    _mp4Label => 4,
    _mkvLabel => 5,
    _ => 6,
  };

  // Missing metadata across shares is not evidence of a different release.
  // Within one share, distinct combinations are intentional alternatives.
  static bool _hasVariants(List<_Candidate> files) {
    if (files.length < 2) return false;
    String? audio;
    String? range;
    final byShare = <String, String>{};
    for (final file in files) {
      audio ??= file.audioTag;
      range ??= file.dynamicRangeTag;
      if (file.audioTag != null && file.audioTag != audio ||
          file.dynamicRangeTag != null && file.dynamicRangeTag != range) {
        return true;
      }
      final first = byShare.putIfAbsent(file.shareKey, () => file.variantKey);
      if (first != file.variantKey) return true;
    }
    return false;
  }

  /// Prefer subtitles for each file, then the most complete share in this tier.
  static List<PlayEpisode> _chooseOnePerEpisode(List<_Candidate> bucket) {
    final byEpisode = <String, List<_Candidate>>{};
    final coverage = <String, Set<(String, String)>>{};
    final subtitled = <String, Set<(String, String)>>{};
    final firstOrder = <String, int>{};
    for (final file in bucket) {
      byEpisode.putIfAbsent(file.episodeKey, () => []).add(file);
      final share = file.shareKey;
      final key = (file.episodeKey, file.variantKey);
      coverage.putIfAbsent(share, () => {}).add(key);
      if (file.hasSubtitles) subtitled.putIfAbsent(share, () => {}).add(key);
      firstOrder.putIfAbsent(share, () => file.order);
    }
    final shareOrder = coverage.keys.toList()
      ..sort((a, b) {
        final count = coverage[b]!.length.compareTo(coverage[a]!.length);
        if (count != 0) return count;
        final subs = (subtitled[b]?.length ?? 0).compareTo(
          subtitled[a]?.length ?? 0,
        );
        if (subs != 0) return subs;
        return firstOrder[a]!.compareTo(firstOrder[b]!);
      });
    final shareRank = <String, int>{
      for (var i = 0; i < shareOrder.length; i++) shareOrder[i]: i,
    };

    final episodeKeys = byEpisode.keys.toList()
      ..sort((a, b) {
        final left = byEpisode[a]!.first;
        final right = byEpisode[b]!.first;
        final season = (left.season ?? -1).compareTo(right.season ?? -1);
        if (season != 0) return season;
        final number = left.number.compareTo(right.number);
        if (number != 0) return number;
        final part = _partRank(left.part).compareTo(_partRank(right.part));
        return part != 0 ? part : left.order.compareTo(right.order);
      });

    final chosen = <PlayEpisode>[];
    for (final key in episodeKeys) {
      final files = byEpisode[key]!;
      final split = _hasVariants(files);
      // Map insertion order keeps variants and equally ranked files stable.
      final best = <String, _Candidate>{};
      for (final file in files) {
        final variant = split ? file.variantKey : '';
        final previous = best[variant];
        if (previous == null ||
            (file.hasSubtitles != previous.hasSubtitles
                ? file.hasSubtitles
                : shareRank[file.shareKey]! < shareRank[previous.shareKey]!)) {
          best[variant] = file;
        }
      }
      chosen.addAll(best.values.map((file) => file.episode));
    }
    return chosen;
  }
}

// Choosing a subtitled copy from another share can erase the evidence that
// two variants originally coexisted. Don't infer variants again from winners.
final class _GroupedSource extends PlaySource {
  _GroupedSource(String name, List<PlayEpisode> files)
    : super(name: name, episodes: List.unmodifiable(files));
}

class _Candidate {
  _Candidate({
    required this.episode,
    required this.season,
    required this.number,
    required this.ownText,
    required this.part,
    required this.order,
  });

  final PlayEpisode episode;
  final int? season;
  final int number;
  final String ownText;
  final String part;
  final int order;
  late final String episodeKey = '${season ?? ''}#$number#$part';
  late final String shareKey = episode.url.trim();
  bool get hasSubtitles => episode.panSubtitles.isNotEmpty;

  // Only inspect release tags once duplicate episode keys warrant grouping.
  late final String _path = episode.panPath.toLowerCase();
  late final String? audioTag =
      _tagFor(ownText, _audioTags) ?? _tagFor(_path, _audioTags);
  late final String? dynamicRangeTag =
      _tagFor(ownText, _rangeTags) ?? _tagFor(_path, _rangeTags);
  late final String variantKey = '${audioTag ?? ''}|${dynamicRangeTag ?? ''}';

  static final _audioTags = {
    '双语': RegExp(r'双语|多音轨'),
    '粤语': RegExp(r'粤语|粤配|港版|cantonese'),
    '国语': RegExp(r'国语|国配|中配|普通话|mandarin'),
    '原声': RegExp(r'原声|原音'),
    '英语': RegExp(r'英语|英配'),
    '日语': RegExp(r'日语|日配'),
    '韩语': RegExp(r'韩语|韩配'),
  };
  static final _rangeTags = {
    'DV': RegExp(
      r'杜比(?!全景声|音效|声道)|dolby[\s._-]*vision|(?<![a-z0-9])(?:dovi|dv)(?![a-z0-9])',
    ),
    'HDR': RegExp(r'(?<![a-z0-9])hdr(?:10[+p]?)?(?![a-z0-9])'),
    'SDR': RegExp(r'(?<![a-z0-9])sdr(?![a-z0-9])'),
  };

  static String? _tagFor(String text, Map<String, RegExp> tags) {
    for (final tag in tags.entries) {
      if (tag.value.hasMatch(text)) return tag.key;
    }
    return null;
  }
}
