import 'dart:convert';

import 'package:dio/dio.dart';

import '../models/playback_models.dart';
import '../models/site_config.dart';
import '../models/vod_item.dart';
import '../utils/http_client.dart';
import 'cms_source_engine.dart';

class AppYsV2Engine {
  AppYsV2Engine({HttpClient? httpClient}) : _http = httpClient ?? HttpClient();

  final HttpClient _http;
  final _filterCache = <String, Map<String, List<BrowseFilterGroup>>>{};

  static Uri _base(SiteConfig site) {
    final uri = Uri.parse(site.apiUrl.trim());
    return uri.replace(path: uri.path.replaceFirst(RegExp(r'/+$'), ''));
  }

  static bool _v1(SiteConfig site) => _base(site).path.toLowerCase().endsWith('/v1.vod');

  static Map<String, String> _headers(SiteConfig site) {
    if (site.ext.isEmpty) return const {};
    try {
      final data = jsonDecode(site.ext);
      if (data is Map && data['headers'] is Map) {
        return (data['headers'] as Map).map((k, v) => MapEntry('$k', '$v'));
      }
    } on FormatException {
      return const {};
    }
    return const {};
  }

  Future<dynamic> _get(SiteConfig site, String path, [Map<String, String> query = const {}]) {
    final uri = _base(site);
    final url = uri.replace(
      path: uri.path + path,
      queryParameters: query.isEmpty ? null : {...uri.queryParameters, ...query},
    );
    return _http.getJsonWithVpnOrDirectFallback(url.toString(), headers: _headers(site));
  }

  static Object? _data(Object? response) =>
      response is Map ? response['data'] ?? response : response;

  static Iterable<Map> _rows(Object? value) {
    if (value is Map) {
      value = value['typelist'] ?? value['list'] ?? value['vlist'] ?? value['class'];
    }
    return value is List ? value.whereType<Map>() : const [];
  }

  List<BrowseFilterGroup> getCategoryFilters(String sourceId, String typeId) =>
      _filterCache[sourceId]?[typeId] ?? const [];

  static List<BrowseFilterGroup> _groups(Object? extend) {
    if (extend is String && extend.startsWith('{')) {
      try {
        extend = jsonDecode(extend);
      } on FormatException {
        return const [];
      }
    }
    if (extend is! Map) return const [];
    final groups = <BrowseFilterGroup>[];
    for (final entry in const {'class': '类型', 'area': '地区', 'year': '年份'}.entries) {
      final field = extend[entry.key];
      final values = field is List ? field : (field ?? '').toString().split(RegExp('[,，]'));
      final options = <BrowseFilterOption>[];
      for (final value in values) {
        final text = value.toString().trim();
        if (text.isNotEmpty) {
          options.add(BrowseFilterOption(label: text, value: text));
        }
      }
      if (options.isNotEmpty) {
        groups.add(BrowseFilterGroup(key: entry.key, label: entry.value, options: options));
      }
    }
    return groups;
  }

  List<VodCategory> parseNavJson(Object? json, SiteConfig site) {
    final cache = <String, List<BrowseFilterGroup>>{};
    final categories = <VodCategory>[];
    for (final row in _rows(_data(json))) {
      final id = (row['type_id'] ?? row['id'] ?? '').toString();
      final name = (row['type_name'] ?? row['name'] ?? '').toString();
      if (id.isEmpty || name.isEmpty || cache.containsKey(id)) continue;
      cache[id] = _groups(row['type_extend']);
      categories.add(VodCategory(typeId: id, typeName: name));
    }
    _filterCache[site.sourceId] = cache;
    return categories;
  }

  List<VodItem> parseVodListJson(Object? json, SiteConfig site) {
    final seen = <String>{};
    final items = <VodItem>[];
    for (final group in _rows(_data(json))) {
      final rows = group['vlist'] is List ? _rows(group['vlist']) : [group];
      for (final row in rows) {
        final item = CmsSourceEngine.parseJsonVod(row, site);
        if (item != null && seen.add(item.id)) items.add(item);
      }
    }
    return items;
  }

  HomePageData parseHomeJson(
    Object? json,
    SiteConfig site, {
    List<VodCategory> categories = const [],
  }) => HomePageData(
    categories: categories.isEmpty ? parseNavJson(json, site) : categories,
    items: parseVodListJson(json, site),
  );

  Future<HomePageData> fetchHome(SiteConfig site) async {
    if (_v1(site)) {
      final types = parseNavJson(await _get(site, '/types'), site);
      final items = await fetchCategory(site, types.firstOrNull?.typeId ?? '');
      return HomePageData(categories: types, items: items);
    }
    List<VodCategory> types;
    try {
      types = parseNavJson(await _get(site, '/nav'), site);
    } on DioException catch (e) {
      if (CancelToken.isCancel(e)) rethrow;
      types = const [];
    } on FormatException {
      types = const [];
    }
    return parseHomeJson(await _get(site, '/index_video', {'token': ''}), site, categories: types);
  }

  Future<List<VodItem>> fetchCategory(
    SiteConfig site,
    String typeId, {
    int page = 1,
    BrowseFilterSelection? filters,
  }) async {
    final v1 = _v1(site);
    final data = await _get(site, v1 ? '' : '/video', {
      if (typeId.isNotEmpty) (v1 ? 'type' : 'tid'): typeId,
      if (!v1 || filters != null)
        for (final key in const ['class', 'area', 'year']) key: filters?.valueForKey(key) ?? '',
      if (!v1) 'lang': '',
      'limit': '20',
      (v1 ? 'page' : 'pg'): '$page',
    });
    return parseVodListJson(data, site);
  }

  Future<List<VodItem>> search(SiteConfig site, String keyword, {int page = 1}) async {
    if (_v1(site)) {
      return parseVodListJson(
        await _get(site, '', {'wd': keyword, 'page': '$page', 'limit': '20'}),
        site,
      );
    }
    for (final key in const ['text', 'wd']) {
      final items = parseVodListJson(
        await _get(site, '/search', {key: keyword, 'pg': '$page'}),
        site,
      );
      if (items.isNotEmpty) return items;
    }
    return const [];
  }

  Future<VodItem?> fetchDetail(SiteConfig site, String vodId) async {
    final data = _v1(site)
        ? await _get(site, '/detail', {'vod_id': vodId})
        : await _get(site, '/video_detail', {'id': vodId});
    return parseDetailJson(data, site, vodId: vodId);
  }

  VodItem? parseDetailJson(Object? json, SiteConfig site, {String? vodId}) {
    var data = _data(json);
    if (data is Map && data['vod_id'] == null) {
      data = data['vod'] ?? data['list'] ?? data;
    }
    if (data is List) data = data.firstOrNull;
    if (data is! Map) return null;
    final sources = <PlaySource>[];
    for (final key in const ['vod_url_with_player', 'vod_play_list']) {
      final raw = data[key];
      final groups = raw is Map
          ? (raw.containsKey('urls') ? [raw] : raw.values)
          : raw is List
          ? raw
          : const [];
      for (final group in groups.whereType<Map>()) {
        final player = group['player_info'];
        final name =
            (player is Map ? player['show'] : null) ??
            group['name'] ??
            group['code'] ??
            group['from'] ??
            '';
        final links = group['urls'] ?? group['url'];
        final urls = links is List
            ? [
                for (final link in links)
                  if (link is Map && link['url'] != null)
                    "${link['name'] ?? ''}\$${link['url']}"
                  else if (link is String)
                    link,
              ].join('#')
            : (links ?? '').toString();
        sources.addAll(CmsSourceEngine.parsePlaySources('$name', urls, siteKey: site.key));
      }
      if (sources.isNotEmpty) break;
    }
    return CmsSourceEngine.parseJsonVod(
      {'vod_id': vodId, ...data},
      site,
      playSources: sources.isEmpty ? null : sources,
    );
  }

  Future<PlayableStream?> resolvePlay(SiteConfig site, PlayEpisode episode) async {
    final url = CmsSourceEngine.unwrapPushUrl(episode.url);
    final headers = _headers(site);
    final path = Uri.tryParse(url)?.path.toLowerCase() ?? '';
    if (headers.isEmpty && !const ['.m3u8', '.mp4', '.flv', '.mkv'].any(path.endsWith)) {
      return null;
    }
    return PlayableStream(url: url, headers: headers, title: episode.name);
  }
}
