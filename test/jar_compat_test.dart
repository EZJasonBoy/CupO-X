import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cupo_x/core/cloud/pan_resolver.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/app_ys_v2_engine.dart';
import 'package:cupo_x/core/sources/cms_source_engine.dart';
import 'package:cupo_x/core/sources/lan_push_server.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/sources/subscription_loader.dart';
import 'package:cupo_x/core/sources/xbpq_engine.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/ui/pages/settings_page.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _pan = 'https://pan-demo.example.test';
const _cms = 'https://cms-demo.example.test/api.php/provide/vod';
const _app = 'https://appys-demo.example.test/api.php/app';
const _xb = 'https://xbpq-demo.example.test';
const _notice = '检测到 JAR 源，已做兼容处理';

Map<String, Object?> _jar(Object? ext, {String api = 'csp_demo', String key = 'demo'}) => {
  'key': key,
  'type': 3,
  'api': api,
  'ext': ext,
};
String _config(List sites) => jsonEncode({'sites': sites});

class _LocalPan extends PanResolver {
  _LocalPan({required super.storage});

  @override
  Future<PlayableStream> resolvePlayableStream(
    PlayEpisode episode, {
    bool forceRefresh = false,
  }) async => PlayableStream(url: '$_pan/${episode.panProvider}.mp4', title: episode.name);
}

class _NoHome extends CmsSourceEngine {
  @override
  Future<HomePageData> fetchHome(SiteConfig site) async => const HomePageData();
}

Future<SourceManager> _manager() async {
  SharedPreferences.setMockInitialValues({});
  final dir = Directory('test').createTempSync('jar_compat_');
  addTearDown(() => dir.deleteSync(recursive: true));
  final storage = StorageService(supportDirectory: dir);
  final manager = SourceManager(
    storage: storage,
    panResolver: _LocalPan(storage: storage),
    cmsEngine: _NoHome(),
  );
  await manager.init();
  addTearDown(manager.dispose);
  return manager;
}

Future<String> _serve(FutureOr<Object> Function(HttpRequest req) handler) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen((req) async {
    final body = await handler(req);
    req.response.headers.contentType = ContentType.text;
    req.response.write(body is String ? body : jsonEncode(body));
    await req.response.close();
  });
  return 'http://127.0.0.1:${server.port}';
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  final loader = SubscriptionLoader();
  final share = 'https://pan.${PanProvider.quark.hostSuffixes.first}/s/synthetic000';
  setUp(() {
    final old = HttpOverrides.current;
    HttpOverrides.global = null;
    addTearDown(() => HttpOverrides.global = old);
  });

  test(
    'offline conversion preserves source order, native precedence, flags and result metadata',
    () {
      final res = loader.parseSubscriptionText(
        _config([
          _jar(r'http://127.0.0.1:9978/file/tok.txt$$$https://pan-demo.example.test/list$$$1'),
          _jar('$_pan/other'),
          _jar(
            '名称'
            r'$$$'
            '$_cms/',
          ),
          _jar({
            'config': {
              'data': {
                'urls': ['$_pan/p.png', '$_cms/at/xml/'],
              },
            },
          }),
          _jar(
            jsonEncode({
              'sites': [
                {'name': 'App', 'api': _app},
                {'host': '//xbpq-demo.example.test'},
              ],
            }),
          ),
          _jar({'主页url': _xb, '标题': '<b>&&</b>'}),
          {
            ..._jar({'site': '$_app/more'}),
            'searchable': 0,
            'quickSearch': 0,
            'enabled': 0,
          },
          {'key': 'demo', 'type': 1, 'api': '$_cms?x=1'},
          _jar(null),
        ]),
      );
      expect(res.sites.map((s) => s.type), [
        SiteType.panHtml,
        SiteType.cmsXml,
        SiteType.appYsV2,
        SiteType.panHtml,
        SiteType.xbpq,
        SiteType.appYsV2,
        SiteType.cmsJson,
      ]);
      expect(res.sites.first.apiUrl, _pan);
      expect(res.sites.last.key, 'demo');
      expect(res.sites.map((s) => s.key).toSet(), hasLength(7));
      expect(res.sites.map((s) => s.order), orderedEquals(List.generate(7, (i) => i)));
      expect(res.sites[5].enabled || res.sites[5].quickSearch || res.sites[5].searchable, isFalse);
      expect(res.adaptedJarCount, 5);
      expect(res.skippedJarCount, 3);
      expect(res.warnings, [_notice]);
      expect(res.loadSummary, _notice);
      final saved = res.withSelection(null).toJson();
      final parsed = SubscriptionImportResult.fromJson(saved);
      expect(parsed.toJson(), saved);
      expect(parsed.adaptedJarCount, 5);
      saved.remove('adaptedJarCount');
      expect(SubscriptionImportResult.fromJson(saved).adaptedJarCount, 0);
      expect(SiteConfig.fromJson({'type': 'future'}).type, SiteType.cmsJson);
      expect(res.withSelection(null, adaptedJar: 9).adaptedJarCount, 9);
    },
  );

  test('CSP DRPY and JS scripts stay native while unrelated scripts are skipped', () {
    final result = loader.parseSubscriptionText(
      _config([
        for (final api in ['csp_drpy', 'csp_drpy2', 'csp_JS', 'csp_demo'])
          _jar('./js/$api.js', api: api, key: api),
      ]),
      baseUrl: 'https://sub-demo.example.test/root/config.json',
    );
    expect(result.sites.map((s) => s.key), ['csp_drpy', 'csp_drpy2', 'csp_JS']);
    for (final site in result.sites) {
      expect(site.type, SiteType.catvodJs);
      expect(site.apiUrl, 'https://sub-demo.example.test/root/js/${site.key}.js');
    }
    expect(result.skippedJarCount, 1);
    expect(result.adaptedJarCount, 0);
  });

  test(
    'redirected configs resolve relative URLs at the final location and reject private hops',
    () async {
      var crossedOrigin = false;
      final other = await _serve((_) {
        crossedOrigin = true;
        return {'site': _pan};
      });
      final base = await _serve((req) {
        if (req.uri.path == '/mirror/config.json') return {'url': './api.php/app'};
        final (status, location) = switch (req.uri.path) {
          '/start.json' => (301, './mirror/next'),
          '/mirror/next' => (302, 'config.json'),
          '/blocked.txt' => (307, '/next'),
          _ => (308, '$other/private'),
        };
        req.response.statusCode = status;
        req.response.headers.set(HttpHeaders.locationHeader, location);
        return {'site': _xb};
      });
      final result = await loader.loadFromText(
        _config([_jar('./start.json'), _jar('./blocked.txt')]),
        baseUrl: '$base/sub',
      );
      expect(result.sites.single.apiUrl, '$base/mirror/api.php/app');
      expect(result.skippedJarCount, 1);
      expect(crossedOrigin, isFalse);
    },
  );

  test('XBPQ follows redirects and accepts page paths excluded from site discovery', () async {
    final seen = <String>[];
    final base = await _serve((req) {
      seen.add(req.uri.path);
      if (req.uri.path == '/callback/results') {
        return '<li><a href="/token/detail">示例</a></li>';
      }
      if (req.uri.path == '/token/detail') return '<p>简介</p>';
      final first = req.uri.path == '/auth/search';
      req.response.statusCode = first ? 307 : 308;
      req.response.headers.set(HttpHeaders.locationHeader, first ? '/mirror' : '/callback/results');
      return 'redirect';
    });
    final site = SiteConfig(
      key: 'redirect',
      name: '测试',
      type: SiteType.xbpq,
      apiUrl: base,
      ext: jsonEncode({
        '搜索url': '/auth/search?q={wd}',
        '数组': '<li>&&</li>',
        '标题': '<a&&>&&<',
        '链接': 'href="&&"',
        '简介': '<p>&&</p>',
      }),
    );
    final engine = XbpqEngine();
    final result = await engine.search(site, '示例');
    expect(result.single.title, '示例');
    expect((await engine.fetchDetail(site, result.single.id))?.content, '简介');
    expect(seen, ['/auth/search', '/mirror', '/callback/results', '/token/detail']);
  });

  test('filters private hosts, cloud providers, scripts, authentication and utility spiders', () {
    final sites = [
      for (final ext in [
        'png',
        'jpg',
        'webp',
        'ico',
        'py',
        'js',
        'jar',
        'apk',
        'zip',
        'm3u8',
        'pdf',
      ])
        _jar('$_pan/a.$ext?q=1'),
      for (final path in [
        'oauth',
        'qrcode',
        'login',
        'auth/session',
        'passport',
        'danmu',
        'cookie.txt',
        'tok.txt',
      ])
        _jar('$_pan/$path'),
      for (final host in [
        'localhost',
        'bare',
        '192.168.1.2',
        '10.0.0.1',
        '172.16.0.5',
        '127.0.0.2',
        '100.64.1.1',
        '169.254.8.1',
        '[::1]',
        '[fc00::3]',
        '[fe80::1]',
        'host.lan',
        'host.local',
        'host.internal',
        for (final provider in PanProvider.values) provider.hostSuffixes.first,
        ...PanProvider.extraDirectCloudHostSuffixes,
      ])
        _jar('http://$host/path'),
      for (final name in ['Push', 'LocalFile', 'Douban', 'Config', 'WebDav', 'Live'])
        _jar(_pan, api: 'csp_$name'),
      _jar(share),
      _jar('file:///path'),
      _jar('http://127.0.0.1:9978/file/a.txt'),
      _jar('http://127.0.0.1:9978/proxy'),
    ];
    final res = loader.parseSubscriptionText(_config(sites), baseUrl: 'http://127.0.0.1:9978/main');
    expect(res.sites, isEmpty);
    expect(res.skippedJarCount, sites.length);
    expect(res.isAndroidJarOnly, isTrue);
    expect(res.warnings, [SubscriptionLoader.kAndroidJarOnlyMessage]);
    final multi = loader.parseSubscriptionText(
      _config([
        _jar({
          'sites': [
            for (var i = 0; i < 13; i++) {'url': '$_cms/$i'},
          ],
        }),
        _jar('$_pan/logo.jpg#$_pan/home'),
        _jar(
          '$_pan'
          r'$$$tok',
        ),
      ]),
    );
    expect(multi.sites, hasLength(11));
    expect(multi.adaptedJarCount, 2);
  });

  test(
    'remote configs use six workers, 24 requests, timeout, priority and no offline I/O',
    () async {
      var inflight = 0, peak = 0, calls = 0;
      final seen = <String>[];
      final base = await _serve((req) async {
        calls++;
        inflight++;
        if (inflight > peak) peak = inflight;
        final path = req.uri.path;
        seen.add(path);
        await Future<void>.delayed(Duration(milliseconds: path.endsWith('slow.json') ? 3300 : 35));
        inflight--;
        switch (path) {
          case '/ext/pan.json':
            return base64Encode(utf8.encode(jsonEncode({'site': _pan})));
          case '/ext/appys.txt':
            return '# demo\n// skip\n$_pan/icon.png\n$_app';
          case '/ext/xbpq.json':
            return '\uFEFF/* demo */ {"主页url":"$_xb","分类":"电影\$1"}';
          case '/ext/error.json':
            req.response.statusCode = 500;
        }
        return '{broken';
      });
      final body = _config([
        _jar('./ext/pan.json', key: '网盘'),
        _jar('./ext/slow.json'),
        _jar('./ext/error.json'),
        _jar('./ext/appys.txt', api: 'csp_AppYsV2'),
        for (var i = 0; i < 24; i++) _jar('./ext/$i.json'),
        _jar('./ext/xbpq.json', api: 'csp_XBPQ'),
      ]);
      final offline = loader.parseSubscriptionText(body, baseUrl: '$base/sub');
      expect(offline.skippedJarCount, 29);
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(calls, 0);
      final clock = Stopwatch()..start();
      final res = await loader.loadFromText(body, baseUrl: '$base/sub');
      expect(clock.elapsedMilliseconds, lessThan(3000));
      expect(calls, 24);
      expect(peak, inInclusiveRange(2, 6));
      expect(seen, containsAll(['/ext/error.json', '/ext/slow.json', '/ext/xbpq.json']));
      expect(res.sites.map((s) => s.type), [SiteType.panHtml, SiteType.appYsV2, SiteType.xbpq]);
      expect(res.adaptedJarCount, 3);
      expect(res.skippedJarCount, 26);
    },
  );

  test('slow requests across fallback routes share one four-second budget', () async {
    var calls = 0;
    final base = await _serve((req) async {
      if (req.uri.path.startsWith('/route')) {
        return _config([for (var i = 0; i < 12; i++) _jar('./slow$i.json')]);
      }
      calls++;
      await Future<void>.delayed(const Duration(milliseconds: 3200));
      return '';
    });
    final timer = Stopwatch()..start();
    final result = await loader.loadFromText(
      jsonEncode({
        'urls': [
          {'url': '$base/route1'},
          {'url': '$base/route2'},
        ],
      }),
    );
    expect(result.isAndroidJarOnly, isTrue);
    expect(calls, inInclusiveRange(12, 18));
    expect(timer.elapsedMilliseconds, lessThan(4500));
  });

  test(
    'URL, direct warehouse, nested manifest and both LAN push paths preserve the notice',
    () async {
      final body = _config([_jar('./one.json')]);
      final base = await _serve(
        (req) => switch (req.uri.path) {
          '/one.json' => {'url': _cms},
          '/store' => {
            'storeHouse': [
              {'url': './routes'},
            ],
          },
          '/routes' => {
            'urls': [
              {'url': './sub'},
            ],
          },
          _ => body,
        },
      );
      final inspected = await loader.inspectStoreHouse(
        StoreHouseItem(name: 'test', url: '$base/sub'),
      );
      expect(inspected.directResult?.adaptedJarCount, 1);
      final manager = await _manager();
      for (final type in [LanPushType.subscriptionUrl, LanPushType.subscriptionJson]) {
        final result = await LanPushServer.applyPayloadToSourceManager(
          manager,
          LanPushPayload(
            type: type,
            value: type == LanPushType.subscriptionUrl ? '$base/store' : _config([_jar(_cms)]),
          ),
        );
        expect(result.jarCompatApplied, isTrue);
        expect(result.message, _notice);
        expect(result.siteCount, 1);
      }
      final rejected = await manager.importSubscriptionText(_config([_jar(null)]));
      expect(rejected.isAndroidJarOnly, isTrue);
      expect(manager.sites.single.apiUrl, _cms);
    },
  );

  test('AppYsV2 parser accepts standard sources, grouped lists and structured playback', () {
    final site = loader.parseSubscriptionText(_config([_jar(_app)])).sites.single;
    final engine = AppYsV2Engine();
    const vod = {'vod_id': 1, 'vod_name': '示例', 'vod_score': '8.2', 'vod_pic': '/img.jpg'};
    final home = engine.parseHomeJson({
      'list': [
        {
          'type_id': 3,
          'type_name': '示例',
          'vlist': [vod, vod],
        },
      ],
    }, site);
    expect(home.categories.single.typeId, '3');
    expect(home.items.single.score, '8.2');
    expect(home.items.single.posterUrl, 'https://appys-demo.example.test/img.jpg');
    for (final data in [
      {'vod_play_url': 'push://$share', 'vod_play_from': '盘'},
      {
        'vod_play_list': [
          {
            'from': '盘',
            'urls': [
              {'name': '资源', 'url': share},
            ],
          },
        ],
      },
    ]) {
      final episode = engine
          .parseDetailJson({...vod, ...data}, site)!
          .playSources
          .single
          .episodes
          .single;
      expect(episode.panProvider, PanProvider.quark.id);
      expect(episode.siteKey, site.key);
      expect(episode.playFlag, '盘');
    }
  });

  for (final endpoint in [
    'api.php/app',
    'xgapp.php/v1',
    'xgapp.php/v2',
    'xgapp.php/v3',
    'mogai_api.php/v1.vod',
  ]) {
    test('SourceManager routes $endpoint home, filters, page, search and detail', () async {
      final v1 = endpoint.endsWith('v1.vod');
      final paths = <Uri>[];
      const vod = {'vod_id': '9', 'vod_name': '测试片'};
      const nav = {
        'type_id': 7,
        'type_name': '电影',
        'type_extend': {'area': '甲,乙', 'year': '2026,2025'},
      };
      final base = await _serve((req) {
        paths.add(req.uri);
        final path = req.uri.path;
        expect(path, startsWith('/$endpoint'));
        if (path.endsWith('/types')) {
          return {
            'data': {
              'typelist': [nav],
            },
          };
        }
        if (path.endsWith('/nav')) {
          return {
            'list': [nav],
          };
        }
        if (path.endsWith('/index_video')) {
          return {
            'list': [
              {
                'vlist': [vod, vod],
              },
            ],
          };
        }
        if (path.endsWith('/video_detail')) {
          return {
            'data': {
              ...vod,
              'vod_url_with_player': [
                {'name': '线路', 'url': r'正片$push://https://appys-demo.example.test/film.mp4'},
              ],
            },
          };
        }
        if (path.endsWith('/detail')) {
          return {
            'data': {
              ...vod,
              'vod_play_list': {
                'a': {
                  'player_info': {'show': '线路'},
                  'urls': [
                    {'name': '正片', 'url': 'https://appys-demo.example.test/film.mp4'},
                  ],
                },
              },
            },
          };
        }
        if (req.uri.queryParameters.containsKey('text')) return {'list': []};
        return {
          'data': {
            'list': [vod],
          },
        };
      });
      final manager = await _manager();
      final res = loader.parseSubscriptionText(
        _config([
          _jar({
            'api': '$base/$endpoint/',
            'headers': {'X-Demo': 'yes'},
          }),
        ]),
        baseUrl: '$base/sub',
      );
      await manager.applySubscriptionResult(res, activateFirstSite: true);
      final home = await manager.loadHome(forceRefresh: true);
      expect(home.items.single.id, '9');
      final groups = await manager.loadCategoryFilters(home.categories.single);
      expect(groups.first.options.last.value, '乙');
      expect(
        (await manager.loadCategory(
          '7',
          page: 2,
          filters: const BrowseFilterSelection(area: '乙'),
        )).single.id,
        '9',
      );
      expect(paths.last.queryParameters, containsPair(v1 ? 'page' : 'pg', '2'));
      expect(paths.last.queryParameters, containsPair('area', '乙'));
      final chunk = await manager.aggregateSearch('测试 & A').where((c) => !c.completed).single;
      expect(chunk.error, isEmpty);
      expect(paths.last.queryParameters, containsPair('wd', '测试 & A'));
      final detail = await manager.loadDetail(chunk.items.single);
      expect(paths.last.queryParameters, containsPair(v1 ? 'vod_id' : 'id', '9'));
      final ep = detail.playSources.single.episodes.single;
      expect(ep.name, '正片');
      expect(ep.playFlag, '线路');
      final stream = await manager.resolveEpisodeStream(ep);
      expect(stream.url, endsWith('/film.mp4'));
      expect(stream.headers['X-Demo'], 'yes');
    });
  }

  test('XBPQ boundaries advance, cap items, fall back and reject malformed rules', () async {
    expect(XbpqEngine.extractBetween('p[a]', 'x&&y||p&&[&&]'), 'a');
    expect(XbpqEngine.extractBetween('[a]', r'x&&y$$[&&]'), 'a');
    expect(XbpqEngine.extractBetween('[a]', r'/prefix/$$[&&]'), '/prefix/a');
    expect(XbpqEngine.extractAllBetween('abc', '&&'), isEmpty);
    expect(XbpqEngine.extractAllBetween('[a]', '[&&>||[&&]'), ['[a]']);
    expect(XbpqEngine.extractAllBetween('[]' * 700, '[&&]', maxItems: 1000), hasLength(500));
    const site = SiteConfig(key: 'bad', name: 'bad', type: SiteType.xbpq, apiUrl: _xb, ext: '{bad');
    final engine = XbpqEngine();
    expect((await engine.fetchHome(site)).isEmpty, isTrue);
    expect(await engine.fetchCategory(site, '1'), isEmpty);
    expect(await engine.search(site, 'example'), isEmpty);
    expect(await engine.fetchDetail(site, '/id'), isNull);
  });

  test('XBPQ routes templates, headers, media, player JSON and cloud shares end to end', () async {
    final seen = <Uri>[];
    const card =
        '<main><li><a href="/film" title="示例 &amp; 影片"><img src="/cover.jpg"><em>高清</em></a></li></main>';
    final base = await _serve((req) {
      seen.add(req.uri);
      expect(req.headers.value('X-Demo'), 'ok');
      final path = req.uri.path;
      if (path == '/film') {
        return '<p>测试<b>简介</b></p><h3>本地</h3><ol>'
            '<a href="/direct.m3u8">第一集</a><a href="/jump">跳转</a>'
            '<a href="/p0">明文</a><a href="/p1">转义</a><a href="/p2">编码</a>'
            '<a href="$share">盘</a><a href="/cloud">跳转盘</a></ol>';
      }
      if (path == '/jump') return 'source="/stream.mp4"';
      if (path == '/cloud') return 'source="$share"';
      if (path == '/fallback') return '资源 $share';
      if (path.startsWith('/p')) {
        final mode = int.parse(path.substring(2));
        final encoded = Uri.encodeComponent('/media.m3u8');
        final url = [r'\/media.m3u8', encoded, base64Encode(utf8.encode(encoded))][mode];
        return 'var player_aaaa = ${jsonEncode({
          'encrypt': mode,
          'url': url,
          'meta': {'key': '}'},
        })};';
      }
      return card;
    });
    final rule = {
      '主页url': '$base/home',
      '请求头': r'X-Demo$ok',
      '播放请求头': {'X-Player': 'yes'},
      '分类': r'电影$1$$电视剧$2',
      '分类url': '/cat/{cateId}/{catePg}?y={year}[firstPage=/first/{cateId}];;ignore',
      '二次截取': '<main>&&</main>',
      '数组': '<li>&&</li>',
      '标题': r'bad&&bad$$title="&&"',
      '替换词': r'示例=>测试$$无效=>',
      '图片': 'src="&&"',
      '副标题': '<em>&&</em>',
      '链接': 'href="&&"',
      '搜索url': '/find?q={wd}&p={pg}',
      '搜索数组': '<li>&&</li>',
      '简介': '<p>&&</p>',
      '线路数组': '<h3>&&</h3>',
      '线路标题': '>&&<',
      '播放数组': '<ol>&&</ol>',
      '播放列表': '<a&&</a>',
      '播放标题': '>&&<',
      '播放链接': 'href="&&"',
      '跳转播放链接': 'source="&&"',
    };
    final manager = await _manager();
    final res = loader.parseSubscriptionText(
      _config([_jar(rule, api: 'csp_XBPQ')]),
      baseUrl: '$base/sub',
    );
    await manager.applySubscriptionResult(res, activateFirstSite: true);
    final home = await manager.loadHome(forceRefresh: true);
    expect(home.items.single.title, '测试 & 影片');
    expect(home.items.single.remarks, '高清');
    expect(home.items.single.posterUrl, '$base/cover.jpg');
    expect(home.categories.last.typeId, '2');
    await manager.loadCategory('1');
    expect(seen.last.path, '/first/1');
    await manager.loadCategory('2', page: 3, filters: const BrowseFilterSelection(year: '2025'));
    expect(seen.last.toString(), '/cat/2/3?y=2025');
    final chunk = await manager.aggregateSearch('测试 & A').where((c) => !c.completed).single;
    expect(chunk.error, isEmpty);
    expect(seen.last.queryParameters['q'], '测试 & A');
    final detail = await manager.loadDetail(chunk.items.single, expandPanShares: false);
    expect(detail.content, '测试 简介');
    final eps = detail.playSources.single.episodes;
    expect(eps.first.playFlag, '本地');
    final direct = await manager.resolveEpisodeStream(eps.first);
    expect(direct.url, '$base/direct.m3u8');
    expect(seen.last.path, '/film');
    expect(direct.headers['X-Player'], 'yes');
    final jump = await manager.resolveEpisodeStream(eps[1]);
    expect(jump.url, '$base/stream.mp4');
    expect(jump.headers['Referer'], '$base/jump');
    for (final ep in eps.skip(2).take(3)) {
      expect((await manager.resolveEpisodeStream(ep)).url, '$base/media.m3u8');
    }
    expect(eps[5].isPanLink, isTrue);
    for (final ep in eps.skip(5)) {
      expect((await manager.resolveEpisodeStream(ep)).url, '$_pan/quark.mp4');
    }
    final fallback = await manager.loadDetail(
      detail.copyWith(id: '$base/fallback'),
      expandPanShares: false,
    );
    expect(fallback.playSources.single.episodes.single.isPanLink, isTrue);
  });

  testWidgets('Settings imports show one short notice, preserve previous sites and switch routes', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1200, 1000);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    final manager = (await tester.runAsync(_manager))!;
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(body: SettingsPage(sourceManager: manager)),
      ),
    );
    Future<void> paste(String text) async {
      final button = find.text('粘贴 JSON 导入');
      await tester.ensureVisible(button);
      await tester.tap(button);
      await tester.pumpAndSettle();
      await tester.enterText(
        find.descendant(of: find.byType(AlertDialog), matching: find.byType(TextField)),
        text,
      );
      await tester.tap(find.text('一键解析导入'));
      await tester.pumpAndSettle();
    }

    Future<void> dismiss() async {
      await tester.pump(const Duration(seconds: 5));
      await tester.pumpAndSettle();
    }

    final jar = _config([_jar(_cms)]);
    await paste(jar);
    expect(find.text(_notice), findsOneWidget);
    expect(tester.widget<SnackBar>(find.byType(SnackBar)).duration.inMilliseconds, 2800);
    await dismiss();
    expect(find.text(_notice), findsNothing);
    await paste(
      _config([
        {'key': 'native', 'api': _cms, 'type': 1},
      ]),
    );
    expect(find.text(_notice), findsNothing);
    expect(manager.sites.single.key, 'native');
    await dismiss();
    await paste(_config([_jar(null)]));
    expect(find.text(SubscriptionLoader.kAndroidJarOnlyMessage), findsOneWidget);
    expect(manager.sites.single.key, 'native');
    await dismiss();
    final base = (await tester.runAsync(() => _serve((_) => jar)))!;
    await manager.applySubscriptionResult(
      SubscriptionImportResult(
        sites: manager.sites,
        multiRepo: MultiRepoConfig(
          rootUrl: '$base/root',
          routes: [
            RepoRouteItem(name: '普通', url: '$base/native'),
            RepoRouteItem(name: '兼容', url: '$base/jar'),
          ],
          activeRouteIndex: 0,
          activeRouteUrl: '$base/native',
        ),
      ),
      updateMultiRepo: true,
    );
    await tester.pumpAndSettle();
    final open = find.byKey(const ValueKey('settings_switch_repo_btn'));
    await tester.ensureVisible(open);
    await tester.tap(open);
    await tester.pumpAndSettle();
    await tester.runAsync(() async {
      await tester.tap(find.byKey(const ValueKey('multi_repo_route_1')));
      while (manager.isSwitchingRepo) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    });
    await tester.pumpAndSettle();
    expect(find.text(_notice), findsOneWidget);
    expect(manager.sites.single.key, 'demo');
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
