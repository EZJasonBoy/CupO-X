import 'dart:async' show Completer, TimeoutException;
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';

import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/cloud/pan_resolver.dart';
import 'package:cupo_x/core/cloud/quark_drive.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/catpaw_bundle_host.dart';
import 'package:cupo_x/core/sources/catvod_dart_fallback.dart';
import 'package:cupo_x/core/sources/catvod_js_engine.dart';
import 'package:cupo_x/core/sources/catvod_js_prelude.dart';
import 'package:cupo_x/core/utils/http_client.dart' as cupo_http;
import 'package:cupo_x/core/sources/lan_push_server.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/sources/subscription_loader.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _StubQuarkDriveEngine extends QuarkDriveEngine {
  bool expandCalled = false;
  bool resolveCalled = false;
  String? lastPwdId;

  @override
  Future<String> getShareStoken(
    String pwdId, {
    String passcode = '',
    String cookie = '',
  }) async {
    expandCalled = true;
    lastPwdId = pwdId;
    return 'stub_stoken_$pwdId';
  }

  @override
  Future<List<CloudShareFile>> listShareVideos(
    String pwdId,
    String stoken, {
    String cookie = '',
    String pdirFid = '0',
    int depth = 0,
  }) async {
    return const [
      CloudShareFile(
        fid: 'fid_ep01',
        fileName: '流浪地球2.4K.Remux.mkv',
        shareFidToken: 'tok_ep01',
        size: 1024 * 1024 * 500,
      ),
    ];
  }

  @override
  Future<PlayableStream> resolveDirectStream({
    required String pwdId,
    required String fid,
    required String shareFidToken,
    required String fileName,
    required String cookie,
    String passcode = '',
    String stoken = '',
    Future<void> Function(String updatedCookie)? onCookieUpdated,
  }) async {
    resolveCalled = true;
    lastPwdId = pwdId;
    return const PlayableStream(
      url: 'https://quark-cdn.example.com/4k/remux.mkv',
      headers: {'Referer': 'https://pan.quark.cn/'},
      title: '流浪地球2.4K.Remux.mkv',
      qualityLabel: '4K 原画',
      useLocalProxy: true,
    );
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('CatVodOpen Subscription & Relative Path Resolution', () {
    final loader = SubscriptionLoader();

    test(
      'parses CatVodOpen {"video":{"sites":[...]}} and resolves relative .js paths',
      () {
        const configJson = '''
{
  "video": {
    "sites": [
      {
        "key": "cat_nodejs",
        "name": "猫源测试站",
        "type": 3,
        "api": "./nodejs/test_spider.js",
        "searchable": 1,
        "quickSearch": 1,
        "ext": "./ext/config.json"
      },
      {
        "key": "cat_parent_rel",
        "name": "上级目录猫源",
        "type": 3,
        "api": "../js/parent_spider.js"
      },
      {
        "key": "cat_ext_js",
        "name": "Ext指向JS",
        "type": 3,
        "api": "drpy_js",
        "ext": "./spiders/ext_spider.js"
      },
      {
        "key": "android_jar_only",
        "name": "仅安卓JAR源",
        "type": 3,
        "api": "csp_AndroidOnly",
        "jar": "./spider.jar"
      }
    ]
  },
  "lives": [
    { "name": "央视高清", "url": "./live/tv.m3u" }
  ]
}
''';

        final res = loader.parseSubscriptionText(
          configJson,
          baseUrl: 'https://cat.example.com/repo/sub/config.json',
        );

        expect(res.skippedJarCount, 1);
        expect(res.sites, hasLength(3));

        expect(res.sites[0].key, 'cat_nodejs');
        expect(res.sites[0].type, SiteType.catvodJs);
        expect(
          res.sites[0].apiUrl,
          'https://cat.example.com/repo/sub/nodejs/test_spider.js',
        );
        expect(
          res.sites[0].ext,
          'https://cat.example.com/repo/sub/ext/config.json',
        );

        expect(res.sites[1].key, 'cat_parent_rel');
        expect(res.sites[1].type, SiteType.catvodJs);
        expect(
          res.sites[1].apiUrl,
          'https://cat.example.com/repo/js/parent_spider.js',
        );

        expect(res.sites[2].key, 'cat_ext_js');
        expect(res.sites[2].type, SiteType.catvodJs);
        expect(
          res.sites[2].apiUrl,
          'https://cat.example.com/repo/sub/spiders/ext_spider.js',
        );

        expect(res.lives, hasLength(1));
        expect(res.lives.first.url, 'https://cat.example.com/repo/sub/live/tv.m3u');
      },
    );

    test('parses TVBox top-level {"sites":[...]} JS spiders and LanPush JSON', () async {
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await Directory.systemTemp.createTemp('cupox_catvod_sub_');
      final storage = StorageService(supportDirectory: tmpDir);
      await storage.init();
      final manager = SourceManager(storage: storage);
      await manager.init();
      try {
        const tvboxJson = '''
{
  "sites": [
    {
      "key": "tvbox_js_1",
      "name": "极速猫源",
      "type": 3,
      "api": "https://cdn.example.com/spiders/demo_open.js",
      "ext": {"site": "https://demo.example.com"}
    }
  ]
}
''';

        final pushRes = await LanPushServer.applyPayloadToSourceManager(
          manager,
          const LanPushPayload(
            type: LanPushType.subscriptionJson,
            value: tvboxJson,
          ),
        );
        expect(pushRes.ok, isTrue);
        expect(pushRes.siteCount, 1);
        expect(manager.sites.single.type, SiteType.catvodJs);
        expect(
          manager.sites.single.apiUrl,
          'https://cdn.example.com/spiders/demo_open.js',
        );
      } finally {
        await manager.catvodJsEngine.dispose();
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      }
    });
  });

  group('CatVodCrypto & CatVodHtmlSelector', () {
    test('matches standard MD5 / SHA1 / SHA256 vectors and AES CBC/ECB round-trip', () {
      expect(CatVodCrypto.md5Hex('hello'), '5d41402abc4b2a76b9719d911017c592');
      expect(
        CatVodCrypto.sha1Hex('hello'),
        'aaf4c61ddcc5e8a2dabede0f3b482cd9aea9434d',
      );
      expect(
        CatVodCrypto.sha256Hex('hello'),
        '2cf24dba5fb0a30e26e83b2ac5b9e29e1b161e5c1fa7425e73043362938b9824',
      );

      final key = utf8.encode('1234567890abcdef');
      final iv = utf8.encode('abcdef1234567890');
      const plain = 'https://cdn.example.com/hls/secret_4k.m3u8?token=xyz';

      final encCbc = CatVodCrypto.aesEncrypt(utf8.encode(plain), key, iv: iv, mode: 'CBC');
      final decCbc = utf8.decode(
        CatVodCrypto.aesDecrypt(encCbc, key, iv: iv, mode: 'CBC'),
      );
      expect(decCbc, plain);

      final encEcb = CatVodCrypto.aesEncrypt(utf8.encode(plain), key, mode: 'ECB');
      final decEcb = utf8.decode(
        CatVodCrypto.aesDecrypt(encEcb, key, mode: 'ECB'),
      );
      expect(decEcb, plain);
    });

    test('evaluates pdfa, pdfh, and pd with &&, ||, :eq(n), Text, Html, and relative URLs', () {
      const html = '''
<div class="grid">
  <div class="card">
    <a class="link" href="/vod/101.html" title="流浪地球2">
      <img data-original="/img/wandering.jpg" src="/img/placeholder.png" />
      <h3 class="title">流浪地球2<span class="badge">AD</span></h3>
    </a>
    <div class="meta"><span>4K</span><span>2023</span></div>
  </div>
  <div class="card">
    <a class="link" href="/vod/102.html">
      <img src="/img/threebody.jpg" />
      <h3 class="title">三体</h3>
    </a>
    <div class="meta"><span>全30集</span><span>2023</span></div>
  </div>
</div>
''';

      final cards = CatVodHtmlSelector.pdfa(html, '.grid&&.card');
      expect(cards, hasLength(2));
      expect(CatVodHtmlSelector.pdfh(cards[0], '.title--span&&Text'), '流浪地球2');
      expect(CatVodHtmlSelector.pdfh(cards[0], '.meta span:eq(1)&&Text'), '2023');
      expect(CatVodHtmlSelector.pdfh(cards[1], '.meta span:eq(-1)&&Text'), '2023');
      expect(
        CatVodHtmlSelector.pd(cards[0], 'img&&data-original||src', 'https://vod.test/list/'),
        'https://vod.test/img/wandering.jpg',
      );
      expect(
        CatVodHtmlSelector.pd(cards[1], 'img&&data-original||src', 'https://vod.test/list/'),
        'https://vod.test/img/threebody.jpg',
      );
      expect(
        CatVodHtmlSelector.pdfh(cards[0], '.meta&&Html'),
        contains('<span>4K</span>'),
      );
    });
  });

  group('CatVodJsEngine End-to-End 6-Step Lifecycle (Node & Pure-Dart Fallback)', () {
    late HttpServer server;
    late String baseUrl;
    late String encryptedStreamB64;
    HttpOverrides? prevOverrides;

    const aesKey = 'cupox_aes_16key!';
    const aesIv = 'cupox_aes_16_iv!';
    const realStreamUrl = 'https://cdn.example.com/hls/wandering_4k.m3u8';

    setUp(() async {
      prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
      final cipherBytes = CatVodCrypto.aesEncrypt(
        utf8.encode(realStreamUrl),
        utf8.encode(aesKey),
        iv: utf8.encode(aesIv),
        mode: 'CBC',
      );
      encryptedStreamB64 = base64Encode(cipherBytes);

      server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      baseUrl = 'http://127.0.0.1:${server.port}';

      server.listen((req) async {
        final path = req.uri.path;
        final res = req.response;
        res.headers.set('Cache-Control', 'no-store');

        if (path == '/sub/config.json') {
          res.headers.contentType = ContentType.json;
          res.write(jsonEncode({
            'video': {
              'sites': [
                {
                  'key': 'cat_e2e',
                  'name': '全链路猫源测试',
                  'type': 3,
                  'api': './nodejs/test_spider.js',
                  'searchable': 1,
                  'quickSearch': 1,
                  'ext': baseUrl,
                },
              ],
            },
          }));
        } else if (path == '/sub/nodejs/helper.js') {
          res.headers.contentType = ContentType('application', 'javascript', charset: 'utf-8');
          res.write('''
export function formatRemarks(raw) {
  return '[' + String(raw || '').trim() + ']';
}

export function decryptPlayUrl(cipherB64, keyStr, ivStr) {
  const key = CryptoJS.enc.Utf8.parse(keyStr);
  const iv = CryptoJS.enc.Utf8.parse(ivStr);
  const decrypted = CryptoJS.AES.decrypt(cipherB64, key, {
    iv: iv,
    mode: CryptoJS.mode.CBC,
    padding: CryptoJS.pad.Pkcs7
  });
  return decrypted.toString(CryptoJS.enc.Utf8);
}
''');
        } else if (path == '/sub/nodejs/test_spider.js') {
          res.headers.contentType = ContentType('application', 'javascript', charset: 'utf-8');
          res.write('''
import { formatRemarks, decryptPlayUrl } from './helper.js';

let host = '';

async function init(ext) {
  host = String(ext || '');
  local.set('cat_e2e', 'init_sig', md5X(host));
}

async function home(filter) {
  return JSON.stringify({
    class: [
      { type_id: '1', type_name: '电影' },
      { type_id: '2', type_name: '剧集' }
    ],
    filters: {
      '1': [
        {
          key: 'area',
          name: '地区',
          value: [
            { n: '全部', v: '' },
            { n: '中国大陆', v: '中国大陆' },
            { n: '美国', v: '美国' }
          ]
        }
      ]
    },
    list: []
  });
}

async function homeVod() {
  const r = await req(host + '/index.html', { headers: { 'X-Spider': 'cat_e2e' } });
  const cards = pdfa(r.content, '.vod-list&&.vod-card');
  const list = [];
  for (const card of cards) {
    list.push({
      vod_id: pdfh(card, 'a&&data-id'),
      vod_name: pdfh(card, '.title&&Text'),
      vod_pic: pd(card, 'img&&data-src||src', host),
      vod_remarks: formatRemarks(pdfh(card, '.badge:eq(0)&&Text'))
    });
  }
  return JSON.stringify({ list: list });
}

async function category(tid, pg, filter, extend) {
  const area = (extend && extend.area) ? extend.area : '';
  const url = host + '/cat/' + tid + '?pg=' + pg + '&area=' + encodeURIComponent(area);
  const r = await req(url, {});
  const cards = pdfa(r.content, '.cat-list&&.vod-card');
  const list = [];
  for (const card of cards) {
    list.push({
      vod_id: pdfh(card, 'a&&data-id'),
      vod_name: pdfh(card, '.title&&Text'),
      vod_pic: pd(card, 'img&&src', host),
      vod_remarks: pdfh(card, '.badge&&Text')
    });
  }
  return JSON.stringify({ list: list });
}

async function detail(id) {
  const r = await req(host + '/detail/' + id + '.html', {});
  const title = pdfh(r.content, 'h1.vod-title&&Text');
  const desc = pdfh(r.content, '.vod-desc&&Text');
  const playId = pdfh(r.content, '.ep-link&&data-play');
  return JSON.stringify({
    list: [
      {
        vod_id: id,
        vod_name: title,
        vod_pic: pd(r.content, '.vod-poster&&src', host),
        vod_content: desc,
        vod_play_from: '猫源加密直链\$\$\$夸克网盘直通',
        vod_play_url: '4K正片\$' + playId + '\$\$\$4K原盘\$push://https://pan.quark.cn/s/catquark999?pwd=k888'
      }
    ]
  });
}

async function search(wd, quick, pg) {
  const r = await req(host + '/search?wd=' + encodeURIComponent(wd) + '&pg=' + (pg || '1'), {});
  const cards = pdfa(r.content, '.search-list&&.vod-card');
  const list = [];
  for (const card of cards) {
    list.push({
      vod_id: pdfh(card, 'a&&data-id'),
      vod_name: pdfh(card, '.title&&Text'),
      vod_pic: pd(card, 'img&&src', host),
      vod_remarks: pdfh(card, '.badge&&Text')
    });
  }
  return JSON.stringify({ list: list });
}

async function play(flag, id, flags) {
  const r = await req(host + '/api/play', {
    method: 'post',
    postType: 'json',
    data: { id: id, flag: flag, sig: local.get('cat_e2e', 'init_sig') }
  });
  const payload = JSON.parse(r.content);
  if (payload.panUrl) {
    return JSON.stringify({ url: payload.panUrl });
  }
  const decrypted = decryptPlayUrl(payload.cipher, '$aesKey', '$aesIv');
  return JSON.stringify({
    url: decrypted,
    header: {
      'Referer': host + '/',
      'X-Decrypted': '1'
    }
  });
}

export function __JS_SPIDER__() {
  return {
    init: init,
    home: home,
    homeVod: homeVod,
    category: category,
    detail: detail,
    search: search,
    play: play
  };
}
''');
        } else if (path == '/index.html') {
          res.headers.contentType = ContentType.html;
          res.write('''
<div class="vod-list">
  <div class="vod-card">
    <a data-id="vod_101" href="/detail/vod_101.html">
      <img data-src="/posters/101.jpg" src="/posters/fallback.jpg" />
      <span class="title">流浪地球2</span>
      <span class="badge">4K杜比</span>
    </a>
  </div>
</div>
''');
        } else if (path == '/cat/1') {
          final pg = req.uri.queryParameters['pg'] ?? '1';
          final area = req.uri.queryParameters['area'] ?? '';
          res.headers.contentType = ContentType.html;
          res.write('''
<div class="cat-list">
  <div class="vod-card">
    <a data-id="vod_cat_$pg">
      <img src="/posters/cat_$pg.jpg" />
      <span class="title">星际穿越-$area-P$pg</span>
      <span class="badge">HDR</span>
    </a>
  </div>
</div>
''');
        } else if (path == '/detail/vod_101.html') {
          res.headers.contentType = ContentType.html;
          res.write('''
<div class="detail">
  <h1 class="vod-title">流浪地球2</h1>
  <img class="vod-poster" src="/posters/101_big.jpg" />
  <div class="vod-desc">太阳即将毁灭，人类启动流浪地球计划。</div>
  <a class="ep-link" data-play="ep_cipher_101">播放</a>
</div>
''');
        } else if (path == '/search') {
          final wd = req.uri.queryParameters['wd'] ?? '';
          res.headers.contentType = ContentType.html;
          res.write('''
<div class="search-list">
  <div class="vod-card">
    <a data-id="vod_101">
      <img src="/posters/101.jpg" />
      <span class="title">搜索命中：$wd</span>
      <span class="badge">HD</span>
    </a>
  </div>
</div>
''');
        } else if (path == '/api/play') {
          final bodyStr = await utf8.decoder.bind(req).join();
          final body = jsonDecode(bodyStr) as Map<String, dynamic>;
          res.headers.contentType = ContentType.json;
          if (body['id'] == 'ep_pan_baidu') {
            res.write(jsonEncode({
              'panUrl': 'push://https://pan.baidu.com/s/1CatVodBaiduShare?pwd=b234',
            }));
          } else if (body['id'] == 'ep_pan_quark') {
            res.write(jsonEncode({
              'panUrl': 'https://pan.quark.cn/s/catplayquark88?pwd=q999',
            }));
          } else {
            res.write(jsonEncode({
              'cipher': encryptedStreamB64,
              'receivedSig': body['sig'],
            }));
          }
        } else {
          res.statusCode = HttpStatus.notFound;
        }
        await res.close();
      });
    });

    tearDown(() async {
      HttpOverrides.global = prevOverrides;
      await server.close(force: true);
    });

    Future<void> runFullLifecycleSuite(CatVodJsRuntimeMode mode) async {
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await Directory.systemTemp.createTemp('cupox_catvod_e2e_');
      final storage = StorageService(supportDirectory: tmpDir);
      await storage.init();
      await storage.setQuarkCookie('__puus=stub_cookie_ok');

      final stubQuark = _StubQuarkDriveEngine();
      final panResolver = PanResolver(
        storage: storage,
        quarkDrive: stubQuark,
        streamProxy: LocalStreamProxy(),
      );
      final jsEngine = CatVodJsEngine(runtimeMode: mode);
      final manager = SourceManager(
        storage: storage,
        catvodJsEngine: jsEngine,
        panResolver: panResolver,
      );
      await manager.init();

      try {
        // 1. Import CatVodOpen config with relative `./nodejs/test_spider.js`
        final imported = await manager.importSubscription('$baseUrl/sub/config.json');
        expect(imported.sites, hasLength(1));
        final site = imported.sites.single;
        expect(site.type, SiteType.catvodJs);
        expect(site.apiUrl, '$baseUrl/sub/nodejs/test_spider.js');

        // 2. init -> home -> homeVod
        await manager.setActiveSite(site.key, refreshHome: true);
        if (mode == CatVodJsRuntimeMode.dartFallback) {
          expect(jsEngine.activeBackendName, 'dart_fallback');
        } else {
          expect(jsEngine.activeBackendName, isNot('uninitialized'));
        }
        expect(manager.homeData.categories, hasLength(2));
        expect(manager.homeData.categories.first.typeName, '电影');
        expect(manager.homeData.items, hasLength(1));
        expect(manager.homeData.items.first.title, '流浪地球2');
        expect(manager.homeData.items.first.posterUrl, '$baseUrl/posters/101.jpg');
        expect(manager.homeData.items.first.remarks, '[4K杜比]');
        expect(
          jsEngine.localStore['cat_e2e:init_sig'],
          CatVodCrypto.md5Hex(baseUrl),
        );

        // Verify spider filter groups wired to BrowsePage
        final catFilters = await manager.loadCategoryFilters(
          manager.homeData.categories.first,
        );
        expect(catFilters.any((g) => g.key == 'area'), isTrue);

        // 3. category(tid, pg, filter, extend)
        final catItems = await manager.loadCategory(
          '1',
          page: 2,
          filters: const BrowseFilterSelection(area: '美国'),
        );
        expect(catItems, hasLength(1));
        expect(catItems.first.title, '星际穿越-美国-P2');

        // 4. search(wd, quick, pg) through aggregateSearch
        final chunks = await manager.aggregateSearch('流浪').toList();
        final matched = chunks
            .where((c) => !c.completed)
            .expand((c) => c.items)
            .toList();
        expect(matched, hasLength(1));
        expect(matched.first.title, '搜索命中：流浪');

        // 5. detail(id) — including automatic Quark share expansion from `push://`!
        final detailed = await manager.loadDetail(manager.homeData.items.first);
        expect(detailed.title, '流浪地球2');
        expect(detailed.content, contains('流浪地球计划'));
        expect(detailed.playSources, hasLength(2));
        expect(detailed.playSources[0].name, '猫源加密直链');
        expect(detailed.playSources[0].episodes.single.url, 'ep_cipher_101');
        expect(detailed.playSources[0].episodes.single.siteKey, site.key);

        // Cloud-drive share link in detail() was automatically expanded via PanResolver!
        expect(stubQuark.expandCalled, isTrue);
        expect(stubQuark.lastPwdId, 'catquark999');
        expect(detailed.playSources[1].episodes.single.isExpandedPanFile, isTrue);
        expect(detailed.playSources[1].episodes.single.panProvider, 'quark');

        // 6. play(flag, id, flags) -> AES-CBC decryption -> final stream + headers
        final directStream = await manager.resolveEpisodeStream(
          detailed.playSources[0].episodes.single,
        );
        expect(directStream.url, realStreamUrl);
        expect(directStream.headers['Referer'], '$baseUrl/');
        expect(directStream.headers['X-Decrypted'], '1');

        // 7A. Cloud-drive linkage in play(): Quark link -> PanResolver + LocalStreamProxy!
        final quarkFromPlay = await manager.resolveEpisodeStream(
          PlayEpisode(
            name: '4K夸克彩蛋',
            url: 'ep_pan_quark',
            siteKey: site.key,
            playFlag: '猫源加密直链',
          ),
        );
        expect(stubQuark.resolveCalled, isTrue);
        expect(stubQuark.lastPwdId, 'catplayquark88');
        expect(quarkFromPlay.useLocalProxy, isTrue);
        expect(quarkFromPlay.qualityLabel, '4K 原画');

        // 7B. Cloud-drive linkage in play(): Baidu `push://` link -> routes into PanResolver!
        await expectLater(
          manager.resolveEpisodeStream(
            PlayEpisode(
              name: '百度彩蛋',
              url: 'ep_pan_baidu',
              siteKey: site.key,
              playFlag: '猫源加密直链',
            ),
          ),
          throwsA(
            isA<PanAuthRequiredException>().having(
              (e) => e.provider,
              'provider',
              PanProvider.baidu,
            ),
          ),
        );
      } finally {
        await jsEngine.dispose();
        await panResolver.streamProxy.dispose();
        if (tmpDir.existsSync()) tmpDir.deleteSync(recursive: true);
      }
    }

    test('executes complete 6-step CatVod spider + pan linkage on host JS runtime', () async {
      await runFullLifecycleSuite(CatVodJsRuntimeMode.auto);
    });

    test('executes complete 6-step CatVod spider + pan linkage on pure-Dart fallback', () async {
      await runFullLifecycleSuite(CatVodJsRuntimeMode.dartFallback);
    });
  });

  group('CatVodJsEngine Resilience Hardening (NO_CONTEXT rebuild, ESM caps, Node timeout)', () {
    HttpOverrides? prevOverrides;

    setUp(() {
      prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
    });

    tearDown(() {
      HttpOverrides.global = prevOverrides;
    });

    test('transparently rebuilds & re-inits session when native channel returns NO_CONTEXT', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.headers.contentType = ContentType('application', 'javascript', charset: 'utf-8');
        req.response.write('export default { init() {}, home() {}, category() {} };');
        await req.response.close();
      });

      const testChannel = MethodChannel('com.cupo.x/js_runtime_test_evict');
      final activeContexts = <String>{};
      var createCount = 0;
      var initCount = 0;
      var categoryCalls = 0;

      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(testChannel, (call) async {
        final args = call.arguments is Map
            ? Map<String, dynamic>.from(call.arguments as Map)
            : const <String, dynamic>{};
        switch (call.method) {
          case 'isAvailable':
            return true;
          case 'createContext':
            createCount++;
            activeContexts.add(args['contextId'].toString());
            return true;
          case 'evalAsync':
            final ctxId = args['contextId'].toString();
            final script = args['script'].toString();
            if (!activeContexts.contains(ctxId)) {
              throw PlatformException(
                code: 'NO_CONTEXT',
                message: 'WebView context evicted: $ctxId',
              );
            }
            if (script.contains('sp["init"]')) {
              initCount++;
              return jsonEncode({'ok': true, 'value': null, 'localDirty': {}});
            }
            if (script.contains('sp["home"]')) {
              return jsonEncode({
                'ok': true,
                'value': jsonEncode({
                  'class': [
                    {'type_id': '1', 'type_name': '电影'},
                  ],
                  'list': [
                    {'vod_id': 'v1', 'vod_name': '首刷电影'},
                  ],
                }),
                'localDirty': {},
              });
            }
            if (script.contains('sp["category"]')) {
              categoryCalls++;
              return jsonEncode({
                'ok': true,
                'value': jsonEncode({
                  'list': [
                    {'vod_id': 'v2', 'vod_name': '重建后拉取成功'},
                  ],
                }),
                'localDirty': {},
              });
            }
            return jsonEncode({'ok': true, 'value': null, 'localDirty': {}});
          case 'disposeContext':
            activeContexts.remove(args['contextId'].toString());
            return null;
          default:
            return null;
        }
      });

      final engine = CatVodJsEngine(
        runtimeMode: CatVodJsRuntimeMode.auto,
        channel: testChannel,
      );
      final site = SiteConfig(
        key: 'evict_site',
        name: '并发淘汰测试站',
        type: SiteType.catvodJs,
        apiUrl: '$baseUrl/spider.js',
      );

      try {
        final home = await engine.fetchHome(site);
        expect(home.items.single.title, '首刷电影');
        expect(createCount, 1);
        expect(initCount, 1);

        // Simulate Android WebView LRU eviction clearing the old context.
        activeContexts.clear();

        // Next call hits NO_CONTEXT -> engine must transparently rebuild, re-init, and succeed!
        final catItems = await engine.fetchCategory(site, '1');
        expect(catItems, hasLength(1));
        expect(catItems.single.title, '重建后拉取成功');
        expect(createCount, 2);
        expect(initCount, 2);
        expect(categoryCalls, 1);
      } finally {
        await engine.dispose();
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(testChannel, null);
        await server.close(force: true);
      }
    });

    test('enforces ESM import maxDepth=8 and maxModules=32 truncation caps', () async {
      final fetchedPaths = <String>[];
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';

      server.listen((req) async {
        final path = req.uri.path;
        fetchedPaths.add(path);
        req.response.headers.contentType = ContentType('application', 'javascript', charset: 'utf-8');

        final deepMatch = RegExp(r'^/deep/m(\d+)\.js$').firstMatch(path);
        if (deepMatch != null) {
          final idx = int.parse(deepMatch.group(1)!);
          if (idx < 12) {
            req.response.write(
              "import { v as next$idx } from './m${idx + 1}.js';\nexport const v = $idx;\n",
            );
          } else {
            req.response.write('export const v = 12;\n');
          }
        } else if (path == '/wide/entry.js') {
          final sb = StringBuffer();
          for (var i = 0; i < 40; i++) {
            sb.writeln("import { w as w$i } from './s$i.js';");
          }
          sb.writeln('export default { init() {} };');
          req.response.write(sb.toString());
        } else if (RegExp(r'^/wide/s\d+\.js$').hasMatch(path)) {
          req.response.write('export const w = 1;\n');
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      final engine = CatVodJsEngine(runtimeMode: CatVodJsRuntimeMode.dartFallback);
      try {
        final deepBundle = await engine.bundleSpiderScript('$baseUrl/deep/m0.js');
        expect(deepBundle.inlinedModuleCount, CatVodJsEngine.maxImportDepth);
        expect(fetchedPaths, contains('/deep/m8.js'));
        expect(fetchedPaths, isNot(contains('/deep/m9.js')));

        fetchedPaths.clear();
        final wideBundle = await engine.bundleSpiderScript('$baseUrl/wide/entry.js');
        expect(wideBundle.inlinedModuleCount, CatVodJsEngine.maxInlinedModules);
        expect(fetchedPaths, contains('/wide/s31.js'));
        expect(fetchedPaths, isNot(contains('/wide/s32.js')));
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test('cleans up Node worker _pending map on RPC timeout', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.headers.contentType = ContentType('application', 'javascript', charset: 'utf-8');
        req.response.write('''
export function __JS_SPIDER__() {
  return {
    init() {},
    search() {
      return new Promise(() => {});
    }
  };
}
''');
        await req.response.close();
      });

      final engine = CatVodJsEngine(
        runtimeMode: CatVodJsRuntimeMode.hostProcess,
        nodeRpcTimeout: const Duration(milliseconds: 350),
      );
      final site = SiteConfig(
        key: 'hang_site',
        name: '超时挂起测试站',
        type: SiteType.catvodJs,
        apiUrl: '$baseUrl/hang.js',
      );

      try {
        await engine.ensureInitialized(site);
        if (engine.activeBackendName == 'node_worker') {
          await expectLater(
            engine.search(site, '测试'),
            throwsA(isA<TimeoutException>()),
          );
          expect(engine.pendingNodeRpcCount, 0);
        }
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });
  });

  group('v1.0.23 Wild CatVodOpen Engine 7-Bug Root-Cause Fixes', () {
    HttpOverrides? prevOverrides;

    setUp(() {
      prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
    });

    tearDown(() {
      HttpOverrides.global = prevOverrides;
    });

    test('1. cat built-in exports (load/Crypto/Uri/jinja2/dayjs/_) & assets://js/lib/* mappings', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.headers.contentType =
            ContentType('application', 'javascript', charset: 'utf-8');
        req.response.write(r'''
import { load, Crypto, Uri, jinja2, dayjs, _ } from 'assets://js/lib/cat.js';
import { load as cheerioLoad } from 'assets://js/lib/cheerio.min.js';
import 'assets://js/lib/crypto-js.js';
import _lod from 'assets://js/lib/lodash.min.js';

async function init(cfg) {}
async function home(filter) {
  const $ = load('<div class="wrap"><a href="/v/1">第一部</a><a href="/v/2">第二部</a></div>');
  const $2 = cheerioLoad('<p>ok</p>');
  const uri = new Uri('https://example.com/api?a=1').addQueryParam('b', '2').replaceQueryParam('a', '9');
  const tpl = jinja2.render('{% for x in items %}{% if x > 1 %}{{ x | string }}{% endif %}{% endfor %}-{{ name | upper }}', { items: [1, 2, 3], name: 'cupo' });
  const dateStr = dayjs('2026-12-15 08:30:00').add(2, 'day').format('YYYY-MM-DD HH:mm');
  const b64 = Crypto.enc.Base64.stringify(Crypto.enc.Utf8.parse('hello'));
  const hmac1 = Crypto.HmacSHA1('msg', 'key').toString(Crypto.enc.Hex);
  const mapped = _.map($('a'), (el) => el.attribs.href);
  const emptyCheck = _.isEmpty($('span.nonexistent'));
  const sorted = _lod.sortBy([{ k: 3 }, { k: 1 }, { k: 2 }], 'k').map(o => o.k).join(',');
  const merged = _.merge({ a: { x: 1 } }, { a: { y: 2 } });
  const cloned = _.cloneDeep(merged);
  cloned.a.x = 99;
  const uniqed = _.uniqBy([{ id: 1 }, { id: 1 }, { id: 2 }], 'id').length;
  const chunked = _.chunk(_.range(1, 5), 2);
  return JSON.stringify({
    class: [{ type_id: '1', type_name: '综合' }],
    list: [{
      vod_id: 'v1',
      vod_name: [
        $2('p').text(),
        uri.toString(),
        tpl,
        dateStr,
        b64,
        hmac1.length,
        mapped.join('|'),
        emptyCheck,
        sorted,
        merged.a.x,
        merged.a.y,
        uniqed,
        _.flatten(chunked).join(''),
        _.get({ nested: { v: 'ok' } }, 'nested.v'),
        _.floor(3.9),
      ].join('::')
    }]
  });
}
export function __jsEvalReturn() { return { init, home }; }
''');
        await req.response.close();
      });

      final engine = CatVodJsEngine(runtimeMode: CatVodJsRuntimeMode.hostProcess);
      final site = SiteConfig(
        key: 'cat_builtins',
        name: 'Cat全量导出测试',
        type: SiteType.catvodJs,
        apiUrl: '$baseUrl/spider.js',
      );
      try {
        final home = await engine.fetchHome(site);
        expect(home.items, hasLength(1));
        expect(
          home.items.single.title,
          'ok::https://example.com/api?a=9&b=2::23-CUPO::2026-12-17 08:30::aGVsbG8=::40::/v/1|/v/2::true::1,2,3::1::2::2::1234::ok::3',
        );
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test('2. fetchDetail preserves routes when detail() omits vod_name & logs errors clearly', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.headers.contentType =
            ContentType('application', 'javascript', charset: 'utf-8');
        req.response.write(r'''
async function init(cfg) {}
async function detail(id) {
  if (id === 'empty') return '{}';
  if (id === 'boom') throw new Error('upstream detail failure');
  return JSON.stringify({
    list: [{
      vod_id: id,
      vod_remarks: '',
      vod_play_from: '视聚场',
      vod_play_url: '点击播放$https://hls.example.com/' + id + '/2000.m3u8'
    }]
  });
}
async function play(flag, id, flags) {
  return JSON.stringify({ parse: 0, url: id });
}
export function __jsEvalReturn() { return { init, detail, play }; }
''');
        await req.response.close();
      });

      final engine = CatVodJsEngine(runtimeMode: CatVodJsRuntimeMode.hostProcess);
      final site = SiteConfig(
        key: 'cntv_like',
        name: '央视测试',
        type: SiteType.catvodJs,
        apiUrl: '$baseUrl/cntv.js',
      );
      try {
        final withTitle = await engine.fetchDetail(
          site,
          'guid_123',
          fallbackTitle: '动物世界',
        );
        expect(withTitle, isNotNull);
        expect(withTitle!.title, '动物世界');
        expect(withTitle.playSources, hasLength(1));
        expect(withTitle.playSources.single.episodes.single.url,
            'https://hls.example.com/guid_123/2000.m3u8');

        final withoutTitle = await engine.fetchDetail(site, 'guid_456');
        expect(withoutTitle, isNotNull);
        expect(withoutTitle!.title, contains('guid_456'));
        expect(withoutTitle.playSources, hasLength(1));

        final emptyDetail = await engine.fetchDetail(site, 'empty');
        expect(emptyDetail, isNull);
        expect(engine.recentErrors.any((e) => e.contains('detail(empty)')), isTrue);

        await expectLater(engine.fetchDetail(site, 'boom'), throwsA(isA<StateError>()));
        expect(engine.recentErrors.any((e) => e.contains('upstream detail failure')), isTrue);
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test('3. minified & obfuscated ESM transpiler handles import *as, ;import"...", Unicode id & export default{}', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.headers.contentType =
            ContentType('application', 'javascript', charset: 'utf-8');
        if (req.uri.path == '/utils.js') {
          req.response.write('export function tag(s){return "[OBF:"+s+"]";}');
        } else if (req.uri.path == '/muban.js') {
          req.response.write('export default{prefix:"DRPY"};');
        } else {
          // Single-line minified + obfuscated `*as` + Unicode identifier + `export default{...}`
          req.response.write(
            r'import"assets://js/lib/crypto-js.js";import *as _0x5f from"./utils.js";import 模板 from"./muban.js";import{load}from"assets://js/lib/cat.js";function init(){}function home(){const $=load("<b>"+_0x5f.tag(模板.prefix)+"</b>");return JSON.stringify({class:[{type_id:"1",type_name:$("b").text()}],list:[]});}export default{init:init,home:home};',
          );
        }
        await req.response.close();
      });

      final engine = CatVodJsEngine(runtimeMode: CatVodJsRuntimeMode.hostProcess);
      final site = SiteConfig(
        key: 'min_obf',
        name: '压缩混淆源',
        type: SiteType.catvodJs,
        apiUrl: '$baseUrl/min.js',
      );
      try {
        final home = await engine.fetchHome(site);
        expect(home.categories, hasLength(1));
        expect(home.categories.single.typeName, '[OBF:DRPY]');
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test('4. bare npm packages (axios/http/https/dayjs/qs) & CatPawOpen Fastify spider run without 404', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';
      final requestedPaths = <String>[];
      server.listen((req) async {
        requestedPaths.add(req.uri.path);
        if (req.uri.path == '/util/req.js') {
          req.response.headers.contentType = ContentType('application', 'javascript', charset: 'utf-8');
          req.response.write('''
import _axios from 'axios';
import https from 'https';
import http from 'http';
const req = _axios.create({
  httpsAgent: new https.Agent({ keepAlive: true }),
  httpAgent: new http.Agent({ keepAlive: true }),
});
export default req;
''');
        } else if (req.uri.path == '/spider/kkys.js') {
          req.response.headers.contentType = ContentType('application', 'javascript', charset: 'utf-8');
          req.response.write('''
import req from '../util/req.js';
import dayjs from 'dayjs';
import qs from 'qs';

async function init(inReq) {
  await inReq.server.db.push(inReq.server.prefix + '/dev', { ok: true });
  return {};
}
async function home(inReq) {
  const dev = await inReq.server.db.getObjectDefault(inReq.server.prefix + '/dev', {});
  const res = await req('$baseUrl/api/cats', {
    method: 'post',
    headers: { 'Content-Type': 'application/x-www-form-urlencoded' },
    data: { ts: dayjs('2026-12-15').format('YYYYMMDD'), ok: dev.ok ? '1' : '0' }
  });
  return { class: res.data.classes };
}
async function detail(inReq) {
  return {
    list: [{
      vod_id: inReq.body.id,
      vod_name: '快看测试片',
      vod_play_from: 'kk',
      vod_play_url: '正片\$play_777'
    }]
  };
}
async function play(inReq) {
  const q = qs.stringify({ id: inReq.body.id });
  return { parse: 0, url: '$baseUrl/stream.m3u8?' + q };
}
export default {
  meta: { key: 'kkys_mock', name: '快看模拟', type: 3 },
  api: async (fastify) => {
    fastify.post('/init', init);
    fastify.post('/home', home);
    fastify.post('/detail', detail);
    fastify.post('/play', play);
  }
};
''');
        } else if (req.uri.path == '/api/cats') {
          final body = await utf8.decoder.bind(req).join();
          req.response.headers.contentType = ContentType.json;
          req.response.write(jsonEncode({
            'classes': [
              {'type_id': '1', 'type_name': '电影($body)'},
            ],
          }));
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      final engine = CatVodJsEngine(runtimeMode: CatVodJsRuntimeMode.hostProcess);
      final site = SiteConfig(
        key: 'kkys_mock',
        name: '快看模拟',
        type: SiteType.catvodJs,
        apiUrl: '$baseUrl/spider/kkys.js',
      );
      try {
        final home = await engine.fetchHome(site);
        expect(home.categories, hasLength(1));
        expect(home.categories.single.typeName, contains('ts=20261215'));
        expect(home.categories.single.typeName, contains('ok=1'));
        // Confirm bare package names were NEVER requested as HTTP URLs
        expect(requestedPaths.any((p) => p.contains('axios') || p.contains('dayjs') || p.contains('https')), isFalse);

        final detail = await engine.fetchDetail(site, 'v99');
        expect(detail, isNotNull);
        final play = await engine.resolvePlay(site, flag: 'kk', id: 'play_777');
        expect(play.url, '$baseUrl/stream.m3u8?id=play_777');
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test('5. wrapCheerio supports Symbol.iterator, attribs, children[0].data, :contains(>), :has, next/prev/parent', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.headers.contentType =
            ContentType('application', 'javascript', charset: 'utf-8');
        req.response.write(r'''
import { load } from './lib/cat.js';
async function init() {}
async function home() {
  const html = `
    <div class="list">
      <div class="card"><h3>片甲</h3><a href="/p/1">播放甲</a><span class="meta">HD</span></div>
      <div class="card"><h3>片乙</h3><a href="/p/2">播放乙</a><span class="meta">4K</span></div>
      <div class="card"><p>无标题</p></div>
    </div>
    <div class="pager"><a href="/p2">下一页</a><a href="/p3">></a></div>
  `;
  const $ = load(html);
  const cards = $('div.card:has(h3)');
  const rows = [];
  for (const el of cards) {
    const a = $(el).find('a').first()[0];
    const h3 = $(el).children('h3')[0];
    const nextMeta = $(el).find('a').next('.meta').text();
    const prevTag = $(el).find('.meta').prev().attr('href');
    const parentCls = $(el).find('h3').parent().attr('class');
    rows.push([a.attribs.href, h3.children[0].data, nextMeta, prevTag, parentCls].join('|'));
  }
  const hasNext = $('.pager > a:contains(下一页)').length === 1;
  const hasArrow = $('.pager > a:contains(>)').length === 1;
  const eq1 = cards.eq(1).find('h3').text();
  const lastMeta = $('.meta').last().text();
  const mapped = cards.map((i, el) => $(el).find('h3').text()).get().join('+');
  return JSON.stringify({
    class: [{ type_id: '1', type_name: '测试' }],
    list: [{
      vod_id: 'dom_ok',
      vod_name: [rows.join(';'), hasNext, hasArrow, eq1, lastMeta, mapped].join('::')
    }]
  });
}
export function __jsEvalReturn() { return { init, home }; }
''');
        await req.response.close();
      });

      final engine = CatVodJsEngine(runtimeMode: CatVodJsRuntimeMode.hostProcess);
      final site = SiteConfig(
        key: 'cheerio_deep',
        name: 'Cheerio深度测试',
        type: SiteType.catvodJs,
        apiUrl: '$baseUrl/dom.js',
      );
      try {
        final home = await engine.fetchHome(site);
        expect(home.items, hasLength(1));
        expect(
          home.items.single.title,
          '/p/1|片甲|HD|/p/1|card;/p/2|片乙|4K|/p/2|card::true::true::片乙::4K::片甲+片乙',
        );
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test('6. req() normalizes single and multiple set-cookie response headers as Array', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        if (req.uri.path == '/single') {
          req.response.headers.add('set-cookie', 'sid=onlyone; Path=/');
          req.response.write('ok1');
        } else if (req.uri.path == '/multi') {
          req.response.headers.add('set-cookie', 'a=1; Path=/');
          req.response.headers.add('set-cookie', 'b=2; Path=/');
          req.response.write('ok2');
        } else {
          req.response.headers.contentType =
              ContentType('application', 'javascript', charset: 'utf-8');
          req.response.write('''
async function init() {}
async function home() {
  const r1 = await req('$baseUrl/single', { method: 'get' });
  const r2 = await req('$baseUrl/multi', { method: 'get' });
  const c1 = Array.isArray(r1.headers['set-cookie'])
    ? r1.headers['set-cookie'].map(x => x.split(';')[0]).join(';')
    : 'NOT_ARRAY';
  const c2 = Array.isArray(r2.headers['set-cookie'])
    ? r2.headers['set-cookie'].map(x => x.split(';')[0]).join(';')
    : 'NOT_ARRAY';
  return JSON.stringify({
    class: [{ type_id: '1', type_name: c1 + '|' + c2 }],
    list: []
  });
}
export function __jsEvalReturn() { return { init, home }; }
''');
        }
        await req.response.close();
      });

      final engine = CatVodJsEngine(runtimeMode: CatVodJsRuntimeMode.hostProcess);
      final site = SiteConfig(
        key: 'cookie_norm',
        name: 'Cookie数组标准化测试',
        type: SiteType.catvodJs,
        apiUrl: '$baseUrl/cookie.js',
      );
      try {
        final home = await engine.fetchHome(site);
        expect(home.categories, hasLength(1));
        expect(home.categories.single.typeName, 'sid=onlyone|a=1;b=2');
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test('7. QuickJS //bb... and binary bytecode sources fail fast with clear Chinese message', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.headers.contentType =
            ContentType('application', 'javascript', charset: 'utf-8');
        if (req.uri.path == '/bb.js') {
          req.response.write('//bbQ0FUT1BTEGNhaWppLmpzLGFzc2V0czovL2pzL2xpYi9jYXQuanMcX19qc0V2YWxSZXR1cm4=');
        } else {
          req.response.add(<int>[0x02, 0x00, 0x01, 0x43, 0x41, 0x54, 0x4f, 0x50, 0x00, 0x00]);
        }
        await req.response.close();
      });

      final engine = CatVodJsEngine(runtimeMode: CatVodJsRuntimeMode.hostProcess);
      try {
        expect(
          CatVodJsEngine.isQuickJsBytecode('//bbQ0FUT1BTEGNhaWppLmpzLGFzc2V0czovL2pz'),
          isTrue,
        );
        expect(
          CatVodJsEngine.isQuickJsBytecode('// normal comment\nexport function init() {}'),
          isFalse,
        );

        await expectLater(
          engine.bundleSpiderScript('$baseUrl/bb.js'),
          throwsA(
            isA<CatVodUnsupportedBytecodeException>().having(
              (e) => e.toString(),
              'message',
              contains('QuickJS 预编译字节码格式'),
            ),
          ),
        );
        await expectLater(
          engine.bundleSpiderScript('$baseUrl/bin.js'),
          throwsA(isA<CatVodUnsupportedBytecodeException>()),
        );
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test('8. [P0] prelude polyfills globalThis in legacy WebView / Chrome 69-70 lacking globalThis', () async {
      // Verify prelude defines globalThis from window/this when globalThis is absent.
      final nodeCheck = await Process.run(
        Platform.isWindows ? 'where' : 'which',
        ['node'],
      );
      if (nodeCheck.exitCode != 0) return;
      final nodePath = nodeCheck.stdout.toString().split(RegExp(r'\r?\n')).first.trim();
      final proc = await Process.start(nodePath, const ['-']);
      final stdoutFuture = proc.stdout.transform(utf8.decoder).join();
      final stderrFuture = proc.stderr.transform(utf8.decoder).join();
      proc.stdin.write('''
const vm = require('vm');
const prelude = ${jsonEncode(kCatVodJsPrelude)};
const win = {};
win.window = win;
win.self = win;
// Simulate legacy WebView (Chrome 69-70) where globalThis is undefined
const ctx = vm.createContext(win);
vm.runInContext('delete globalThis;', ctx);
vm.runInContext(prelude, ctx);
const ok = vm.runInContext('typeof globalThis === "object" && globalThis === window && typeof globalThis.__cupoRequire === "function"', ctx);
const bufOk = vm.runInContext('Buffer.from("6869", "hex").toString("utf8") === "hi" && Buffer.isBuffer(Buffer.concat([Buffer.from("a"), Buffer.alloc(1, 98)]))', ctx);
const urlOk = vm.runInContext('new URL("/v?k=1", "https://ex.com/a/").searchParams.get("k") === "1"', ctx);
console.log(JSON.stringify({ ok, bufOk, urlOk }));
''');
      await proc.stdin.close();
      final exitCode = await proc.exitCode;
      final stdoutText = await stdoutFuture;
      final stderrText = await stderrFuture;
      expect(exitCode, 0, reason: stderrText);
      final decoded = jsonDecode(stdoutText.trim()) as Map<String, dynamic>;
      expect(decoded['ok'], isTrue);
      expect(decoded['bufOk'], isTrue);
      expect(decoded['urlOk'], isTrue);
    });

    test('9. [P1/P2] parseHtmlDom handles standalone / without hanging & guards out-of-range HTML entities', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.headers.contentType =
            ContentType('application', 'javascript', charset: 'utf-8');
        req.response.write(r'''
import { load } from 'assets://js/lib/cat.js';
async function init() {}
async function home() {
  const html = '<br / ><img src="x" / alt="y"><div data-a="1" / / title="ok">&#x99999999; &#9999999999; &#65;</div>';
  const $ = load(html);
  const img = $('img').first();
  const div = $('div').first();
  return JSON.stringify({
    class: [{ type_id: '1', type_name: [img.attr('src'), img.attr('alt'), div.attr('title'), div.text().trim()].join('|') }],
    list: []
  });
}
export function __jsEvalReturn() { return { init, home }; }
''');
        await req.response.close();
      });

      final engine = CatVodJsEngine(runtimeMode: CatVodJsRuntimeMode.hostProcess);
      final site = SiteConfig(
        key: 'html_slash_guard',
        name: 'HTML防死循环测试',
        type: SiteType.catvodJs,
        apiUrl: '$baseUrl/html.js',
      );
      try {
        final home = await engine.fetchHome(site).timeout(const Duration(seconds: 5));
        expect(home.categories, hasLength(1));
        expect(home.categories.single.typeName, 'x|y|ok|&#x99999999; &#9999999999; A');
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });

    test(r'10. [P2] ESM transpiler supports destructuring exports, multi-declarator exports & regex inside template ${}', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final baseUrl = 'http://127.0.0.1:${server.port}';
      server.listen((req) async {
        req.response.headers.contentType =
            ContentType('application', 'javascript', charset: 'utf-8');
        if (req.uri.path == '/exports.js') {
          req.response.write(r'''
const srcObj = { alpha: 'A', beta: 'B', nested: { deep: 'D' } };
export const { alpha, beta: betaAlias, nested: { deep }, fallback = 'F' } = srcObj;
export const n1 = 10, n2 = 20;
export const [headVal, ...restVals] = ['H', 'T1', 'T2'];
const cleaned = `${'{ok}'.replace(/}/g, '').replace(/{/g, '')}`;
export function getCleaned() { return cleaned; }
''');
        } else {
          req.response.write(r'''
import { alpha, betaAlias, deep, fallback, n1, n2, headVal, restVals, getCleaned } from './exports.js';
import { Buffer } from 'buffer';
import { URL } from 'url';
async function init() {}
async function home() {
  const b = Buffer.from('cupo', 'utf8').toString('hex');
  const u = new URL('https://cupo.test/p?x=42').searchParams.get('x');
  return JSON.stringify({
    class: [{
      type_id: '1',
      type_name: [alpha, betaAlias, deep, fallback, n1 + n2, headVal, restVals.join('+'), getCleaned(), b, u].join(':')
    }],
    list: []
  });
}
export function __jsEvalReturn() { return { init, home }; }
''');
        }
        await req.response.close();
      });

      final engine = CatVodJsEngine(runtimeMode: CatVodJsRuntimeMode.hostProcess);
      final site = SiteConfig(
        key: 'esm_destructure',
        name: 'ESM解构多声明测试',
        type: SiteType.catvodJs,
        apiUrl: '$baseUrl/entry.js',
      );
      try {
        final home = await engine.fetchHome(site);
        expect(home.categories, hasLength(1));
        expect(
          home.categories.single.typeName,
          'A:B:D:F:30:H:T1+T2:ok:6375706f:42',
        );
      } finally {
        await engine.dispose();
        await server.close(force: true);
      }
    });
  });

  group('v1.0.23 CatVodNode index.js.md5 Aggregate Bundle & Basic Auth', () {
    HttpOverrides? prevOverrides;

    setUp(() {
      prevOverrides = HttpOverrides.current;
      HttpOverrides.global = null;
    });

    tearDown(() {
      HttpOverrides.global = prevOverrides;
    });

    test('HttpClient.extractBasicAuth converts user:pass@ to Basic Authorization & redacts display URL', () {
      final parsed = cupo_http.HttpClient.extractBasicAuth(
        'https://alice:s3cr3t@demo.example.invalid/cat/index.js.md5?v=1',
      );
      expect(parsed.cleanUrl, 'https://demo.example.invalid/cat/index.js.md5?v=1');
      expect(
        parsed.authHeaders['Authorization'],
        'Basic ${base64Encode(utf8.encode('alice:s3cr3t'))}',
      );
      expect(
        cupo_http.HttpClient.stripUserInfoForDisplay(
          'https://alice:s3cr3t@demo.example.invalid/cat/index.js.md5',
        ),
        'https://demo.example.invalid/cat/index.js.md5',
      );
      expect(CatPawBundleHost.isJsMd5Url('https://demo.example.invalid/index.js.md5'), isTrue);
      expect(
        CatPawBundleHost.stripMd5Suffix('https://alice:s3cr3t@demo.example.invalid/cat/index.js.md5'),
        'https://alice:s3cr3t@demo.example.invalid/cat/index.js',
      );
    });

    test('imports Basic-Auth *.js.md5 CatVodNode bundle, enumerates /config sites & runs 6-step lifecycle + 401 guard', () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final expectedAuth = 'Basic ${base64Encode(utf8.encode('demoUser:demoPass'))}';
      final authSeenPaths = <String>[];

      // Synthetic CatVodNode CJS Fastify-style aggregate bundle (0 external deps)
      const syntheticBundleJs = r'''
'use strict';
module.exports = {
  async start(cfg) {
    const brand = (cfg && cfg.brand) || 'MockCatPaw';
    const srv = globalThis.catServerFactory((req, res) => {
      const chunks = [];
      req.on('data', (c) => chunks.push(c));
      req.on('end', () => {
        let body = {};
        try {
          const raw = Buffer.concat(chunks).toString('utf8');
          if (raw) body = JSON.parse(raw);
        } catch (_) {}
        res.setHeader('Content-Type', 'application/json; charset=utf-8');
        if (req.method === 'GET' && req.url === '/config') {
          res.end(JSON.stringify({
            video: {
              sites: [
                { key: 'nodejs_demo_vod', name: brand + '测试站', type: 3, api: '/spider/demo_vod/3', searchable: 1, quickSearch: 1 },
                { key: 'nodejs_demo_2', name: brand + '二号站', type: 3, api: '/spider/demo_2/3', searchable: 1, quickSearch: 0 }
              ]
            }
          }));
          return;
        }
        if (req.url === '/spider/demo_vod/3/init') {
          res.end(JSON.stringify({ ok: true }));
          return;
        }
        if (req.url === '/spider/demo_vod/3/home') {
          res.end(JSON.stringify({
            class: [{ type_id: 'movie', type_name: '电影' }],
            list: [{ vod_id: 'm100', vod_name: '测试影片', vod_pic: 'https://img.example.invalid/p.jpg', vod_remarks: '4K' }]
          }));
          return;
        }
        if (req.url === '/spider/demo_vod/3/category') {
          res.end(JSON.stringify({
            list: [{ vod_id: 'm200', vod_name: '分类影片_' + body.id + '_p' + body.page, vod_pic: '', vod_remarks: 'HD' }]
          }));
          return;
        }
        if (req.url === '/spider/demo_vod/3/search') {
          res.end(JSON.stringify({
            list: [{ vod_id: 's300', vod_name: '搜索命中:' + body.wd, vod_pic: '', vod_remarks: '1080P' }]
          }));
          return;
        }
        if (req.url === '/spider/demo_vod/3/detail') {
          res.end(JSON.stringify({
            list: [{ vod_id: body.id, vod_play_from: '极速线路', vod_play_url: '第1集$ep_777' }]
          }));
          return;
        }
        if (req.url === '/spider/demo_vod/3/play') {
          res.end(JSON.stringify({ parse: 0, url: '/proxy/stream/' + body.id + '.m3u8' }));
          return;
        }
        res.statusCode = 404;
        res.end('{}');
      });
    });
    await new Promise((resolve) => srv.listen(9988, '127.0.0.1', resolve));
    return srv;
  }
};
''';

      server.listen((req) async {
        final authHeader = req.headers.value(HttpHeaders.authorizationHeader);
        if (authHeader != expectedAuth) {
          req.response.statusCode = HttpStatus.unauthorized;
          req.response.write('Invalid credentials');
          await req.response.close();
          return;
        }
        authSeenPaths.add(req.uri.path);
        if (req.uri.path == '/cat/index.js.md5') {
          req.response.write('abcdef0123456789abcdef0123456789');
        } else if (req.uri.path == '/cat/index.js') {
          req.response.headers.contentType =
              ContentType('application', 'javascript', charset: 'utf-8');
          req.response.write(syntheticBundleJs);
        } else if (req.uri.path == '/cat/index.config.js') {
          req.response.headers.contentType =
              ContentType('application', 'javascript', charset: 'utf-8');
          req.response.write('module.exports = { brand: "合成聚合" };');
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      final tempCache = await Directory.systemTemp.createTemp('cupox_catpaw_test_');
      final host = CatPawBundleHost(cacheRoot: tempCache);
      final loader = SubscriptionLoader(catPawHost: host);
      final engine = CatVodJsEngine(
        runtimeMode: CatVodJsRuntimeMode.hostProcess,
        catPawHost: host,
      );

      try {
        // 1. Wrong Basic Auth credentials -> clear Chinese 401 message
        await expectLater(
          loader.loadFromUrl(
            'http://wrong:pass@127.0.0.1:${server.port}/cat/index.js.md5',
          ),
          throwsA(
            isA<FormatException>().having(
              (e) => e.message,
              'message',
              contains('HTTP 401'),
            ),
          ),
        );

        // 2. Valid Basic Auth `*.js.md5` -> auto-maps to sibling `index.js` + `index.config.js`
        final imported = await loader.loadFromUrl(
          'http://demoUser:demoPass@127.0.0.1:${server.port}/cat/index.js.md5',
        );
        expect(authSeenPaths, containsAll(['/cat/index.js.md5', '/cat/index.js', '/cat/index.config.js']));
        expect(imported.sites, hasLength(2));
        final site = imported.sites.first;
        expect(site.type, SiteType.catvodJs);
        expect(site.name, '合成聚合测试站');
        expect(CatPawBundleHost.isCatPawBundleSiteUrl(site.apiUrl), isTrue);

        // 3. Full 6-step lifecycle through CatVodJsEngine
        final home = await engine.fetchHome(site);
        expect(home.categories, hasLength(1));
        expect(home.items.single.title, '测试影片');

        final catItems = await engine.fetchCategory(site, 'movie', page: 2);
        expect(catItems.single.title, '分类影片_movie_p2');

        final searchItems = await engine.search(site, '星际');
        expect(searchItems.single.title, '搜索命中:星际');

        final detail = await engine.fetchDetail(site, 'm100', fallbackTitle: '测试影片');
        expect(detail, isNotNull);
        expect(detail!.title, '测试影片');
        expect(detail.playSources.single.episodes.single.url, 'ep_777');

        final play = await engine.resolvePlay(site, flag: '极速线路', id: 'ep_777');
        expect(play.url, matches(RegExp(r'^http://127\.0\.0\.1:\d+/proxy/stream/ep_777\.m3u8$')));

        // 4. Direct `index.js` URL (without `.md5`) also enumerates all sites
        final directImport = await loader.loadFromUrl(
          'http://demoUser:demoPass@127.0.0.1:${server.port}/cat/index.js',
        );
        expect(directImport.sites, hasLength(2));
      } finally {
        await engine.dispose();
        await server.close(force: true);
        if (tempCache.existsSync()) {
          await tempCache.delete(recursive: true);
        }
      }
    });

    test('zero-preset public closed loop: LAN push Basic-Auth index.js.md5 activates media site, survives cold restart & refreshes', () async {
      SharedPreferences.setMockInitialValues({});
      final supportDir = await Directory.systemTemp.createTemp('cupox_pub_loop_');
      final cacheDir1 = await Directory.systemTemp.createTemp('cupox_catpaw_c1_');
      final cacheDir2 = await Directory.systemTemp.createTemp('cupox_catpaw_c2_');
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      final expectedAuth = 'Basic ${base64Encode(utf8.encode('pubUser:pubPass'))}';
      var md5FetchCount = 0;

      const bundleJs = r'''
'use strict';
module.exports = {
  async start() {
    const srv = globalThis.catServerFactory((req, res) => {
      const chunks = [];
      req.on('data', (c) => chunks.push(c));
      req.on('end', () => {
        let body = {};
        try {
          const raw = Buffer.concat(chunks).toString('utf8');
          if (raw) body = JSON.parse(raw);
        } catch (_) {}
        res.setHeader('Content-Type', 'application/json; charset=utf-8');
        if (req.method === 'GET' && req.url === '/config') {
          res.end(JSON.stringify({
            video: {
              sites: [
                { key: 'nodejs_baseset', name: '配置中心', type: 3, api: '/spider/baseset/3', searchable: 0 },
                { key: 'nodejs_live_vod', name: '影院主站', type: 3, api: '/spider/live_vod/3', searchable: 1, quickSearch: 1 }
              ]
            }
          }));
          return;
        }
        if (req.url === '/spider/live_vod/3/init') { res.end('{}'); return; }
        if (req.url === '/spider/live_vod/3/home') {
          res.end(JSON.stringify({
            class: [{ type_id: '1', type_name: '热播' }],
            list: [{ vod_id: 'v_cold', vod_name: '冷启复现片', vod_pic: '', vod_remarks: '4K' }]
          }));
          return;
        }
        if (req.url === '/spider/live_vod/3/detail') {
          res.end(JSON.stringify({
            list: [{ vod_id: body.id, vod_play_from: '直连', vod_play_url: '正片$p_cold' }]
          }));
          return;
        }
        if (req.url === '/spider/live_vod/3/play') {
          res.end(JSON.stringify({ parse: 0, url: '/proxy/cold_' + body.id + '.m3u8' }));
          return;
        }
        res.statusCode = 404;
        res.end('{}');
      });
    });
    await new Promise((resolve) => srv.listen(8888, '127.0.0.1', resolve));
    return srv;
  }
};
''';

      server.listen((req) async {
        if (req.headers.value(HttpHeaders.authorizationHeader) != expectedAuth) {
          req.response.statusCode = HttpStatus.unauthorized;
          await req.response.close();
          return;
        }
        if (req.uri.path == '/pub/index.js.md5') {
          md5FetchCount++;
          req.response.write('11223344556677889900aabbccddeeff');
        } else if (req.uri.path == '/pub/index.js') {
          req.response.headers.contentType =
              ContentType('application', 'javascript', charset: 'utf-8');
          req.response.write(bundleJs);
        } else {
          req.response.statusCode = HttpStatus.notFound;
        }
        await req.response.close();
      });

      Future<void> closeSession(SourceManager manager, CatPawBundleHost host) async {
        // Import and refresh return before the background home request finishes.
        if (manager.isLoadingHome) {
          final done = Completer<void>();
          void onHomeChanged() {
            if (manager.isLoadingHome) return;
            manager.removeListener(onHomeChanged);
            done.complete();
          }

          manager.addListener(onHomeChanged);
          await done.future;
        }
        // SourceManager.dispose starts engine cleanup without awaiting it.
        await host.dispose();
        manager.dispose();
      }

      final host1 = CatPawBundleHost(cacheRoot: cacheDir1);
      final storage1 = StorageService(supportDirectory: supportDir);
      await storage1.init();
      final manager1 = SourceManager(
        storage: storage1,
        subscriptionLoader: SubscriptionLoader(catPawHost: host1),
        catvodJsEngine: CatVodJsEngine(
          runtimeMode: CatVodJsRuntimeMode.hostProcess,
          catPawHost: host1,
        ),
      );
      await manager1.init();

      late final CatPawBundleHost host2;
      SourceManager? manager2;
      try {
        // Fresh 0-preset state starts empty
        expect(manager1.sites, isEmpty);

        // 1. Push Basic-Auth `index.js.md5` via LAN QR push
        final pushUrl =
            'http://pubUser:pubPass@127.0.0.1:${server.port}/pub/index.js.md5';
        final pushRes = await LanPushServer.applyPayloadToSourceManager(
          manager1,
          LanPushPayload(type: LanPushType.subscriptionUrl, value: pushUrl),
        );
        expect(pushRes.ok, isTrue, reason: pushRes.message);
        expect(pushRes.siteCount, 2);

        // Skips utility `nodejs_baseset` and auto-activates `nodejs_live_vod`
        expect(manager1.activeSite?.key, 'nodejs_live_vod');
        expect(storage1.subscriptionUrl, pushUrl);
        expect(storage1.getSites(), hasLength(2));

        // 2. Simulate full cold restart: tear down first manager & host completely
        await closeSession(manager1, host1);

        host2 = CatPawBundleHost(cacheRoot: cacheDir2);
        final storage2 = StorageService(supportDirectory: supportDir);
        await storage2.init();
        manager2 = SourceManager(
          storage: storage2,
          subscriptionLoader: SubscriptionLoader(catPawHost: host2),
          catvodJsEngine: CatVodJsEngine(
            runtimeMode: CatVodJsRuntimeMode.hostProcess,
            catPawHost: host2,
          ),
        );
        await manager2.init();

        // Restored directly from SharedPreferences with zero re-import!
        expect(manager2.sites, hasLength(2));
        expect(manager2.activeSite?.key, 'nodejs_live_vod');

        await manager2.loadHome(forceRefresh: true);
        expect(manager2.homeError, isEmpty);
        expect(manager2.homeData.items, hasLength(1));
        expect(manager2.homeData.items.single.title, '冷启复现片');

        final detailed = await manager2.loadDetail(manager2.homeData.items.single);
        expect(detailed.playSources, hasLength(1));
        final ep = detailed.playSources.single.episodes.single;
        final stream = await manager2.resolveEpisodeStream(
          ep,
          siteKey: detailed.siteKey,
          playFlag: detailed.playSources.single.name,
        );
        expect(stream.url, matches(RegExp(r'^http://127\.0\.0\.1:\d+/proxy/cold_p_cold\.m3u8$')));

        // 3. Refresh persisted subscription re-fetches index.js.md5 with Basic Auth
        final beforeRefresh = md5FetchCount;
        final refreshed = await manager2.refreshSubscription();
        expect(refreshed, isNotNull);
        expect(md5FetchCount, greaterThan(beforeRefresh));
        expect(manager2.activeSite?.key, 'nodejs_live_vod');
      } finally {
        if (manager2 != null) await closeSession(manager2, host2);
        await server.close(force: true);
        for (final d in [supportDir, cacheDir1, cacheDir2]) {
          if (d.existsSync()) await d.delete(recursive: true);
        }
      }
    });
  });
}
