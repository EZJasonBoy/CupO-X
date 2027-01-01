import 'dart:convert';

import '../cloud/pan_resolver.dart';
import '../models/playback_models.dart';
import '../models/site_config.dart';
import '../models/vod_item.dart';
import '../utils/gbk_decoder.dart';
import '../utils/http_client.dart';
import '../utils/poster_url_sanitizer.dart';
import 'cms_source_engine.dart';
import 'jar_compat_extractor.dart';

class XbpqRule {
  XbpqRule(SiteConfig site) : fields = _decode(site.ext), base = Uri.tryParse(site.apiUrl);

  final Map fields;
  final Uri? base;
  static Map _decode(String raw) {
    try {
      final value = HttpClient.decodeLenientJson(raw, allowComments: true);
      return value is Map ? value : const {};
    } on FormatException {
      return const {};
    }
  }

  String operator [](String key) => fields[key]?.toString().trim() ?? '';
  String get home => this['主页url'].isEmpty ? base.toString() : this['主页url'];
  String get jumpPlayUrl => this['跳转播放链接'];

  Map<String, String> headers(String key) {
    final value = fields[key];
    if (value is Map) return value.map((k, v) => MapEntry('$k', '$v'));
    final raw = this[key];
    if (raw == '手机' || raw == '电脑') {
      return {'User-Agent': raw == '手机' ? HttpClient.mobileUserAgent : HttpClient.desktopUserAgent};
    }
    final out = <String, String>{};
    for (final pair in raw.split('#')) {
      final index = pair.indexOf(r'$');
      if (index > 0) {
        out[pair.substring(0, index).trim()] = pair.substring(index + 1).trim();
      }
    }
    return out;
  }

  String url(String value, {String prefix = '', String suffix = '', String? from}) {
    if (value.isEmpty) return '';
    final path = '$prefix$value$suffix'
        .replaceAll('&amp;', '&')
        .replaceAll(r'\/', '/')
        .replaceAll(r'\u002f', '/')
        .replaceAll(r'\u002F', '/');
    final relative = Uri.tryParse(path);
    final origin = Uri.tryParse(from ?? home);
    if (relative == null || origin == null) return '';
    final uri = (base?.resolveUri(origin) ?? origin).resolveUri(relative);
    return (uri.scheme == 'https' || uri.scheme == 'http') &&
            JarCompatExtractor.isSafeAuthority(uri, base)
        ? uri.toString()
        : '';
  }

  String template(
    String pattern,
    int page, {
    String id = '',
    String keyword = '',
    BrowseFilterSelection? filters,
  }) {
    const marker = '[firstPage=';
    final first = pattern.indexOf(marker);
    if (first >= 0) {
      final end = pattern.indexOf(']', first);
      if (end < 0) return '';
      pattern = page == 1
          ? pattern.substring(first + marker.length, end)
          : pattern.replaceRange(first, end + 1, '');
    }
    var path = pattern.split(';;').first;
    final args = {
      'cateId': id,
      'catePg': '$page',
      'pg': '$page',
      'wd': keyword,
      for (final key in const ['area', 'by', 'class', 'year', 'lang', 'letter'])
        key: filters?.valueForKey(key) ?? '',
    };
    for (final arg in args.entries) {
      path = path.replaceAll('{${arg.key}}', Uri.encodeComponent(arg.value));
    }
    return url(path);
  }

  String clean(String raw) {
    var text = raw
        .replaceAll(RegExp(r'<[^<>]*>'), ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&lt;', '<')
        .replaceAll('&gt;', '>')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll('&nbsp;', ' ');
    for (final word in this['替换词'].split(r'$$')) {
      final i = word.indexOf('=>');
      if (i > 0) {
        text = text.replaceAll(word.substring(0, i), word.substring(i + 2));
      }
    }
    return text.replaceAll(RegExp(r'\s+'), ' ').trim();
  }
}

class XbpqEngine {
  XbpqEngine({HttpClient? httpClient}) : _http = httpClient ?? HttpClient();
  final HttpClient _http;

  // Delimiters are literals. Never compile a publisher's rule as a regexp.
  static String extractBetween(String source, String rule) {
    for (final variant in rule.split('||')) {
      var prefix = '';
      for (final option in variant.split(r'$$')) {
        final parts = option.split('&&');
        if (parts.length < 2) {
          if (option.startsWith('http') || option.startsWith('/')) {
            prefix = option;
          }
          continue;
        }
        var cursor = 0;
        for (final part in parts.take(parts.length - 1)) {
          final offset = source.indexOf(part, cursor);
          if (offset < 0) {
            cursor = -1;
            break;
          }
          cursor = offset + part.length;
        }
        if (cursor < 0) continue;
        final end = parts.last.isEmpty ? source.length : source.indexOf(parts.last, cursor);
        if (end <= cursor) continue;
        final text = source.substring(cursor, end).trim();
        if (text.isNotEmpty) return prefix + text;
      }
    }
    return '';
  }

  // Keep both boundaries so a card can read attributes of its opening tag.
  static List<String> extractAllBetween(String source, String rule, {int maxItems = 500}) {
    final out = <String>[];
    alternatives:
    for (final option in rule.split('||').expand((s) => s.split(r'$$'))) {
      final parts = option.split('&&');
      if (parts.length < 2 || parts.first.isEmpty) continue;
      var cursor = 0;
      while (cursor < source.length && out.length < maxItems && out.length < 500) {
        final start = source.indexOf(parts.first, cursor);
        if (start < 0) break;
        cursor = start + parts.first.length;
        for (final part in parts.skip(1)) {
          final end = part.isEmpty ? source.length : source.indexOf(part, cursor);
          if (end < 0) {
            if (out.isNotEmpty) return out;
            continue alternatives;
          }
          cursor = end + part.length;
        }
        out.add(source.substring(start, cursor));
      }
      if (out.isNotEmpty) break;
    }
    return out;
  }

  Future<String> _fetchHtml(XbpqRule rule, String url) async {
    if (rule.fields.isEmpty || url.isEmpty) return '';
    final response = await _http.getBytesResponse(
      url,
      headers: rule.headers('请求头'),
      allowRedirect: (uri) => JarCompatExtractor.isSafeAuthority(uri, rule.base),
    );
    final bytes = response.data ?? const <int>[];
    SearchRequest.current?.check();
    return rule['编码'].toLowerCase().startsWith('gb')
        ? CupoTextDecoder.decodeGbk(bytes)
        : CupoTextDecoder.decodeBytes(bytes);
  }

  List<VodCategory> _categories(XbpqRule rule, String html) {
    final types = <VodCategory>[];
    void add(String name, String id) {
      if (id.isNotEmpty && name.isNotEmpty) {
        types.add(VodCategory(typeId: id, typeName: name));
      }
    }

    for (final entry in rule['分类'].split('#')) {
      final parts = entry.split(r'$').where((s) => s.isNotEmpty).toList();
      for (var i = 1; i < parts.length; i += 2) {
        add(parts[i - 1].trim(), parts[i].trim());
      }
    }
    if (types.isEmpty) {
      for (final row in extractAllBetween(html, rule['分类数组'])) {
        add(rule.clean(extractBetween(row, rule['分类标题'])), extractBetween(row, rule['分类ID']));
      }
    }
    return types;
  }

  List<VodItem> _cards(SiteConfig site, XbpqRule rule, String html, {bool search = false}) {
    String field(String key) => search && rule['搜索$key'].isNotEmpty ? rule['搜索$key'] : rule[key];
    final scope = field('二次截取');
    final body = scope.isEmpty ? html : extractBetween(html, scope);
    final items = <VodItem>[];
    final excluded = rule['过滤词'].split(r'$$').where((s) => s.isNotEmpty);
    for (final row in extractAllBetween(body, field('数组'))) {
      if (excluded.any(row.contains)) continue;
      String read(String key) => extractBetween(row, field(key));
      final title = rule.clean(read('标题'));
      final id = rule.url(read('链接'), prefix: field('链接前缀'), suffix: field('链接后缀'));
      if (title.isEmpty || id.isEmpty) continue;
      items.add(
        VodItem(
          id: id,
          siteKey: site.key,
          siteName: site.name,
          title: title,
          remarks: rule.clean(read('副标题')),
          posterUrl: PosterUrlSanitizer.sanitize(rule.url(read('图片'), prefix: field('图片前缀'))),
        ),
      );
    }
    return items;
  }

  Future<HomePageData> fetchHome(SiteConfig site) async {
    final rule = XbpqRule(site);
    final html = rule['数组'].isEmpty && rule['分类数组'].isEmpty
        ? ''
        : await _fetchHtml(rule, rule.url(rule.home));
    return HomePageData(categories: _categories(rule, html), items: _cards(site, rule, html));
  }

  Future<List<VodItem>> fetchCategory(
    SiteConfig site,
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
  }) async {
    final rule = XbpqRule(site);
    if (rule['数组'].isEmpty) return const [];
    final url = rule.template(rule['分类url'], page, id: typeId, filters: filters);
    return _cards(site, rule, await _fetchHtml(rule, url));
  }

  Future<List<VodItem>> search(SiteConfig site, String keyword, {int page = 1}) async {
    final rule = XbpqRule(site);
    if (rule['搜索数组'].isEmpty && rule['数组'].isEmpty) return const [];
    final url = rule.template(rule['搜索url'], page, keyword: keyword);
    return _cards(site, rule, await _fetchHtml(rule, url), search: true);
  }

  List<PlaySource> _sources(SiteConfig site, XbpqRule rule, String html) {
    final routes = extractAllBetween(html, rule['线路数组']);
    final section = rule['播放二次截取'];
    final body = section.isEmpty ? html : extractBetween(html, section);
    final groups = rule['播放数组'].isEmpty && (section.isNotEmpty || rule['播放列表'].isNotEmpty)
        ? [body]
        : extractAllBetween(body, rule['播放数组']);
    final sources = <PlaySource>[];
    String or(String key, String fallback) => rule[key].isEmpty ? fallback : rule[key];
    for (final (i, group) in groups.indexed) {
      final label = rule.clean(extractBetween(routes.elementAtOrNull(i) ?? '', rule['线路标题']));
      final name = label.isEmpty ? '线路${i + 1}' : label;
      final episodes = <PlayEpisode>[];
      for (final entry in extractAllBetween(group, or('播放列表', '<a&&</a>'))) {
        final title = rule.clean(extractBetween(entry, or('播放标题', '>&&<')));
        final link = CmsSourceEngine.unwrapPushUrl(extractBetween(entry, or('播放链接', 'href="&&"')));
        final url = rule.url(link, prefix: rule['播放链接前缀'], suffix: rule['播放链接后缀']);
        if (url.isEmpty) continue;
        final pan = PanResolver.parsePanUrl(url);
        episodes.add(
          PlayEpisode(
            name: title.isEmpty ? '第${episodes.length + 1}集' : title,
            url: pan?.canonicalUrl ?? url,
            passcode: pan?.passcode ?? '',
            panProvider: pan?.provider.id ?? '',
            siteKey: site.key,
            playFlag: name,
          ),
        );
      }
      if (episodes.isNotEmpty) {
        sources.add(PlaySource(name: name, episodes: episodes));
      }
    }
    if (sources.isEmpty) {
      final shares = PanResolver.extractPanLinksFromText(html);
      if (shares.isNotEmpty) {
        sources.add(
          PlaySource(
            name: '网盘',
            episodes: [
              for (final pan in shares)
                PlayEpisode(
                  name: pan.provider.displayName,
                  url: pan.canonicalUrl,
                  panProvider: pan.provider.id,
                  passcode: pan.passcode,
                  siteKey: site.key,
                  playFlag: '网盘',
                ),
            ],
          ),
        );
      }
    }
    return sources;
  }

  Future<VodItem?> fetchDetail(SiteConfig site, String vodIdOrUrl) async {
    final rule = XbpqRule(site);
    final html = await _fetchHtml(rule, rule.url(vodIdOrUrl));
    if (html.isEmpty) return null;
    String read(String key) => rule.clean(extractBetween(html, rule[key]));
    return VodItem(
      id: vodIdOrUrl,
      siteKey: site.key,
      siteName: site.name,
      title: read('详情标题'),
      content: read('简介'),
      director: read('导演'),
      actor: read('主演'),
      year: read('影片年代'),
      area: read('影片地区'),
      remarks: read('影片状态'),
      playSources: _sources(site, rule, html),
    );
  }

  static String _playerUrl(String html) {
    final marker = html.indexOf('player_aaaa');
    if (marker < 0) return '';
    final start = html.indexOf('{', marker);
    if (start < 0) return '';
    var depth = 0, end = start;
    var quoted = false;
    for (; end < html.length; end++) {
      final char = html[end];
      if (quoted && char == r'\') {
        end++;
      } else if (char == '"') {
        quoted = !quoted;
      } else if (!quoted && char == '{') {
        depth++;
      } else if (!quoted && char == '}' && --depth == 0) {
        break;
      }
    }
    if (end >= html.length) return '';
    try {
      final player = jsonDecode(html.substring(start, end + 1)) as Map;
      final url = (player['url'] ?? '').toString();
      return switch (player['encrypt'].toString()) {
        '1' => Uri.decodeComponent(url),
        '2' => Uri.decodeComponent(utf8.decode(base64Decode(url))),
        _ => url,
      };
    } on FormatException {
      return '';
    } on ArgumentError {
      return '';
    }
  }

  Future<PlayableStream?> resolvePlay(SiteConfig site, PlayEpisode episode) async {
    final rule = XbpqRule(site);
    final url = rule.url(episode.url);
    if (url.isEmpty) return null;
    final path = Uri.parse(url).path.toLowerCase();
    final direct =
        const ['.m3u8', '.mp4', '.flv', '.mkv', '.ts'].any(path.endsWith) ||
        episode.isPanLink ||
        PanResolver.isPanUrl(url) ||
        const {'1', '是', 'true'}.contains(rule['免嗅']);
    var target = url;
    if (!direct) {
      final html = await _fetchHtml(rule, url);
      final jump = extractBetween(html, rule.jumpPlayUrl);
      target = rule.url(jump.isEmpty ? _playerUrl(html) : jump, from: url);
      if (target.isEmpty) return null;
    }
    return PlayableStream(
      url: target,
      title: episode.name,
      headers: {
        'Referer': direct ? rule.home : url,
        ...rule.headers('请求头'),
        ...rule.headers('播放请求头'),
      },
    );
  }
}
