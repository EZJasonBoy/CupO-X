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

  static final RegExp _seasonEpisodePattern = RegExp(
    r'(?<![A-Za-z0-9])S\s*\d{1,2}\s*[._\-\s]*E\s*(\d{1,4})(?![0-9])',
    caseSensitive: false,
  );
  static final RegExp _chineseEpisodePattern = RegExp(
    r'第\s*0*(\d{1,4})\s*[集话話期]',
  );
  static final RegExp _episodePrefixPattern = RegExp(
    r'(?<![A-Za-z0-9])(?:EP|E)\s*[._\-\s]*0*(\d{1,4})(?![0-9])',
    caseSensitive: false,
  );
  static final RegExp _bareNumberPattern = RegExp(r'^0*(\d{1,4})(?=\D|$)');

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
    final ownText = '${episode.panFileName} ${episode.name}'.toLowerCase();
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

  /// Extracts the episode number from an expanded share file.
  ///
  /// Looks at `SxxEyy`, `第 N 集/话/期`, `EPxx`, then a bare numeric stem such
  /// as `01.mp4` (used by the second 1080P share). Returns null for extras
  /// (trailers, NFO leftovers, …) that do not name an episode.
  static int? episodeNumberFor(PlayEpisode episode) {
    final texts = <String>[
      if (episode.panFileName.trim().isNotEmpty) episode.panFileName,
      if (episode.name.trim().isNotEmpty) episode.name,
      if (episode.panPath.trim().isNotEmpty) episode.panPath,
    ];
    for (final text in texts) {
      final seasonEpisode =
          _seasonEpisodePattern.firstMatch(text) ??
          _chineseEpisodePattern.firstMatch(text) ??
          _episodePrefixPattern.firstMatch(text);
      if (seasonEpisode != null) {
        final number = int.tryParse(seasonEpisode.group(1)!);
        if (number != null) return number;
      }
    }

    final fileName = episode.panFileName.trim().isNotEmpty
        ? episode.panFileName.trim()
        : episode.name.trim();
    if (fileName.isEmpty) return null;
    final stem = fileName.replaceFirst(_fileExtension, '').trim();
    final bare = _bareNumberPattern.firstMatch(stem);
    if (bare != null) return int.tryParse(bare.group(1)!);
    return null;
  }

  /// Splits [source] by quality tier when it contains duplicate episodes from
  /// different releases. Returns `[source]` unchanged when no duplicates exist.
  static List<PlaySource> groupSource(PlaySource source) {
    if (source.episodes.length < 2) return [source];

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
      final key = '${season ?? ''}#$number';
      if (!seenKeys.add(key)) hasDuplicate = true;
      candidates.add(
        _Candidate(
          episode: episode,
          season: season,
          number: number,
          version: versionLabelFor(episode),
          shareKey: episode.url.trim(),
          order: i,
          episodeKey: key,
        ),
      );
    }

    if (!hasDuplicate) return [source];

    final buckets = <String, List<_Candidate>>{};
    for (final candidate in candidates) {
      buckets.putIfAbsent(candidate.version, () => []).add(candidate);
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
      if (chosen.isEmpty) continue;
      result.add(
        PlaySource(
          name: '$baseName · $version',
          episodes: List<PlayEpisode>.unmodifiable(chosen),
        ),
      );
    }
    if (misc.isNotEmpty) {
      result.add(
        PlaySource(
          name: '$baseName · 其他',
          episodes: List<PlayEpisode>.unmodifiable(misc),
        ),
      );
    }
    return result.isEmpty ? [source] : result;
  }

  /// Finds [episodeName] in the (possibly regrouped) [vod].
  ///
  /// Grouping changes route indices, so a stored watch history that only kept
  /// the old route and episode positions can point at the wrong release (or
  /// out of range). Matching the saved episode name relocates it exactly;
  /// returns null when the name cannot be found so callers can fall back to
  /// clamped indices.
  static ({int routeIndex, int episodeIndex})? locateEpisode(
    VodItem vod,
    String episodeName,
  ) {
    final wanted = episodeName.trim();
    if (wanted.isEmpty) return null;
    for (var pass = 0; pass < 2; pass++) {
      for (var r = 0; r < vod.playSources.length; r++) {
        final episodes = vod.playSources[r].episodes;
        for (var i = 0; i < episodes.length; i++) {
          final candidate = pass == 0
              ? episodes[i].name
              : episodes[i].panFileName;
          if (candidate.trim() == wanted) {
            return (routeIndex: r, episodeIndex: i);
          }
        }
      }
    }
    return null;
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

  /// For one quality tier, picks one file per (season, episode). The share
  /// that covers the most distinct episodes in this tier wins; the next best
  /// share only fills gaps it leaves. This prefers a complete 8-episode 1080P
  /// release over a partial 6-episode one, without mixing the two.
  static List<PlayEpisode> _chooseOnePerEpisode(List<_Candidate> bucket) {
    final coverage = <String, Set<String>>{};
    final firstOrder = <String, int>{};
    for (final candidate in bucket) {
      coverage
          .putIfAbsent(candidate.shareKey, () => <String>{})
          .add(candidate.episodeKey);
      firstOrder.putIfAbsent(candidate.shareKey, () => candidate.order);
    }
    final shareOrder = coverage.keys.toList()
      ..sort((a, b) {
        final byCoverage = coverage[b]!.length.compareTo(coverage[a]!.length);
        if (byCoverage != 0) return byCoverage;
        return firstOrder[a]!.compareTo(firstOrder[b]!);
      });
    final shareRank = <String, int>{
      for (var i = 0; i < shareOrder.length; i++) shareOrder[i]: i,
    };

    final byEpisode = <String, List<_Candidate>>{};
    for (final candidate in bucket) {
      byEpisode.putIfAbsent(candidate.episodeKey, () => []).add(candidate);
    }
    final episodeKeys = byEpisode.keys.toList()
      ..sort((a, b) {
        final left = byEpisode[a]!.first;
        final right = byEpisode[b]!.first;
        final season = (left.season ?? -1).compareTo(right.season ?? -1);
        if (season != 0) return season;
        final number = left.number.compareTo(right.number);
        if (number != 0) return number;
        return left.order.compareTo(right.order);
      });

    final chosen = <PlayEpisode>[];
    for (final key in episodeKeys) {
      final candidates = byEpisode[key]!;
      candidates.sort((a, b) {
        final rank = shareRank[a.shareKey]!.compareTo(shareRank[b.shareKey]!);
        if (rank != 0) return rank;
        return a.order.compareTo(b.order);
      });
      chosen.add(candidates.first.episode);
    }
    return chosen;
  }
}

class _Candidate {
  const _Candidate({
    required this.episode,
    required this.season,
    required this.number,
    required this.version,
    required this.shareKey,
    required this.order,
    required this.episodeKey,
  });

  final PlayEpisode episode;
  final int? season;
  final int number;
  final String version;
  final String shareKey;
  final int order;
  final String episodeKey;
}
