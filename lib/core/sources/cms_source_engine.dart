import 'package:xml/xml.dart';

import '../cloud/pan_resolver.dart';
import '../models/site_config.dart';
import '../models/vod_item.dart';
import '../utils/http_client.dart';
import '../utils/poster_url_sanitizer.dart';
import '../utils/title_cleaner.dart';

/// Apple CMS v10 JSON (`ac=list` / `ac=detail` / `ac=videolist` / `wd=` / `t=` / `pg=`)
/// and XML (`<rss><list>`) source engine with `vod_play_from` / `vod_play_url`
/// parsing and automatic Quark / UC cloud share link recognition.
class CmsSourceEngine {
  CmsSourceEngine({HttpClient? httpClient})
      : _http = httpClient ?? HttpClient();

  static final RegExp _htmlTagRegex = RegExp(r'<[^>]*>');
  static final RegExp _multiWhitespace = RegExp(r'\s+');

  final HttpClient _http;

  Future<HomePageData> fetchHome(SiteConfig site) async {
    if (site.type == SiteType.cmsXml) {
      final listXml = await _http.getTextWithVpnOrDirectFallback(
        _buildUrl(site.apiUrl, {'ac': 'list'}),
      );
      final baseHome = parseXmlHome(listXml, site);
      try {
        final detailXml = await _http.getTextWithVpnOrDirectFallback(
          _buildUrl(site.apiUrl, {'ac': 'videolist', 'pg': '1'}),
        );
        final detailHome = parseXmlHome(detailXml, site);
        if (detailHome.items.isNotEmpty) {
          return HomePageData(
            categories: baseHome.categories.isNotEmpty
                ? baseHome.categories
                : detailHome.categories,
            items: detailHome.items,
          );
        }
      } catch (_) {
        // Fallback to list response.
      }
      return baseHome;
    }

    final listData = await _http.getJsonWithVpnOrDirectFallback(
      _buildUrl(site.apiUrl, {'ac': 'list'}),
    );
    final baseHome = parseJsonHome(listData, site);
    final hasPosters = baseHome.items.any((e) => e.posterUrl.isNotEmpty);
    if (hasPosters && baseHome.items.isNotEmpty) {
      return baseHome;
    }

    try {
      final detailData = await _http.getJsonWithVpnOrDirectFallback(
        _buildUrl(site.apiUrl, {'ac': 'detail', 'pg': '1'}),
      );
      final detailHome = parseJsonHome(detailData, site);
      if (detailHome.items.isNotEmpty) {
        return HomePageData(
          categories: baseHome.categories.isNotEmpty
              ? baseHome.categories
              : detailHome.categories,
          items: detailHome.items,
        );
      }
    } catch (_) {
      // Fallback to list items.
    }
    return baseHome;
  }

  Future<List<VodItem>> fetchCategory(
    SiteConfig site,
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
  }) async {
    Future<List<VodItem>> fetchSinglePage(int p) async {
      final extraParams = <String, String>{
        if (filters?.year.isNotEmpty == true) 'year': filters!.year,
        if (filters?.area.isNotEmpty == true) 'area': filters!.area,
        if (filters?.genreClass.isNotEmpty == true) 'class': filters!.genreClass,
        if (filters?.sortBy.isNotEmpty == true) 'by': filters!.sortBy,
      };
      if (site.type == SiteType.cmsXml) {
        final xml = await _http.getTextWithVpnOrDirectFallback(
          _buildUrl(site.apiUrl, {
            'ac': 'videolist',
            't': typeId,
            'pg': '$p',
            ...extraParams,
          }),
        );
        return parseXmlHome(xml, site).items;
      }

      final json = await _http.getJsonWithVpnOrDirectFallback(
        _buildUrl(site.apiUrl, {
          'ac': 'detail',
          't': typeId,
          'pg': '$p',
          ...extraParams,
        }),
      );
      return parseJsonHome(json, site).items;
    }

    final firstPageItems = await fetchSinglePage(page);
    if (filters == null || filters.isEmpty) {
      return firstPageItems;
    }

    var filtered = firstPageItems.where(filters.matchesVod).toList();
    // Many MacCMS v10 JSON endpoints ignore `area`/`class`/`year` query params;
    // when page 1 shrinks below 10 after local matching, scan up to 2 more pages
    // so filtered results stay rich.
    if (page == 1 && filtered.length < 10 && firstPageItems.isNotEmpty) {
      final seenIds = filtered.map((e) => e.id).toSet();
      for (var extraPage = 2; extraPage <= 3; extraPage++) {
        try {
          final more = await fetchSinglePage(extraPage);
          if (more.isEmpty) break;
          for (final item in more.where(filters.matchesVod)) {
            if (seenIds.add(item.id)) {
              filtered.add(item);
            }
          }
          if (filtered.length >= 12) break;
        } catch (_) {
          break;
        }
      }
    }

    if (filters.sortBy.isNotEmpty) {
      filtered.sort(
        (a, b) => BrowseFilterSelection.compareForSort(a, b, filters.sortBy),
      );
    }
    return filtered;
  }

  Future<List<VodItem>> search(
    SiteConfig site,
    String keyword, {
    int page = 1,
  }) async {
    final kw = keyword.trim();
    if (kw.isEmpty) return const [];

    if (site.type == SiteType.cmsXml) {
      final xml = await _http.getTextWithVpnOrDirectFallback(
        _buildUrl(site.apiUrl, {
          'ac': 'videolist',
          'wd': kw,
          'pg': '$page',
        }),
      );
      return parseXmlHome(xml, site).items;
    }

    final json = await _http.getJsonWithVpnOrDirectFallback(
      _buildUrl(site.apiUrl, {
        'ac': 'detail',
        'wd': kw,
        'pg': '$page',
      }),
    );
    return parseJsonHome(json, site).items;
  }

  Future<VodItem?> fetchDetail(SiteConfig site, String vodId) async {
    if (vodId.trim().isEmpty) return null;

    if (site.type == SiteType.cmsXml) {
      final xml = await _http.getTextWithVpnOrDirectFallback(
        _buildUrl(site.apiUrl, {'ac': 'videolist', 'ids': vodId}),
      );
      final items = parseXmlHome(xml, site).items;
      return items.isNotEmpty ? items.first : null;
    }

    final json = await _http.getJsonWithVpnOrDirectFallback(
      _buildUrl(site.apiUrl, {'ac': 'detail', 'ids': vodId}),
    );
    final items = parseJsonHome(json, site).items;
    return items.isNotEmpty ? items.first : null;
  }

  // ---------------------------------------------------------------------------
  // Pure Parsers (exposed for offline unit testing)
  // ---------------------------------------------------------------------------

  HomePageData parseJsonHome(dynamic decoded, SiteConfig site) {
    if (decoded is! Map) return const HomePageData();

    final categories = <VodCategory>[];
    final rawClass = decoded['class'];
    if (rawClass is List) {
      for (final c in rawClass) {
        if (c is! Map) continue;
        final id = (c['type_id'] ?? '').toString().trim();
        final name = (c['type_name'] ?? '').toString().trim();
        if (id.isNotEmpty && name.isNotEmpty) {
          categories.add(VodCategory(typeId: id, typeName: name));
        }
      }
    }

    final items = <VodItem>[];
    final rawList = decoded['list'];
    if (rawList is List) {
      for (final entry in rawList) {
        if (entry is! Map) continue;
        final item = parseJsonVod(Map<String, dynamic>.from(entry), site);
        if (item != null) items.add(item);
      }
    }

    return HomePageData(categories: categories, items: items);
  }

  static final RegExp _unescapedAmpRegex = RegExp(
    r'&(?!amp;|lt;|gt;|quot;|apos;|#\d+;|#x[0-9a-fA-F]+;)',
  );

  HomePageData parseXmlHome(String xmlText, SiteConfig site) {
    var cleaned = xmlText;
    if (cleaned.startsWith('\uFEFF')) {
      cleaned = cleaned.substring(1);
    }
    cleaned = cleaned.trim();
    if (cleaned.isEmpty) return const HomePageData();

    // Strip any PHP warning / HTML noise prepended before `<?xml` or `<rss`.
    final xmlDeclIdx = cleaned.indexOf('<?xml');
    final rssIdx = cleaned.indexOf('<rss');
    var startIdx = -1;
    if (xmlDeclIdx >= 0 && (rssIdx < 0 || xmlDeclIdx < rssIdx)) {
      startIdx = xmlDeclIdx;
    } else if (rssIdx >= 0) {
      startIdx = rssIdx;
    }
    if (startIdx > 0) {
      cleaned = cleaned.substring(startIdx);
    }

    // Escape bare `&` outside CDATA blocks and valid XML entities so malformed CMS XML still parses.
    cleaned = cleaned.splitMapJoin(
      RegExp(r'<!\[CDATA\[[\s\S]*?\]\]>'),
      onMatch: (m) => m.group(0)!,
      onNonMatch: (nonCdata) => nonCdata.replaceAll(_unescapedAmpRegex, '&amp;'),
    );

    final XmlDocument document;
    try {
      document = XmlDocument.parse(cleaned);
    } on XmlException {
      return const HomePageData();
    }

    final categories = <VodCategory>[];
    for (final ty in document.findAllElements('ty')) {
      final id = (ty.getAttribute('id') ?? '').trim();
      final name = ty.innerText.trim();
      if (id.isNotEmpty && name.isNotEmpty) {
        categories.add(VodCategory(typeId: id, typeName: name));
      }
    }

    final items = <VodItem>[];
    for (final video in document.findAllElements('video')) {
      final id = _xmlText(video, 'id');
      final title = _xmlText(video, 'name');
      if (id.isEmpty || title.isEmpty) continue;

      final pic = PosterUrlSanitizer.sanitize(
        _xmlText(video, 'pic'),
        baseUrl: site.apiUrl,
      );
      final rawRemarks = _xmlText(video, 'note');
      final year = _xmlText(video, 'year');
      final area = _xmlText(video, 'area');
      final typeName = _xmlText(video, 'type');
      final actor = _xmlText(video, 'actor');
      final director = _xmlText(video, 'director');
      final content = _cleanHtmlContent(_xmlText(video, 'des'));
      final rawScore = _xmlText(video, 'score');
      final scoreVal = TitleCleaner.extractScore(rawScore);

      final playSources = <PlaySource>[];
      final dl = video.getElement('dl');
      if (dl != null) {
        for (final dd in dl.findElements('dd')) {
          final flag = (dd.getAttribute('flag') ?? '默认线路').trim();
          final rawUrls = dd.innerText.trim();
          if (rawUrls.isEmpty) continue;
          final parsed = parsePlaySources(flag, rawUrls);
          playSources.addAll(parsed);
        }
      }

      items.add(
        VodItem(
          id: id,
          siteKey: site.key,
          siteName: site.name,
          title: title,
          posterUrl: pic,
          remarks: TitleCleaner.cleanRemarks(rawRemarks),
          year: year,
          area: area,
          typeName: typeName,
          score: scoreVal != null ? scoreVal.toStringAsFixed(1) : '',
          actor: actor,
          director: director,
          content: content,
          playSources: playSources,
        ),
      );
    }

    return HomePageData(categories: categories, items: items);
  }

  /// Splits Apple CMS `vod_play_from` and `vod_play_url` using `$$$`, `#`, `$`
  /// and automatically identifies embedded Quark / UC / Baidu share links
  /// (including `push://` CatVod prefixes).
  static List<PlaySource> parsePlaySources(
    String playFrom,
    String playUrl, {
    String siteKey = '',
  }) {
    final trimmedUrl = playUrl.trim();
    if (trimmedUrl.isEmpty) return const [];

    final fromParts = playFrom.trim().isEmpty
        ? const <String>[]
        : playFrom.split(r'$$$');
    final urlGroups = trimmedUrl.split(r'$$$');

    final sources = <PlaySource>[];
    for (var i = 0; i < urlGroups.length; i++) {
      final groupStr = urlGroups[i].trim();
      if (groupStr.isEmpty) continue;

      final sourceName = i < fromParts.length && fromParts[i].trim().isNotEmpty
          ? fromParts[i].trim()
          : '线路${i + 1}';

      final episodes = <PlayEpisode>[];
      final rawEpisodes = groupStr.split('#');
      for (var epIdx = 0; epIdx < rawEpisodes.length; epIdx++) {
        final entry = rawEpisodes[epIdx].trim();
        if (entry.isEmpty) continue;

        String epName;
        String epUrl;
        final dollarIdx = entry.indexOf(r'$');
        if (dollarIdx >= 0) {
          epName = entry.substring(0, dollarIdx).trim();
          epUrl = entry.substring(dollarIdx + 1).trim();
        } else {
          epName = '第${epIdx + 1}集';
          epUrl = entry;
        }
        if (epUrl.isEmpty) continue;
        if (epName.isEmpty) epName = '第${epIdx + 1}集';

        final unwrappedUrl = unwrapPushUrl(epUrl);
        final pan = PanResolver.parsePanUrl(unwrappedUrl);
        episodes.add(
          PlayEpisode(
            name: epName,
            url: pan?.canonicalUrl ?? unwrappedUrl,
            passcode: pan?.passcode ?? '',
            panProvider: pan?.provider.id ?? '',
            siteKey: siteKey,
            playFlag: sourceName,
          ),
        );
      }

      if (episodes.isNotEmpty) {
        sources.add(PlaySource(name: sourceName, episodes: episodes));
      }
    }

    return sources;
  }

  /// Strips CatVod/TVBox `push://` prefix (e.g. `push://https://pan.quark.cn/s/...`).
  static String unwrapPushUrl(String raw) {
    final trimmed = raw.trim();
    if (trimmed.toLowerCase().startsWith('push://')) {
      return trimmed.substring(7).trim();
    }
    return trimmed;
  }

  static VodItem? parseJsonVod(Map map, SiteConfig site,
      {List<PlaySource>? playSources}) {
    final id = (map['vod_id'] ?? '').toString().trim();
    final title = (map['vod_name'] ?? '').toString().trim();
    if (id.isEmpty || title.isEmpty) return null;

    final poster = PosterUrlSanitizer.sanitize(
      (map['vod_pic'] ?? '').toString(),
      baseUrl: site.apiUrl,
    );
    final rawRemarks = (map['vod_remarks'] ?? '').toString();
    final year = (map['vod_year'] ?? '').toString().trim();
    final area = (map['vod_area'] ?? '').toString().trim();
    final typeName = (map['type_name'] ?? '').toString().trim();
    final actor = (map['vod_actor'] ?? '').toString().trim();
    final director = (map['vod_director'] ?? '').toString().trim();
    final content = _cleanHtmlContent((map['vod_content'] ?? '').toString());

    final rawScore = (map['vod_douban_score'] ?? map['vod_score'] ?? '').toString();
    final scoreVal = TitleCleaner.extractScore(rawScore);

    final playFrom = (map['vod_play_from'] ?? '').toString();
    final playUrl = (map['vod_play_url'] ?? '').toString();
    playSources ??= parsePlaySources(playFrom, playUrl, siteKey: site.key);

    return VodItem(
      id: id,
      siteKey: site.key,
      siteName: site.name,
      title: title,
      posterUrl: poster,
      remarks: TitleCleaner.cleanRemarks(rawRemarks),
      year: year,
      area: area,
      typeName: typeName,
      score: scoreVal != null ? scoreVal.toStringAsFixed(1) : '',
      actor: actor,
      director: director,
      content: content,
      playSources: playSources,
    );
  }

  static String _buildUrl(String baseUrl, Map<String, String> params) {
    final uri = Uri.parse(baseUrl);
    final merged = Map<String, String>.from(uri.queryParameters)..addAll(params);
    return uri.replace(queryParameters: merged).toString();
  }

  static String _xmlText(XmlElement parent, String tag) {
    return parent.getElement(tag)?.innerText.trim() ?? '';
  }

  static String _cleanHtmlContent(String raw) {
    if (raw.trim().isEmpty) return '';
    return raw
        .replaceAll(_htmlTagRegex, ' ')
        .replaceAll('&nbsp;', ' ')
        .replaceAll('&amp;', '&')
        .replaceAll('&quot;', '"')
        .replaceAll('&#39;', "'")
        .replaceAll(_multiWhitespace, ' ')
        .trim();
  }
}
