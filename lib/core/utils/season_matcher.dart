/// Season-marker parsing for cloud-drive share expansion.
///
/// Source detail pages often name a title after one season while the linked
/// share also contains earlier seasons. These helpers only read explicit
/// season markers from a title or a share-relative path; they never guess
/// from episode numbering alone.
class SeasonMatcher {
  SeasonMatcher._();

  static const Map<String, int> _chineseDigitValues = {
    '零': 0,
    '〇': 0,
    '一': 1,
    '二': 2,
    '两': 2,
    '三': 3,
    '四': 4,
    '五': 5,
    '六': 6,
    '七': 7,
    '八': 8,
    '九': 9,
  };

  static const Map<String, int> _chineseUnitValues = {'十': 10, '百': 100};

  /// Explicit single-season markers: `第 5 季`, `第五季`, `S05`, `Season 5`.
  static final RegExp _seasonPattern = RegExp(
    r'第\s*([0-9０-９]+|[零〇一二两三四五六七八九十百]+)\s*季'
    r'|(?<![A-Za-z])S\s*([0-9]{1,3})(?=\s*(?:E\s*[0-9]{1,4}|[^A-Za-z0-9]|$))'
    r'|(?<![A-Za-z])Season\s*[._\-]?\s*([0-9]{1,3})(?![0-9])',
    caseSensitive: false,
  );

  /// Multi-season buckets such as `1-4季`, `第1-4季`, `S01-S04` and
  /// `Season 1-4`. They must not be mistaken for a concrete season.
  static final RegExp _seasonRangePattern = RegExp(
    r'(?:第\s*)?[0-9０-９]{1,3}\s*[-~～—–至到]\s*(?:第\s*)?[0-9０-９]{1,3}\s*季'
    r'|(?:第\s*)?[零〇一二两三四五六七八九十百]+\s*[-~～—–至到]\s*(?:第\s*)?[零〇一二两三四五六七八九十百]+\s*季'
    r'|(?<![A-Za-z])S\s*[0-9]{1,3}\s*[-~～—–至到]\s*S?\s*[0-9]{1,3}(?![0-9])'
    r'|(?<![A-Za-z])Season\s*[._\-]?\s*[0-9]{1,3}\s*[-~～—–至到]\s*[0-9]{1,3}(?![0-9])',
    caseSensitive: false,
  );

  static final RegExp _fullWidthDigits = RegExp(r'[０-９]');

  /// Returns the single season named by a title, or null when the title does
  /// not name exactly one season (e.g. `1-4季` range buckets).
  static int? seasonOfTitle(String title) {
    final text = title.trim();
    if (text.isEmpty || _seasonRangePattern.hasMatch(text)) return null;
    final numbers = <int>{};
    for (final match in _seasonPattern.allMatches(text)) {
      final number = _numberFromMatch(match);
      if (number != null) numbers.add(number);
    }
    return numbers.length == 1 ? numbers.first : null;
  }

  /// Returns the deepest explicit single-season marker in [path].
  ///
  /// The file name is checked first, then parent directories from deepest to
  /// shallowest. `1-4季` range buckets and conflicting markers make the path
  /// ambiguous and return null rather than leaking into an ancestor's label.
  static int? seasonOfPath(String path) {
    final segments = path.split(RegExp(r'[\\/]+'));
    for (var i = segments.length - 1; i >= 0; i--) {
      final segment = segments[i].trim();
      if (segment.isEmpty) continue;
      if (_seasonRangePattern.hasMatch(segment)) return null;
      final numbers = <int>{};
      for (final match in _seasonPattern.allMatches(segment)) {
        final number = _numberFromMatch(match);
        if (number != null) numbers.add(number);
      }
      if (numbers.length == 1) return numbers.first;
      if (numbers.length > 1) return null;
    }
    return null;
  }

  static int? _numberFromMatch(RegExpMatch match) {
    final raw = match.group(1) ?? match.group(2) ?? match.group(3);
    if (raw == null || raw.isEmpty) return null;
    final ascii = raw.replaceAllMapped(
      _fullWidthDigits,
      (m) => String.fromCharCode(m.group(0)!.codeUnitAt(0) - 0xFEE0),
    );
    final parsed = int.tryParse(ascii);
    if (parsed != null) return parsed;
    return _chineseNumberToInt(raw);
  }

  static int? _chineseNumberToInt(String raw) {
    var total = 0;
    var current = 0;
    for (final rune in raw.runes) {
      final ch = String.fromCharCode(rune);
      final digit = _chineseDigitValues[ch];
      if (digit != null) {
        current = digit;
        continue;
      }
      final unit = _chineseUnitValues[ch];
      if (unit == null) return null;
      if (current == 0) current = 1;
      total += current * unit;
      current = 0;
    }
    return total + current;
  }
}
