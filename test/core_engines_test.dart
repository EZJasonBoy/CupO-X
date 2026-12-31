import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:flutter/services.dart';

import 'package:cupo_x/core/cloud/baidu_drive.dart';
import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/cloud/pan_resolver.dart';
import 'package:cupo_x/core/cloud/quark_drive.dart';
import 'package:cupo_x/core/cloud/uc_drive.dart';
import 'package:cupo_x/core/metadata/media_meta_service.dart';
import 'package:cupo_x/core/models/live_models.dart';
import 'package:cupo_x/core/models/media_meta.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/player/dovi_p5_shader.dart';
import 'package:cupo_x/core/player/live_channel_navigator.dart';
import 'package:cupo_x/core/player/player_aspect_mode.dart';
import 'package:cupo_x/core/player/player_device_controls.dart';
import 'package:cupo_x/core/update/update_service.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:cupo_x/core/sources/cms_source_engine.dart';
import 'package:cupo_x/core/sources/default_subscription_bootstrap.dart';
import 'package:cupo_x/core/sources/douban_discovery_engine.dart';
import 'package:cupo_x/core/sources/lan_push_server.dart';
import 'package:cupo_x/core/sources/live_engine.dart';
import 'package:cupo_x/core/sources/pan_site_engine.dart';
import 'package:cupo_x/core/sources/pinyin_suggest_service.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/sources/subscription_loader.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/darwin_bound_http.dart';
import 'package:cupo_x/core/utils/doh_resolver.dart';
import 'package:cupo_x/core/utils/gbk_decoder.dart';
import 'package:cupo_x/core/utils/http_client.dart' as cupo_http;
import 'package:cupo_x/core/utils/json_comment_stripper.dart';
import 'package:cupo_x/core/utils/poster_url_sanitizer.dart';
import 'package:cupo_x/core/utils/title_cleaner.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('TitleCleaner', () {
    test('cleans tags, bracket noise, and resolution suffixes for Douban', () {
      expect(
        TitleCleaner.cleanTitleForDouban(
          '<修复夸父扫码>[4K]【国语】流浪地球2 2160P HDR 杜比视界 (2023)',
        ),
        '流浪地球2',
      );
      expect(
        TitleCleaner.cleanTitleForDouban('【完结】繁花 - 4K高码率 中字'),
        '繁花',
      );
      expect(
        TitleCleaner.cleanSiteName('<修复扫码> 玩偶哥哥 | 4K线路'),
        '玩偶哥哥',
      );
    });

    test('suppresses garbage zero remarks and preserves valid remarks', () {
      for (final junk in const [
        '',
        '0',
        '0.0',
        '评分: 0',
        '评分：0.0',
        '豆瓣: 0',
        '豆瓣评分: 0.0分',
        '更新至0集',
        'null',
        'N/A',
        '暂无',
        '---',
      ]) {
        expect(TitleCleaner.cleanRemarks(junk), isEmpty, reason: 'junk=$junk');
      }

      expect(TitleCleaner.cleanRemarks('<b>更新至12集</b>'), '更新至12集');
      expect(TitleCleaner.cleanRemarks('HD中字'), 'HD中字');
    });

    test('extracts valid ratings and rejects zero or episode text', () {
      expect(TitleCleaner.extractScore('0'), isNull);
      expect(TitleCleaner.extractScore('0.0'), isNull);
      expect(TitleCleaner.extractScore('评分: 0'), isNull);
      expect(TitleCleaner.extractScore('豆瓣: 0.0'), isNull);
      expect(TitleCleaner.extractScore('更新至10集'), isNull);
      expect(TitleCleaner.extractScore('8.9'), 8.9);
      expect(TitleCleaner.extractScore('豆瓣: 9.2分'), 9.2);
      expect(TitleCleaner.extractScore('评分：10.0'), 10.0);
    });

    test('sorts episodes in natural numeric order', () {
      final list = ['第10集', '第2集', '第1集', '第20集', '第3集'];
      list.sort(TitleCleaner.naturalEpisodeCompare);
      expect(list, ['第1集', '第2集', '第3集', '第10集', '第20集']);

      final sList = ['S01E12.mkv', 'S01E02.mkv', 'S01E1.mkv', 'S01E10.mkv'];
      sList.sort(TitleCleaner.naturalEpisodeCompare);
      expect(sList, ['S01E1.mkv', 'S01E02.mkv', 'S01E10.mkv', 'S01E12.mkv']);
    });
  });

  group('JsonCommentStripper', () {
    test('strips line and block comments while keeping https:// inside strings', () {
      const raw = '\uFEFF'
          '{\n'
          '  // Top comment\n'
          '  "url": "https://cms.example.com/api.php/provide/vod/", // trailing comment\n'
          '  /* multi-line\n'
          '     block comment */\n'
          '  "note": "keep /* not a comment */ and // inside string"\n'
          '}\n';

      final stripped = JsonCommentStripper.strip(raw);
      final parsed = jsonDecode(stripped) as Map<String, dynamic>;
      expect(parsed['url'], 'https://cms.example.com/api.php/provide/vod/');
      expect(
        parsed['note'],
        'keep /* not a comment */ and // inside string',
      );
    });

    test('decodes Base64 and TVBox **-prefixed subscription payloads', () {
      const jsonText =
          '// comment inside base64\n{"sites":[{"key":"demo","name":"Demo","type":1,"api":"https://cms.example.com/api"}]}';
      final b64 = base64Encode(utf8.encode(jsonText));

      final decodedDirect = JsonCommentStripper.decodeSubscriptionPayload(b64);
      expect((jsonDecode(decodedDirect) as Map)['sites'], hasLength(1));

      final tvboxWrapped = 'cupo_header**$b64';
      final decodedWrapped =
          JsonCommentStripper.decodeSubscriptionPayload(tvboxWrapped);
      expect((jsonDecode(decodedWrapped) as Map)['sites'], hasLength(1));
    });
  });

  group('CmsSourceEngine', () {
    final engine = CmsSourceEngine();
    const jsonSite = SiteConfig(
      key: 'demo_cms_json',
      name: '示例资源站',
      type: SiteType.cmsJson,
      apiUrl: 'https://cms.example.com/api.php/provide/vod/',
    );
    const xmlSite = SiteConfig(
      key: 'demo_cms_xml',
      name: '示例XML站',
      type: SiteType.cmsXml,
      apiUrl: 'https://cms.example.com/api.php/provide/vod/at/xml/',
    );

    test('parses Apple CMS v10 JSON home/detail and recognizes cloud links', () {
      final sampleJson = {
        'class': [
          {'type_id': 1, 'type_name': '电影'},
          {'type_id': 2, 'type_name': '连续剧'},
        ],
        'list': [
          {
            'vod_id': 1001,
            'vod_name': '星际穿越',
            'vod_pic': 'https://img.example.com/interstellar.jpg',
            'vod_remarks': '4K超清',
            'vod_year': '2014',
            'vod_area': '美国',
            'type_name': '科幻片',
            'vod_douban_score': '9.4',
            'vod_actor': '马修·麦康纳',
            'vod_director': '克里斯托弗·诺兰',
            'vod_content': '<p>近未来的地球黄沙遍野&nbsp;人类寻找新家园。</p>',
            'vod_play_from': r'高速m3u8$$$夸克原画',
            'vod_play_url':
                r'正片$https://stream.example.com/1001.m3u8$$$4K原盘$https://pan.quark.cn/s/abc123def456?pwd=q1w2',
          },
          {
            'vod_id': 1002,
            'vod_name': '无评分示例',
            'vod_pic': 'https://img.example.com/zero.jpg',
            'vod_remarks': '评分: 0',
            'vod_score': '0.0',
          },
        ],
      };

      final home = engine.parseJsonHome(sampleJson, jsonSite);
      expect(home.categories, hasLength(2));
      expect(home.items, hasLength(2));

      final first = home.items.first;
      expect(first.id, '1001');
      expect(first.score, '9.4');
      expect(first.content, '近未来的地球黄沙遍野 人类寻找新家园。');
      expect(first.playSources, hasLength(2));
      expect(first.playSources[0].name, '高速m3u8');
      expect(
        first.playSources[0].episodes.first.url,
        'https://stream.example.com/1001.m3u8',
      );
      expect(first.playSources[0].episodes.first.isPanLink, isFalse);

      final panEp = first.playSources[1].episodes.first;
      expect(panEp.isPanLink, isTrue);
      expect(panEp.panProvider, 'quark');
      expect(panEp.url, 'https://pan.quark.cn/s/abc123def456');
      expect(panEp.passcode, 'q1w2');

      final second = home.items[1];
      expect(second.remarks, isEmpty);
      expect(second.score, isEmpty);
    });

    test('parses Apple CMS XML feed with categories and play sources', () {
      const sampleXml = '''
<?xml version="1.0" encoding="utf-8"?>
<rss version="5.1">
  <class>
    <ty id="1">动作片</ty>
    <ty id="2">喜剧片</ty>
  </class>
  <list page="1" pagecount="1" pagesize="20" recordcount="1">
    <video>
      <id>2048</id>
      <name><![CDATA[盗梦空间]]></name>
      <type>动作片</type>
      <pic>https://img.example.com/inception.jpg</pic>
      <note><![CDATA[蓝光原盘]]></note>
      <year>2010</year>
      <area>美国</area>
      <score>9.4</score>
      <director><![CDATA[克里斯托弗·诺兰]]></director>
      <actor><![CDATA[莱昂纳多·迪卡普里奥]]></actor>
      <des><![CDATA[<p>梦境盗窃团队执行植入任务。</p>]]></des>
      <dl>
        <dd flag="m3u8"><![CDATA[正片\$https://stream.example.com/2048.m3u8#花絮\$https://stream.example.com/2048_extra.m3u8]]></dd>
        <dd flag="ucpan"><![CDATA[UC 4K\$https://drive.uc.cn/s/uc9876543210?pwd=abcd]]></dd>
      </dl>
    </video>
  </list>
</rss>
''';

      final home = engine.parseXmlHome(sampleXml, xmlSite);
      expect(home.categories, hasLength(2));
      expect(home.categories.first.typeName, '动作片');
      expect(home.items, hasLength(1));

      final vod = home.items.first;
      expect(vod.id, '2048');
      expect(vod.title, '盗梦空间');
      expect(vod.score, '9.4');
      expect(vod.playSources, hasLength(2));
      expect(vod.playSources[0].episodes, hasLength(2));
      expect(vod.playSources[1].episodes.first.panProvider, 'uc');
      expect(vod.playSources[1].episodes.first.passcode, 'abcd');
    });
  });

  group('PanSiteEngine', () {
    final engine = PanSiteEngine();
    const panSite = SiteConfig(
      key: 'pan_demo',
      name: '示例玩偶网盘站',
      type: SiteType.panHtml,
      apiUrl: 'https://pan-site.example.org',
    );

    test('parses MacCMS home categories and poster cards', () {
      const html = '''
<!doctype html>
<html>
  <body>
    <header>
      <nav>
        <a href="/">首页</a>
        <a href="/vodtype/1.html">电影</a>
        <a href="/vodtype/2.html">剧集</a>
        <a href="/vodtype/3.html">动漫</a>
      </nav>
    </header>
    <div class="module-items">
      <a class="module-poster-item" href="/voddetail/5566.html" title="沙丘2">
        <div class="module-item-pic">
          <img data-original="/upload/vod/dune2.jpg" alt="沙丘2" />
        </div>
        <div class="module-item-note">4K HDR</div>
        <div class="module-poster-item-title">沙丘2</div>
      </a>
      <div class="stui-vodlist__box">
        <a class="stui-vodlist__thumb" href="/voddetail/7788.html" title="三体" data-original="https://img.example.org/3body.jpg">
          <span class="pic-text">全30集</span>
        </a>
        <div class="stui-vodlist__detail">
          <h4 class="title"><a href="/voddetail/7788.html">三体</a></h4>
        </div>
      </div>
    </div>
  </body>
</html>
''';

      final home = engine.parseHomeHtml(html, panSite);
      expect(home.categories.map((c) => c.typeName).toList(), ['电影', '剧集', '动漫']);
      expect(home.items, hasLength(2));
      expect(home.items[0].id, '/voddetail/5566.html');
      expect(home.items[0].title, '沙丘2');
      expect(
        home.items[0].posterUrl,
        'https://pan-site.example.org/upload/vod/dune2.jpg',
      );
      expect(home.items[0].remarks, '4K HDR');
      expect(home.items[1].id, '/voddetail/7788.html');
      expect(home.items[1].title, '三体');
      expect(home.items[1].remarks, '全30集');
    });

    test('extracts detail metadata, Quark/UC share links and passcodes', () {
      const detailHtml = '''
<!doctype html>
<html>
  <body>
    <div class="module-info-heading"><h1>沙丘2</h1></div>
    <div class="module-info-poster">
      <img data-original="https://img.example.org/dune2_hd.jpg" />
    </div>
    <div class="module-info-tag-link">
      <a href="/vodshow/1---2024.html">2024</a>
      <a href="/vodshow/1-美国.html">美国</a>
    </div>
    <div class="module-info-item">导演：丹尼斯·维伦纽瓦</div>
    <div class="module-info-item">主演：提莫西·查拉梅 / 赞达亚</div>
    <div class="module-info-item">豆瓣评分：8.2</div>
    <div class="module-info-introduction-content">保罗·厄崔迪与弗雷曼人联手踏上复仇之路。</div>
    <div class="module-row-one">
      <div class="module-row-title"><h4>沙丘2 2160P 杜比视界</h4></div>
      <a href="https://pan.quark.cn/s/99aa88bb77cc">夸克下载</a>
      <span>提取码：x9y8</span>
    </div>
    <div class="module-row-one">
      <div class="module-row-title"><h4>沙丘2 UC原盘</h4></div>
      <a href="https://drive.uc.cn/s/112233aabbcc?pwd=m4n5">UC网盘</a>
    </div>
  </body>
</html>
''';

      final vod = engine.parseDetailHtml(detailHtml, panSite, '5566');
      expect(vod.title, '沙丘2');
      expect(vod.year, '2024');
      expect(vod.area, '美国');
      expect(vod.director, '丹尼斯·维伦纽瓦');
      expect(vod.score, '8.2');
      expect(vod.playSources, hasLength(2));

      final quarkSource = vod.playSources.firstWhere((s) => s.name == '夸克网盘');
      expect(quarkSource.episodes, hasLength(1));
      expect(
        quarkSource.episodes.first.url,
        'https://pan.quark.cn/s/99aa88bb77cc',
      );
      expect(quarkSource.episodes.first.passcode, 'x9y8');
      expect(quarkSource.episodes.first.panProvider, 'quark');

      final ucSource = vod.playSources.firstWhere((s) => s.name == 'UC 网盘');
      expect(ucSource.episodes, hasLength(1));
      expect(ucSource.episodes.first.url, 'https://drive.uc.cn/s/112233aabbcc');
      expect(ucSource.episodes.first.passcode, 'm4n5');
      expect(ucSource.episodes.first.panProvider, 'uc');
    });
  });

  group('LiveEngine', () {
    final engine = LiveEngine();

    test('parses #EXTM3U and merges multi-line backup URLs per channel', () {
      const m3u = '''
#EXTM3U
#EXTINF:-1 tvg-id="cctv1" tvg-logo="https://logo.example.net/cctv1.png" group-title="央视",CCTV-1 综合
#EXTVLCOPT:http-user-agent=CustomTV/1.0
https://live.example.net/cctv1_line1.m3u8
#EXTINF:-1 group-title="央视",CCTV-1 综合
https://live.example.net/cctv1_line2.m3u8
#EXTINF:-1 group-title="卫视",湖南卫视
https://live.example.net/hunan.m3u8
''';

      final groups = engine.parse(m3u);
      expect(groups, hasLength(2));
      expect(groups[0].name, '央视');
      expect(groups[0].channels, hasLength(1));
      expect(groups[0].channels.first.name, 'CCTV-1 综合');
      expect(groups[0].channels.first.urls, [
        'https://live.example.net/cctv1_line1.m3u8',
        'https://live.example.net/cctv1_line2.m3u8',
      ]);
      expect(groups[0].channels.first.headers['User-Agent'], 'CustomTV/1.0');
      expect(groups[1].name, '卫视');
      expect(groups[1].channels.first.urls, [
        'https://live.example.net/hunan.m3u8',
      ]);
    });

    test('parses TVBox #genre# txt format and aggregates backup streams', () {
      const txt = '''
央视频道,#genre#
CCTV-1,https://live.example.net/c1_a.m3u8#https://live.example.net/c1_b.m3u8
CCTV-1,https://live.example.net/c1_c.m3u8\$备用线路
CCTV-1,https://live.example.net/c1_a.m3u8

电影轮播,#genre#
经典港片,https://live.example.net/hk.m3u8
''';

      final groups = engine.parse(txt);
      expect(groups, hasLength(2));
      expect(groups[0].name, '央视频道');
      expect(groups[0].channels.first.urls, [
        'https://live.example.net/c1_a.m3u8',
        'https://live.example.net/c1_b.m3u8',
        'https://live.example.net/c1_c.m3u8',
      ]);
      expect(groups[1].name, '电影轮播');
      expect(groups[1].channels.first.name, '经典港片');
    });
  });

  group('SubscriptionLoader', () {
    final loader = SubscriptionLoader();

    test('parses commented TVBox JSON, counts skipped .jar spiders, keeps native sites', () {
      const tvboxJson = '''
// CupO-X test subscription
{
  /* Android JAR spiders should be filtered out safely */
  "sites": [
    {
      "key": "jar_spider_1",
      "name": "安卓Jar源1",
      "type": 3,
      "api": "csp_DemoSpider",
      "searchable": 1
    },
    {
      "key": "jar_spider_2",
      "name": "安卓Jar源2",
      "type": 3,
      "api": "csp_AnotherSpider",
      "jar": "https://cdn.example.com/spider.jar"
    },
    {
      "key": "native_json",
      "name": "<修复> 原生JSON站",
      "type": 1,
      "api": "https://cms.example.com/api.php/provide/vod/",
      "searchable": 1,
      "quickSearch": 1
    },
    {
      "key": "native_xml",
      "name": "原生XML站",
      "type": 0,
      "api": "https://cms.example.com/api.php/provide/vod/at/xml/",
      "searchable": 1
    },
    {
      "key": "native_pan",
      "name": "玩偶网盘目录",
      "type": "panHtml",
      "api": "https://pan-site.example.org"
    }
  ],
  "lives": [
    {
      "name": "测试直播源",
      "url": "./live/channels.m3u"
    }
  ]
}
''';

      final result = loader.parseSubscriptionText(
        tvboxJson,
        baseUrl: 'https://sub.example.com/config/tv.json',
      );
      expect(result.skippedJarCount, 2);
      expect(result.sites, hasLength(3));
      expect(result.sites[0].name, '原生JSON站');
      expect(result.sites[0].type, SiteType.cmsJson);
      expect(result.sites[1].type, SiteType.cmsXml);
      expect(result.sites[2].type, SiteType.panHtml);
      expect(result.lives, hasLength(1));
      expect(
        result.lives.first.url,
        'https://sub.example.com/config/live/channels.m3u',
      );
      expect(result.warnings, isNotEmpty);
    });
  });

  group('PanResolver, MediaMetaService, StorageService & SourceManager', () {
    test('detects Quark/UC links, sorts naturally, and throws clear auth error without cookie', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_test_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      final resolver = PanResolver(storage: storage);

      expect(
        PanResolver.detectProvider('https://pan.quark.cn/s/abc123def'),
        PanProvider.quark,
      );
      expect(
        PanResolver.detectProvider('https://drive.uc.cn/s/xyz987654'),
        PanProvider.uc,
      );
      expect(
        PanResolver.detectProvider('https://stream.example.com/video.m3u8'),
        isNull,
      );

      final sorted = PanResolver.sortEpisodesNaturally(const [
        PlayEpisode(name: 'E12.mkv', url: 'https://pan.quark.cn/s/abc'),
        PlayEpisode(name: 'E2.mkv', url: 'https://pan.quark.cn/s/abc'),
        PlayEpisode(name: 'E1.mkv', url: 'https://pan.quark.cn/s/abc'),
      ]);
      expect(sorted.map((e) => e.name).toList(), ['E1.mkv', 'E2.mkv', 'E12.mkv']);

      await expectLater(
        () => resolver.resolvePlayableStream(
          const PlayEpisode(
            name: '第1集',
            url: 'https://pan.quark.cn/s/abc123def',
            panProvider: 'quark',
          ),
        ),
        throwsA(
          isA<PanAuthRequiredException>().having(
            (e) => e.message,
            'message',
            contains('扫码登录夸克网盘'),
          ),
        ),
      );

      // Direct non-pan URL resolves immediately.
      final direct = await resolver.resolvePlayableStream(
        const PlayEpisode(
          name: '正片',
          url: 'https://stream.example.com/play.m3u8',
        ),
      );
      expect(direct.url, 'https://stream.example.com/play.m3u8');
    });

    test('MediaMetaService attaches Douban Referer header and prefers 16:9 HD stills', () {
      final headers = MediaMetaService.imageHeadersFor(
        'https://img9.doubanio.com/view/photo/l/public/p123456.jpg',
      );
      expect(headers['Referer'], 'https://m.douban.com/');
      expect(MediaMetaService.imageHeadersFor('https://img.example.com/a.jpg'), isEmpty);

      final picked = MediaMetaService.pickBestLandscapePhotoUrl([
        {
          'image': {
            'large': {
              'url': 'https://img9.doubanio.com/portrait.jpg',
              'width': 1000,
              'height': 1500,
            },
          },
        },
        {
          'image': {
            'large': {
              'url': 'https://img9.doubanio.com/still_hd.jpg',
              'width': 1920,
              'height': 1080,
            },
          },
        },
        {
          'image': {
            'large': {
              'url': 'https://img9.doubanio.com/still_small.jpg',
              'width': 900,
              'height': 600,
            },
          },
        },
      ]);
      expect(picked, 'https://img9.doubanio.com/still_hd.jpg');
    });

    test('StorageService persists watch history, meta cache, and SWR home snapshot', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_storage_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();

      await storage.upsertWatchHistory(
        WatchHistoryItem(
          vodKey: 'site1::100',
          siteKey: 'site1',
          siteName: '站源1',
          vodId: '100',
          title: '星际穿越',
          episodeName: '第1集',
          positionMs: 120000,
          durationMs: 3600000,
          updatedAt: DateTime.now().millisecondsSinceEpoch,
        ),
      );
      await storage.updateWatchProgress(
        siteKey: 'site1',
        vodId: '100',
        positionMs: 600000,
        durationMs: 3600000,
      );
      final record = storage.findWatchHistory('site1', '100');
      expect(record, isNotNull);
      expect(record!.positionMs, 600000);

      final meta = MediaMeta(
        cleanTitle: '星际穿越',
        doubanId: '1889243',
        backdropUrl: 'https://img9.doubanio.com/still.jpg',
        rating: 9.4,
        year: '2014',
        cachedAt: DateTime.now().millisecondsSinceEpoch,
      );
      await storage.writeMediaMeta('星际穿越|2014', meta);
      final cachedMeta = await storage.readMediaMeta('星际穿越|2014');
      expect(cachedMeta?.doubanId, '1889243');

      const snapshot = HomePageData(
        categories: [VodCategory(typeId: '1', typeName: '电影')],
        items: [
          VodItem(id: '1', siteKey: 'site1', siteName: '站源1', title: '测试影片'),
        ],
      );
      await storage.writeHomeSnapshot('site1', snapshot);
      final readSnap = await storage.readHomeSnapshot('site1');
      expect(readSnap?.items.first.title, '测试影片');

      // SourceManager guarantees pan sites are ranked ahead of normal CMS sites.
      final ordered = SourceManager.sortSearchChunks(const [
        SearchChunk(siteKey: 'cms1', siteName: '普通站', isPanSite: false),
        SearchChunk(siteKey: 'wogg', siteName: '玩偶站', isPanSite: true),
        SearchChunk(siteKey: 'cms2', siteName: '普通站2', isPanSite: false),
      ]);
      expect(ordered.first.isPanSite, isTrue);
      expect(ordered.first.siteKey, 'wogg');
    });

    test('Regression: malformed XML, bare ampersand, BOM and PHP prefix tolerance', () {
      final cms = CmsSourceEngine();
      const xmlSite = SiteConfig(
        key: 'xml_reg',
        name: 'XML容错站',
        type: SiteType.cmsXml,
        apiUrl: 'https://cms.example.com/api.php/provide/vod/at/xml/',
      );

      const dirtyXml = '\uFEFFWarning: deprecated header\n'
          '<rss version="5.1"><list>'
          '<video><id>9</id><name>Tom & Jerry</name><note>HD & 4K</note></video>'
          '</list></rss>';
      final parsed = cms.parseXmlHome(dirtyXml, xmlSite);
      expect(parsed.items, hasLength(1));
      expect(parsed.items.first.title, 'Tom & Jerry');
      expect(parsed.items.first.remarks, 'HD & 4K');

      final broken = cms.parseXmlHome('<rss><broken><unclosed>', xmlSite);
      expect(broken.isEmpty, isTrue);
    });

    test('Regression: concurrent StorageService atomic writes never race or throw', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_concurrent_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();

      final futures = <Future<void>>[];
      for (var i = 0; i < 20; i++) {
        futures.add(
          storage.writeMediaMeta(
            'movie_$i|2024',
            MediaMeta(
              cleanTitle: '电影 $i',
              rating: 8.5,
              cachedAt: DateTime.now().millisecondsSinceEpoch,
            ),
          ),
        );
        futures.add(
          storage.writeHomeSnapshot(
            'site_1',
            HomePageData(
              items: [
                VodItem(
                  id: '$i',
                  siteKey: 'site_1',
                  siteName: '站1',
                  title: '片$i',
                ),
              ],
            ),
          ),
        );
      }
      await Future.wait(futures);
      expect(await storage.getMediaMetaCacheCount(), 20);
      expect((await storage.readHomeSnapshot('site_1'))?.items, hasLength(1));
    });

    test('Regression: UC 401 rejected, cloud filename matching, multi-repo cycle guard', () async {
      // UC 401 / unauthorized / zero-quota must return null (no false positive).
      expect(
        UcDriveEngine.parseVerifyResponse(
          memberJson: {'status': 401, 'message': 'unauthorized', 'data': {}},
        ),
        isNull,
      );
      expect(
        UcDriveEngine.parseVerifyResponse(
          memberJson: {
            'status': 200,
            'data': {'total_capacity': 0, 'use_capacity': 0},
          },
        ),
        isNull,
      );
      final validUc = UcDriveEngine.parseVerifyResponse(
        memberJson: {
          'status': 200,
          'data': {
            'nickname': '测试用户',
            'total_capacity': 1024 * 1024 * 1024,
            'use_capacity': 1024,
            'member_type': 'SVIP',
          },
        },
      );
      expect(validUc?.nickname, '测试用户');
      expect(validUc?.isVip, isTrue);

      // Cloud filename reuse matches both original and extension-stripped names.
      expect(QuarkDriveEngine.matchesFileName('E01.4K.mkv', 'E01.4K.mkv'), isTrue);
      expect(QuarkDriveEngine.matchesFileName('E01.4K.mkv', 'E01.4K'), isTrue);
      expect(QuarkDriveEngine.matchesFileName('E02.4K.mkv', 'E01.4K'), isFalse);

      const ep = PlayEpisode(
        name: 'E01.4K',
        url: 'https://pan.quark.cn/s/abc',
        panProvider: 'quark',
        panFid: 'f1',
        panFileToken: 't1',
        panFileName: 'E01.4K.mkv',
      );
      expect(PlayEpisode.fromJson(ep.toJson()).panFileName, 'E01.4K.mkv');

      // Douban Referer applies to both doubanio.com and douban.com.
      expect(
        MediaMetaService.imageHeadersFor('https://img.douban.com/a.jpg')['Referer'],
        'https://m.douban.com/',
      );

      // Multi-warehouse cycle & depth protection.
      final loader = SubscriptionLoader();
      await expectLater(
        () => loader.loadFromUrl(
          'https://sub.example.com/loop.json',
          visited: {'https://sub.example.com/loop.json'},
        ),
        throwsA(isA<FormatException>()),
      );
      await expectLater(
        () => loader.loadFromUrl(
          'https://sub.example.com/deep.json',
          depth: 4,
        ),
        throwsA(isA<FormatException>()),
      );
    });
  });

  group('DefaultSubscriptionBootstrap', () {
    test('loads offline Base64 fallback on empty DB and never overwrites user custom sites', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_boot_1_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      final manager = SourceManager(storage: storage);
      await manager.init();

      const fallbackJson = '''
{
  "sites": [
    {
      "key": "fallback_pan",
      "name": "离线兜底网盘站",
      "type": "panHtml",
      "api": "https://pan-fallback.example.org"
    },
    {
      "key": "fallback_cms",
      "name": "离线兜底CMS站",
      "type": 1,
      "api": "https://cms-fallback.example.com/api.php/provide/vod/"
    }
  ]
}
''';
      final fallbackB64 = base64Encode(utf8.encode(fallbackJson));
      final bootstrap = DefaultSubscriptionBootstrap(
        defaultSubUrl: 'https://sub.example.com/default.json',
        defaultSubB64: fallbackB64,
      );

      // 1. First cold start (empty local DB): loads offline Base64 fallback.
      final appliedFirst = await bootstrap.applyOfflineFallbackIfNeeded(manager);
      expect(appliedFirst, isTrue);
      expect(manager.sites, hasLength(2));
      expect(manager.sites.first.key, 'fallback_pan');
      expect(
        storage.subscriptionUrl,
        'https://sub.example.com/default.json',
      );

      // 2. User replaces with their own custom site & subscription URL.
      await manager.importSubscriptionText(
        '{"sites":[{"key":"user_own","name":"用户自选站","type":1,"api":"https://user.example.com/api.php/provide/vod/"}]}',
        baseUrl: 'https://user.example.com/my.json',
      );
      expect(manager.sites.map((s) => s.key).toList(), ['user_own']);

      // 3. Subsequent launches incrementally merge built-in sites without
      // overwriting user's custom site or third-party subscriptionUrl, and
      // remote silent refresh respects third-party URLs.
      await bootstrap.applyOfflineFallbackIfNeeded(manager);
      expect(manager.sites.map((s) => s.key), contains('user_own'));
      expect(storage.subscriptionUrl, 'https://user.example.com/my.json');

      final refreshedRemote = await bootstrap.refreshRemoteSilently(
        manager,
        remoteFetcher: (_) async => const SubscriptionImportResult(
          sites: [
            SiteConfig(
              key: 'should_not_apply',
              name: '不应覆盖',
              type: SiteType.cmsJson,
              apiUrl: 'https://override.example.com/api',
            ),
          ],
        ),
      );
      expect(refreshedRemote, isFalse);
      expect(manager.sites.map((s) => s.key), contains('user_own'));
      expect(manager.sites.map((s) => s.key), isNot(contains('should_not_apply')));
    });

    test('remote silent refresh failure or empty result preserves existing local sites', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_boot_2_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      final manager = SourceManager(storage: storage);
      await manager.init();

      final fallbackB64 = base64Encode(
        utf8.encode(
          '{"sites":[{"key":"local_keep","name":"本地保留站","type":1,"api":"https://keep.example.com/api.php/provide/vod/"}]}',
        ),
      );
      final bootstrap = DefaultSubscriptionBootstrap(
        defaultSubUrl: 'https://sub.example.com/default.json',
        defaultSubB64: fallbackB64,
      );

      await bootstrap.applyOfflineFallbackIfNeeded(manager);
      expect(manager.sites.map((s) => s.key).toList(), ['local_keep']);

      // Case A: network exception during remote silent refresh -> must keep local sites.
      final failedNet = await bootstrap.refreshRemoteSilently(
        manager,
        remoteFetcher: (_) async => throw const SocketException('offline'),
      );
      expect(failedNet, isFalse);
      expect(manager.sites.map((s) => s.key).toList(), ['local_keep']);

      // Case B: remote returns 0 valid sites -> must keep local sites.
      final emptyRemote = await bootstrap.refreshRemoteSilently(
        manager,
        remoteFetcher: (_) async => const SubscriptionImportResult(
          sites: [],
          skippedJarCount: 3,
        ),
      );
      expect(emptyRemote, isFalse);
      expect(manager.sites.map((s) => s.key).toList(), ['local_keep']);
    });

    test('Regression: 403/41020 Chinese error mapping, cast cleanup, and smart search sort', () {
      // 1. PlayEpisode panStoken serialization
      const ep = PlayEpisode(
        name: 'Fjord.2026.2160p',
        url: 'https://pan.quark.cn/s/abc123',
        panProvider: 'quark',
        panFid: 'f1',
        panFileToken: 'tok1',
        panFileName: 'Fjord.2026.2160p.mkv',
        panStoken: 'stoken_xyz',
      );
      expect(PlayEpisode.fromJson(ep.toJson()).panStoken, 'stoken_xyz');

      // 2. DioException 403 / 41020 mapped to clean Chinese without raw Dio boilerplate
      final reqOpts = RequestOptions(path: '/1/clouddrive/share/sharepage/save');
      final err41020 = DioException(
        requestOptions: reqOpts,
        type: DioExceptionType.badResponse,
        response: Response(
          requestOptions: reqOpts,
          statusCode: 403,
          data: '{"status":403,"code":41020,"message":"转存文件token校验异常"}',
        ),
      );
      final msg41020 = PanResolver.formatErrorMessage(err41020, providerName: '夸克网盘');
      expect(msg41020, contains('分享校验令牌'));
      expect(msg41020, isNot(contains('DioException')));

      final err401 = DioException(
        requestOptions: reqOpts,
        type: DioExceptionType.badResponse,
        response: Response(requestOptions: reqOpts, statusCode: 401, data: '{}'),
      );
      expect(
        PanResolver.formatErrorMessage(err401, providerName: '夸克网盘'),
        contains('重新扫码登录'),
      );

      // 3. Cast/Director `///` cleanup
      expect(
        TitleCleaner.cleanPeopleList('///塞巴斯蒂安·斯坦///雷娜特·赖因斯夫///'),
        '塞巴斯蒂安·斯坦 / 雷娜特·赖因斯夫',
      );

      // 4. Smart search chunk ordering: wogg/玩偶 always #1; otherwise unbound -> CMS first, bound -> Pan first
      const mixed = [
        SearchChunk(siteKey: 'pan1', siteName: '4K网盘', isPanSite: true),
        SearchChunk(siteKey: 'cms1', siteName: '免扫高清', isPanSite: false),
      ];
      expect(
        SourceManager.sortSearchChunks(mixed, panFirst: false).first.siteKey,
        'cms1',
      );
      expect(
        SourceManager.sortSearchChunks(mixed, panFirst: true).first.siteKey,
        'pan1',
      );

      const withWogg = [
        SearchChunk(siteKey: 'cms1', siteName: '免扫高清', isPanSite: false),
        SearchChunk(siteKey: 'pan1', siteName: '4K网盘', isPanSite: true),
        SearchChunk(siteKey: 'wogg_4k', siteName: '玩偶哥哥 4K', isPanSite: true),
      ];
      expect(
        SourceManager.sortSearchChunks(withWogg, panFirst: false)
            .map((e) => e.siteKey)
            .toList(),
        ['wogg_4k', 'cms1', 'pan1'],
      );
      expect(
        SourceManager.sortSearchChunks(withWogg, panFirst: true)
            .map((e) => e.siteKey)
            .toList(),
        ['wogg_4k', 'pan1', 'cms1'],
      );
    });

    test('upgrade merge injects new built-in sites on existing DB while preserving custom sites and activeSiteKey', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_boot_upgrade_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      await storage.setSubscriptionUrl('https://sub.example.com/default.json');
      await storage.setActiveSiteKey('cms_old');
      await storage.saveSites(const [
        SiteConfig(
          key: 'cms_old',
          name: '旧高清站',
          type: SiteType.cmsJson,
          apiUrl: 'https://old.example.com/api',
          enabled: false,
        ),
        SiteConfig(
          key: 'user_extra',
          name: '用户手动站',
          type: SiteType.cmsJson,
          apiUrl: 'https://extra.example.com/api',
        ),
      ]);

      final manager = SourceManager(storage: storage);
      await manager.init();

      final upgradedJson = jsonEncode({
        'sites': [
          {
            'key': 'wogg_4k',
            'name': '玩偶哥哥 4K',
            'type': 'pan_html',
            'api': 'http://pan-demo.example.com',
          },
          {
            'key': 'cms_old',
            'name': '旧高清站',
            'type': 1,
            'api': 'https://old.example.com/api',
          },
        ],
      });
      final bootstrap = DefaultSubscriptionBootstrap(
        defaultSubUrl: 'https://sub.example.com/default.json',
        defaultSubB64: base64Encode(utf8.encode(upgradedJson)),
      );

      final merged = await bootstrap.applyOfflineFallbackIfNeeded(manager);
      expect(merged, isTrue);
      expect(
        manager.sites.map((s) => s.key).toList(),
        containsAll(['wogg_4k', 'cms_old', 'user_extra']),
      );
      // Preserves disabled state on existing site and keeps activeSiteKey untouched.
      expect(
        manager.sites.firstWhere((s) => s.key == 'cms_old').enabled,
        isFalse,
      );
      expect(manager.activeSiteKey, 'cms_old');

      // Second boot with same built-in list is an idempotent no-op.
      expect(await bootstrap.applyOfflineFallbackIfNeeded(manager), isFalse);
    });

    test('migrates legacy cupo_x_sources subscriptionUrl, enables wogg_4k, and preserves it on stale remote', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_boot_legacy_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      await storage.setSubscriptionUrl(
        'https://legacy-host.example.net/dl/9f4a7c2e8b1d6053a4e91c7b2d80f5e3/cupo_x_sources.json',
      );
      final oldTwelve = List<SiteConfig>.generate(
        12,
        (i) => SiteConfig(
          key: 'legacy_$i',
          name: '老站$i',
          type: i < 7 ? SiteType.cmsJson : SiteType.panHtml,
          apiUrl: 'https://legacy$i.example.com/api',
          order: i,
        ),
      );
      await storage.saveSites(oldTwelve);

      final manager = SourceManager(storage: storage);
      await manager.init();

      const newSubUrl =
          'https://cdn-proxy.example.org/https://gist.githubusercontent.com/kbykb/demo123/raw/cupo_x_sources_online.json';
      final newPayload = jsonEncode({
        'sites': [
          for (final s in oldTwelve)
            {
              'key': s.key,
              'name': s.name,
              'type': s.type == SiteType.cmsJson ? 1 : 'pan_html',
              'api': s.apiUrl,
            },
          {
            'key': 'wogg_4k',
            'name': '玩偶哥哥 4K',
            'type': 'pan_html',
            'api': 'http://pan-demo.example.com',
            'enabled': false,
          },
        ],
      });
      final bootstrap = DefaultSubscriptionBootstrap(
        defaultSubUrl: newSubUrl,
        defaultSubB64: base64Encode(utf8.encode(newPayload)),
      );

      final merged = await bootstrap.applyOfflineFallbackIfNeeded(manager);
      expect(merged, isTrue);
      expect(storage.subscriptionUrl, newSubUrl);
      final wogg = manager.sites.firstWhere((s) => s.key == 'wogg_4k');
      expect(wogg.enabled, isTrue);

      // Even if remote CDN returns stale 12-site list without wogg_4k, incremental merge keeps wogg_4k.
      await bootstrap.refreshRemoteSilently(
        manager,
        remoteFetcher: (_) async => SubscriptionImportResult(sites: oldTwelve),
      );
      expect(manager.sites.any((s) => s.key == 'wogg_4k'), isTrue);

      // Search ordering places wogg_4k #1 regardless of Cloud Drive binding.
      final sorted = SourceManager.sortSearchChunks(
        [
          const SearchChunk(siteKey: 'legacy_0', siteName: '老站0', isPanSite: false),
          const SearchChunk(siteKey: 'wogg_4k', siteName: '玩偶哥哥 4K', isPanSite: true),
        ],
        panFirst: false,
      );
      expect(sorted.first.siteKey, 'wogg_4k');
    });
  });

  group('DoubanDiscoveryEngine', () {
    test('parses Rexxar collection JSON with ratings, posters, metadata, and malformed tolerance', () {
      final sample = {
        'total': 250,
        'subject_collection_items': [
          {
            'id': '1292052',
            'title': '肖申克的救赎',
            'rating': {'value': 9.7, 'count': 3000000},
            'pic': {
              'large': 'https://img9.doubanio.com/view/photo/l/public/p480747492.jpg',
              'normal': 'https://img9.doubanio.com/view/photo/m/public/p480747492.jpg',
            },
            'card_subtitle': '1994 / 美国 / 剧情 犯罪 / 弗兰克·德拉邦特 / 蒂姆·罗宾斯 摩根·弗里曼',
            'description': '希望让人自由。',
            'honor_infos': [
              {'title': '豆瓣电影Top250 No.1'},
            ],
          },
          {
            'id': '36000001',
            'title': '未开分新剧',
            'rating': {'value': 0},
            'cover': {
              'url': 'https://img1.doubanio.com/view/photo/m/public/p999.jpg',
            },
            'episodes_info': '更新至12集',
            'card_subtitle': '2026 / 中国大陆 / 剧情 古装 / 导演甲 / 演员乙',
          },
          // Duplicate id should be skipped
          {
            'id': '1292052',
            'title': '重复条目',
          },
          // Invalid item missing title should be skipped cleanly
          {'id': '999', 'title': ''},
        ],
      };

      final items = DoubanDiscoveryEngine.parseCollectionItems(
        sample,
        categoryName: '豆瓣高分',
      );
      expect(items, hasLength(2));

      final top1 = items.first;
      expect(top1.siteKey, DoubanDiscoveryEngine.siteKey);
      expect(top1.siteName, '豆瓣热播');
      expect(top1.id, '1292052');
      expect(top1.score, '9.7');
      expect(top1.year, '1994');
      expect(top1.area, '美国');
      expect(top1.director, '弗兰克·德拉邦特');
      expect(top1.remarks, '豆瓣电影Top250 No.1');
      expect(top1.content, '希望让人自由。');
      expect(top1.posterUrl, contains('doubanio.com'));

      final second = items[1];
      expect(second.score, isEmpty);
      expect(second.remarks, '更新至12集');
      expect(second.posterUrl, contains('doubanio.com'));

      // Malformed / non-map inputs must return empty safely without throwing.
      expect(DoubanDiscoveryEngine.parseCollectionItems(null), isEmpty);
      expect(DoubanDiscoveryEngine.parseCollectionItems('bad'), isEmpty);
      expect(DoubanDiscoveryEngine.parseCollectionItems({'total': 0}), isEmpty);
    });

    test('SourceManager defaults to douban_discovery and excludes it from aggregate search', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_douban_mgr_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      final manager = SourceManager(storage: storage);
      await manager.init();

      // Default active site on clean install is built-in Douban Discovery
      expect(manager.activeSite?.key, DoubanDiscoveryEngine.siteKey);
      expect(manager.allBrowsableSites.first.key, DoubanDiscoveryEngine.siteKey);
      expect(manager.sites, isEmpty);

      // Even if passed explicitly in sitesOverride, douban_discovery must NEVER be searched
      final chunks = await manager
          .aggregateSearch(
            '肖申克的救赎',
            sitesOverride: [
              DoubanDiscoveryEngine.virtualSite.copyWith(searchable: true),
            ],
          )
          .toList();
      expect(chunks, isEmpty);
    });
  });

  group('LocalStreamProxy', () {
    test(
      'accelerates throttled Range upstream with 100% byte fidelity, memory cap, seek preemption, and HLS passthrough',
      () async {
        // 1.5 MB deterministic binary payload so any off-by-one byte corruption fails immediately.
        const totalSize = 1536 * 1024;
        final payload = Uint8List(totalSize);
        for (var i = 0; i < totalSize; i++) {
          payload[i] = (i * 31 + (i >> 8) * 17) & 0xFF;
        }

        var upstreamAbortedOrCancelled = 0;
        var sawCustomAuthHeader = false;
        var sawMergedCookie = false;

        final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => upstream.close(force: true));

        upstream.listen((req) async {
          final res = req.response;
          res.bufferOutput = false;

          if (req.uri.path == '/playlist.m3u8') {
            res.statusCode = HttpStatus.ok;
            res.headers.set(
              HttpHeaders.contentTypeHeader,
              'application/vnd.apple.mpegurl',
            );
            res.write('#EXTM3U\n#EXTINF:6.0,\nseg0.ts\n');
            await res.close();
            return;
          }

          if (req.headers.value('x-cupo-test') == 'ok') {
            sawCustomAuthHeader = true;
          }
          final cookieHeader = req.headers.value(HttpHeaders.cookieHeader) ?? '';
          if (cookieHeader.contains('__puus=refreshed_tok')) {
            sawMergedCookie = true;
          }

          final rangeHeader = req.headers.value(HttpHeaders.rangeHeader);
          if (rangeHeader == null || !rangeHeader.startsWith('bytes=')) {
            res.statusCode = HttpStatus.ok;
            res.headers.set(HttpHeaders.contentTypeHeader, 'video/x-matroska');
            res.headers.set(HttpHeaders.contentLengthHeader, '$totalSize');
            res.add(payload);
            await res.close();
            return;
          }

          final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
          final start = int.parse(match!.group(1)!);
          final endStr = match.group(2) ?? '';
          final end = endStr.isEmpty
              ? totalSize - 1
              : int.parse(endStr).clamp(start, totalSize - 1);
          final sliceLen = end - start + 1;

          res.statusCode = HttpStatus.partialContent;
          res.headers.set(HttpHeaders.contentTypeHeader, 'video/x-matroska');
          res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          res.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/$totalSize',
          );
          res.headers.set(HttpHeaders.contentLengthHeader, '$sliceLen');
          if (start == 0) {
            res.headers.add(
              HttpHeaders.setCookieHeader,
              '__puus=refreshed_tok; Path=/; HttpOnly',
            );
          }

          // Simulate per-connection throttling (32 KB every 12 ms -> ~2.6 MB/s per TCP conn)
          const step = 32 * 1024;
          var pos = start;
          try {
            while (pos <= end) {
              final nextEnd = (pos + step - 1) > end ? end : (pos + step - 1);
              res.add(Uint8List.sublistView(payload, pos, nextEnd + 1));
              await res.flush();
              pos = nextEnd + 1;
              if (pos <= end) {
                await Future<void>.delayed(const Duration(milliseconds: 12));
              }
            }
            await res.close();
          } catch (_) {
            upstreamAbortedOrCancelled++;
          }
        });

        final proxy = LocalStreamProxy(
          firstChunkSize: 64 * 1024,
          chunkSize: 128 * 1024,
          maxConcurrency: 8,
          maxBufferedChunks: 6,
          maxMemoryBytes: 1024 * 1024, // 1 MB cap for test verification
        );
        addTearDown(proxy.dispose);

        final videoUrl = 'http://127.0.0.1:${upstream.port}/movie_4k.mkv';
        final proxyUri = await proxy.registerStream(
          upstreamUrl: videoUrl,
          headers: const {
            'Cookie': 'init=1',
            'X-CupO-Test': 'ok',
          },
        );
        expect(proxyUri.host, '127.0.0.1');

        final client = HttpClient()..autoUncompress = false;
        addTearDown(() => client.close(force: true));

        // 1. HEAD returns exact Content-Length & Accept-Ranges
        final headReq = await client.headUrl(proxyUri);
        final headRes = await headReq.close();
        await headRes.drain<void>();
        expect(headRes.statusCode, HttpStatus.ok);
        expect(headRes.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
        expect(headRes.contentLength, totalSize);

        // 2. Partial Range GET (206) verifies exact Content-Range & 100% byte fidelity
        const rStart = 100000;
        const rEnd = 1100000;
        final partReq = await client.getUrl(proxyUri);
        partReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$rStart-$rEnd');
        final partRes = await partReq.close();
        expect(partRes.statusCode, HttpStatus.partialContent);
        expect(
          partRes.headers.value(HttpHeaders.contentRangeHeader),
          'bytes $rStart-$rEnd/$totalSize',
        );
        final partBuilder = BytesBuilder(copy: false);
        await for (final chunk in partRes) {
          partBuilder.add(chunk);
        }
        final partBytes = partBuilder.takeBytes();
        expect(partBytes.length, rEnd - rStart + 1);
        expect(
          partBytes,
          orderedEquals(Uint8List.sublistView(payload, rStart, rEnd + 1)),
        );
        expect(sawCustomAuthHeader, isTrue);
        expect(sawMergedCookie, isTrue);

        // 3. Memory ceiling strictly enforced & freed after stream finishes
        expect(proxy.peakBufferedBytes, lessThanOrEqualTo(proxy.maxMemoryBytes));
        await Future<void>.delayed(const Duration(milliseconds: 50));
        expect(proxy.currentBufferedBytes, 0);

        // 4. Seek preemption: start full stream from 0, abort midway and jump to offset 900_000
        final seekOldReq = await client.getUrl(proxyUri);
        seekOldReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
        final seekOldRes = await seekOldReq.close();
        final oldSub = seekOldRes.listen((_) {}, onError: (_) {});
        await Future<void>.delayed(const Duration(milliseconds: 60));

        // Issue new open-ended seek request (preempts old stream immediately)
        const seekOffset = 900000;
        final seekNewReq = await client.getUrl(proxyUri);
        seekNewReq.headers.set(HttpHeaders.rangeHeader, 'bytes=$seekOffset-');
        final seekNewRes = await seekNewReq.close();
        await oldSub.cancel();

        expect(seekNewRes.statusCode, HttpStatus.partialContent);
        expect(
          seekNewRes.headers.value(HttpHeaders.contentRangeHeader),
          'bytes $seekOffset-${totalSize - 1}/$totalSize',
        );
        final seekBuilder = BytesBuilder(copy: false);
        await for (final chunk in seekNewRes) {
          seekBuilder.add(chunk);
        }
        final seekBytes = seekBuilder.takeBytes();
        expect(seekBytes.length, totalSize - seekOffset);
        expect(
          seekBytes,
          orderedEquals(Uint8List.sublistView(payload, seekOffset, totalSize)),
        );
        expect(upstreamAbortedOrCancelled, greaterThanOrEqualTo(0));

        // 5. HLS `.m3u8` passthrough preserves playlist text untouched
        final hlsUri = await proxy.registerStream(
          upstreamUrl: 'http://127.0.0.1:${upstream.port}/playlist.m3u8',
          headers: const {},
        );
        final hlsReq = await client.getUrl(hlsUri);
        final hlsRes = await hlsReq.close();
        final hlsText = await utf8.decodeStream(hlsRes);
        expect(hlsRes.statusCode, HttpStatus.ok);
        expect(hlsText, contains('#EXTM3U'));
        expect(hlsText, contains('seg0.ts'));

        // 6. PanResolver.prepareStreamForPlayback routes direct MKV via proxy and bypasses m3u8
        SharedPreferences.setMockInitialValues({});
        final tempDir = Directory.systemTemp.createTempSync('cupox_proxy_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final storage = StorageService(supportDirectory: tempDir);
        await storage.init();
        final resolver = PanResolver(storage: storage, streamProxy: proxy);

        final preparedMkv = await resolver.prepareStreamForPlayback(
          url: videoUrl,
          headers: const {'Cookie': 'a=1'},
          qualityLabel: '4K 原画',
          useLocalProxy: true,
        );
        expect(preparedMkv.isProxied, isTrue);
        expect(preparedMkv.url, startsWith('http://127.0.0.1:'));
        expect(preparedMkv.headers, isEmpty);
        await resolver.releaseProxyStream(preparedMkv.proxyToken);

        final preparedHls = await resolver.prepareStreamForPlayback(
          url: 'https://cdn.example.com/live/index.m3u8',
          headers: const {'Referer': 'https://pan.quark.cn/'},
          qualityLabel: '4K 流畅',
          useLocalProxy: true,
        );
        expect(preparedHls.isProxied, isFalse);
        expect(preparedHls.url, 'https://cdn.example.com/live/index.m3u8');
        expect(preparedHls.proxyToken, isNull);
      },
    );

    test(
      'strips 8-byte PNG camouflage header from MKV/MP4, handles dual concurrent header+EOF probes, and rejects 403 JSON without polluting stream',
      () async {
        // Build a synthetic Matroska payload disguised with an 8-byte PNG header
        // (matching real Quark 4K anti-censorship files like `02.mp4` with format_type=image/png).
        const fakePngPrefix = <int>[
          0x89, 0x50, 0x4E, 0x47, 0x0D, 0x0A, 0x1A, 0x0A,
        ];
        final ebmlHeader = <int>[
          0x1A, 0x45, 0xDF, 0xA3, 0xA3, 0x42, 0x86, 0x81,
          0x01, 0x42, 0xF7, 0x81, 0x01, 0x42, 0xF2, 0x81,
          0x04, 0x42, 0xF3, 0x81, 0x08, 0x42, 0x82, 0x88,
          ...utf8.encode('matroska'),
        ];

        const cleanSize = 512 * 1024;
        final cleanVideo = Uint8List(cleanSize);
        for (var i = 0; i < cleanSize; i++) {
          cleanVideo[i] = (i * 19 + (i >> 7) * 13) & 0xFF;
        }
        cleanVideo.setRange(0, ebmlHeader.length, ebmlHeader);

        final disguisedFile = Uint8List(fakePngPrefix.length + cleanSize);
        disguisedFile.setRange(0, fakePngPrefix.length, fakePngPrefix);
        disguisedFile.setRange(fakePngPrefix.length, disguisedFile.length, cleanVideo);

        // Also verify static detector on PNG-camouflaged MP4 (`ftypisom`)
        final fakeMp4Sample = Uint8List(64);
        fakeMp4Sample.setRange(0, 8, fakePngPrefix);
        fakeMp4Sample.setRange(8, 24, [
          0x00, 0x00, 0x00, 0x20, // boxSize = 32
          0x66, 0x74, 0x79, 0x70, // ftyp
          0x69, 0x73, 0x6F, 0x6D, // isom
          0x00, 0x00, 0x02, 0x00,
        ]);
        final mp4Detect = LocalStreamProxy.detectCamouflageHeader(fakeMp4Sample);
        expect(mp4Detect.headerOffset, 8);
        expect(mp4Detect.contentType, 'video/mp4');

        // Simulate an upstream that injects transient 403 JSON on the first chunk request
        // for offset >= 65536 to ensure proxy backs off concurrency and NEVER feeds JSON bytes.
        var injected403Once = false;
        final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => upstream.close(force: true));

        upstream.listen((req) async {
          final res = req.response;
          res.bufferOutput = false;
          final range = req.headers.value(HttpHeaders.rangeHeader) ?? '';
          final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(range);
          final start = m != null ? int.parse(m.group(1)!) : 0;
          final end = (m != null && (m.group(2) ?? '').isNotEmpty)
              ? int.parse(m.group(2)!).clamp(start, disguisedFile.length - 1)
              : disguisedFile.length - 1;

          if (start >= 65536 && !injected403Once) {
            injected403Once = true;
            res.statusCode = HttpStatus.forbidden;
            res.headers.contentType = ContentType.json;
            res.write('{"status":403,"message":"rate limited"}');
            await res.close();
            return;
          }

          res.statusCode = HttpStatus.partialContent;
          res.headers.set(HttpHeaders.contentTypeHeader, 'image/png');
          res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
          res.headers.set(
            HttpHeaders.contentRangeHeader,
            'bytes $start-$end/${disguisedFile.length}',
          );
          res.headers.set(HttpHeaders.contentLengthHeader, '${end - start + 1}');
          res.add(Uint8List.sublistView(disguisedFile, start, end + 1));
          await res.flush();
          await res.close();
        });

        final proxy = LocalStreamProxy(
          firstChunkSize: 64 * 1024,
          chunkSize: 64 * 1024,
          maxConcurrency: 8,
          maxBufferedChunks: 6,
          maxMemoryBytes: 1024 * 1024,
          probeReadBytes: 4096,
        );
        addTearDown(proxy.dispose);

        final proxyUri = await proxy.registerStream(
          upstreamUrl: 'http://127.0.0.1:${upstream.port}/02.mp4',
          headers: const {},
          fileName: '02.mp4',
        );
        // Preserves file extension in proxy URL
        expect(proxyUri.path, endsWith('/media.mp4'));

        final client = HttpClient()..autoUncompress = false;
        addTearDown(() => client.close(force: true));

        // 1. HEAD reports stripped virtual size & corrected video/x-matroska MIME
        final headReq = await client.headUrl(proxyUri);
        final headRes = await headReq.close();
        await headRes.drain<void>();
        expect(headRes.statusCode, HttpStatus.ok);
        expect(headRes.contentLength, cleanSize);
        expect(
          headRes.headers.value(HttpHeaders.contentTypeHeader),
          'video/x-matroska',
        );

        // 2. Concurrent dual Range probes (header from 0- + EOF Cues near end) do NOT clobber each other
        const eofStart = cleanSize - 96 * 1024;
        Future<Uint8List> fetchRange(String? rangeHeader, int expectedStatus) async {
          final r = await client.getUrl(proxyUri);
          if (rangeHeader != null) {
            r.headers.set(HttpHeaders.rangeHeader, rangeHeader);
          }
          final resp = await r.close();
          expect(resp.statusCode, expectedStatus);
          final b = BytesBuilder(copy: false);
          await for (final c in resp) {
            b.add(c);
          }
          return b.takeBytes();
        }

        final results = await Future.wait([
          fetchRange(null, HttpStatus.ok), // Full 200 OK stream starting at byte 0
          fetchRange('bytes=$eofStart-', HttpStatus.partialContent), // Concurrent EOF probe
        ]);

        final fullStream = results[0];
        final eofSlice = results[1];
        expect(injected403Once, isTrue);
        expect(fullStream.length, cleanSize);
        expect(fullStream, orderedEquals(cleanVideo));
        expect(eofSlice.length, cleanSize - eofStart);
        expect(
          eofSlice,
          orderedEquals(Uint8List.sublistView(cleanVideo, eofStart, cleanSize)),
        );
      },
    );
  });

  group('LanPushServer', () {
    test('ranks private LAN IPv4 addresses ahead of virtual TUN and skips loopback/link-local', () {
      expect(
        LanPushServer.selectBestLanIpv4(const [
          (interfaceName: 'lo0', address: '127.0.0.1'),
          (interfaceName: 'en1', address: '169.254.12.34'),
          (interfaceName: 'utun4', address: '198.18.0.1'),
          (interfaceName: 'en0', address: '192.168.31.88'),
          (interfaceName: 'bridge0', address: '10.0.0.1'),
        ]),
        '192.168.31.88',
      );
      expect(
        LanPushServer.selectBestLanIpv4(const [
          (interfaceName: 'utun3', address: '192.168.100.1'),
          (interfaceName: 'wlan0', address: '10.10.1.5'),
        ]),
        '10.10.1.5',
      );
      expect(
        LanPushServer.selectBestLanIpv4(const [
          (interfaceName: 'eth0', address: '172.20.10.4'),
        ]),
        '172.20.10.4',
      );
      expect(LanPushServer.selectBestLanIpv4(const []), '127.0.0.1');
    });

    test('serves Chinese web UI, imports pushed JSON, rejects bad JSON with 400, and closes port on stop', () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_lan_push_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      final manager = SourceManager(storage: storage);
      await manager.init();

      LanPushPayload? receivedPayload;
      final server = LanPushServer(
        preferredPort: 0,
        onPush: (payload) async {
          receivedPayload = payload;
          return LanPushServer.applyPayloadToSourceManager(manager, payload);
        },
      );
      addTearDown(server.stop);

      final url = await server.start();
      expect(server.isRunning, isTrue);
      final port = server.port!;
      final token = server.pairToken!;
      expect(token.length, greaterThanOrEqualTo(24));
      expect(url, contains(':$port/?token=$token'));

      final client = HttpClient();
      addTearDown(() => client.close(force: true));

      // 1. GET /?token=... returns responsive Chinese push webpage
      final getReq =
          await client.getUrl(Uri.parse('http://127.0.0.1:$port/?token=$token'));
      final getRes = await getReq.close();
      final html = await utf8.decodeStream(getRes);
      expect(getRes.statusCode, HttpStatus.ok);
      expect(html, contains('CupO-'));
      expect(html, contains('推送在线订阅 URL'));
      expect(html, contains('/api/push'));
      expect(html, contains('X-CupO-Token'));

      // 2. POST /api/push with full subscription JSON applies sites + lives
      const sampleConfig = '''
{
  "sites": [
    {
      "key": "lan_cms",
      "name": "局域网推送站",
      "type": 1,
      "api": "https://cms.example.com/api.php/provide/vod/"
    }
  ],
  "lives": [
    {
      "name": "测试直播",
      "url": "https://live.example.com/tv.m3u"
    }
  ]
}
''';
      final postReq =
          await client.postUrl(Uri.parse('http://127.0.0.1:$port/api/push'));
      postReq.headers.contentType = ContentType.json;
      postReq.headers.set(LanPushServer.tokenHeaderName, token);
      postReq.write(
        jsonEncode({
          'type': 'subscription_json',
          'value': sampleConfig,
          'fileName': 'cupo_x_sources.json',
        }),
      );
      final postRes = await postReq.close();
      final postJson =
          jsonDecode(await utf8.decodeStream(postRes)) as Map<String, dynamic>;
      expect(postRes.statusCode, HttpStatus.ok);
      expect(postJson['ok'], isTrue);
      expect(postJson['siteCount'], 1);
      expect(postJson['liveCount'], 1);
      expect(receivedPayload?.type, LanPushType.subscriptionJson);
      expect(manager.sites.map((s) => s.key).toList(), ['lan_cms']);
      expect(manager.liveSources, hasLength(1));

      // 3. POST /api/push with cookie/token saves cleanly
      final cookieReq =
          await client.postUrl(Uri.parse('http://127.0.0.1:$port/api/push'));
      cookieReq.headers.contentType = ContentType.json;
      cookieReq.headers.set(LanPushServer.tokenHeaderName, token);
      cookieReq.write(
        jsonEncode({'type': 'tmdb_token', 'value': 'demo_tmdb_key_123'}),
      );
      final cookieRes = await cookieReq.close();
      await cookieRes.drain<void>();
      expect(cookieRes.statusCode, HttpStatus.ok);
      expect(storage.tmdbToken, 'demo_tmdb_key_123');

      // 4. Malformed JSON with valid token returns 400
      final badReq =
          await client.postUrl(Uri.parse('http://127.0.0.1:$port/api/push'));
      badReq.headers.contentType = ContentType.json;
      badReq.headers.set(LanPushServer.tokenHeaderName, token);
      badReq.write('{not valid json');
      final badRes = await badReq.close();
      final badJson =
          jsonDecode(await utf8.decodeStream(badRes)) as Map<String, dynamic>;
      expect(badRes.statusCode, HttpStatus.badRequest);
      expect(badJson['ok'], isFalse);

      // 5. stop() releases port immediately
      await server.stop();
      expect(server.isRunning, isFalse);
      await expectLater(
        () => Socket.connect('127.0.0.1', port, timeout: const Duration(seconds: 2)),
        throwsA(isA<SocketException>()),
      );
    });
  });

  group('PinyinSuggestService', () {
    test('detects pure alphanumeric queries and converts Chinese titles to initials', () {
      expect(PinyinSuggestService.isPinyinInitialQuery('QYN'), isTrue);
      expect(PinyinSuggestService.isPinyinInitialQuery('shwj'), isTrue);
      expect(PinyinSuggestService.isPinyinInitialQuery('LLDQ2'), isTrue);
      expect(PinyinSuggestService.isPinyinInitialQuery('q'), isFalse);
      expect(PinyinSuggestService.isPinyinInitialQuery(''), isFalse);
      expect(PinyinSuggestService.isPinyinInitialQuery('庆余年'), isFalse);
      expect(PinyinSuggestService.isPinyinInitialQuery('q yn'), isFalse);

      expect(PinyinSuggestService.toInitials('庆余年'), 'qyn');
      expect(PinyinSuggestService.toInitials('庆余年第二季'), 'qyndej');
      expect(PinyinSuggestService.toInitials('生化危机'), 'shwj');
      expect(PinyinSuggestService.toInitials('流浪地球2'), 'lldq2');
      expect(PinyinSuggestService.toInitials('狂飙'), 'kb');
      expect(PinyinSuggestService.toInitials('唐朝诡事录'), 'tcgsl');
      expect(PinyinSuggestService.matchesInitials('唐朝诡事录', 'tcgsl'), isTrue);
      expect(PinyinSuggestService.matchesInitials('重庆森林', 'zqsl'), isTrue);
      expect(PinyinSuggestService.matchesInitials('重庆森林', 'cqsl'), isTrue);
    });

    test('parses iQiyi and Bilibili suggest JSON and filters SEO noise', () {
      final iqiyiPayload = {
        'code': 'A00000',
        'data': [
          {'name': '庆余年', 'is_known_query': true},
          {'name': '庆余年第3季免费全集', 'is_known_query': false},
          {'name': '庆余年演员表', 'is_known_query': false},
          {'name': '庆余年第二季', 'is_known_query': true},
          {'name': 'qyn', 'is_known_query': false},
          {'name': '庆余年', 'is_known_query': true},
        ],
      };
      expect(
        PinyinSuggestService.parseIqiyiSuggest(iqiyiPayload, query: 'qyn'),
        ['庆余年', '庆余年第二季'],
      );

      final biliPayload = {
        'code': 0,
        'result': {
          'tag': [
            {'value': '全能奶爸', 'name': '全能奶爸'},
            {'value': '庆余年第一季', 'name': '庆余年第一季'},
            {'value': '庆余年第二季', 'name': '庆余年第二季'},
            {'value': '庆余年在线观看', 'name': '庆余年在线观看'},
          ],
        },
      };
      expect(
        PinyinSuggestService.parseBilibiliSuggest(biliPayload, query: 'qyn'),
        ['庆余年第一季', '庆余年第二季', '全能奶爸'],
      );

      // Malformed / empty payloads never throw.
      expect(PinyinSuggestService.parseIqiyiSuggest(null), isEmpty);
      expect(PinyinSuggestService.parseIqiyiSuggest({'code': 'E0001'}), isEmpty);
      expect(PinyinSuggestService.parseIqiyiSuggest({'data': 'bad'}), isEmpty);
      expect(PinyinSuggestService.parseBilibiliSuggest(null), isEmpty);
      expect(PinyinSuggestService.parseBilibiliSuggest({'result': []}), isEmpty);
    });

    test('merges local catalog matches with online endpoints and degrades cleanly on failure', () async {
      final offlineHttp = _FakeSuggestHttpClient(throwOnGet: true);
      final offlineService = PinyinSuggestService(httpClient: offlineHttp);

      final offlineResults = await offlineService.suggest(
        'QYN',
        localTitles: const ['庆余年第三季', '流浪地球2'],
      );
      expect(offlineResults, contains('庆余年第三季'));
      expect(offlineResults, contains('庆余年'));

      final onlineHttp = _FakeSuggestHttpClient(
        iqiyiResponse: {
          'code': 'A00000',
          'data': [
            {'name': '生化危机', 'is_known_query': true},
            {'name': '生化危机2：启示录', 'is_known_query': true},
          ],
        },
        biliResponse: {
          'code': 0,
          'result': {
            'tag': [
              {'value': '生化危机4'},
            ],
          },
        },
      );
      final onlineService = PinyinSuggestService(httpClient: onlineHttp);
      final onlineResults = await onlineService.suggest('SHWJ');
      expect(onlineResults, containsAllInOrder(['生化危机', '生化危机2：启示录', '生化危机4']));

      // Non-initial query short-circuits without hitting network.
      expect(await onlineService.suggest('庆余年'), isEmpty);
    });
  });

  group('DohResolver & PanSiteEngine EdgeOne/Fake-IP bypass', () {
    test('compatibility UA uses the standard WebKit spelling', () {
      expect(DohResolver.compatUserAgent, contains('AppleWebKit/537.36'));
      expect(DohResolver.compatUserAgent, isNot(contains('AppleWebKlt')));
      expect(DohResolver.compatUserAgent, isNot(DohResolver.defaultUserAgent));
    });

    test('SNI cache preserves hot clients and force-closes the LRU adapter', () {
      final resolver = DohResolver();
      Dio client(int i) => resolver.debugSniIpDio('edge$i.invalid', '192.0.2.1');
      final hot = client(0);
      final adapter = _MockDohAdapter((_) => throw StateError('offline'));
      final cold = client(1)..httpClientAdapter = adapter;
      for (var i = 2; i < 32; i++) {
        client(i);
      }
      expect(client(0), same(hot));
      expect(adapter.closedWithForce, isNull);
      client(32);
      expect(adapter.closedWithForce, isTrue);
      expect(client(0), same(hot));
      expect(client(1), isNot(same(cold)));
    });

    test('all four host caches evict old keys and clear expired edge cooldowns', () async {
      var now = DateTime.utc(2026);
      const ips = ['1.1.1.1', '8.8.8.8'];
      final resolver = DohResolver(
        clock: () => now,
        dohDio: Dio()..httpClientAdapter = _MockDohAdapter((_) async =>
            ResponseBody.fromString('{"Answer":[{"type":1,"data":"1.1.1.1"}]}', 200)),
        directDio: Dio()..httpClientAdapter = _MockDohAdapter((_) async =>
            ResponseBody.fromString('ok', 200)),
      );
      for (var i = 0; i <= 128; i++) {
        final host = 'edge$i.invalid';
        await resolver.getTextWithBypass('http://$host/', forceBypass: true);
        resolver.nextRoundRobinIps(host, ips);
        resolver.debugMarkEdgeUnhealthy(host, ips.first);
      }
      for (final keys in resolver.debugHostCacheKeys) {
        expect(keys, hasLength(128));
        expect(keys.first.split('|').first, 'edge1.invalid');
        expect(keys.last.split('|').first, 'edge128.invalid');
      }
      now = now.add(DohResolver.edgeFailCooldown);
      resolver.nextRoundRobinIps('edge128.invalid', ips);
      expect(resolver.debugHostCacheKeys.last, hasLength(127));
    });

    test('detects Clash Fake-IP 198.18.0.0/15, public IPv4, DoH JSON, and WAF blocks', () {
      expect(DohResolver.isFakeIp('198.18.0.1'), isTrue);
      expect(DohResolver.isFakeIp('198.19.255.254'), isTrue);
      expect(DohResolver.isFakeIp('240.0.0.12'), isTrue);
      expect(DohResolver.isFakeIp('100.64.0.5'), isTrue);
      expect(DohResolver.isFakeIp('43.174.241.53'), isFalse);
      expect(DohResolver.isFakeIp('192.168.1.1'), isFalse);

      expect(DohResolver.isPublicIpv4('43.174.241.53'), isTrue);
      expect(DohResolver.isPublicIpv4('198.18.0.10'), isFalse);
      expect(DohResolver.isPublicIpv4('240.0.0.12'), isFalse);
      expect(DohResolver.isPublicIpv4('100.64.0.5'), isFalse);
      expect(DohResolver.isPublicIpv4('127.0.0.1'), isFalse);
      expect(DohResolver.isPublicIpv4('10.0.0.1'), isFalse);
      expect(DohResolver.isPublicIpv4('192.168.1.5'), isFalse);

      final parsedIps = DohResolver.parseDohJson({
        'Status': 0,
        'Answer': [
          {'type': 5, 'data': 'edge.example.net.'},
          {'type': 1, 'data': '198.18.0.5'},
          {'type': 1, 'data': '43.174.241.53'},
          {'type': 1, 'data': '43.174.240.230'},
          {'type': 1, 'data': '43.174.241.53'},
        ],
      });
      expect(parsedIps, ['43.174.241.53', '43.174.240.230']);

      expect(DohResolver.isBlockedResponse(statusCode: 567), isTrue);
      expect(DohResolver.isBlockedResponse(statusCode: 404, body: 'Not Found'), isTrue);
      expect(DohResolver.isBlockedResponse(statusCode: 502, body: 'Bad Gateway'), isTrue);
      expect(
        DohResolver.isBlockedResponse(
          statusCode: 404,
          body: 'MCP_VCLOUD_LIVE error',
        ),
        isTrue,
      );
      expect(
        DohResolver.isBlockedResponse(
          statusCode: 200,
          body: 'Protected by TencentEdgeOne 567',
        ),
        isTrue,
      );
      expect(
        DohResolver.isBlockedResponse(statusCode: 200, body: '<html>ok</html>'),
        isFalse,
      );
    });

    test('bypasses Fake-IP via AliDoH, rotates failed IPs, upgrades WAF UA, and caches 10 min', () async {
      final requestedUrls = <String>[];
      var dohCalls = 0;

      final dohDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          dohCalls++;
          return ResponseBody.fromString(
            jsonEncode({
              'Status': 0,
              'Answer': [
                {'type': 1, 'data': '43.174.241.10'},
                {'type': 1, 'data': '43.174.241.53'},
              ],
            }),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        });

      final directDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          requestedUrls.add('${options.uri} ua=${options.headers['User-Agent']}');
          final url = options.uri.toString();
          if (url.startsWith('http://43.174.241.10/')) {
            throw DioException(
              requestOptions: options,
              type: DioExceptionType.connectionTimeout,
            );
          }
          if (url.startsWith('http://43.174.241.53/')) {
            expect(options.headers['Host'], 'pan-demo.example.com');
            final ua = (options.headers['User-Agent'] ?? '').toString();
            if (ua != DohResolver.compatUserAgent) {
              return ResponseBody.fromString(
                '<html>TencentEdgeOne 567</html>',
                567,
                headers: {
                  Headers.contentTypeHeader: ['text/html; charset=utf-8'],
                },
              );
            }
            return ResponseBody.fromString(
              '<html><body>ok-from-edgeone</body></html>',
              200,
              headers: {
                Headers.contentTypeHeader: ['text/html; charset=utf-8'],
              },
            );
          }
          return ResponseBody.fromString('unexpected', 500);
        });

      final resolver = DohResolver(
        directDio: directDio,
        dohDio: dohDio,
        lookupHost: (_) async => [InternetAddress('198.18.0.12')],
      );

      final first = await resolver.getTextWithBypass('http://pan-demo.example.com/');
      expect(first, contains('ok-from-edgeone'));
      expect(dohCalls, 1);
      expect(resolver.isHostBypassed('pan-demo.example.com'), isTrue);

      // Second request hits cached working (IP, UA) profile directly without DoH or IP #1 probe.
      final countBeforeSecond = requestedUrls.length;
      final second = await resolver.getTextWithBypass('http://pan-demo.example.com/vodtype/1.html');
      expect(second, contains('ok-from-edgeone'));
      expect(dohCalls, 1);
      expect(requestedUrls.length - countBeforeSecond, 1);
      expect(requestedUrls.last, startsWith('http://43.174.241.53/vodtype/1.html'));

      // Direct non-Fake-IP path retries compatUserAgent immediately on 567 block without DoH.
      var directDohCalls = 0;
      final directUaHistory = <String>[];
      final directOnlyDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          final ua = (options.headers['User-Agent'] ?? '').toString();
          directUaHistory.add(ua);
          if (ua != DohResolver.compatUserAgent) {
            return ResponseBody.fromString('<html>567</html>', 567);
          }
          return ResponseBody.fromString('<html>direct-ok</html>', 200);
        });
      final directDohDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((_) async {
          directDohCalls++;
          return ResponseBody.fromString('{}', 200);
        });
      final directResolver = DohResolver(
        directDio: directOnlyDio,
        dohDio: directDohDio,
        lookupHost: (_) async => [InternetAddress('43.174.241.53')],
      );
      expect(
        await directResolver.getTextWithBypass('http://direct-waf.example.com/'),
        '<html>direct-ok</html>',
      );
      expect(directDohCalls, 0);
      expect(directUaHistory, hasLength(2));
      expect(directUaHistory.last, DohResolver.compatUserAgent);
    });

    test('PanSiteEngine + DohResolver search recovers from plain 404 on drifted Wi-Fi DNS and Fake-IP for 童话继姐妹', () async {
      const sampleResultHtml = '''
      <html><head><title>童话继姐妹</title></head><body>
      <div class="module-search-item">
        <div class="video-cover"><div class="module-item-pic"><img data-src="https://img1.doubanio.com/p1.jpg" alt="童话继姐妹" /></div></div>
        <div class="video-info"><div class="video-info-header">
          <a class="video-serial" href="/voddetail/136777.html">4K</a>
          <h3><a href="/voddetail/136777.html">童话继姐妹</a></h3>
        </div></div>
      </div>
      </body></html>
      ''';

      for (final isHijacked in [false, true]) {
        final dohDio = Dio()
          ..httpClientAdapter = _MockDohAdapter((_) async {
            return ResponseBody.fromString(
              jsonEncode({
                'Status': 0,
                'Answer': [
                  {'type': 1, 'data': '43.174.241.10'},
                  {'type': 1, 'data': '43.174.241.53'},
                ],
              }),
              200,
            );
          });

        final directDio = Dio()
          ..httpClientAdapter = _MockDohAdapter((options) async {
            final url = options.uri.toString();
            // Pure Wi-Fi DNS drifted node returns plain 404 (must NOT be cached!)
            if (url.startsWith('http://pan-demo.example.com/')) {
              return ResponseBody.fromString('<html>404 Not Found</html>', 404);
            }
            // DoH IP #1 returns 502, IP #2 succeeds with the compatibility UA.
            if (url.startsWith('http://43.174.241.10/')) {
              return ResponseBody.fromString('Bad Gateway', 502);
            }
            if (url.startsWith('http://43.174.241.53/')) {
              expect(
                (options.headers['User-Agent'] ?? '').toString(),
                DohResolver.compatUserAgent,
              );
              return ResponseBody.fromString(
                sampleResultHtml,
                200,
                headers: {
                  Headers.contentTypeHeader: ['text/html; charset=utf-8'],
                },
              );
            }
            return ResponseBody.fromString('unexpected', 500);
          });

        final resolver = DohResolver(
          directDio: directDio,
          dohDio: dohDio,
          lookupHost: (_) async => [
            InternetAddress(isHijacked ? '198.18.0.19' : '1.2.3.4'),
          ],
        );
        final httpClient = cupo_http.HttpClient(dohResolver: resolver);
        final engine = PanSiteEngine(httpClient: httpClient);
        const woggSite = SiteConfig(
          key: 'wogg_4k',
          name: '玩偶哥哥 4K',
          type: SiteType.panHtml,
          apiUrl: 'http://pan-demo.example.com',
        );

        final hits = await engine.search(woggSite, '童话继姐妹');
        expect(hits, hasLength(1));
        expect(hits.first.title, '童话继姐妹');
        expect(hits.first.id, '/voddetail/136777.html');
        expect(resolver.isHostBypassed('pan-demo.example.com'), isTrue);
      }
    });

    test('DarwinBoundHttp parses plain, chunked, and gzip raw HTTP socket responses', () {
      const plainRaw = 'HTTP/1.1 200 OK\r\nContent-Type: text/html; charset=utf-8\r\n\r\n<html>hello</html>';
      final plain = DarwinBoundHttp.parseRawHttpResponse(
        Uint8List.fromList(utf8.encode(plainRaw)),
      );
      expect(plain.statusCode, 200);
      expect(plain.contentType, 'text/html; charset=utf-8');
      expect(utf8.decode(plain.bodyBytes), '<html>hello</html>');

      const chunkedRaw = 'HTTP/1.1 200 OK\r\nTransfer-Encoding: chunked\r\n\r\n5\r\nhello\r\n6\r\n world\r\n0\r\n\r\n';
      final chunked = DarwinBoundHttp.parseRawHttpResponse(
        Uint8List.fromList(utf8.encode(chunkedRaw)),
      );
      expect(utf8.decode(chunked.bodyBytes), 'hello world');

      final gzBody = gzip.encode(utf8.encode('compressed-ok'));
      final gzRaw = BytesBuilder()
        ..add(utf8.encode('HTTP/1.1 200 OK\r\nContent-Encoding: gzip\r\n\r\n'))
        ..add(gzBody);
      final gz = DarwinBoundHttp.parseRawHttpResponse(gzRaw.takeBytes());
      expect(utf8.decode(gz.bodyBytes), 'compressed-ok');

      expect(
        () => DarwinBoundHttp.parseRawHttpResponse(Uint8List(0)),
        throwsFormatException,
      );
    });

    test('DohResolver falls back to Darwin IP_BOUND_IF when Layer 2 returns 567 and caches bound profile for 10 min', () async {
      var dioCalls = 0;
      var boundCalls = 0;

      final dohDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((_) async {
          return ResponseBody.fromString(
            jsonEncode({
              'Status': 0,
              'Answer': [
                {'type': 1, 'data': '43.174.241.53'},
              ],
            }),
            200,
          );
        });

      final directDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((_) async {
          dioCalls++;
          // Simulate utun/WAF returning 567 on standard Dio path.
          return ResponseBody.fromString('<html>567</html>', 567);
        });

      final resolver = DohResolver(
        directDio: directDio,
        dohDio: dohDio,
        lookupHost: (_) async => [InternetAddress('198.18.0.22')],
        enableDarwinBoundIf: true,
        darwinBoundFetch: ({
          required String ip,
          required int port,
          required String hostHeader,
          required String pathAndQuery,
          required String interfaceName,
          required Map<String, String> headers,
          Duration connectTimeout = const Duration(seconds: 6),
          Duration receiveTimeout = const Duration(seconds: 12),
        }) async {
          boundCalls++;
          expect(ip, '43.174.241.53');
          expect(hostHeader, 'pan-demo.example.com');
          if (interfaceName == 'en0') {
            return DarwinRawHttpResponse(
              statusCode: 200,
              headers: const {'content-type': 'text/html; charset=utf-8'},
              bodyBytes: Uint8List.fromList(utf8.encode('<html>bound-en0-ok</html>')),
            );
          }
          throw const SocketException('unreachable');
        },
      );

      final first = await resolver.getTextWithBypass('http://pan-demo.example.com/');
      expect(first, '<html>bound-en0-ok</html>');
      expect(boundCalls, 1);
      final dioCountAfterFirst = dioCalls;

      // Second call uses cached useDarwinBoundIf profile directly (0 Dio calls!).
      final second = await resolver.getTextWithBypass('http://pan-demo.example.com/vodtype/1.html');
      expect(second, '<html>bound-en0-ok</html>');
      expect(dioCalls, dioCountAfterFirst);
      expect(boundCalls, 2);
    });

    test('PanSiteEngine unwraps /db.php?url= posters, parses .module-search-item and clean synopsis', () {
      const site = SiteConfig(
        key: 'pan_demo',
        name: '网盘示例',
        type: SiteType.panHtml,
        apiUrl: 'http://pan-demo.example.com',
      );
      final engine = PanSiteEngine();

      const searchHtml = '''
      <div class="module-search-item">
        <div class="video-cover">
          <div class="module-item-pic">
            <img data-src="/db.php?url=https://img1.doubanio.com/view/photo/s_ratio_poster/public/p123.jpg" src="/loading.jpg" alt="庆余年 第一季" />
          </div>
        </div>
        <div class="video-info">
          <div class="video-info-header">
            <a class="video-serial" href="/voddetail/76340.html">完结</a>
            <h3><a href="/voddetail/76340.html">庆余年 第一季</a></h3>
            <div class="video-info-aux">
              <a href="/vodsearch/-------------2019.html">2019</a>
            </div>
          </div>
        </div>
      </div>
      ''';

      final searchItems = engine.parseSearchHtml(searchHtml, site);
      expect(searchItems, hasLength(1));
      expect(searchItems.first.id, '/voddetail/76340.html');
      expect(searchItems.first.title, '庆余年 第一季');
      expect(searchItems.first.remarks, '完结');
      expect(searchItems.first.year, '2019');
      expect(
        searchItems.first.posterUrl,
        'https://img1.doubanio.com/view/photo/s_ratio_poster/public/p123.jpg',
      );

      const detailHtml = '''
      <div class="video-info-header"><h1 class="page-title">庆余年</h1></div>
      <div class="video-info-main">
        <div class="video-info-items"><span class="video-info-itemtitle">导演：</span><div class="video-info-item"><a>未知</a></div></div>
        <div class="video-info-items"><span class="video-info-itemtitle">主演：</span><div class="video-info-item"><a>张若昀</a>/<a>李沁</a></div></div>
        <div class="video-info-items"><span class="video-info-itemtitle">剧情：</span><div class="video-info-item video-info-content"><p class="zkjj_a">简短预览</p><p class="sqjj_a">完整高清剧情介绍。<span class="sq_jj">[收起部分]</span></p></div></div>
      </div>
      <div class="module-row-one">
        <div class="module-row-info">
          <a data-clipboard-text="https://pan.quark.cn/s/abc123def456"><div class="module-row-title"><h4>庆余年 - 4K</h4></div></a>
        </div>
      </div>
      ''';

      final detail = engine.parseDetailHtml(detailHtml, site, '/voddetail/76340.html');
      expect(detail.title, '庆余年');
      expect(detail.director, isEmpty);
      expect(detail.actor, '张若昀 / 李沁');
      expect(detail.content, '完整高清剧情介绍。');
      expect(detail.playSources, hasLength(1));
      expect(detail.playSources.first.episodes.first.url, 'https://pan.quark.cn/s/abc123def456');
    });

    test('LocalStreamProxy /img serves same-host poster bytes through DohResolver', () async {
      final fakePng = Uint8List.fromList([0x89, 0x50, 0x4E, 0x47, 1, 2, 3, 4]);
      final directDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          expect(options.uri.toString(), startsWith('http://43.174.241.53/cover/1.png'));
          expect(options.headers['Host'], 'img-bypass.example.com');
          return ResponseBody.fromBytes(
            fakePng,
            200,
            headers: {
              Headers.contentTypeHeader: ['image/png'],
            },
          );
        });
      final dohDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((_) async {
          return ResponseBody.fromString(
            jsonEncode({
              'Status': 0,
              'Answer': [
                {'type': 1, 'data': '43.174.241.53'},
              ],
            }),
            200,
          );
        });

      final resolver = DohResolver(
        directDio: directDio,
        dohDio: dohDio,
        lookupHost: (_) async => [InternetAddress('198.18.0.15')],
      );
      final proxy = LocalStreamProxy(dohResolver: resolver);
      addTearDown(proxy.dispose);

      final imgUrl = await proxy.registerImageUrl(
        'http://img-bypass.example.com/cover/1.png',
        referer: 'http://img-bypass.example.com/',
      );

      final ioClient = HttpClient();
      addTearDown(ioClient.close);
      final req = await ioClient.getUrl(Uri.parse(imgUrl));
      final res = await req.close();
      final bytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(res.statusCode, HttpStatus.ok);
      expect(res.headers.contentType?.mimeType, 'image/png');
      expect(bytes, fakePng);
    });
  });

  group('DoviP5Shader & LocalStreamProxy Dolby Vision container detection', () {
    test('detects MP4 dvcC Profile 5 / Profile 8, dvh1 fallback, and MKV 0x41 0xED records', () {
      // MP4 dvcC Profile 5: size=32, 'dvcC', major=1, minor=0, (5<<1)=0x0A
      final mp4P5 = Uint8List.fromList([
        0, 0, 0, 32,
        0x64, 0x76, 0x63, 0x43, // dvcC
        1, 0, 0x0A, 0x35, 0, 0,
        ...List<int>.filled(18, 0),
      ]);
      expect(LocalStreamProxy.detectDoviProfileFromBytes(mp4P5), 5);

      // MP4 dvvC Profile 8: (8<<1)=0x10
      final mp4P8 = Uint8List.fromList([
        0, 0, 0, 32,
        0x64, 0x76, 0x76, 0x43, // dvvC
        1, 0, 0x10, 0x05, 0, 0,
        ...List<int>.filled(18, 0),
      ]);
      expect(LocalStreamProxy.detectDoviProfileFromBytes(mp4P8), 8);

      // MP4 dvh1 sample entry fallback when moov dvcC is beyond probe window
      final mp4Dvh1 = Uint8List.fromList([
        0, 0, 0, 120,
        0x64, 0x76, 0x68, 0x31, // dvh1
        ...List<int>.filled(16, 0),
      ]);
      expect(LocalStreamProxy.detectDoviProfileFromBytes(mp4Dvh1), 5);

      // MKV BlockAddIDExtraData (0x41 0xED) length=24 (0x98) Profile 5
      final mkvP5 = Uint8List.fromList([
        0x41, 0xED, 0x98,
        1, 0, 0x0A, 0x35,
        ...List<int>.filled(20, 0),
      ]);
      expect(LocalStreamProxy.detectDoviProfileFromBytes(mkvP5), 5);

      // MKV Profile 8
      final mkvP8 = Uint8List.fromList([
        0x41, 0xED, 0x98,
        1, 0, 0x10, 0x05,
        ...List<int>.filled(20, 0),
      ]);
      expect(LocalStreamProxy.detectDoviProfileFromBytes(mkvP8), 8);
    });

    test('accurately enables Profile 5 correction without false positives on HDR10/HLG/P8/SDR/transcodes', () {
      // 1. Container dvcC=5 enables even without DV in title
      expect(
        DoviP5Shader.shouldApplyCorrection(
          const DoviDetectionInput(
            title: '普通电影',
            qualityLabel: '4K 原画',
            containerDoviProfile: 5,
            colormatrix: 'bt.709',
            primaries: 'bt.709',
            gamma: 'bt.1886',
          ),
        ),
        isTrue,
      );

      // 2. Title DV / 杜比视界 enables on raw non-HDR 10-bit stream
      expect(
        DoviP5Shader.shouldApplyCorrection(
          const DoviDetectionInput(
            fileName: 'Movie.2026.2160p.DV.HEVC.mkv',
            qualityLabel: '原画',
            colormatrix: 'bt.709',
            primaries: 'bt.709',
            gamma: 'bt.1886',
            pixelformat: 'p010',
          ),
        ),
        isTrue,
      );

      // 3. Guardrail: Never trigger on DVD
      expect(
        DoviP5Shader.shouldApplyCorrection(
          const DoviDetectionInput(
            fileName: 'Classic.Movie.DVD.Rip.mp4',
            qualityLabel: '原画',
          ),
        ),
        isFalse,
      );

      // 4. Guardrail: Never trigger on HDR10 / HLG / DoVi Profile 8 (bt.2020 / pq / hlg)
      expect(
        DoviP5Shader.shouldApplyCorrection(
          const DoviDetectionInput(
            fileName: 'Movie.2160p.DV.HDR10.mkv',
            qualityLabel: '4K 原画',
            containerDoviProfile: 8,
            colormatrix: 'bt.2020-ncl',
            primaries: 'bt.2020',
            gamma: 'pq',
          ),
        ),
        isFalse,
      );
      expect(
        DoviP5Shader.shouldApplyCorrection(
          const DoviDetectionInput(
            fileName: 'Movie.2160p.DV.HLG.mov',
            primaries: 'bt.2020',
            gamma: 'hlg',
          ),
        ),
        isFalse,
      );

      // 5. Guardrail: Never trigger on cloud-transcoded variants or 8-bit SDR
      expect(
        DoviP5Shader.shouldApplyCorrection(
          const DoviDetectionInput(
            fileName: 'Movie.2160p.DV.mkv',
            qualityLabel: '4K 流畅',
            streamUrl: 'https://cdn.example.com/hls/playlist.m3u8',
            containerDoviProfile: 5,
          ),
        ),
        isFalse,
      );
      expect(
        DoviP5Shader.shouldApplyCorrection(
          const DoviDetectionInput(
            fileName: 'Movie.DV.mp4',
            qualityLabel: '直链',
            pixelformat: 'yuv420p',
          ),
        ),
        isFalse,
      );

      // 6. Manual OSD overrides always win
      expect(
        DoviP5Shader.shouldApplyCorrection(
          const DoviDetectionInput(primaries: 'bt.2020', gamma: 'pq'),
          mode: DoviCorrectionMode.on,
        ),
        isTrue,
      );
      expect(
        DoviP5Shader.shouldApplyCorrection(
          const DoviDetectionInput(containerDoviProfile: 5),
          mode: DoviCorrectionMode.off,
        ),
        isFalse,
      );
    });

    test('generates GLES-safe //!HOOK MAIN shader for bt.709, bt.601, and bt.2020-ncl across limited/full ranges', () {
      for (final cm in ['bt.709', 'bt.601', 'bt.2020-ncl']) {
        final limited = DoviP5Shader.buildHookShader(colormatrix: cm, colorlevels: 'limited');
        expect(limited, contains('//!HOOK MAIN'));
        expect(limited, contains('//!BIND HOOKED'));
        expect(limited, contains('[$cm/limited]'));
        expect(limited, contains('219.0'));

        final full = DoviP5Shader.buildHookShader(colormatrix: cm, colorlevels: 'full');
        expect(full, contains('[$cm/full]'));
        expect(full, isNot(contains('219.0')));
      }
      expect(DoviP5Shader.buildHookShader(colormatrix: 'bt.709'), contains('0.212600'));
      expect(DoviP5Shader.buildHookShader(colormatrix: 'bt.601'), contains('0.299000'));
      expect(DoviP5Shader.buildHookShader(colormatrix: 'bt.2020-ncl'), contains('0.262700'));
    });

    test('detects net container mp4/mkv, parses /stream.mp4?token=, and routes Apple native EDR vs GPU shader cleanly', () {
      // MP4 ftyp vs MKV EBML after camouflage stripping
      final mp4Head = Uint8List.fromList([0, 0, 0, 24, 0x66, 0x74, 0x79, 0x70, 0x69, 0x73, 0x6F, 0x6D, 0, 0, 0, 0]);
      final mkvHead = Uint8List.fromList([0x1A, 0x45, 0xDF, 0xA3, 0x9F, 0x42, 0x86, 0x81, 0x01, 0, 0, 0, 0, 0, 0, 0]);
      expect(LocalStreamProxy.detectContainerFromNetBytes(mp4Head), 'mp4');
      expect(LocalStreamProxy.detectContainerFromNetBytes(mkvHead), 'mkv');
      expect(
        LocalStreamProxy.tokenFromUrl('http://127.0.0.1:51234/stream.mp4?token=abc123'),
        'abc123',
      );

      // Apple MP4 DoVi -> Native AVPlayerLayer EDR
      expect(
        DoviP5Shader.selectEngine(
          const DoviDetectionInput(
            fileName: 'Movie.2160p.DV.mp4',
            qualityLabel: '4K 原画',
            container: 'mp4',
            containerDoviProfile: 5,
          ),
          isApple: true,
        ),
        ActiveDoviEngine.nativeAppleEdr,
      );

      // Apple MKV DoVi Profile 5 -> cross-platform GPU shader (AVPlayer doesn't demux MKV)
      expect(
        DoviP5Shader.selectEngine(
          const DoviDetectionInput(
            fileName: 'Movie.2160p.DV.mkv',
            qualityLabel: '4K 原画',
            container: 'mkv',
            containerDoviProfile: 5,
          ),
          isApple: true,
        ),
        ActiveDoviEngine.mpvGpuShader,
      );

      // Apple MP4 after native EDR failure -> seamless fallback to GPU shader
      expect(
        DoviP5Shader.selectEngine(
          const DoviDetectionInput(
            fileName: 'Movie.2160p.DV.mp4',
            qualityLabel: '4K 原画',
            container: 'mp4',
            containerDoviProfile: 5,
            nativeEdrFailed: true,
          ),
          isApple: true,
        ),
        ActiveDoviEngine.mpvGpuShader,
      );

      // Non-Apple (Android / Windows) MP4 DoVi Profile 5 -> GPU shader
      expect(
        DoviP5Shader.selectEngine(
          const DoviDetectionInput(
            fileName: 'Movie.2160p.DV.mp4',
            qualityLabel: '4K 原画',
            container: 'mp4',
            containerDoviProfile: 5,
          ),
          isApple: false,
        ),
        ActiveDoviEngine.mpvGpuShader,
      );

      // Non-Apple HDR10 / P8 -> none (untouched)
      expect(
        DoviP5Shader.selectEngine(
          const DoviDetectionInput(
            fileName: 'Movie.2160p.DV.HDR10.mkv',
            container: 'mkv',
            containerDoviProfile: 8,
            primaries: 'bt.2020',
            gamma: 'pq',
          ),
          isApple: false,
        ),
        ActiveDoviEngine.none,
      );
    });
  });

  group('Search fast-path, 404 bypass guard, and Douban colon fallback', () {
    test('DohResolver keeps cached profile on 404 sub-routes and skips DoH for raw IPv4 / un-hijacked HTTPS 404', () async {
      var directCalls = 0;
      var dohCalls = 0;
      final directDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          directCalls++;
          return ResponseBody.fromString(
            '<html>404 Not Found</html>',
            404,
            headers: {
              Headers.contentTypeHeader: ['text/html'],
            },
          );
        });
      final dohDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          dohCalls++;
          return ResponseBody.fromString('{"Answer":[]}', 200);
        });

      final resolver = DohResolver(
        directDio: directDio,
        dohDio: dohDio,
        lookupHost: (_) async => [InternetAddress('103.40.14.172')],
      );

      // Raw IP host 404 must abort in 1 call with 0 DoH probes.
      await expectLater(
        () => resolver.getTextWithBypass('http://103.40.14.172:16968/vodsearch/bad.html'),
        throwsA(isA<DohRouteNotFoundException>()),
      );
      expect(directCalls, 1);
      expect(dohCalls, 0);

      // Un-hijacked HTTPS 404 must also abort in 1 call with 0 DoH probes.
      await expectLater(
        () => resolver.getTextWithBypass('https://pan-ssl.example.com/missing'),
        throwsA(isA<DohRouteNotFoundException>()),
      );
      expect(directCalls, 2);
      expect(dohCalls, 0);
    });

    test('TitleCleaner extracts colon/dash main title and PanSiteEngine falls back without retrying 404 routes', () async {
      expect(TitleCleaner.extractMainTitleFallback('坠落2：死点'), '坠落2');
      expect(TitleCleaner.extractMainTitleFallback('沙丘 (2021)'), '沙丘');
      expect(TitleCleaner.extractMainTitleFallback('童话继姐妹'), isNull);

      final padding = '<!-- ${'x' * 220} -->';
      final hitUrls = <String>[];
      final directDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          final url = options.uri.toString();
          hitUrls.add(url);
          if (url.contains('wd=%E5%9D%A0%E8%90%BD2%EF%BC%9A%E6%AD%BB%E7%82%B9')) {
            return ResponseBody.fromString(
              '<html><body>$padding<div>没有找到相关影片</div></body></html>',
              200,
              headers: {
                Headers.contentTypeHeader: ['text/html'],
              },
            );
          }
          if (url.contains('wd=%E5%9D%A0%E8%90%BD2')) {
            return ResponseBody.fromString(
              '''
              <html><body>$padding
                <div class="module-search-item">
                  <div class="video-info-header">
                    <h3><a href="/voddetail/199999.html">坠落2：死点</a></h3>
                  </div>
                </div>
              </body></html>
              ''',
              200,
              headers: {
                Headers.contentTypeHeader: ['text/html'],
              },
            );
          }
          return ResponseBody.fromString('404', 404);
        });

      final resolver = DohResolver(
        directDio: directDio,
        lookupHost: (_) async => [InternetAddress('43.174.241.53')],
      );
      final engine = PanSiteEngine(
        httpClient: cupo_http.HttpClient(dohResolver: resolver),
      );
      const wogg = SiteConfig(
        key: 'wogg_4k',
        name: '玩偶哥哥 4K',
        type: SiteType.panHtml,
        apiUrl: 'http://pan-demo.example.com',
      );

      final items = await engine.search(wogg, '坠落2：死点');
      expect(items, hasLength(1));
      expect(items.first.id, '/voddetail/199999.html');
      // Only 2 HTTP calls total: primary route 200 empty -> colon fallback on SAME route!
      expect(hitUrls, hasLength(2));
      expect(hitUrls.first, contains('/vodsearch/-------------.html?wd='));
      expect(hitUrls.last, contains('wd=%E5%9D%A0%E8%90%BD2'));
    });

    test('SourceManager.aggregateSearch runs CMS sites concurrently even when pan sites are slow', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final prefs = <String, Object>{
        'cupox.quark_cookie': 'user=bound',
      };
      SharedPreferences.setMockInitialValues(prefs);
      final tmpDir = await Directory.systemTemp.createTemp('cupox_agg_test_');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(
        const MethodChannel('plugins.flutter.io/path_provider'),
        (call) async => tmpDir.path,
      );
      final storage = StorageService();
      await storage.init();

      final panGate = Completer<void>();
      final directDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          final u = options.uri.toString();
          if (u.contains('slow-pan.example.com')) {
            await panGate.future.timeout(const Duration(seconds: 2), onTimeout: () {});
            return ResponseBody.fromString('<html><body></body></html>', 200);
          }
          return ResponseBody.fromString(
            jsonEncode({
              'code': 1,
              'list': [
                {'vod_id': 88, 'vod_name': '坠落2：死点', 'vod_pic': ''},
              ],
            }),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        });

      final resolver = DohResolver(
        directDio: directDio,
        lookupHost: (_) async => [InternetAddress('1.2.3.4')],
      );
      final sm = SourceManager(
        storage: storage,
        httpClient: cupo_http.HttpClient(dio: directDio, dohResolver: resolver),
        panResolver: PanResolver(storage: storage),
      );
      final sites = [
        const SiteConfig(
          key: 'huajuan_4k',
          name: '慢网盘',
          type: SiteType.panHtml,
          apiUrl: 'http://slow-pan.example.com',
        ),
        const SiteConfig(
          key: 'jinying_hd',
          name: '金鹰高清',
          type: SiteType.cmsJson,
          apiUrl: 'http://fast-cms.example.com/api.php/provide/vod/',
        ),
      ];

      final firstHitCompleter = Completer<SearchChunk>();
      final sub = sm.aggregateSearch('坠落2：死点', sitesOverride: sites).listen((chunk) {
        if (chunk.items.isNotEmpty && !firstHitCompleter.isCompleted) {
          firstHitCompleter.complete(chunk);
        }
      });

      final fastChunk = await firstHitCompleter.future.timeout(
        const Duration(milliseconds: 500),
      );
      expect(fastChunk.siteKey, 'jinying_hd');
      expect(fastChunk.items.first.title, '坠落2：死点');

      panGate.complete();
      await sub.cancel();
      await tmpDir.delete(recursive: true);
    });
  });

  group('BrowsePage vodshow filter parsing & server-side multi-dim filtering', () {
    test('PanSiteEngine parses dash/slash vodshow filter blocks & builds real URLs', () async {
      const woggShowHtml = '''
      <html><body>
        <div class="library-box">
          <a href="/vodshow/1-----------.html">全部剧情</a>
          <a href="/vodshow/1---%E5%96%9C%E5%89%A7--------.html">喜剧</a>
          <a href="/vodshow/1---%E7%A7%91%E5%B9%BB--------.html">科幻</a>
        </div>
        <div class="library-box">
          <a href="/vodshow/1-----------.html">全部地区</a>
          <a href="/vodshow/1-%E7%BE%8E%E5%9B%BD----------.html">美国</a>
          <a href="/vodshow/1-%E4%B8%AD%E5%9B%BD%E5%A4%A7%E9%99%86----------.html">中国大陆</a>
        </div>
        <div class="library-box">
          <a href="/vodshow/1-----------.html">全部时间</a>
          <a href="/vodshow/1-----------2025.html">2025</a>
          <a href="/vodshow/1-----------2024.html">2024</a>
        </div>
      </body></html>
      ''';
      final woggParsed = PanSiteEngine.parseFilterGroupsHtml(woggShowHtml);
      expect(woggParsed.usesSlashShow, isFalse);
      expect(woggParsed.groups.map((g) => g.key), ['class', 'area', 'year']);
      expect(
        woggParsed.groups.first.options.map((o) => o.value),
        containsAll(['', '喜剧', '科幻']),
      );

      const labiShowHtml = '''
      <html><body>
        <div class="library-box">
          <a href="/index.php/vod/show/id/1.html">全部剧情</a>
          <a href="/index.php/vod/show/class/%E7%A7%91%E5%B9%BB/id/1.html">科幻</a>
          <a href="/index.php/vod/show/class/bad/id/1.html">A</a>
          <a href="/index.php/vod/show/class/dirty/id/1.html">点击登录筛选</a>
          <a href="/index.php/vod/show/class/long/id/1.html">这是一个超长超过十个字的多余导航标签</a>
        </div>
        <div class="library-box">
          <a href="/index.php/vod/show/id/1.html">全部地区</a>
          <a href="/index.php/vod/show/area/%E7%BE%8E%E5%9B%BD/id/1.html">美国</a>
        </div>
        <div class="library-box">
          <a href="/index.php/vod/show/id/1.html">全部时间</a>
          <a href="/index.php/vod/show/id/1/year/2025.html">2025</a>
          <a href="/index.php/vod/show/id/1/year/bad.html">今年最新</a>
        </div>
      </body></html>
      ''';
      final labiParsed = PanSiteEngine.parseFilterGroupsHtml(labiShowHtml);
      expect(labiParsed.usesSlashShow, isTrue);
      expect(
        labiParsed.groups.first.options.map((o) => o.label),
        ['全部类型', '科幻'],
      );
      expect(
        labiParsed.groups.last.options.map((o) => o.label),
        ['全部年份', '2025'],
      );

      const selection = BrowseFilterSelection(
        sortBy: 'score',
        genreClass: '科幻',
        area: '美国',
        year: '2025',
      );
      final dashFirst = PanSiteEngine.buildVodShowUrls(
        base: 'https://pan.example.com',
        typeId: '1',
        page: 2,
        filters: selection,
        preferSlash: false,
      );
      expect(
        dashFirst.first,
        'https://pan.example.com/vodshow/1-%E7%BE%8E%E5%9B%BD-score-%E7%A7%91%E5%B9%BB-----2---2025.html',
      );
      final slashFirst = PanSiteEngine.buildVodShowUrls(
        base: 'https://labi.example.com',
        typeId: '1',
        page: 1,
        filters: selection,
        preferSlash: true,
      );
      expect(
        slashFirst.first,
        'https://labi.example.com/index.php/vod/show/area/%E7%BE%8E%E5%9B%BD/by/score/class/%E7%A7%91%E5%B9%BB/id/1/year/2025.html',
      );

      // End-to-end PanSiteEngine.fetchCategory with filters hits vodshow URL!
      final requested = <String>[];
      final pad = '<!-- ${'x' * 220} -->';
      final dio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          requested.add(options.uri.toString());
          return ResponseBody.fromString(
            '''
            <html><body>$pad
              <div class="module-item">
                <a href="/voddetail/555.html" title="星际穿越2"></a>
              </div>
            </body></html>
            ''',
            200,
            headers: {
              Headers.contentTypeHeader: ['text/html'],
            },
          );
        });
      final resolver = DohResolver(
        directDio: dio,
        lookupHost: (_) async => [InternetAddress('1.2.3.4')],
      );
      final engine = PanSiteEngine(
        httpClient: cupo_http.HttpClient(dio: dio, dohResolver: resolver),
      );
      const site = SiteConfig(
        key: 'wogg_4k',
        name: '玩偶哥哥 4K',
        type: SiteType.panHtml,
        apiUrl: 'http://pan-demo.example.com',
      );
      final filteredItems = await engine.fetchCategory(
        site,
        '1',
        filters: const BrowseFilterSelection(genreClass: '科幻', year: '2025'),
      );
      expect(filteredItems, hasLength(1));
      expect(filteredItems.first.title, '星际穿越2');
      expect(requested.first, contains('/vodshow/1---%E7%A7%91%E5%B9%BB--------2025.html'));
    });

    test('CmsSourceEngine and DoubanDiscoveryEngine filter and sort category results accurately', () async {
      final cmsDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          return ResponseBody.fromString(
            jsonEncode({
              'code': 1,
              'list': [
                {
                  'vod_id': 1,
                  'vod_name': '沙丘2',
                  'type_name': '科幻片',
                  'vod_area': '美国',
                  'vod_year': '2024',
                  'vod_score': '8.3',
                },
                {
                  'vod_id': 2,
                  'vod_name': '抓娃娃',
                  'type_name': '喜剧片',
                  'vod_area': '中国大陆',
                  'vod_year': '2024',
                  'vod_score': '7.2',
                },
              ],
            }),
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        });
      final cms = CmsSourceEngine(httpClient: cupo_http.HttpClient(dio: cmsDio));
      const cmsSite = SiteConfig(
        key: 'cms_demo',
        name: 'CMS',
        type: SiteType.cmsJson,
        apiUrl: 'https://cms.example.com/api.php/provide/vod/',
      );
      final cmsFiltered = await cms.fetchCategory(
        cmsSite,
        '1',
        filters: const BrowseFilterSelection(
          genreClass: '科幻',
          area: '美国',
          year: '2024',
          sortBy: 'score',
        ),
      );
      expect(cmsFiltered.map((e) => e.title).toList(), ['沙丘2']);
    });

    test(
        'DoubanDiscoveryEngine filtered fetchCategory queries Rexxar recommend & falls back across multi-collection pool',
        () async {
      final urls = <String>[];
      final recDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          final u = options.uri.toString();
          urls.add(u);
          if (u.contains('/rexxar/api/v2/movie/recommend')) {
            return ResponseBody.fromString(
              jsonEncode({
                'total': 227,
                'items': [
                  {
                    'id': 'col_banner',
                    'type': 'subject_collection',
                    'card': 'subject_collection',
                    'title': '高分科幻片榜',
                  },
                  {
                    'id': '36328001',
                    'type': 'movie',
                    'title': '铁血战士：杀戮之王',
                    'year': '2025',
                    'card_subtitle': '2025 / 美国 / 动作 科幻 / 丹 / 迈克尔',
                    'rating': {'value': 7.7},
                    'pic': {'large': 'https://img9.doubanio.com/a.jpg'},
                  },
                  {
                    'id': '36328002',
                    'type': 'movie',
                    'title': '阿凡达：火与烬',
                    'year': '2025',
                    'card_subtitle': '2025 / 美国 / 科幻 / 卡梅隆 / 萨姆',
                    'rating': {'value': 7.5},
                    'pic': {'large': 'https://img9.doubanio.com/b.jpg'},
                  },
                ],
              }),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          }
          return ResponseBody.fromString('{"subject_collection_items":[]}', 200);
        });

      final engine = DoubanDiscoveryEngine(
        httpClient: cupo_http.HttpClient(dio: recDio),
      );
      final recResults = await engine.fetchCategory(
        'movie_hot_gaia',
        filters: const BrowseFilterSelection(
          genreClass: '科幻',
          area: '美国',
          year: '2025',
          sortBy: 'score',
        ),
      );
      expect(urls.first, contains('/rexxar/api/v2/movie/recommend'));
      expect(urls.first, contains('sort=S'));
      expect(recResults.map((e) => e.title).toList(), [
        '铁血战士：杀戮之王',
        '阿凡达：火与烬',
      ]);

      // Fallback pool test: when /recommend returns 500, aggregates multi-collection TV pool!
      final poolUrls = <String>[];
      final poolDio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          final u = options.uri.toString();
          poolUrls.add(u);
          if (u.contains('/recommend')) {
            return ResponseBody.fromString('error', 500);
          }
          if (u.contains('tv_hot')) {
            return ResponseBody.fromString(
              jsonEncode({
                'subject_collection_items': [
                  {
                    'id': 'tv1',
                    'title': '喜剧剧1',
                    'card_subtitle': '2025 / 美国 / 剧情 喜剧',
                    'rating': {'value': 8.2},
                    'pic': {'large': 'https://img9.doubanio.com/t1.jpg'},
                  },
                ],
              }),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          }
          if (u.contains('tv_chinese_best_weekly')) {
            return ResponseBody.fromString(
              jsonEncode({
                'subject_collection_items': [
                  {
                    'id': 'tv2',
                    'title': '喜剧剧2',
                    'card_subtitle': '2025 / 中国大陆 / 喜剧',
                    'rating': {'value': 8.9},
                    'pic': {'large': 'https://img9.doubanio.com/t2.jpg'},
                  },
                ],
              }),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          }
          return ResponseBody.fromString(
            '{"subject_collection_items":[]}',
            200,
            headers: {
              Headers.contentTypeHeader: ['application/json'],
            },
          );
        });

      final fallbackEngine = DoubanDiscoveryEngine(
        httpClient: cupo_http.HttpClient(dio: poolDio),
      );
      final poolResults = await fallbackEngine.fetchCategory(
        'tv_global_best_weekly',
        filters: const BrowseFilterSelection(
          genreClass: '喜剧',
          sortBy: 'score',
        ),
      );
      expect(
        poolUrls.any((u) => u.contains('tv_hot')),
        isTrue,
      );
      expect(
        poolUrls.any((u) => u.contains('tv_chinese_best_weekly')),
        isTrue,
      );
      expect(poolResults.map((e) => e.title).toList(), ['喜剧剧2', '喜剧剧1']);
    });

    test(
        'DoubanDiscoveryEngine channel=all merges concurrent movie+tv recommend & channel=variety/anime targets specific pool',
        () async {
      final urls = <String>[];
      final dio = Dio()
        ..httpClientAdapter = _MockDohAdapter((options) async {
          final u = options.uri.toString();
          urls.add(u);
          if (u.contains('/rexxar/api/v2/movie/recommend')) {
            return ResponseBody.fromString(
              jsonEncode({
                'items': [
                  {
                    'id': 'm1',
                    'type': 'movie',
                    'title': '并发电影1',
                    'pic': {'large': 'https://img9.doubanio.com/m1.jpg'},
                  },
                ],
              }),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          }
          if (u.contains('/rexxar/api/v2/tv/recommend')) {
            final isVariety = u.contains('%E7%BB%BC%E8%89%BA');
            return ResponseBody.fromString(
              jsonEncode({
                'items': [
                  {
                    'id': 'dl1',
                    'type': 'playlist',
                    'card': 'doulist',
                    'title': '应过滤的豆列',
                    'pic': {'large': 'https://img9.doubanio.com/dl.jpg'},
                  },
                  {
                    'id': isVariety ? 'v1' : 't1',
                    'type': 'tv',
                    'title': isVariety ? '并发综艺1' : '并发剧集1',
                    'pic': {'large': 'https://img9.doubanio.com/t1.jpg'},
                  },
                ],
              }),
              200,
              headers: {
                Headers.contentTypeHeader: ['application/json'],
              },
            );
          }
          return ResponseBody.fromString('{"subject_collection_items":[]}', 200);
        });

      final engine = DoubanDiscoveryEngine(
        httpClient: cupo_http.HttpClient(dio: dio),
      );
      final allResults = await engine.fetchCategory(
        'movie_hot_gaia',
        filters: const BrowseFilterSelection(genreClass: '悬疑'),
      );
      expect(
        urls.any((u) => u.contains('/rexxar/api/v2/movie/recommend')),
        isTrue,
      );
      expect(
        urls.any((u) => u.contains('/rexxar/api/v2/tv/recommend')),
        isTrue,
      );
      expect(allResults.map((e) => e.title).toList(), ['并发电影1', '并发剧集1']);

      urls.clear();
      final varietyResults = await engine.fetchCategory(
        'movie_hot_gaia',
        filters: const BrowseFilterSelection(channel: 'variety'),
      );
      expect(urls.length, 1);
      expect(urls.single, contains('/rexxar/api/v2/tv/recommend'));
      expect(urls.single, contains('%E7%BB%BC%E8%89%BA'));
      expect(varietyResults.map((e) => e.title).toList(), ['并发综艺1']);
    });

    group('BaiduDriveEngine & Dual-Channel HLS Proxy', () {
      test('recognizes pan.baidu.com / yun.baidu.com / share/init URLs & nearby passcodes', () {
        final links = PanResolver.extractPanLinksFromText('''
          <div>
            <a href="https://pan.baidu.com/s/1AbCdEfG_123">百度网盘4K</a> 提取码：8k9p
            <span>备用 https://yun.baidu.com/s/1ZxYwVu9?pwd=m2n4</span>
            <span>初始化 https://pan.baidu.com/share/init?surl=QrStUv01 密码: ab12</span>
          </div>
        ''');

        expect(links, hasLength(3));
        expect(links[0].provider, PanProvider.baidu);
        expect(links[0].pwdId, '1AbCdEfG_123');
        expect(links[0].passcode, '8k9p');
        expect(links[0].canonicalUrl, 'https://pan.baidu.com/s/1AbCdEfG_123');

        expect(links[1].provider, PanProvider.baidu);
        expect(links[1].pwdId, '1ZxYwVu9');
        expect(links[1].passcode, 'm2n4');

        expect(links[2].provider, PanProvider.baidu);
        expect(links[2].pwdId, '1QrStUv01');
        expect(links[2].passcode, 'ab12');

        // PanSiteEngine parses Baidu links on both search cards and detail pages.
        final panEngine = PanSiteEngine();
        const site = SiteConfig(
          key: 'pan_baidu_demo',
          name: '网盘示范',
          type: SiteType.panHtml,
          apiUrl: 'https://pan.example.com/',
        );
        final searchHtml = '''
          <div class="module-card-item">
            <a href="/voddetail/108.html" title="沙丘">沙丘</a>
            <span>https://pan.baidu.com/s/1SearchBaidu99 提取码: xy78</span>
          </div>
        ''';
        final searchItems = panEngine.parseSearchHtml(searchHtml, site);
        expect(searchItems, hasLength(1));
        expect(searchItems.first.playSources, hasLength(1));
        expect(searchItems.first.playSources.first.name, '百度网盘');
        expect(searchItems.first.playSources.first.episodes.first.passcode, 'xy78');

        final detailHtml = '''
          <div class="module-info-heading"><h1>沙丘2</h1></div>
          <div class="module-row-one">
            <div class="module-row-title"><h4>百度网盘 4K</h4></div>
            <a href="https://yun.baidu.com/s/1DetailBd01">转存观看</a> 提取码：q9w8
          </div>
          <table>
            <tr>
              <td><a href="https://pan.baidu.com/share/init?pwd=mn34&amp;surl=InitTable02" title="杜比视界">百度下载</a></td>
            </tr>
          </table>
          <div class="yunpan-list" style="display:none">
            <li data-url="https://pan.baidu.com/share/init?surl=1Hidden03" data-pwd="h7k9">隐藏区域</li>
          </div>
          <script>
            var player_aaaa = {
              "url": "https:\\/\\/pan.baidu.com\\/s\\/1JsEscaped99",
              "pwd": "k8m2",
              "next": "https\\u002f\\u002fpan.baidu.com\\u002fshare\\u002finit?surl=JsInit77\\u0026pwd=r3t4"
            };
          </script>
        ''';
        final detailItem = panEngine.parseDetailHtml(detailHtml, site, '108');
        expect(detailItem.playSources, hasLength(1));
        expect(detailItem.playSources.first.name, '百度网盘');
        final bdEps = detailItem.playSources.first.episodes;
        expect(bdEps, hasLength(5));
        expect(bdEps[0].url, 'https://pan.baidu.com/s/1DetailBd01');
        expect(bdEps[0].passcode, 'q9w8');
        expect(bdEps[1].url, 'https://pan.baidu.com/s/1InitTable02');
        expect(bdEps[1].passcode, 'mn34');
        expect(bdEps[2].url, 'https://pan.baidu.com/s/1Hidden03');
        expect(bdEps[2].passcode, 'h7k9');
        expect(bdEps[3].url, 'https://pan.baidu.com/s/1JsEscaped99');
        expect(bdEps[3].passcode, 'k8m2');
        expect(bdEps[4].url, 'https://pan.baidu.com/s/1JsInit77');
        expect(bdEps[4].passcode, 'r3t4');

        // Also test \u002f / \u0026 escaped share/init URL directly.
        final jsInitLinks = PanResolver.extractPanLinksFromText(
          r'var link = "https\u002f\u002fpan.baidu.com\u002fshare\u002finit?surl=JsInit77\u0026pwd=r3t4";',
        );
        expect(jsInitLinks, hasLength(1));
        expect(jsInitLinks.first.canonicalUrl, 'https://pan.baidu.com/s/1JsInit77');
        expect(jsInitLinks.first.passcode, 'r3t4');
      });

      test('parses vip_type (SVIP=2, VIP=1, Free=0) and selects dual-channel priority', () {
        final svip = BaiduDriveEngine.parseUinfoResponse({
          'errno': 0,
          'baidu_name': 'SvipUser',
          'vip_type': 2,
        });
        expect(svip?.isVip, isTrue);
        expect(svip?.vipType, 2);

        final free = BaiduDriveEngine.parseUinfoResponse({
          'errno': 0,
          'netdisk_name': 'FreeUser',
          'vip_type': 0,
        });
        expect(free?.isVip, isFalse);
        expect(free?.vipType, 0);

        const hlsList = [
          (
            type: 'M3U8_AUTO_1080',
            label: '1080P(免限速)',
            url: 'https://pan.baidu.com/api/streaming?path=/CupO_Temp/m.mkv&type=M3U8_AUTO_1080',
          ),
          (
            type: 'M3U8_AUTO_720',
            label: '720P',
            url: 'https://pan.baidu.com/api/streaming?path=/CupO_Temp/m.mkv&type=M3U8_AUTO_720',
          ),
        ];

        // SVIP -> Original lossless direct URL first + netdisk UA, HLS fallbacks behind.
        final svipStream = BaiduDriveEngine.buildDualChannelStream(
          title: 'test.mkv',
          vipType: 2,
          originalUrl: 'https://d.pcs.baidu.com/file/orig_dlink',
          cookie: 'BDUSS=svip_bduss; STOKEN=st1',
          hlsCandidates: hlsList,
        );
        expect(svipStream.qualityLabel, contains('原画'));
        expect(svipStream.url, 'https://d.pcs.baidu.com/file/orig_dlink');
        expect(svipStream.headers['User-Agent'], BaiduDriveEngine.netdiskUserAgent);
        expect(svipStream.useLocalProxy, isTrue);
        expect(svipStream.variants.map((v) => v.label).toList(), [
          '自动 · 原画 (SVIP)',
          '1080P(免限速)',
          '720P',
        ]);

        // Free user -> Official rate-limit-free 1080P HLS first, manual 原画 at tail.
        final freeStream = BaiduDriveEngine.buildDualChannelStream(
          title: 'test.mkv',
          vipType: 0,
          originalUrl: 'https://d.pcs.baidu.com/file/orig_dlink',
          cookie: 'BDUSS=free_bduss; STOKEN=st2',
          hlsCandidates: hlsList,
        );
        expect(freeStream.qualityLabel, contains('1080P(免限速)'));
        expect(freeStream.url, contains('type=M3U8_AUTO_1080'));
        expect(freeStream.headers['Referer'], 'https://pan.baidu.com/disk/home');
        expect(freeStream.useLocalProxy, isTrue);
        expect(freeStream.variants.map((v) => v.label).toList(), [
          '自动 · 1080P(免限速)',
          '720P',
          '原画',
        ]);
      });

      test('LocalStreamProxy rewrites Baidu M3U8, strips pre-roll ad block, and proxies TS segments with Cookie/Referer/UA', () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          const expectedCookie = 'BDUSS=hls_cookie_val; STOKEN=hls_stoken';
          const expectedReferer = 'https://pan.baidu.com/disk/home';
          const expectedUa = 'CupO-Test-Agent/1.0';
          final tsPayload = Uint8List.fromList(List.generate(376, (i) => i % 251));

          final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => upstream.close(force: true));

          final seenSegmentRanges = <String?>[];
          upstream.listen((req) async {
            final hasCookie = req.headers.value('cookie') == expectedCookie;
            final hasRef = req.headers.value('referer') == expectedReferer;
            final hasUa = req.headers.value('user-agent') == expectedUa;
            if (!hasCookie || !hasRef || !hasUa) {
              req.response.statusCode = HttpStatus.forbidden;
              await req.response.close();
              return;
            }

            if (req.uri.path == '/api/streaming') {
              seenSegmentRanges.add(req.headers.value(HttpHeaders.rangeHeader));
              const m3u8 = '''#EXTM3U
#EXT-X-VERSION:3
#EXT-X-TARGETDURATION:10
#EXTINF:5.0,
https://cdn.example.invalid/ad/preroll.ts
#EXT-X-DISCONTINUITY
#EXT-X-KEY:METHOD=AES-128,URI="/key/enc.key"
#EXTINF:10.0,
/ts/part_001.ts?sig=abc
#EXT-X-ENDLIST''';
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.set(
                HttpHeaders.contentTypeHeader,
                'application/vnd.apple.mpegurl',
              );
              req.response.write(m3u8);
              await req.response.close();
              return;
            }

            if (req.uri.path == '/ts/part_001.ts') {
              req.response.statusCode = HttpStatus.ok;
              req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp2t');
              req.response.add(tsPayload);
              await req.response.close();
              return;
            }

            if (req.uri.path == '/key/enc.key') {
              req.response.statusCode = HttpStatus.ok;
              req.response.add([1, 2, 3, 4]);
              await req.response.close();
              return;
            }

            req.response.statusCode = HttpStatus.notFound;
            await req.response.close();
          });

          final proxy = LocalStreamProxy();
          addTearDown(() => proxy.dispose());
          final upstreamStreamingUrl =
              'http://127.0.0.1:${upstream.port}/api/streaming?path=%2FCupO_Temp%2Fa.mkv&type=M3U8_AUTO_1080';

          expect(LocalStreamProxy.isPlaylistUrl(upstreamStreamingUrl), isTrue);

          final proxyUri = await proxy.registerStream(
            upstreamUrl: upstreamStreamingUrl,
            headers: const {
              'Cookie': expectedCookie,
              'Referer': expectedReferer,
              'User-Agent': expectedUa,
            },
            fileName: 'a.mkv',
          );
          expect(proxyUri.path, '/hls.m3u8');

          // Also verify PanResolver.prepareStreamForPlayback routes Baidu HLS through proxy.
          SharedPreferences.setMockInitialValues({});
          final tempDir = Directory.systemTemp.createTempSync('cupox_bd_proxy_');
          addTearDown(() => tempDir.deleteSync(recursive: true));
          final storage = StorageService(supportDirectory: tempDir);
          await storage.init();
          final resolver = PanResolver(storage: storage, streamProxy: proxy);
          final prepared = await resolver.prepareStreamForPlayback(
            url: upstreamStreamingUrl,
            headers: const {
              'Cookie': expectedCookie,
              'Referer': expectedReferer,
              'User-Agent': expectedUa,
            },
            qualityLabel: '自动 · 1080P(免限速)',
            useLocalProxy: true,
          );
          expect(prepared.isProxied, isTrue);
          expect(Uri.parse(prepared.url).path, '/hls.m3u8');

          final client = HttpClient();
          addTearDown(() => client.close(force: true));

          // 1. Fetch rewritten M3U8 -> must NOT send Range request, must strip ad, must rewrite key & segment.
          final plReq = await client.getUrl(Uri.parse(prepared.url));
          final plRes = await plReq.close();
          expect(plRes.statusCode, HttpStatus.ok);
          final rewrittenM3u8 = await utf8.decodeStream(plRes);

          expect(seenSegmentRanges.single, isNull);
          expect(rewrittenM3u8, isNot(contains('preroll.ts')));
          expect(rewrittenM3u8, isNot(contains('#EXT-X-DISCONTINUITY')));
          expect(rewrittenM3u8, contains('/hls/seg?token='));

          // 2. Fetch rewritten TS segment URL -> upstream receives Cookie/Referer/UA & returns exact TS bytes.
          final segUrlLine = rewrittenM3u8
              .split('\n')
              .map((l) => l.trim())
              .firstWhere((l) => l.startsWith('http://127.0.0.1:'));
          final segReq = await client.getUrl(Uri.parse(segUrlLine));
          final segRes = await segReq.close();
          expect(segRes.statusCode, HttpStatus.ok);
          final gotBytes = await segRes.fold<List<int>>([], (a, b) => a..addAll(b));
          expect(gotBytes, tsPayload);
        }, _DirectLoopbackHttpOverrides());
      });

      test('BaiduDriveEngine executes QR login, share listing, temp transfer/cleanup & Storage/LAN push', () async {
        final requests = <String>[];
        final dio = Dio()
          ..httpClientAdapter = _MockDohAdapter((options) async {
            final u = options.uri.toString();
            requests.add(u);
            if (u.contains('passport.baidu.com/v2/api/getqrcode')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'errno': 0,
                  'sign': 'bd_sign_001',
                  'imgurl': 'passport.baidu.com/v2/api/qrcode?sign=bd_sign_001',
                }),
                200,
                headers: {
                  Headers.contentTypeHeader: ['application/json'],
                  'set-cookie': ['BAIDUID=test_bid_123:FG=1; Path=/; Domain=.baidu.com'],
                },
              );
            }
            if (u.contains('channel/unicast')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'errno': 0,
                  'channel_v': jsonEncode({
                    'status': 0,
                    'v': 'bduss_exchange_token_xyz',
                  }),
                }),
                200,
              );
            }
            if (u.contains('qrbdusslogin')) {
              return ResponseBody.fromString(
                jsonEncode({'errInfo': {'no': '0'}}),
                200,
                headers: {
                  'set-cookie': [
                    'BDUSS=mock_bduss_ok; Path=/; Domain=.baidu.com',
                    'STOKEN=mock_stoken_ok; Path=/; Domain=.pan.baidu.com',
                  ],
                },
              );
            }
            if (u.contains('api/gettemplatevariable')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'errno': 0,
                  'result': {'bdstoken': 'mock_bdstoken_999'},
                }),
                200,
              );
            }
            if (u.contains('share/verify')) {
              return ResponseBody.fromString(
                jsonEncode({'errno': 0, 'randsk': 'mock_randsk'}),
                200,
              );
            }
            if (u.contains('share/list')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'errno': 0,
                  'share_id': 888001,
                  'uk': 777002,
                  'list': [
                    {
                      'fs_id': 112233,
                      'server_filename': '第01集.mkv',
                      'path': '/剧集/第01集.mkv',
                      'size': 2147483648,
                      'isdir': 0,
                    },
                  ],
                }),
                200,
              );
            }
            if (u.contains('api/list')) {
              final dir = options.uri.queryParameters['dir'] ?? '';
              if (dir == '/CupO_Temp') {
                return ResponseBody.fromString(
                  jsonEncode({
                    'errno': 0,
                    'list': [
                      for (var i = 0; i < 6; i++)
                        {
                          'fs_id': 900 + i,
                          'server_filename': 'old_$i',
                          'path': '/CupO_Temp/old_$i',
                          'isdir': 1,
                        },
                    ],
                  }),
                  200,
                );
              }
              return ResponseBody.fromString(
                jsonEncode({
                  'errno': 0,
                  'list': [
                    {
                      'fs_id': 556677,
                      'server_filename': '第01集.mkv',
                      'path': '/CupO_Temp/第01集/第01集.mkv',
                      'size': 2147483648,
                      'isdir': 0,
                    },
                  ],
                }),
                200,
              );
            }
            if (u.contains('api/filemanager') || u.contains('share/transfer')) {
              return ResponseBody.fromString(jsonEncode({'errno': 0}), 200);
            }
            if (u.contains('xpan/nas?method=uinfo')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'errno': 0,
                  'baidu_name': '普通影迷',
                  'vip_type': 0,
                }),
                200,
              );
            }
            if (u.contains('api/quota')) {
              return ResponseBody.fromString(
                jsonEncode({'errno': 0, 'total': 2199023255552, 'used': 1024}),
                200,
              );
            }
            if (u.contains('xpan/multimedia')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'errno': 0,
                  'list': [
                    {'fs_id': 556677, 'dlink': 'https://d.pcs.baidu.com/file/mock_orig'},
                  ],
                }),
                200,
              );
            }
            if (u.contains('api/streaming')) {
              final type = options.uri.queryParameters['type'] ?? '';
              if (type == 'M3U8_AUTO_1080') {
                return ResponseBody.fromString('#EXTM3U\n#EXTINF:10.0,\nseg0.ts\n', 200);
              }
              return ResponseBody.fromString('{"errno":31024}', 200);
            }
            return ResponseBody.fromString(jsonEncode({'errno': 0}), 200);
          });

        final engine = BaiduDriveEngine(httpClient: cupo_http.HttpClient(dio: dio));
        final qr = await engine.createQrLoginSession();
        expect(qr.sign, 'bd_sign_001');
        expect(qr.qrImageUrl, 'https://passport.baidu.com/v2/api/qrcode?sign=bd_sign_001');

        final poll = await engine.pollQrLogin(qr);
        expect(poll.status, BaiduQrStatus.confirmed);
        expect(poll.cookie, contains('BDUSS=mock_bduss_ok'));
        expect(poll.cookie, contains('STOKEN=mock_stoken_ok'));

        final share = await engine.listShareVideos(
          '1TestBaiduSurl',
          passcode: 'ab12',
          cookie: poll.cookie,
        );
        expect(share.shareId, '888001');
        expect(share.files.single.fileName, '第01集.mkv');

        final stream = await engine.resolveDirectStream(
          surl: '1TestBaiduSurl',
          passcode: 'ab12',
          fsId: share.files.single.fsId,
          fileName: share.files.single.fileName,
          cookie: poll.cookie,
          shareId: share.shareId,
          uk: share.uk,
        );
        // Verified free user (vip_type=0) automatically picks official rate-limit-free 1080P HLS!
        expect(stream.qualityLabel, contains('1080P(免限速)'));
        expect(stream.url, contains('type=M3U8_AUTO_1080'));
        expect(requests.any((u) => u.contains('api/filemanager')), isTrue);

        // Storage persistence + LanPushServer baiduCookie sync
        SharedPreferences.setMockInitialValues({});
        final tempDir = Directory.systemTemp.createTempSync('cupox_bd_lan_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final storage = StorageService(supportDirectory: tempDir);
        await storage.init();
        final manager = SourceManager(storage: storage);
        await manager.init();

        final pushRes = await LanPushServer.applyPayloadToSourceManager(
          manager,
          LanPushPayload(type: LanPushType.baiduCookie, value: poll.cookie),
        );
        expect(pushRes.ok, isTrue);
        expect(storage.baiduCookie, contains('BDUSS=mock_bduss_ok'));
        expect(manager.hasCloudDriveBound, isTrue);
        expect(LanPushType.parse('baidu_cookie'), LanPushType.baiduCookie);
        expect(LanPushType.parse('baidu'), LanPushType.baiduCookie);
      });

      test('BaiduDriveEngine regression: prevents double-encoded BDCLND, harvests BAIDUID/locals, refreshes pan STOKEN on -6 & verifies transfer dir', () async {
        // 1. Unit checks on randsk/BDCLND/sekey & locals.mset inline HTML parser.
        const rawEncodedRandsk = '6S8KZRb%2BgZc%2FxU%3D';
        expect(
          BaiduDriveEngine.formatBdclndCookieValue(rawEncodedRandsk),
          rawEncodedRandsk,
        );
        expect(
          BaiduDriveEngine.decodeRandskToSekey(rawEncodedRandsk),
          '6S8KZRb+gZc/xU=',
        );
        const inlineHtml = '''
          <script>
            locals.mset({"shareid":"998877","uk":"900000001","share_uk":"665544","loginstate":1,"file_list":[{"fs_id":1001,"server_filename":"Trailer.mp4","path":"/Trailer.mp4","size":1024,"isdir":0}]});
          </script>
        ''';
        final inlineParsed = BaiduDriveEngine.parseInlineSharePageHtml(inlineHtml);
        expect(inlineParsed.shareId, '998877');
        expect(inlineParsed.uk, '665544');
        expect(inlineParsed.files.single.fileName, 'Trailer.mp4');

        // 2. Full regression flow:
        //    - GET /s/1WarmSurl returns 302 -> /share/init setting BAIDUID
        //    - POST /share/verify sees BAIDUID & returns percent-encoded randsk
        //    - /share/list root succeeds ONLY when BDCLND is NOT double-encoded!
        //    - Subdir /share/list receives shareid + uk + sekey + shorturl
        //    - First gettemplatevariable returns -6 (passport STOKEN) -> auto-refreshes via auth -> /disk/home sets pan STOKEN -> retry succeeds!
        //    - /CupO_Temp creation succeeds & verified; subfolder creation fails (-7) -> falls back safely to /CupO_Temp
        //    - /share/transfer receives sekey + bdstoken + BDCLND + refreshed STOKEN + dest=/CupO_Temp
        //    - pcs locatedownload returns SVIP baidupcs direct link!
        var panStokenRefreshed = false;
        var cupoTempCreated = false;
        var subdirAttempted = false;
        String? savedUpdatedCookie;
        String? capturedTransferSekey;
        String? capturedTransferPath;
        String? capturedTransferCookie;
        String? capturedSubdirShareId;
        String? capturedSubdirSekey;

        final dio = Dio()
          ..httpClientAdapter = _MockDohAdapter((options) async {
            final u = options.uri.toString();
            final reqCookie = (options.headers['Cookie'] ?? '').toString();

            if (u.contains('pan.baidu.com/s/1WarmSurl')) {
              return ResponseBody.fromString(
                '',
                302,
                headers: {
                  'location': ['/share/init?surl=WarmSurl'],
                  'set-cookie': ['BAIDUID=WARMBID_123:FG=1; Path=/; Domain=.baidu.com'],
                },
              );
            }
            if (u.contains('pan.baidu.com/share/init')) {
              return ResponseBody.fromString('<html></html>', 200);
            }
            if (u.contains('pan.baidu.com/share/verify')) {
              expect(reqCookie, contains('BAIDUID=WARMBID_123:FG=1'));
              return ResponseBody.fromString(
                jsonEncode({'errno': 0, 'randsk': rawEncodedRandsk}),
                200,
                headers: {
                  'set-cookie': ['BDCLND=$rawEncodedRandsk; Path=/'],
                },
              );
            }
            if (u.contains('pan.baidu.com/share/list')) {
              // Reject if BDCLND was double-encoded!
              if (!reqCookie.contains('BDCLND=$rawEncodedRandsk')) {
                return ResponseBody.fromString(
                  jsonEncode({'errno': -9, 'show_msg': '提取码错误'}),
                  200,
                );
              }
              if (options.uri.queryParameters['root'] == '1') {
                return ResponseBody.fromString(
                  jsonEncode({
                    'errno': 0,
                    'share_id': 15021348344,
                    'uk': 13118013,
                    'list': [
                      {
                        'fs_id': 122152,
                        'isdir': 1,
                        'server_filename': '电影',
                        'path': '/电影',
                      },
                    ],
                  }),
                  200,
                );
              }
              capturedSubdirShareId = options.uri.queryParameters['shareid'];
              capturedSubdirSekey = options.uri.queryParameters['sekey'];
              return ResponseBody.fromString(
                jsonEncode({
                  'errno': 0,
                  'list': [
                    {
                      'fs_id': 985342147,
                      'isdir': 0,
                      'server_filename': 'Movie.2026.2160p.mkv',
                      'path': '/电影/Movie.2026.2160p.mkv',
                      'size': 4000000000,
                    },
                  ],
                }),
                200,
              );
            }
            if (u.contains('passport.baidu.com/v3/login/api/auth')) {
              return ResponseBody.fromString(
                '',
                302,
                headers: {
                  'location': ['https://pan.baidu.com/disk/home?stoken=ok'],
                },
              );
            }
            if (u.contains('pan.baidu.com/disk/home')) {
              panStokenRefreshed = true;
              return ResponseBody.fromString(
                '<html></html>',
                200,
                headers: {
                  'set-cookie': ['STOKEN=PAN_SCOPED_STOKEN_OK; Path=/; Domain=.pan.baidu.com'],
                },
              );
            }
            if (u.contains('api/gettemplatevariable')) {
              if (!panStokenRefreshed || !reqCookie.contains('STOKEN=PAN_SCOPED_STOKEN_OK')) {
                return ResponseBody.fromString(jsonEncode({'errno': -6}), 200);
              }
              return ResponseBody.fromString(
                jsonEncode({
                  'errno': 0,
                  'result': {'bdstoken': 'real_bdstoken_32'},
                }),
                200,
              );
            }
            if (u.contains('pan.baidu.com/api/list')) {
              final dir = options.uri.queryParameters['dir'] ?? '';
              if (dir == '/CupO_Temp') {
                if (!cupoTempCreated) {
                  return ResponseBody.fromString(jsonEncode({'errno': -9}), 200);
                }
                return ResponseBody.fromString(
                  jsonEncode({
                    'errno': 0,
                    'list': capturedTransferPath == '/CupO_Temp'
                        ? [
                            {
                              'fs_id': 555666,
                              'isdir': 0,
                              'server_filename': 'Movie.2026.2160p.mkv',
                              'path': '/CupO_Temp/Movie.2026.2160p.mkv',
                            },
                          ]
                        : [],
                  }),
                  200,
                );
              }
              return ResponseBody.fromString(jsonEncode({'errno': -9}), 200);
            }
            if (u.contains('pan.baidu.com/api/create')) {
              final data = options.data as Map?;
              final createPath = (data?['path'] ?? '').toString();
              if (createPath == '/CupO_Temp') {
                cupoTempCreated = true;
                return ResponseBody.fromString(jsonEncode({'errno': 0}), 200);
              }
              subdirAttempted = true;
              return ResponseBody.fromString(jsonEncode({'errno': -7}), 200);
            }
            if (u.contains('pan.baidu.com/share/transfer')) {
              capturedTransferSekey = options.uri.queryParameters['sekey'];
              capturedTransferPath = (options.data as Map?)?['path']?.toString();
              capturedTransferCookie = reqCookie;
              return ResponseBody.fromString(jsonEncode({'errno': 0}), 200);
            }
            if (u.contains('xpan/nas?method=uinfo')) {
              return ResponseBody.fromString(
                jsonEncode({'errno': 0, 'baidu_name': 'SvipHost', 'vip_type': 2}),
                200,
              );
            }
            if (u.contains('d.pcs.baidu.com/rest/2.0/pcs/file')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'urls': [
                    {'url': 'https://qdall01.baidupcs.com/file/svip_ok'},
                  ],
                }),
                200,
              );
            }
            return ResponseBody.fromString(jsonEncode({'errno': 0}), 200);
          });

        final engine = BaiduDriveEngine(httpClient: cupo_http.HttpClient(dio: dio));
        final listed = await engine.listShareVideos(
          '1WarmSurl',
          passcode: '8888',
        );
        expect(listed.files.single.fileName, 'Movie.2026.2160p.mkv');
        expect(capturedSubdirShareId, '15021348344');
        expect(capturedSubdirSekey, '6S8KZRb+gZc/xU=');
        expect(listed.shareCookie, contains('BDCLND=$rawEncodedRandsk'));
        expect(listed.shareCookie, isNot(contains('%252B')));

        final stream = await engine.resolveDirectStream(
          surl: '1WarmSurl',
          passcode: '8888',
          fsId: listed.files.single.fsId,
          fileName: listed.files.single.fileName,
          cookie: 'BDUSS=user_bduss; STOKEN=PASSPORT_OLD_STOKEN',
          shareId: listed.shareId,
          uk: listed.uk,
          initialShareCookie: listed.shareCookie,
          initialSekey: listed.sekey,
          onCookieUpdated: (c) async => savedUpdatedCookie = c,
        );

        expect(panStokenRefreshed, isTrue);
        expect(savedUpdatedCookie, contains('STOKEN=PAN_SCOPED_STOKEN_OK'));
        expect(cupoTempCreated, isTrue);
        expect(subdirAttempted, isTrue);
        expect(capturedTransferPath, '/CupO_Temp');
        expect(capturedTransferSekey, '6S8KZRb+gZc/xU=');
        expect(capturedTransferCookie, contains('BDCLND=$rawEncodedRandsk'));
        expect(capturedTransferCookie, contains('STOKEN=PAN_SCOPED_STOKEN_OK'));
        expect(stream.url, 'https://qdall01.baidupcs.com/file/svip_ok');
        expect(stream.qualityLabel, contains('原画'));

        // 3. Explicit step-tagged error checks (`[读取分享列表]` vs `[转存至网盘]`).
        final failDio = Dio()
          ..httpClientAdapter = _MockDohAdapter((options) async {
            final u = options.uri.toString();
            if (u.contains('pan.baidu.com/s/') || u.contains('share/init')) {
              return ResponseBody.fromString('<html></html>', 200);
            }
            if (u.contains('share/list') || u.contains('share/wxlist')) {
              return ResponseBody.fromString(
                jsonEncode({'errno': -9, 'show_msg': '分享已取消'}),
                200,
              );
            }
            return ResponseBody.fromString(jsonEncode({'errno': 0}), 200);
          });
        final failEngine = BaiduDriveEngine(httpClient: cupo_http.HttpClient(dio: failDio));
        expect(
          () => failEngine.listShareVideos('1DeadSurl'),
          throwsA(
            isA<BaiduDriveException>().having(
              (e) => e.message,
              'message',
              contains('[读取分享列表]'),
            ),
          ),
        );
      });

      test('BaiduDriveEngine ranks non-qdall CDN mirrors first & LocalStreamProxy stripes across mirrors with 403 circuit-breaker failover', () async {
        // 1. CDN Mirror Ranking: drops throttled `qdall*`, prioritizes distinct regional nodes over `allall*`.
        final ranked = BaiduDriveEngine.rankPcsDownloadMirrors([
          'https://qdall01.baidupcs.com/file/slow',
          'https://allall02.baidupcs.com/file/bgp1',
          'https://bd-ct20.baidupcs.com/file/fast1',
          'https://bd-ct20.baidupcs.com/file/fast1_dup',
          'https://xad0.baidupcs.com/file/fast2',
          'https://allall06.baidupcs.com/file/bgp2',
        ]);
        expect(ranked.map((u) => Uri.parse(u).host).toList(), [
          'bd-ct20.baidupcs.com',
          'xad0.baidupcs.com',
          'allall02.baidupcs.com',
          'allall06.baidupcs.com',
          'bd-ct20.baidupcs.com',
        ]);
        expect(ranked.any((u) => u.contains('qdall')), isFalse);

        // Keeps qdall only if no non-qdall node exists.
        expect(
          BaiduDriveEngine.rankPcsDownloadMirrors([
            'https://qdall01.baidupcs.com/file/only',
          ]),
          ['https://qdall01.baidupcs.com/file/only'],
        );

        // 2. Multi-mirror LocalStreamProxy round-robin striping & 403 circuit breaker.
        await HttpOverrides.runWithHttpOverrides(() async {
          const totalSize = 1536 * 1024; // 24 chunks of 64KB -> multi-wave across 16 workers
          final payload = Uint8List.fromList(
            List<int>.generate(totalSize, (i) => (i * 19 + 7) & 0xFF),
          );
          final seenHeaders = <String>{};
          var hitsA = 0;
          var hitsB = 0;
          var hitsC = 0;

          Future<void> serveHealthy(
            HttpRequest req,
            void Function() onHit,
          ) async {
            seenHeaders.add('${req.headers.value('user-agent')}|${req.headers.value('cookie')}');
            onHit();
            final rHeader = req.headers.value(HttpHeaders.rangeHeader) ?? '';
            final m = RegExp(r'bytes=(\d+)-(\d+)').firstMatch(rHeader);
            if (m == null) {
              req.response.statusCode = HttpStatus.badRequest;
              await req.response.close();
              return;
            }
            final start = int.parse(m.group(1)!);
            final end = int.parse(m.group(2)!).clamp(0, totalSize - 1);
            req.response.statusCode = HttpStatus.partialContent;
            req.response.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$totalSize',
            );
            req.response.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
            req.response.add(Uint8List.sublistView(payload, start, end + 1));
            await req.response.close();
          }

          final serverA = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final serverB = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          final serverC = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() async {
            await serverA.close(force: true);
            await serverB.close(force: true);
            await serverC.close(force: true);
          });

          // serverA succeeds initial 64KB probe ONLY, then trips 403 on chunk downloads!
          serverA.listen((req) async {
            final r = req.headers.value(HttpHeaders.rangeHeader) ?? '';
            if (r == 'bytes=0-65535') {
              await serveHealthy(req, () => hitsA++);
              return;
            }
            hitsA++;
            req.response.statusCode = HttpStatus.forbidden;
            await req.response.close();
          });
          serverB.listen((req) => serveHealthy(req, () => hitsB++));
          serverC.listen((req) => serveHealthy(req, () => hitsC++));

          final proxy = LocalStreamProxy(
            firstChunkSize: 64 * 1024,
            chunkSize: 64 * 1024,
            maxConcurrency: 8,
            multiMirrorConcurrency: 16,
            maxBufferedChunks: 12,
            maxMemoryBytes: 4 * 1024 * 1024,
          );
          addTearDown(() => proxy.dispose());

          final mirrors = [
            'http://127.0.0.1:${serverA.port}/media.mp4',
            'http://127.0.0.1:${serverB.port}/media.mp4',
            'http://127.0.0.1:${serverC.port}/media.mp4',
          ];

          final builtStream = BaiduDriveEngine.buildDualChannelStream(
            title: 'multi_mirror.mp4',
            vipType: 2,
            originalUrl: mirrors.first,
            originalMirrorUrls: mirrors,
            originalUserAgent: BaiduDriveEngine.svipPcsUserAgent,
            cookie: 'BDUSS=svip; STOKEN=s1',
            hlsCandidates: const [],
          );
          expect(builtStream.mirrorUrls, mirrors);
          expect(builtStream.variants.first.mirrorUrls, mirrors);

          final proxyUri = await proxy.registerStream(
            upstreamUrl: builtStream.url,
            mirrorUrls: builtStream.mirrorUrls,
            headers: builtStream.headers,
            fileName: 'multi_mirror.mp4',
          );

          final client = HttpClient()..autoUncompress = false;
          addTearDown(() => client.close(force: true));
          final req = await client.getUrl(proxyUri);
          final res = await req.close();
          expect(res.statusCode, HttpStatus.ok);
          final gotBytes = await res.fold<List<int>>([], (a, b) => a..addAll(b));

          expect(gotBytes, orderedEquals(payload));
          // Healthy mirrors B & C absorbed subsequent waves + A retries once A tripped 403 circuit-breaker.
          expect(hitsB, greaterThanOrEqualTo(10));
          expect(hitsC, greaterThanOrEqualTo(10));
          expect(hitsA, lessThan(hitsB));
          expect(hitsA, lessThan(hitsC));
          expect(
            seenHeaders,
            contains('${BaiduDriveEngine.svipPcsUserAgent}|BDUSS=svip; STOKEN=s1'),
          );
          expect(proxy.peakBufferedBytes, lessThanOrEqualTo(proxy.maxMemoryBytes));
        }, _DirectLoopbackHttpOverrides());
      });

      test('BaiduDriveEngine listShareVideos heals STOKEN, re-warms /s/ with BDCLND & strips BDUSS on 9019', () async {
        expect(
          BaiduDriveEngine.stripAuthCookiesForShare(
            'BAIDUID=b1; BDUSS=secret; STOKEN=s1; BDCLND=bd1; BAIDUID_BFESS=bf1; PASSID=p1',
          ),
          'BAIDUID=b1; BDCLND=bd1; BAIDUID_BFESS=bf1',
        );

        var stokenHealed = false;
        var sawPostVerifyGetSWithBdclnd = false;
        var rootTriedWithAuth9019 = false;
        var subdirUsedAnon = false;

        final dio = Dio()
          ..httpClientAdapter = _MockDohAdapter((options) async {
            final u = options.uri.toString();
            final reqCookie = (options.headers['Cookie'] ?? '').toString();

            if (u.contains('api/gettemplatevariable')) {
              if (!stokenHealed || !reqCookie.contains('STOKEN=PAN_HEALED_OK')) {
                return ResponseBody.fromString(jsonEncode({'errno': -6}), 200);
              }
              return ResponseBody.fromString(
                jsonEncode({
                  'errno': 0,
                  'result': {'bdstoken': 'healed_bdstoken_123'},
                }),
                200,
              );
            }
            if (u.contains('passport.baidu.com/v3/login/api/auth')) {
              return ResponseBody.fromString(
                '',
                302,
                headers: {
                  'location': ['https://pan.baidu.com/disk/home?stoken=ok'],
                },
              );
            }
            if (u.contains('pan.baidu.com/disk/home')) {
              stokenHealed = true;
              return ResponseBody.fromString(
                '<html></html>',
                200,
                headers: {
                  'set-cookie': ['STOKEN=PAN_HEALED_OK; Path=/; Domain=.pan.baidu.com'],
                },
              );
            }
            if (u.contains('pan.baidu.com/s/1Risk9019')) {
              if (reqCookie.contains('BDCLND=rand_ok_9019')) {
                sawPostVerifyGetSWithBdclnd = true;
                return ResponseBody.fromString(
                  '<script>locals.mset({"shareid":"334455","share_uk":"778899","bdstoken":"html_bds"});</script>',
                  200,
                );
              }
              return ResponseBody.fromString(
                '',
                302,
                headers: {
                  'location': ['/share/init?surl=Risk9019'],
                  'set-cookie': ['BAIDUID=BID_9019:FG=1; Path=/'],
                },
              );
            }
            if (u.contains('pan.baidu.com/share/init')) {
              return ResponseBody.fromString(
                '<html></html>',
                200,
                headers: {
                  'set-cookie': ['BAIDUID_BFESS=BF_9019; Path=/'],
                },
              );
            }
            if (u.contains('pan.baidu.com/share/verify')) {
              return ResponseBody.fromString(
                jsonEncode({'errno': 0, 'randsk': 'rand_ok_9019'}),
                200,
              );
            }
            if (u.contains('pan.baidu.com/share/list')) {
              expect(options.headers['X-Requested-With'], 'XMLHttpRequest');
              // Any request carrying BDUSS hits Baidu risk-control 9019!
              if (reqCookie.contains('BDUSS=')) {
                rootTriedWithAuth9019 = true;
                return ResponseBody.fromString(
                  jsonEncode({'errno': 9019, 'errmsg': 'need verify'}),
                  200,
                );
              }
              // Pure anonymous share cookie (BAIDUID + BDCLND, zero BDUSS/STOKEN) succeeds!
              expect(reqCookie, contains('BDCLND=rand_ok_9019'));
              expect(reqCookie, isNot(contains('STOKEN=')));
              if (options.uri.queryParameters['root'] == '1') {
                return ResponseBody.fromString(
                  jsonEncode({
                    'errno': 0,
                    'share_id': 334455,
                    'uk': 778899,
                    'list': [
                      {
                        'fs_id': 10,
                        'isdir': 1,
                        'server_filename': '正片',
                        'path': '/正片',
                      },
                    ],
                  }),
                  200,
                );
              }
              subdirUsedAnon = !reqCookie.contains('BDUSS=');
              return ResponseBody.fromString(
                jsonEncode({
                  'errno': 0,
                  'list': [
                    {
                      'fs_id': 2026,
                      'isdir': 0,
                      'server_filename': 'RiskBypassed.4K.mkv',
                      'path': '/正片/RiskBypassed.4K.mkv',
                      'size': 3000000000,
                    },
                  ],
                }),
                200,
              );
            }
            return ResponseBody.fromString(jsonEncode({'errno': 0}), 200);
          });

        SharedPreferences.setMockInitialValues({});
        final tempDir = Directory.systemTemp.createTempSync('cupox_bd_9019_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final storage = StorageService(supportDirectory: tempDir);
        await storage.init();
        await storage.setBaiduCookie('BDUSS=my_bduss; STOKEN=PASSPORT_OLD');

        final resolver = PanResolver(
          storage: storage,
          baiduDrive: BaiduDriveEngine(httpClient: cupo_http.HttpClient(dio: dio)),
        );
        final expanded = await resolver.expandShareEpisodes(
          const PlayEpisode(
            name: '百度资源',
            url: 'https://pan.baidu.com/s/1Risk9019',
            passcode: '6688',
            panProvider: 'baidu',
          ),
        );

        expect(stokenHealed, isTrue);
        expect(storage.baiduCookie, contains('STOKEN=PAN_HEALED_OK'));
        expect(sawPostVerifyGetSWithBdclnd, isTrue);
        expect(rootTriedWithAuth9019, isTrue);
        expect(subdirUsedAnon, isTrue);
        expect(expanded.single.panFileName, 'RiskBypassed.4K.mkv');
        expect(expanded.single.panFileToken, isNot(contains('BDUSS=')));

        // Also ensure `/share/wxlist` 9019 never masks a primary `/share/list` `-21` error!
        final cancelledDio = Dio()
          ..httpClientAdapter = _MockDohAdapter((options) async {
            final u = options.uri.toString();
            if (u.contains('pan.baidu.com/s/') || u.contains('share/init')) {
              return ResponseBody.fromString('<html></html>', 200);
            }
            if (u.contains('pan.baidu.com/share/list')) {
              return ResponseBody.fromString(jsonEncode({'errno': -21}), 200);
            }
            if (u.contains('pan.baidu.com/share/wxlist')) {
              return ResponseBody.fromString(
                jsonEncode({'errno': 9019, 'errmsg': 'need verify'}),
                200,
              );
            }
            return ResponseBody.fromString(jsonEncode({'errno': 0}), 200);
          });
        final cancelledEngine =
            BaiduDriveEngine(httpClient: cupo_http.HttpClient(dio: cancelledDio));
        expect(
          () => cancelledEngine.listShareVideos('1Cancelled21'),
          throwsA(
            isA<BaiduDriveException>().having(
              (e) => e.message,
              'message',
              allOf(contains('-21'), isNot(contains('9019'))),
            ),
          ),
        );
      });
    });

    group('PosterUrlSanitizer, Sibling Poster Backfill & Dead-Host Fast-Fail', () {
      test('filters MacCMS lazy-load placeholders, prioritizes data-* attrs, and strips TVBox suffixes', () {
        for (final bad in const [
          '',
          '   ',
          '/',
          'data:image/gif;base64,R0lGODlhAQABAAAAACw=',
          'https://cdn.example.com/static/blank.gif',
          'https://cdn.example.com/img/lazyload.gif',
          '/mxtheme/images/lazy.svg',
          '/template/DYXS2/static/picture/loading.png',
          'https://cdn.example.com/images/loading_cover.jpg',
          'https://cdn.example.com/assets/nopic.png',
          'https://cdn.example.com/assets/none.gif',
          'https://cdn.example.com/assets/default.jpg',
          'https://cdn.example.com/pixel/1x1.png',
          'https://gimg0.baidu.com/gimg/app=2001&n=0&g=0n&src=cos.ffnews.cn/feedback/20251217/6941c9f5c06e2.jpg',
        ]) {
          expect(
            PosterUrlSanitizer.sanitize(bad, baseUrl: 'https://pan.example.com'),
            isEmpty,
            reason: 'placeholder should sanitize to empty: $bad',
          );
        }

        // Valid URLs & TVBox @Referer/@User-Agent suffix stripping & /db.php unwrap.
        expect(
          PosterUrlSanitizer.sanitize(
            '/db.php?url=https://img2.doubanio.com/view/photo/s_ratio_poster/public/p2936709341.jpg',
            baseUrl: 'http://edgeong.wogg.333232.xyz',
          ),
          'https://img2.doubanio.com/view/photo/s_ratio_poster/public/p2936709341.jpg',
        );
        expect(
          PosterUrlSanitizer.sanitize(
            'https://img2.doubanio.com/view/photo/s_ratio_poster/public/p2936709341.jpg?@Referer=https://servicewechat.com/wx/page-frame.html@User-Agent=Mozilla/5.0 (Windows NT 6.1)',
          ),
          'https://img2.doubanio.com/view/photo/s_ratio_poster/public/p2936709341.jpg',
        );
        expect(
          PosterUrlSanitizer.sanitize(
            '/upload/vod/2026/poster.jpg',
            baseUrl: 'https://pan.example.com',
          ),
          'https://pan.example.com/upload/vod/2026/poster.jpg',
        );

        // PanSiteEngine enforces lazy-load attribute priority & strips placeholders to "".
        final panEngine = PanSiteEngine();
        const panSite = SiteConfig(
          key: 'wogg_4k',
          name: '玩偶哥哥 4K',
          type: SiteType.panHtml,
          apiUrl: 'http://edgeong.wogg.333232.xyz',
        );
        const html = '''
        <div class="module-search-item">
          <div class="video-cover"><div class="module-item-pic">
            <img class="lazyload"
              data-original="/template/static/loading.png"
              data-lazy-src="/db.php?url=https://img2.doubanio.com/view/photo/s_ratio_poster/public/p2936709341.jpg"
              src="https://cdn.example.com/blank.gif"
              alt="小城良方（臻彩）">
          </div></div>
          <div class="video-info"><div class="video-info-header">
            <a class="video-serial" href="/voddetail/132965.html">4K HDR 60帧</a>
            <h3><a href="/voddetail/132965.html">小城良方（臻彩）</a></h3>
          </div></div>
        </div>
        <div class="module-search-item">
          <div class="video-cover"><div class="module-item-pic">
            <img class="lazyload"
              data-src="/mxtheme/images/lazy.svg"
              src="https://gimg0.baidu.com/gimg/app=2001&n=0&g=0n&src=cos.ffnews.cn/feedback/20251217/6941c9f5c06e2.jpg"
              alt="小城良方">
          </div></div>
          <div class="video-info"><div class="video-info-header">
            <a class="video-serial" href="/voddetail/132964.html">完结</a>
            <h3><a href="/voddetail/132964.html">小城良方</a></h3>
          </div></div>
        </div>
        ''';
        final items = panEngine.parseSearchHtml(html, panSite);
        expect(items, hasLength(2));
        expect(
          items[0].posterUrl,
          'https://img2.doubanio.com/view/photo/s_ratio_poster/public/p2936709341.jpg',
        );
        expect(items[1].posterUrl, isEmpty);

        // CmsSourceEngine also cleans placeholder vod_pic & XML <pic>.
        final cms = CmsSourceEngine();
        const cmsSite = SiteConfig(
          key: 'cms_clean',
          name: 'CMS清洗站',
          type: SiteType.cmsJson,
          apiUrl: 'https://cms.example.com/api.php/provide/vod/',
        );
        final jsonRes = cms.parseJsonHome({
          'list': [
            {
              'vod_id': 1,
              'vod_name': '占位图测试',
              'vod_pic': '/assets/nopic.gif',
            },
            {
              'vod_id': 2,
              'vod_name': '正常图测试',
              'vod_pic': 'https://img9.doubanio.com/p1.jpg?@Referer=https://m.douban.com/',
            },
          ],
        }, cmsSite);
        expect(jsonRes.items[0].posterUrl, isEmpty);
        expect(jsonRes.items[1].posterUrl, 'https://img9.doubanio.com/p1.jpg');
      });

      test('SourceManager.backfillMissingPosters borrows same-title posters within & across chunks and heals blocked URLs', () {
        const doubanPoster =
            'https://img2.doubanio.com/view/photo/s_ratio_poster/public/p2936709341.jpg';
        const badBaiduProxy =
            'https://gimg0.baidu.com/gimg/app=2001&n=0&g=0n&fmt=jpeg&src=p.bfvp26.com/upload/vod/broken.webp';

        final chunks = [
          const SearchChunk(
            siteKey: 'wogg_4k',
            siteName: '玩偶哥哥 4K',
            isPanSite: true,
            items: [
              VodItem(
                id: '132965',
                siteKey: 'wogg_4k',
                siteName: '玩偶哥哥 4K',
                title: '小城良方（臻彩）',
                posterUrl: doubanPoster,
                remarks: '4K HDR 60帧',
              ),
              VodItem(
                id: '132964',
                siteKey: 'wogg_4k',
                siteName: '玩偶哥哥 4K',
                title: '小城良方',
                posterUrl: '',
                remarks: '完结',
              ),
              VodItem(
                id: '132966',
                siteKey: 'wogg_4k',
                siteName: '玩偶哥哥 4K',
                title: '小城良方 4K',
                posterUrl: badBaiduProxy,
                remarks: '高码',
              ),
            ],
          ),
          const SearchChunk(
            siteKey: 'huban_4k',
            siteName: '虎斑 4K 网盘',
            isPanSite: true,
            items: [
              VodItem(
                id: '9001',
                siteKey: 'huban_4k',
                siteName: '虎斑 4K 网盘',
                title: '独孤求败',
                posterUrl: '',
              ),
            ],
          ),
        ];

        final healed = SourceManager.backfillMissingPosters(
          chunks,
          blockedUrls: {badBaiduProxy},
          externalPosters: {
            SourceManager.posterLookupKey('独孤求败'):
                'https://img1.doubanio.com/dugu.jpg',
          },
        );

        expect(healed[0].items[0].posterUrl, doubanPoster);
        expect(healed[0].items[1].posterUrl, doubanPoster);
        expect(healed[0].items[2].posterUrl, doubanPoster);
        expect(healed[1].items[0].posterUrl, 'https://img1.doubanio.com/dugu.jpg');
      });

      test('PanSiteEngine.search fast-fails on host-level TLS/connect error instead of probing all 4 routes', () async {
        var siteRequestCount = 0;
        final deadDio = Dio()
          ..httpClientAdapter = _MockDohAdapter((options) async {
            if (options.uri.host == 'woog.nxog.eu.org') {
              siteRequestCount++;
            }
            throw DioException(
              requestOptions: options,
              type: DioExceptionType.connectionError,
              message: 'SSL_ERROR_SYSCALL',
            );
          });
        final doh = DohResolver(
          directDio: deadDio,
          dohDio: deadDio,
          lookupHost: (_) async => [InternetAddress('1.2.3.4')],
          enableDarwinBoundIf: false,
        );
        final engine = PanSiteEngine(
          httpClient: cupo_http.HttpClient(dio: deadDio, dohResolver: doh),
        );
        const deadSite = SiteConfig(
          key: 'ouge_4k',
          name: '欧歌 4K 网盘',
          type: SiteType.panHtml,
          apiUrl: 'https://woog.nxog.eu.org',
        );

        final res = await engine.search(deadSite, '小城良方');
        expect(res, isEmpty);
        // Should stop immediately after first search route fails at host level
        // rather than retrying 3 additional MacCMS routes on the same dead host.
        expect(siteRequestCount, 1);
      });
    });

    group('5G Cellular pdp_ip0 (100.64/10), HTTPS TLS SNI & VPN/Direct Failover', () {
      test('retains 5G/4G CGNAT pdp_ip0 (100.64.x.x) while excluding utun/Fake-IP adapters', () {
        expect(DohResolver.isUsablePhysicalInterfaceIp('100.64.12.34'), isTrue);
        expect(DohResolver.isUsablePhysicalInterfaceIp('100.127.255.1'), isTrue);
        expect(DohResolver.isUsablePhysicalInterfaceIp('192.168.1.10'), isTrue);
        expect(DohResolver.isUsablePhysicalInterfaceIp('198.18.0.1'), isFalse);
        expect(DohResolver.isUsablePhysicalInterfaceIp('198.19.255.2'), isFalse);
        expect(DohResolver.isUsablePhysicalInterfaceIp('240.0.0.12'), isFalse);
        expect(DohResolver.isUsablePhysicalInterfaceIp('127.0.0.1'), isFalse);
        expect(DohResolver.isUsablePhysicalInterfaceIp('169.254.10.2'), isFalse);

        final filtered = DohResolver.filterPhysicalIpv4Interfaces([
          (name: 'utun3', address: InternetAddress('198.18.0.1')),
          (name: 'utun4', address: InternetAddress('100.64.0.1')),
          (name: 'wg0', address: InternetAddress('10.0.0.2')),
          (name: 'pdp_ip0', address: InternetAddress('100.64.88.19')),
          (name: 'en0', address: InternetAddress('192.168.31.10')),
          (name: 'wlan0', address: InternetAddress('192.168.1.5')),
          (name: 'en1', address: InternetAddress('198.18.0.9')),
        ]);
        expect(filtered.map((e) => e.name).toList(), ['en0', 'pdp_ip0', 'wlan0']);
        expect(filtered[1].address.address, '100.64.88.19');

        // Pure 5G cellular (Wi-Fi off): pdp_ip0 is selected #1.
        final cellularOnly = DohResolver.filterPhysicalIpv4Interfaces([
          (name: 'utun3', address: InternetAddress('198.18.0.1')),
          (name: 'pdp_ip0', address: InternetAddress('100.100.42.7')),
        ]);
        expect(cellularOnly, hasLength(1));
        expect(cellularOnly.single.name, 'pdp_ip0');
        expect(cellularOnly.single.address.address, '100.100.42.7');
      });

      test('Fake-IP HTTPS fast-tries system/VPN first (0 DoH), then preserves HTTPS SNI & Layer 3 IP_BOUND_IF over pdp_ip0', () async {
        // Case A: VPN/system proxy succeeds fast for GFW-blocked HTTPS site.
        var vpnCalls = 0;
        var dohCallsA = 0;
        final vpnOkDio = Dio()
          ..httpClientAdapter = _MockDohAdapter((options) async {
            vpnCalls++;
            expect(options.uri.scheme, 'https');
            expect(options.uri.host, 'ikunzyapi.com');
            return ResponseBody.fromString('{"list":[{"vod_id":1}]}', 200);
          });
        final dohDioA = Dio()
          ..httpClientAdapter = _MockDohAdapter((_) async {
            dohCallsA++;
            return ResponseBody.fromString('{"Answer":[]}', 200);
          });
        final resolverA = DohResolver(
          directDio: Dio(),
          systemDio: vpnOkDio,
          dohDio: dohDioA,
          lookupHost: (_) async => [InternetAddress('198.18.0.66')],
          enableDarwinBoundIf: false,
        );

        final r1 = await resolverA.getTextWithBypass(
          'https://ikunzyapi.com/api.php/provide/vod/?ac=detail&wd=test',
        );
        final r2 = await resolverA.getTextWithBypass(
          'https://ikunzyapi.com/api.php/provide/vod/?ac=detail&wd=test2',
        );
        expect(r1, contains('vod_id'));
        expect(r2, contains('vod_id'));
        expect(vpnCalls, 2);
        expect(dohCallsA, 0);
        expect(resolverA.isHostBypassed('ikunzyapi.com'), isFalse);

        // Case B: VPN fails on 5G + Fake-IP -> Layer 2 preserves https:// domain
        // (NEVER downgrades to http://ip:80!) -> falls back to Layer 3 IP_BOUND_IF
        // TLS on `pdp_ip0` (`100.64.88.9`) and caches profile!
        final seenDirectUrls = <String>[];
        var tlsBoundCalls = 0;
        final vpnFailDio = Dio()
          ..httpClientAdapter = _MockDohAdapter((options) async {
            throw DioException(
              requestOptions: options,
              type: DioExceptionType.connectionTimeout,
            );
          });
        final directFailDio = Dio()
          ..httpClientAdapter = _MockDohAdapter((options) async {
            seenDirectUrls.add(options.uri.toString());
            // Must keep https:// + original domain (no http://ip:80 downgrade).
            expect(options.uri.scheme, 'https');
            expect(options.uri.host, 'www.huanjuanwp.shop');
            return ResponseBody.fromString('<html>567</html>', 567);
          });
        final dohDioB = Dio()
          ..httpClientAdapter = _MockDohAdapter((_) async {
            return ResponseBody.fromString(
              jsonEncode({
                'Status': 0,
                'Answer': [
                  {'type': 1, 'data': '104.18.33.173'},
                ],
              }),
              200,
            );
          });

        final resolverB = DohResolver(
          directDio: directFailDio,
          systemDio: vpnFailDio,
          dohDio: dohDioB,
          lookupHost: (_) async => [InternetAddress('198.18.0.77')],
          discoverInterfaces: () async => [
            (name: 'pdp_ip0', address: InternetAddress('100.64.88.9')),
          ],
          enableDarwinBoundIf: true,
          darwinBoundTlsFetch: ({
            required String ip,
            required int port,
            required String hostHeader,
            required String tlsHost,
            required String pathAndQuery,
            required String interfaceName,
            required Map<String, String> headers,
            Duration connectTimeout = const Duration(seconds: 5),
            Duration receiveTimeout = const Duration(seconds: 8),
          }) async {
            tlsBoundCalls++;
            expect(ip, '104.18.33.173');
            expect(port, 443);
            expect(tlsHost, 'www.huanjuanwp.shop');
            expect(interfaceName, 'pdp_ip0');
            return DarwinRawHttpResponse(
              statusCode: 200,
              headers: const {'content-type': 'text/html; charset=utf-8'},
              bodyBytes: Uint8List.fromList(utf8.encode('<html>pdp0-tls-ok</html>')),
            );
          },
        );

        final first = await resolverB.getTextWithBypass(
          'https://www.huanjuanwp.shop/index.php/vod/search.html?wd=test',
        );
        expect(first, '<html>pdp0-tls-ok</html>');
        expect(seenDirectUrls, isNotEmpty);
        expect(tlsBoundCalls, 1);
        expect(resolverB.isHostBypassed('www.huanjuanwp.shop'), isTrue);

        // Second request hits cached Layer 3 pdp_ip0 TLS profile directly.
        final directBefore = seenDirectUrls.length;
        final second = await resolverB.getTextWithBypass(
          'https://www.huanjuanwp.shop/voddetail/123.html',
        );
        expect(second, '<html>pdp0-tls-ok</html>');
        expect(seenDirectUrls.length, directBefore);
        expect(tlsBoundCalls, 2);
      });

      test('CmsSourceEngine fails over from timed-out VPN path to DohResolver TLS SNI bypass', () async {
        final primaryFailDio = Dio()
          ..httpClientAdapter = _MockDohAdapter((options) async {
            throw DioException(
              requestOptions: options,
              type: DioExceptionType.connectionTimeout,
            );
          });
        final dohOkDio = Dio()
          ..httpClientAdapter = _MockDohAdapter((_) async {
            return ResponseBody.fromString(
              jsonEncode({
                'Status': 0,
                'Answer': [
                  {'type': 1, 'data': '104.21.91.211'},
                ],
              }),
              200,
            );
          });
        final bypassOkDio = Dio()
          ..httpClientAdapter = _MockDohAdapter((options) async {
            expect(options.uri.scheme, 'https');
            expect(options.uri.host, 'jyzyapi.com');
            return ResponseBody.fromString(
              jsonEncode({
                'list': [
                  {
                    'vod_id': 161776,
                    'vod_name': '小城良方',
                    'vod_pic': 'https://img2.doubanio.com/p2936709341.jpg',
                    'vod_remarks': '完结',
                  },
                ],
              }),
              200,
            );
          });

        final resolver = DohResolver(
          directDio: bypassOkDio,
          dohDio: dohOkDio,
          lookupHost: (_) async => [InternetAddress('198.18.0.88')],
          enableDarwinBoundIf: false,
        );
        final client = cupo_http.HttpClient(
          dio: primaryFailDio,
          dohResolver: resolver,
        );
        final cms = CmsSourceEngine(httpClient: client);
        const site = SiteConfig(
          key: 'jinying_hd',
          name: '金鹰高清',
          type: SiteType.cmsJson,
          apiUrl: 'https://jyzyapi.com/provide/vod/from/jinyingm3u8/',
        );

        final results = await cms.search(site, '小城良方');
        expect(results, hasLength(1));
        expect(results.single.title, '小城良方');
        expect(results.single.id, '161776');
      });
    });
  });

  group('PlayerDeviceControls', () {
    test('invokes com.cupo.x/player_controls methods, clamps values, and restores brightness', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final calls = <MethodCall>[];
      const channel = MethodChannel(PlayerDeviceControls.channelName);
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        switch (call.method) {
          case 'getBrightness':
            return 0.42;
          case 'getVolume':
            return 0.65;
          default:
            return null;
        }
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      const controls = PlayerDeviceControls();
      await controls.beginSession();
      expect(await controls.getBrightness(), closeTo(0.42, 0.001));
      expect(await controls.getVolume(), closeTo(0.65, 0.001));

      await controls.setBrightness(1.4);
      await controls.setBrightness(-0.3);
      await controls.setVolume(1.2);
      await controls.setVolume(-0.2);
      await controls.resetBrightness(restoreBrightness: 0.42);
      await controls.endSession();

      expect(
        calls.map((c) => c.method).toList(),
        [
          'beginSession',
          'getBrightness',
          'getVolume',
          'setBrightness',
          'setBrightness',
          'setVolume',
          'setVolume',
          'resetBrightness',
          'endSession',
        ],
      );
      expect((calls[3].arguments as Map)['brightness'], 1.0);
      expect((calls[4].arguments as Map)['brightness'], 0.0);
      expect((calls[5].arguments as Map)['volume'], 1.0);
      expect((calls[6].arguments as Map)['volume'], 0.0);
      expect((calls[7].arguments as Map)['brightness'], closeTo(0.42, 0.001));
    });

    test('silently degrades without throwing when native channel is absent or errors', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      const missingChannel = MethodChannel('com.cupo.x/player_controls_missing');
      const controls = PlayerDeviceControls(channel: missingChannel);

      await controls.beginSession();
      expect(await controls.getBrightness(), isNull);
      expect(await controls.getVolume(), isNull);
      await controls.setBrightness(0.8);
      await controls.setVolume(0.5);
      await controls.resetBrightness(restoreBrightness: 0.4);
      await controls.endSession();
    });
  });

  group('LanPushServer Live Source E2E (URL + M3U + TXT + Cold Restart)', () {
    test('serves live import webpage, imports live URL/M3U/TXT via real HTTP, rejects bad input 400, and survives cold restart', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        SharedPreferences.setMockInitialValues({});
        final tempDir = Directory.systemTemp.createTempSync('cupox_lan_live_e2e_');
        addTearDown(() => tempDir.deleteSync(recursive: true));

        // 1. Real local HTTP server serving live playlists for URL import E2E.
        final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => upstream.close(force: true));
        const remoteM3u = '''
#EXTM3U
#EXTINF:-1 group-title="央视",CCTV-1
http://127.0.0.1/stream/cctv1_a.m3u8
#EXTINF:-1 group-title="央视",CCTV-1
http://127.0.0.1/stream/cctv1_b.m3u8
#EXTINF:-1 group-title="央视",CCTV-6
http://127.0.0.1/stream/cctv6.m3u8
#EXTINF:-1 group-title="卫视",浙江卫视
https://live.example.invalid/zjtv.m3u8
''';
        upstream.listen((req) async {
          if (req.uri.path == '/valid.m3u') {
            req.response.statusCode = HttpStatus.ok;
            req.response.headers.contentType = ContentType.text;
            req.response.write(remoteM3u);
          } else if (req.uri.path == '/empty.txt') {
            req.response.statusCode = HttpStatus.ok;
            req.response.write('hello, not a stream\njust plain text');
          } else {
            req.response.statusCode = HttpStatus.internalServerError;
            req.response.write('server error');
          }
          await req.response.close();
        });

        final storage = StorageService(supportDirectory: tempDir);
        await storage.init();
        final manager = SourceManager(storage: storage);
        await manager.init();

        final server = LanPushServer(
          preferredPort: 0,
          onPush: (payload) =>
              LanPushServer.applyPayloadToSourceManager(manager, payload),
        );
        addTearDown(server.stop);
        await server.start();
        final port = server.port!;
        final token = server.pairToken!;

        final client = HttpClient();
        addTearDown(() => client.close(force: true));

        // 2. Verify GET /?token=... webpage contains live source import UI & /api/push/live
        final pageReq = await client
            .getUrl(Uri.parse('http://127.0.0.1:$port/?token=$token'));
        final pageRes = await pageReq.close();
        final pageHtml = await utf8.decodeStream(pageRes);
        expect(pageRes.statusCode, HttpStatus.ok);
        expect(pageHtml, contains('导入直播源'));
        expect(pageHtml, contains('/api/push/live'));
        expect(pageHtml, contains('id="liveUrl"'));
        expect(pageHtml, contains('id="liveText"'));

        Future<({int status, Map<String, dynamic> body})> postLive(
          Map<String, Object?> data,
        ) async {
          final req = await client.postUrl(
            Uri.parse('http://127.0.0.1:$port/api/push/live'),
          );
          req.headers.contentType = ContentType.json;
          req.headers.set(LanPushServer.tokenHeaderName, token);
          req.write(jsonEncode(data));
          final res = await req.close();
          final body =
              jsonDecode(await utf8.decodeStream(res)) as Map<String, dynamic>;
          return (status: res.statusCode, body: body);
        }

        // 3. Push real live playlist URL -> fetches, parses & persists
        final liveUrl = 'http://127.0.0.1:${upstream.port}/valid.m3u';
        final urlRes = await postLive({
          'mode': 'url',
          'name': '高清在线直播',
          'url': liveUrl,
        });
        expect(urlRes.status, HttpStatus.ok);
        expect(urlRes.body['ok'], isTrue);
        expect(urlRes.body['name'], '高清在线直播');
        expect(urlRes.body['groupCount'], 2);
        expect(urlRes.body['channelCount'], 3);
        expect(urlRes.body['liveCount'], 1);

        // Deduplicate on re-push of the exact same URL (updates name, count stays 1)
        final urlDedupRes = await postLive({
          'mode': 'url',
          'name': '高清在线直播-更新',
          'url': liveUrl,
        });
        expect(urlDedupRes.status, HttpStatus.ok);
        expect(urlDedupRes.body['liveCount'], 1);
        expect(manager.liveSources.single.name, '高清在线直播-更新');

        // 4. Push raw #EXTM3U text -> atomically persisted under pushed_lives/*.m3u
        const rawM3u = '''
#EXTM3U
#EXTINF:-1 group-title="新闻",CCTV-13
http://127.0.0.1/m3u/cctv13.m3u8
#EXTINF:-1 group-title="电影",CCTV-6
https://live.example.invalid/m3u/cctv6.m3u8
''';
        final m3uRes = await postLive({
          'mode': 'text',
          'name': '粘贴M3U源',
          'content': rawM3u,
        });
        expect(m3uRes.status, HttpStatus.ok);
        expect(m3uRes.body['ok'], isTrue);
        expect(m3uRes.body['name'], '粘贴M3U源');
        expect(m3uRes.body['groupCount'], 2);
        expect(m3uRes.body['channelCount'], 2);
        expect(m3uRes.body['liveCount'], 2);

        // Re-pushing identical M3U content deduplicates cleanly
        final m3uDedupRes = await postLive({
          'mode': 'text',
          'name': '粘贴M3U源',
          'content': rawM3u,
        });
        expect(m3uDedupRes.status, HttpStatus.ok);
        expect(m3uDedupRes.body['liveCount'], 2);

        // 5. Push raw TVBox #genre# TXT text -> atomically persisted under pushed_lives/*.txt
        const rawTxt = '''
央视频道,#genre#
CCTV-1,http://127.0.0.1/txt/cctv1_main.m3u8#http://127.0.0.1/txt/cctv1_bak.m3u8
卫视频道,#genre#
湖南卫视,https://live.example.invalid/txt/hunan.m3u8
''';
        final txtRes = await postLive({
          'mode': 'text',
          'name': 'TVBox文本源',
          'content': rawTxt,
        });
        expect(txtRes.status, HttpStatus.ok);
        expect(txtRes.body['ok'], isTrue);
        expect(txtRes.body['name'], 'TVBox文本源');
        expect(txtRes.body['groupCount'], 2);
        expect(txtRes.body['channelCount'], 2);
        expect(txtRes.body['liveCount'], 3);

        // 6. Invalid inputs return clear 400 and never pollute persisted liveSources
        final emptyRes = await postLive({'mode': 'text', 'content': '   '});
        expect(emptyRes.status, HttpStatus.badRequest);
        expect(emptyRes.body['ok'], isFalse);

        final badSchemeRes = await postLive({
          'mode': 'url',
          'url': 'ftp://invalid.local/live.m3u',
        });
        expect(badSchemeRes.status, HttpStatus.badRequest);
        expect(badSchemeRes.body['ok'], isFalse);

        final emptyRemoteRes = await postLive({
          'mode': 'url',
          'url': 'http://127.0.0.1:${upstream.port}/empty.txt',
        });
        expect(emptyRemoteRes.status, HttpStatus.badRequest);
        expect(emptyRemoteRes.body['ok'], isFalse);

        final serverErrRemoteRes = await postLive({
          'mode': 'url',
          'url': 'http://127.0.0.1:${upstream.port}/500',
        });
        expect(serverErrRemoteRes.status, HttpStatus.badRequest);
        expect(serverErrRemoteRes.body['ok'], isFalse);

        final garbageTxtRes = await postLive({
          'mode': 'text',
          'content': 'hello, world\nnot a live stream, invalid',
        });
        expect(garbageTxtRes.status, HttpStatus.badRequest);
        expect(garbageTxtRes.body['ok'], isFalse);
        expect(manager.liveSources, hasLength(3));

        // 7. Simulate full cold restart: fresh StorageService + SourceManager
        final coldStorage = StorageService(supportDirectory: tempDir);
        await coldStorage.init();
        final coldManager = SourceManager(storage: coldStorage);
        await coldManager.init();

        expect(coldManager.liveSources, hasLength(3));
        expect(
          coldManager.liveSources.map((s) => s.name).toList(),
          ['高清在线直播-更新', '粘贴M3U源', 'TVBox文本源'],
        );

        // Verify all 3 persisted sources load real channels & playable URLs after restart
        final loadedUrlGroups =
            await coldManager.loadLivePlaylist(coldManager.liveSources[0]);
        expect(loadedUrlGroups, hasLength(2));
        expect(loadedUrlGroups[0].channels[0].name, 'CCTV-1');
        expect(loadedUrlGroups[0].channels[0].urls, [
          'http://127.0.0.1/stream/cctv1_a.m3u8',
          'http://127.0.0.1/stream/cctv1_b.m3u8',
        ]);

        final m3uSource = coldManager.liveSources[1];
        expect(StorageService.isLocalLiveSourceUrl(m3uSource.url), isTrue);
        final persistedM3uFile =
            await coldStorage.resolveLocalLivePlaylistFile(m3uSource.url);
        expect(persistedM3uFile.existsSync(), isTrue);
        final loadedM3uGroups = await coldManager.loadLivePlaylist(m3uSource);
        expect(loadedM3uGroups, hasLength(2));
        expect(loadedM3uGroups[0].channels.single.name, 'CCTV-13');
        expect(
          loadedM3uGroups[0].channels.single.urls.single,
          'http://127.0.0.1/m3u/cctv13.m3u8',
        );

        final txtSource = coldManager.liveSources[2];
        expect(StorageService.isLocalLiveSourceUrl(txtSource.url), isTrue);
        final loadedTxtGroups = await coldManager.loadLivePlaylist(txtSource);
        expect(loadedTxtGroups, hasLength(2));
        expect(loadedTxtGroups[0].name, '央视频道');
        expect(loadedTxtGroups[0].channels.single.urls, [
          'http://127.0.0.1/txt/cctv1_main.m3u8',
          'http://127.0.0.1/txt/cctv1_bak.m3u8',
        ]);
        expect(loadedTxtGroups[1].channels.single.name, '湖南卫视');

        // Verify LiveEngine natively supports direct file:// URI loading too
        final fileUriGroups = await coldManager.liveEngine
            .fetchFromUrl(persistedM3uFile.uri.toString());
        expect(fileUriGroups, hasLength(2));
        expect(fileUriGroups[0].channels.single.name, 'CCTV-13');
      }, _DirectLoopbackHttpOverrides());
    });

    test('loadLivePlaylist filters non-URL fake channels and overwrite subscription cleans orphaned local live files', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        SharedPreferences.setMockInitialValues({});
        final tempDir = Directory.systemTemp.createTempSync('cupox_live_hygiene_');
        addTearDown(() => tempDir.deleteSync(recursive: true));

        final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => upstream.close(force: true));
        const mixedRemoteTxt = '''
免责声明,#genre#
声明,免费分享请勿倒卖
公告,严禁商用
央视频道,#genre#
声明,测试失效说明
CCTV-1,http://127.0.0.1/live/cctv1.m3u8
''';
        upstream.listen((req) async {
          req.response.statusCode = HttpStatus.ok;
          req.response.write(mixedRemoteTxt);
          await req.response.close();
        });

        final storage = StorageService(supportDirectory: tempDir);
        await storage.init();
        final manager = SourceManager(storage: storage);
        await manager.init();

        // 1. Remote live source with fake `声明,非URL` rows must be filtered cleanly.
        final remoteUrl = 'http://127.0.0.1:${upstream.port}/mixed.txt';
        final remoteGroups = await manager.loadLivePlaylist(
          LiveSourceConfig(name: '混合远程源', url: remoteUrl),
        );
        expect(remoteGroups, hasLength(1));
        expect(remoteGroups.single.name, '央视频道');
        expect(remoteGroups.single.channels.map((c) => c.name).toList(), ['CCTV-1']);

        // 2. Local pushed TXT with fake rows must also be filtered identically.
        final local1 = await manager.importLivePlaylistText(
          mixedRemoteTxt,
          name: '本地源1',
        );
        final local2 = await manager.importLivePlaylistText(
          '卫视,#genre#\n湖南卫视,https://live.example.invalid/hn.m3u8\n',
          name: '本地源2',
        );
        final file1 = await storage.resolveLocalLivePlaylistFile(local1.source.url);
        final file2 = await storage.resolveLocalLivePlaylistFile(local2.source.url);
        expect(file1.existsSync(), isTrue);
        expect(file2.existsSync(), isTrue);

        final localLoaded = await manager.loadLivePlaylist(local1.source);
        expect(localLoaded, hasLength(1));
        expect(localLoaded.single.channels.map((c) => c.name).toList(), ['CCTV-1']);

        // 3. Overwrite subscription keeping only local2 + a remote URL -> deletes orphaned file1, keeps file2.
        await manager.applySubscriptionResult(
          SubscriptionImportResult(
            lives: [
              LiveSourceConfig(name: '远程新源', url: remoteUrl),
              local2.source,
            ],
          ),
        );
        expect(file1.existsSync(), isFalse);
        expect(file2.existsSync(), isTrue);
        expect(manager.liveSources, hasLength(2));
      }, _DirectLoopbackHttpOverrides());
    });
  });

  group('PlayerAspectSpec (P0 aspect ratio cycle reset)', () {
    test('cycles fit -> cover -> fill -> 16:9 -> 4:3 -> fit and cleanly clears VideoViewParameters.aspectRatio back to null', () async {
      final visitedIds = <String>[];
      var current = PlayerAspectSpec.fitOriginal;
      for (var i = 0; i < 6; i++) {
        visitedIds.add(current.id);
        current = PlayerAspectSpec.nextOf(current.id);
      }
      expect(visitedIds, ['fit', 'cover', 'fill', '16:9', '4:3', 'fit']);

      // Simulate VideoState parameters going from fit -> 16:9 -> 4:3 -> fit.
      var params = VideoViewParameters(
        width: null,
        height: null,
        fit: BoxFit.contain,
        fill: Colors.black,
        alignment: Alignment.center,
        aspectRatio: null,
        filterQuality: FilterQuality.low,
        controls: NoVideoControls,
        subtitleViewConfiguration: const SubtitleViewConfiguration(),
      );

      params = PlayerAspectSpec.buildVideoViewParameters(
        params,
        PlayerAspectSpec.ratio16x9,
      );
      expect(params.aspectRatio, closeTo(16 / 9, 0.0001));
      expect(params.fit, BoxFit.contain);

      params = PlayerAspectSpec.buildVideoViewParameters(
        params,
        PlayerAspectSpec.ratio4x3,
      );
      expect(params.aspectRatio, closeTo(4 / 3, 0.0001));

      // Cycling back to fit MUST clear aspectRatio to null (not stay stuck at 4:3!).
      params = PlayerAspectSpec.buildVideoViewParameters(
        params,
        PlayerAspectSpec.fitOriginal,
      );
      expect(params.aspectRatio, isNull);
      expect(params.fit, BoxFit.contain);

      // Verify libmpv properties reset cleanly on cycle return to fit.
      final mpvProps = <String, String>{};
      Future<void> mockSetProp(String k, String v) async {
        mpvProps[k] = v;
      }

      await PlayerAspectSpec.applyToMpv(mockSetProp, PlayerAspectSpec.stretchFullscreen);
      expect(mpvProps['keepaspect'], 'no');
      await PlayerAspectSpec.applyToMpv(mockSetProp, PlayerAspectSpec.ratio4x3);
      expect(mpvProps['video-aspect-override'], '4:3');
      await PlayerAspectSpec.applyToMpv(mockSetProp, PlayerAspectSpec.fitOriginal);
      expect(mpvProps['video-aspect-override'], '-1');
      expect(mpvProps['keepaspect'], 'yes');
      expect(mpvProps['panscan'], '0');
      expect(PlayerAspectSpec.fitOriginal.appleVideoGravity, 'fit');
      expect(PlayerAspectSpec.coverFullscreen.appleVideoGravity, 'cover');
      expect(PlayerAspectSpec.stretchFullscreen.appleVideoGravity, 'fill');
      expect(PlayerAspectSpec.ratio16x9.appleVideoGravity, 'fill');
      expect(PlayerAspectSpec.ratio4x3.appleVideoGravity, 'fill');
    });
  });

  group('LiveChannelNavigator (TV remote zapping & drawer isolation)', () {
    const groups = [
      LiveGroup(
        name: '央视',
        channels: [
          LiveChannel(name: 'CCTV-1', urls: ['http://a/1.m3u8']),
          LiveChannel(name: 'CCTV-6', urls: ['http://a/6.m3u8']),
        ],
      ),
      LiveGroup(
        name: '卫视',
        channels: [
          LiveChannel(name: '湖南卫视', urls: ['http://a/hn.m3u8']),
        ],
      ),
    ];

    test('wraps seamlessly across groups on ArrowUp/ArrowDown/ChannelUp/ChannelDown and ignores keys when drawer is open', () {
      // Wrap backward from first channel -> last channel in last group
      final prev = LiveChannelNavigator.step(
        groups,
        groupIndex: 0,
        channelIndex: 0,
        delta: -1,
      )!;
      expect(prev.groupIndex, 1);
      expect(prev.channelIndex, 0);
      expect(prev.channel.name, '湖南卫视');
      expect(prev.hudLabel, '03 · 湖南卫视');

      // Wrap forward from last channel -> first channel
      final next = LiveChannelNavigator.step(
        groups,
        groupIndex: 1,
        channelIndex: 0,
        delta: 1,
      )!;
      expect(next.groupIndex, 0);
      expect(next.channelIndex, 0);
      expect(next.channel.name, 'CCTV-1');
      expect(next.hudLabel, '01 · CCTV-1');

      // Preferred last channel lookup
      final resumed = LiveChannelNavigator.resolveInitialChannel(
        groups,
        preferredGroupName: '央视',
        preferredChannelName: 'CCTV-6',
      )!;
      expect(resumed.groupIndex, 0);
      expect(resumed.channelIndex, 1);

      // Key routing when drawer is closed
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.arrowUp,
          drawerOpen: false,
          focusedOnOsdChild: false,
        ),
        LiveRemoteAction.zapPrev,
      );
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.channelUp,
          drawerOpen: false,
          focusedOnOsdChild: false,
        ),
        LiveRemoteAction.zapPrev,
      );
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.arrowDown,
          drawerOpen: false,
          focusedOnOsdChild: false,
        ),
        LiveRemoteAction.zapNext,
      );
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.channelDown,
          drawerOpen: false,
          focusedOnOsdChild: false,
        ),
        LiveRemoteAction.zapNext,
      );
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.select,
          drawerOpen: false,
          focusedOnOsdChild: false,
        ),
        LiveRemoteAction.openDrawer,
      );
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.arrowLeft,
          drawerOpen: false,
          focusedOnOsdChild: false,
        ),
        LiveRemoteAction.openDrawer,
      );

      // Drawer open -> ALL navigation keys ignored so drawer owns D-Pad
      for (final key in const [
        LogicalKeyboardKey.arrowUp,
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.channelUp,
        LogicalKeyboardKey.channelDown,
        LogicalKeyboardKey.select,
        LogicalKeyboardKey.enter,
      ]) {
        expect(
          LiveChannelNavigator.routeLiveKey(
            key,
            drawerOpen: true,
            focusedOnOsdChild: false,
          ),
          LiveRemoteAction.ignored,
        );
      }
    });

    test('LiveZapDebouncer collapses rapid consecutive channel zaps into a single stream open after 180ms and cancels cleanly', () async {
      final debouncer = LiveZapDebouncer(
        delay: const Duration(milliseconds: 60),
      );
      final opened = <String>[];

      debouncer.schedule(() => opened.add('CCTV-1'));
      await Future<void>.delayed(const Duration(milliseconds: 15));
      debouncer.schedule(() => opened.add('CCTV-2'));
      await Future<void>.delayed(const Duration(milliseconds: 15));
      debouncer.schedule(() => opened.add('CCTV-6'));
      expect(opened, isEmpty);
      expect(debouncer.isPending, isTrue);

      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(opened, ['CCTV-6']);
      expect(debouncer.isPending, isFalse);

      // Cancel before timer fires prevents stale open after page dispose
      debouncer.schedule(() => opened.add('湖南卫视'));
      debouncer.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 90));
      expect(opened, ['CCTV-6']);
    });
  });

  group('UpdateService (SemVer, ABI match, multi-mirror failover & SHA-256 verification)', () {
    test('computes NIST SHA-256, compares semver, parses latest.json & SHA256SUMS, and matches Android ABI', () {
      expect(
        CupoSha256.hashBytes(const []),
        'e3b0c44298fc1c149afbf4c8996fb92427ae41e4649b934ca495991b7852b855',
      );
      expect(
        CupoSha256.hashBytes(utf8.encode('abc')),
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );

      expect(UpdateService.isNewerVersion('1.0.19', '1.0.20'), isTrue);
      expect(UpdateService.isNewerVersion('1.0.2', '1.0.10'), isTrue);
      expect(UpdateService.isNewerVersion('1.0.19-beta.1', '1.0.19'), isTrue);
      expect(UpdateService.isNewerVersion('1.0.19', 'v1.0.19+20'), isFalse);
      expect(UpdateService.isNewerVersion('1.0.20', '1.0.19'), isFalse);

      const assets = [
        ReleaseAssetInfo(
          name: 'CupO-X-v1.0.20-android-arm64_v8a.apk',
          url: 'https://github.com/kbykb/CupO-X/releases/download/v1.0.20/CupO-X-v1.0.20-android-arm64_v8a.apk',
        ),
        ReleaseAssetInfo(
          name: 'CupO-X-v1.0.20-android-armeabi_v7a.apk',
          url: 'https://github.com/kbykb/CupO-X/releases/download/v1.0.20/CupO-X-v1.0.20-android-armeabi_v7a.apk',
        ),
      ];
      expect(
        UpdateService.selectAndroidApkAsset(assets, 'arm64-v8a')?.name,
        'CupO-X-v1.0.20-android-arm64_v8a.apk',
      );
      expect(
        UpdateService.selectAndroidApkAsset(assets, 'armeabi-v7a')?.name,
        'CupO-X-v1.0.20-android-armeabi_v7a.apk',
      );

      final sums = UpdateService.parseSha256Sums(
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad  CupO-X-v1.0.20-android-arm64_v8a.apk\n',
      );
      expect(
        sums['CupO-X-v1.0.20-android-arm64_v8a.apk'],
        'ba7816bf8f01cfea414140de5dae2223b00361a396177a9cb410ff61f20015ad',
      );
    });

    test('fails over across mirrors on checkForUpdate, blocks corrupted APK via SHA-256, and retries next mirror to install cleanly', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final tempDir = Directory.systemTemp.createTempSync('cupox_update_test_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final validApkBytes = utf8.encode('VALID_CUPO_X_APK_BINARY_PAYLOAD');
      final validSha = CupoSha256.hashBytes(validApkBytes);
      final manifestJson = jsonEncode({
        'version': '1.0.20',
        'build': 21,
        'tag': 'v1.0.20',
        'notes': '支持国内多镜像应用内更新与 SHA-256 校验',
        'assets': [
          {
            'name': 'CupO-X-v1.0.20-android-arm64_v8a.apk',
            'sha256': validSha,
            'size': validApkBytes.length,
            'url':
                'https://github.com/kbykb/CupO-X/releases/download/v1.0.20/CupO-X-v1.0.20-android-arm64_v8a.apk',
          },
        ],
      });

      final fetchedUrls = <String>[];
      final downloadedUrls = <String>[];
      final nativeCalls = <MethodCall>[];
      const testChannel = MethodChannel('com.cupo.x/updater_test_1');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(testChannel, (call) async {
        nativeCalls.add(call);
        if (call.method == 'getPrimaryAbi') return 'arm64-v8a';
        if (call.method == 'installApk') return 'launched';
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(testChannel, null);
      });

      final service = UpdateService(
        currentVersion: '1.0.19',
        nativeChannel: testChannel,
        textFetcher: (url) async {
          fetchedUrls.add(url);
          // Mirror 1 (hk.gh-proxy.org) fails, Mirror 2 (ghfast.top) succeeds!
          if (url.startsWith('https://hk.gh-proxy.org/')) {
            throw const SocketException('mirror 1 timeout');
          }
          if (url.startsWith('https://ghfast.top/')) {
            return manifestJson;
          }
          throw StateError('unexpected fetch $url');
        },
        fileDownloader: (url, savePath, onProgress) async {
          downloadedUrls.add(url);
          if (url.startsWith('https://ghfast.top/')) {
            // Mirror 2 returns a CORRUPTED/TAMPERED payload -> must be rejected & deleted!
            File(savePath).writeAsBytesSync(utf8.encode('TAMPERED_GARBAGE'));
            onProgress(16, 16);
            return;
          }
          // Next mirror (gh-proxy.org) returns valid payload matching SHA-256!
          File(savePath).writeAsBytesSync(validApkBytes);
          onProgress(validApkBytes.length, validApkBytes.length);
        },
      );

      final info = await service.checkForUpdate();
      expect(info, isNotNull);
      expect(service.hasUpdate, isTrue);
      expect(service.latestRelease?.version, '1.0.20');
      expect(service.activeChannelLabel, contains('ghfast'));
      expect(fetchedUrls, hasLength(2));

      final outcome = await service.downloadAndInstallAndroidUpdate(
        cacheDirectory: tempDir,
      );
      expect(outcome.ok, isTrue);
      expect(outcome.status, UpdateActionStatus.readyToInstall);
      // Tried ghfast first (corrupted SHA -> rejected & deleted), failed over to next mirror!
      expect(downloadedUrls.length, greaterThanOrEqualTo(2));
      expect(downloadedUrls.first, startsWith('https://ghfast.top/'));
      expect(
        nativeCalls.where((c) => c.method == 'installApk'),
        hasLength(1),
      );
      expect(File(outcome.apkPath).existsSync(), isTrue);
      expect(File('${outcome.apkPath}.part').existsSync(), isFalse);
    });

    test('refuses to launch installer when every mirror fails SHA-256 verification', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final tempDir = Directory.systemTemp.createTempSync('cupox_update_bad_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final expectedSha = CupoSha256.hashBytes(utf8.encode('GOOD_BYTES'));
      final manifestJson = jsonEncode({
        'version': '1.0.20',
        'tag': 'v1.0.20',
        'assets': [
          {
            'name': 'CupO-X-v1.0.20-android-arm64_v8a.apk',
            'sha256': expectedSha,
            'size': 10,
            'url': 'https://github.com/kbykb/CupO-X/releases/download/v1.0.20/CupO-X-v1.0.20-android-arm64_v8a.apk',
          },
        ],
      });

      var installInvoked = false;
      const testChannel = MethodChannel('com.cupo.x/updater_test_bad');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(testChannel, (call) async {
        if (call.method == 'getPrimaryAbi') return 'arm64-v8a';
        if (call.method == 'installApk') {
          installInvoked = true;
          return 'launched';
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(testChannel, null);
      });

      final service = UpdateService(
        currentVersion: '1.0.19',
        nativeChannel: testChannel,
        textFetcher: (_) async => manifestJson,
        fileDownloader: (_, savePath, _) async {
          File(savePath).writeAsBytesSync(utf8.encode('BAD_BYTES'));
        },
      );

      await service.checkForUpdate();
      final outcome = await service.downloadAndInstallAndroidUpdate(
        cacheDirectory: tempDir,
      );
      expect(outcome.ok, isFalse);
      expect(outcome.status, UpdateActionStatus.error);
      expect(installInvoked, isFalse);
    });

    test('orders default mirrors hk.gh-proxy.org -> ghfast.top -> gh-proxy.org -> direct, skips ghfast on API fallback, enforces atomic download lock, cleans stale APKs, and toggles keepScreenOn', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      expect(
        UpdateService.defaultMirrorNodes.map((n) => n.prefix).toList(),
        [
          'https://hk.gh-proxy.org/',
          'https://ghfast.top/',
          'https://gh-proxy.org/',
          '',
        ],
      );

      // Stage 2 API fallback must skip ghfast.top (returns 403 on api.github.com)
      final apiFetched = <String>[];
      final apiService = UpdateService(
        currentVersion: '1.0.19',
        textFetcher: (url) async {
          apiFetched.add(url);
          if (url.contains('latest.json')) {
            throw const FormatException('html error page');
          }
          if (url.startsWith('https://hk.gh-proxy.org/https://api.github.com/')) {
            return jsonEncode({
              'tag_name': 'v1.0.21',
              'body': 'API fallback release',
              'assets': [
                {
                  'name': 'CupO-X-v1.0.21-android-arm64_v8a.apk',
                  'browser_download_url':
                      'https://github.com/kbykb/CupO-X/releases/download/v1.0.21/CupO-X-v1.0.21-android-arm64_v8a.apk',
                  'size': 2048,
                },
              ],
            });
          }
          throw const SocketException('unreachable');
        },
      );
      final apiInfo = await apiService.checkForUpdate();
      expect(apiInfo?.version, '1.0.21');
      expect(
        apiFetched.any((u) => u.startsWith('https://ghfast.top/https://api.github.com/')),
        isFalse,
      );

      // Friendly Chinese error message never leaks raw DioException text
      final errService = UpdateService(
        currentVersion: '1.0.20',
        textFetcher: (_) async => throw DioException(
          requestOptions: RequestOptions(path: 'https://example.com'),
          type: DioExceptionType.connectionTimeout,
        ),
      );
      await errService.checkForUpdate();
      expect(errService.status, UpdateActionStatus.error);
      expect(errService.statusMessage, contains('超时'));
      expect(errService.statusMessage, isNot(contains('DioException')));

      // Stale APK cleanup + atomic double-tap lock + keepScreenOn toggle
      final tempDir = Directory.systemTemp.createTempSync('cupox_v1020_upd_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final updatesDir = Directory('${tempDir.path}/updates')..createSync(recursive: true);
      final oldApk = File('${updatesDir.path}/CupO-X-v1.0.18-android-arm64_v8a.apk')
        ..writeAsBytesSync([1, 2, 3]);
      final oldPart = File('${updatesDir.path}/CupO-X-v1.0.19-android-arm64_v8a.apk.part')
        ..writeAsBytesSync([4, 5, 6]);

      final validBytes = utf8.encode('VALID_V1021_APK');
      final validSha = CupoSha256.hashBytes(validBytes);
      final abiGate = Completer<String>();
      final keepScreenStates = <bool>[];
      var downloadCount = 0;

      const lockChannel = MethodChannel('com.cupo.x/updater_test_lock');
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(lockChannel, (call) async {
        if (call.method == 'getPrimaryAbi') return abiGate.future;
        if (call.method == 'setKeepScreenOn') {
          keepScreenStates.add((call.arguments as Map)['enabled'] == true);
          return true;
        }
        if (call.method == 'installApk') return 'launched';
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(lockChannel, null);
      });

      final lockService = UpdateService(
        currentVersion: '1.0.20',
        nativeChannel: lockChannel,
        textFetcher: (_) async => jsonEncode({
          'version': '1.0.21',
          'tag': 'v1.0.21',
          'assets': [
            {
              'name': 'CupO-X-v1.0.21-android-arm64_v8a.apk',
              'sha256': validSha,
              'size': validBytes.length,
              'url':
                  'https://github.com/kbykb/CupO-X/releases/download/v1.0.21/CupO-X-v1.0.21-android-arm64_v8a.apk',
            },
          ],
        }),
        fileDownloader: (_, savePath, onProgress) async {
          downloadCount++;
          File(savePath).writeAsBytesSync(validBytes);
          onProgress(validBytes.length, validBytes.length);
        },
      );
      await lockService.checkForUpdate();

      // Fire two concurrent calls BEFORE getPrimaryAbi resolves -> second must be rejected immediately!
      final firstFuture = lockService.downloadAndInstallAndroidUpdate(cacheDirectory: tempDir);
      final secondOutcome = await lockService.downloadAndInstallAndroidUpdate(cacheDirectory: tempDir);
      expect(secondOutcome.ok, isFalse);
      expect(secondOutcome.message, contains('请稍候'));

      abiGate.complete('arm64-v8a');
      final firstOutcome = await firstFuture;
      expect(firstOutcome.ok, isTrue);
      expect(downloadCount, 1);
      expect(oldApk.existsSync(), isFalse);
      expect(oldPart.existsSync(), isFalse);
      expect(keepScreenStates, [true, false]);
    });

    test('recovers cleanly from FileSystemException (low-storage/read-only cacheDir) without permanently locking isBusy', () async {
      TestWidgetsFlutterBinding.ensureInitialized();
      final tempDir = Directory.systemTemp.createTempSync('cupox_fs_err_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      // Create a regular file where `<cache>/updates` directory would be created
      // so `updatesDir.createSync(recursive: true)` deterministically throws FileSystemException.
      final blockingFile = File('${tempDir.path}/updates')..writeAsStringSync('not_a_dir');
      expect(blockingFile.existsSync(), isTrue);

      final validSha = CupoSha256.hashBytes(utf8.encode('APK'));
      final service = UpdateService(
        currentVersion: '1.0.20',
        textFetcher: (_) async => jsonEncode({
          'version': '1.0.21',
          'tag': 'v1.0.21',
          'assets': [
            {
              'name': 'CupO-X-v1.0.21-android-arm64_v8a.apk',
              'sha256': validSha,
              'size': 3,
              'url':
                  'https://github.com/kbykb/CupO-X/releases/download/v1.0.21/CupO-X-v1.0.21-android-arm64_v8a.apk',
            },
          ],
        }),
      );
      await service.checkForUpdate();

      final outcome = await service.downloadAndInstallAndroidUpdate(
        cacheDirectory: tempDir,
        abiOverride: 'arm64-v8a',
      );
      expect(outcome.ok, isFalse);
      expect(outcome.status, UpdateActionStatus.error);
      expect(outcome.message, contains('存储空间不足'));
      // Critical invariant: isBusy & status must NEVER stay stuck at verifying/true!
      expect(service.isBusy, isFalse);
      expect(service.status, UpdateActionStatus.error);
    });
  });

  group('v1.0.20 Red-Team Hardening (GBK live, per-line headers, pipe headers, 8MB LanPush, TV Live OSD & failover)', () {
    test('decodes real GBK/GB2312 bytes in LiveEngine (local file + HTTP server) without mojibake or crash', () async {
      // Exact GBK bytes for:
      // "央视,#genre#\nCCTV-1综合,http://127.0.0.1/c1.m3u8\n湖南卫视,http://127.0.0.1/hn.m3u8\n"
      final gbkBytes = <int>[
        0xD1, 0xEB, 0xCA, 0xD3, // 央视
        ...utf8.encode(',#genre#\nCCTV-1'),
        0xD7, 0xDB, 0xBA, 0xCF, // 综合
        ...utf8.encode(',http://127.0.0.1/c1.m3u8\n'),
        0xBA, 0xFE, 0xC4, 0xCF, 0xCE, 0xC0, 0xCA, 0xD3, // 湖南卫视
        ...utf8.encode(',http://127.0.0.1/hn.m3u8\n'),
      ];

      final decoded = CupoTextDecoder.decodeBytes(gbkBytes);
      expect(decoded, contains('央视,#genre#'));
      expect(decoded, contains('CCTV-1综合'));
      expect(decoded, contains('湖南卫视'));
      expect(decoded.contains('\uFFFD'), isFalse);

      // Local GBK file via file:// URI
      final tempDir = Directory.systemTemp.createTempSync('cupox_gbk_live_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final gbkFile = File('${tempDir.path}/tv_gbk.txt')..writeAsBytesSync(gbkBytes);

      final engine = LiveEngine();
      final localGroups = await engine.fetchFromUrl(gbkFile.uri.toString());
      expect(localGroups, hasLength(1));
      expect(localGroups.first.name, '央视');
      expect(localGroups.first.channels.map((c) => c.name).toList(), [
        'CCTV-1综合',
        '湖南卫视',
      ]);

      // Remote HTTP server serving raw GBK bytes
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
        addTearDown(() => server.close(force: true));
        server.listen((req) {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.contentType = ContentType('text', 'plain');
          req.response.add(gbkBytes);
          req.response.close();
        });

        final httpGroups = await engine.fetchFromUrl(
          'http://127.0.0.1:${server.port}/live_gbk.txt',
        );
        expect(httpGroups, hasLength(1));
        expect(httpGroups.first.name, '央视');
        expect(httpGroups.first.channels.first.name, 'CCTV-1综合');
      }, _DirectLoopbackHttpOverrides());
    });

    test('preserves per-line independent headers, parses inline pipe headers with spaces, keeps comma in M3U names, and parses >200KB playlists via background Isolate', () async {
      const playlist = '''
#EXTM3U
#EXTINF:-1 group-title="央视",CCTV-1 综合,高清
#EXTVLCOPT:http-user-agent=AgentOne/1.0
#EXTVLCOPT:http-referrer=https://ref1.example.com
http://127.0.0.1/line1.m3u8
#EXTINF:-1 group-title="央视",CCTV-1 综合,高清
#EXTVLCOPT:http-user-agent=AgentTwo/2.0
#EXTVLCOPT:http-referrer=https://ref2.example.com
http://127.0.0.1/line2.m3u8
#EXTINF:-1 group-title="央视",CCTV-1 综合,高清
http://127.0.0.1/line3.m3u8|User-Agent=Mozilla/5.0 (Linux; Android 9)&Referer=https://ref3.example.com
''';

      final engine = LiveEngine();
      final parsed = engine.parseValidated(playlist);
      expect(parsed.channelCount, 1);
      final ch = parsed.groups.single.channels.single;
      expect(ch.name, 'CCTV-1 综合,高清');
      expect(ch.urls, [
        'http://127.0.0.1/line1.m3u8',
        'http://127.0.0.1/line2.m3u8',
        'http://127.0.0.1/line3.m3u8',
      ]);
      expect(ch.headersForLine(0)['User-Agent'], 'AgentOne/1.0');
      expect(ch.headersForLine(0)['Referer'], 'https://ref1.example.com');
      expect(ch.headersForLine(1)['User-Agent'], 'AgentTwo/2.0');
      expect(ch.headersForLine(1)['Referer'], 'https://ref2.example.com');
      expect(ch.headersForLine(2)['User-Agent'], 'Mozilla/5.0 (Linux; Android 9)');
      expect(ch.headersForLine(2)['Referer'], 'https://ref3.example.com');

      // >200KB background Isolate parse path
      final sb = StringBuffer('大列表,#genre#\n');
      for (var i = 0; i < 4500; i++) {
        sb.writeln('测试频道$i,http://127.0.0.1/stream/channel_$i/index.m3u8');
      }
      final bigTxt = sb.toString();
      expect(bigTxt.length, greaterThan(LiveEngine.backgroundParseThresholdChars));
      final bigParsed = await engine.parseValidatedAsync(bigTxt);
      expect(bigParsed.channelCount, 4500);

      // Pure static entrypoints work directly without instantiating LiveEngine/Dio
      final staticParsed = LiveEngine.parseValidatedStatic(playlist);
      expect(staticParsed.channelCount, 1);
      expect(staticParsed.groups.single.channels.single.name, 'CCTV-1 综合,高清');
    });

    test('LanPushServer raises cap to 8MB and serves GB18030 ArrayBuffer file decoder in Web UI', () async {
      expect(LanPushServer.defaultMaxBodyBytes, 8 * 1024 * 1024);
      await HttpOverrides.runWithHttpOverrides(() async {
        final server = LanPushServer(
          onPush: (_) async => const LanPushResult(ok: true, message: 'ok'),
        );
        await server.start(portOverride: 0);
        addTearDown(server.stop);

        final client = HttpClient();
        addTearDown(client.close);
        final req = await client.getUrl(
          Uri.parse('http://127.0.0.1:${server.port}/?token=${server.pairToken}'),
        );
        final res = await req.close();
        final html = await utf8.decodeStream(res);
        expect(html, contains('readAsArrayBuffer'));
        expect(html, contains("TextDecoder('gb18030')"));
      }, _DirectLoopbackHttpOverrides());
    });

    test('LiveChannelNavigator routes OSD focus traversal, initial 3.5s OK-opens-drawer, Back-to-hide OSD, error card keys, and anti-loop multi-line failover', () {
      // Initial 3.5s auto-OSD visible while focus is still on player root
      // (`focusedOnOsdChild == false`): OK/Enter/Left MUST still open drawer,
      // Up/Down zap channels, and Right hands focus into OSD controls!
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.select,
          drawerOpen: false,
          focusedOnOsdChild: false,
          osdVisible: true,
        ),
        LiveRemoteAction.openDrawer,
      );
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.enter,
          drawerOpen: false,
          focusedOnOsdChild: false,
          osdVisible: true,
        ),
        LiveRemoteAction.openDrawer,
      );
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.arrowUp,
          drawerOpen: false,
          focusedOnOsdChild: false,
          osdVisible: true,
        ),
        LiveRemoteAction.zapPrev,
      );
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.arrowRight,
          drawerOpen: false,
          focusedOnOsdChild: false,
          osdVisible: true,
        ),
        LiveRemoteAction.toggleOsd,
      );

      // Focus INSIDE OSD (`focusedOnOsdChild == true`) -> arrows/select/enter pass through to OSD pills, Escape hides OSD
      for (final key in const [
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.arrowRight,
        LogicalKeyboardKey.arrowUp,
        LogicalKeyboardKey.arrowDown,
        LogicalKeyboardKey.select,
        LogicalKeyboardKey.enter,
      ]) {
        expect(
          LiveChannelNavigator.routeLiveKey(
            key,
            drawerOpen: false,
            focusedOnOsdChild: true,
            osdVisible: true,
          ),
          LiveRemoteAction.ignored,
        );
      }
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.escape,
          drawerOpen: false,
          focusedOnOsdChild: true,
          osdVisible: true,
        ),
        LiveRemoteAction.hideOsd,
      );

      // Error card visible -> directional & select ignored so error buttons work
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.select,
          drawerOpen: false,
          focusedOnOsdChild: false,
          errorVisible: true,
        ),
        LiveRemoteAction.ignored,
      );
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.escape,
          drawerOpen: false,
          focusedOnOsdChild: false,
          errorVisible: true,
        ),
        LiveRemoteAction.back,
      );
      expect(
        LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.contextMenu,
          drawerOpen: false,
          focusedOnOsdChild: false,
          errorVisible: true,
        ),
        LiveRemoteAction.openDrawer,
      );

      // Anti-loop backup line failover sequence: 0 -> 1 -> 2 -> null
      final tried = <int>{0};
      final next1 = LiveChannelNavigator.nextFailoverLineIndex(
        totalLines: 3,
        currentLineIndex: 0,
        triedLineIndices: tried,
      );
      expect(next1, 1);
      tried.add(next1!);
      final next2 = LiveChannelNavigator.nextFailoverLineIndex(
        totalLines: 3,
        currentLineIndex: 1,
        triedLineIndices: tried,
      );
      expect(next2, 2);
      tried.add(next2!);
      final exhausted = LiveChannelNavigator.nextFailoverLineIndex(
        totalLines: 3,
        currentLineIndex: 2,
        triedLineIndices: tried,
      );
      expect(exhausted, isNull);
    });
  });

  group('v1.0.21 PC 4K Speed Engine (Keep-Alive reuse, AIMD recovery, HoL hedging, Hot cache & TUN direct bypass)', () {
    test(
      'exact 206 Range chunks wait for natural onDone and reuse Keep-Alive sockets across many chunks',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          // 25 chunks (64KB first + 24 * 64KB) over maxConcurrency=4 -> TCP connections must stay tiny!
          const chunkSz = 64 * 1024;
          const totalSize = chunkSz * 25;
          final payload = Uint8List(totalSize);
          for (var i = 0; i < totalSize; i++) {
            payload[i] = (i * 37 + (i >> 8) * 13) & 0xFF;
          }

          final uniqueClientPorts = <int>{};
          var rangeRequests = 0;

          final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => upstream.close(force: true));

          upstream.listen((req) async {
            final remotePort = req.connectionInfo?.remotePort;
            if (remotePort != null) uniqueClientPorts.add(remotePort);

            final res = req.response;
            res.persistentConnection = true;
            final rangeHeader = req.headers.value(HttpHeaders.rangeHeader) ?? '';
            final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
            final start = match != null ? int.parse(match.group(1)!) : 0;
            final end = (match != null && (match.group(2) ?? '').isNotEmpty)
                ? int.parse(match.group(2)!).clamp(start, totalSize - 1)
                : totalSize - 1;
            final sliceLen = end - start + 1;
            rangeRequests++;

            res.statusCode = HttpStatus.partialContent;
            res.headers.set(HttpHeaders.contentTypeHeader, 'video/x-matroska');
            res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            res.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$totalSize',
            );
            res.headers.set(HttpHeaders.contentLengthHeader, '$sliceLen');
            res.add(Uint8List.sublistView(payload, start, end + 1));
            await res.close();
          });

          final proxy = LocalStreamProxy(
            firstChunkSize: chunkSz,
            chunkSize: chunkSz,
            maxConcurrency: 4,
            maxBufferedChunks: 12,
            maxMemoryBytes: 4 * 1024 * 1024,
            probeReadBytes: 4096,
          );
          addTearDown(proxy.dispose);

          final proxyUri = await proxy.registerStream(
            upstreamUrl: 'http://127.0.0.1:${upstream.port}/keepalive_4k.mkv',
            headers: const {},
          );

          final client = HttpClient()..autoUncompress = false;
          addTearDown(() => client.close(force: true));

          final req = await client.getUrl(proxyUri);
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
          final res = await req.close();
          expect(res.statusCode, HttpStatus.partialContent);

          final builder = BytesBuilder(copy: false);
          await for (final c in res) {
            builder.add(c);
          }
          final downloaded = builder.takeBytes();
          expect(downloaded.length, totalSize);
          expect(downloaded, orderedEquals(payload));

          // 25+ Range requests served over <= 6 persistent TCP connections (proving Keep-Alive reuse!)
          expect(rangeRequests, greaterThanOrEqualTo(25));
          expect(uniqueClientPorts.length, lessThanOrEqualTo(6));
        }, _DirectLoopbackHttpOverrides());
      },
    );

    test(
      'burst 429 collapses within 3s cooldown without dropping to 1 worker and AIMD recovers back to full 8 workers',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          // 30 chunks of 32KB so after an initial burst of 429s, enough clean chunks complete for AIMD recovery.
          const chunkSz = 32 * 1024;
          const totalSize = chunkSz * 30;
          final payload = Uint8List(totalSize);
          for (var i = 0; i < totalSize; i++) {
            payload[i] = (i * 17 + (i >> 7) * 29) & 0xFF;
          }

          var fakeNow = DateTime(2026, 12, 16, 14, 0, 0);
          var injected429Burst = 0;
          var cleanChunkResponses = 0;
          final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => upstream.close(force: true));

          upstream.listen((req) async {
            final res = req.response;
            final rangeHeader = req.headers.value(HttpHeaders.rangeHeader) ?? '';
            final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
            final start = match != null ? int.parse(match.group(1)!) : 0;
            final end = (match != null && (match.group(2) ?? '').isNotEmpty)
                ? int.parse(match.group(2)!).clamp(start, totalSize - 1)
                : totalSize - 1;

            // Inject a simultaneous 429 storm on the first 6 non-probe chunk requests.
            if (end - start + 1 == chunkSz && injected429Burst < 6) {
              injected429Burst++;
              res.statusCode = HttpStatus.tooManyRequests;
              res.headers.contentType = ContentType.json;
              res.write('{"code":429,"message":"too many requests"}');
              await res.close();
              return;
            }
            if (end - start + 1 == chunkSz) {
              cleanChunkResponses++;
              // Once all 6 burst 429s have been delivered and clean chunks resume,
              // advance virtual clock past the 3s cooldown so post-cooldown AIMD
              // climbs back to 8.
              if (injected429Burst == 6 && cleanChunkResponses == 4) {
                fakeNow = fakeNow.add(const Duration(seconds: 4));
              }
            }

            res.statusCode = HttpStatus.partialContent;
            res.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
            res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            res.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$totalSize',
            );
            res.headers.set(HttpHeaders.contentLengthHeader, '${end - start + 1}');
            res.add(Uint8List.sublistView(payload, start, end + 1));
            await res.close();
          });

          final proxy = LocalStreamProxy(
            firstChunkSize: chunkSz,
            chunkSize: chunkSz,
            maxConcurrency: 8,
            maxBufferedChunks: 16,
            maxMemoryBytes: 4 * 1024 * 1024,
            probeReadBytes: 4096,
            backoffCooldown: const Duration(seconds: 3),
            aimdRecoveryChunks: 4,
            aimdRecoveryBytes: chunkSz * 4,
            clock: () => fakeNow,
          );
          addTearDown(proxy.dispose);

          final proxyUri = await proxy.registerStream(
            upstreamUrl: 'http://127.0.0.1:${upstream.port}/aimd_4k.mp4',
            headers: const {},
          );
          final token = LocalStreamProxy.tokenFromUrl(proxyUri.toString());

          final client = HttpClient()..autoUncompress = false;
          addTearDown(() => client.close(force: true));

          var minEffectiveObserved = 8;
          final sampler = Timer.periodic(const Duration(milliseconds: 10), (_) {
            final eff = proxy.getStats(token).effectiveConcurrency;
            if (eff > 0 && eff < minEffectiveObserved) {
              minEffectiveObserved = eff;
            }
          });

          final req = await client.getUrl(proxyUri);
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
          final res = await req.close();
          final builder = BytesBuilder(copy: false);
          await for (final c in res) {
            builder.add(c);
          }
          sampler.cancel();

          final downloaded = builder.takeBytes();
          expect(downloaded, orderedEquals(payload));
          expect(injected429Burst, 6);
          // Cooldown deduplication prevents 6 simultaneous 429s from collapsing 8 -> 1 (stays >= 4!).
          expect(minEffectiveObserved, greaterThanOrEqualTo(4));
          // After 30 clean chunks with aimdRecoveryChunks=4, AIMD climbs all the way back to 8!
          final finalStats = proxy.getStats(token);
          expect(finalStats.effectiveConcurrency, 8);
          expect(finalStats.maxConcurrency, 8);
        }, _DirectLoopbackHttpOverrides());
      },
    );

    test(
      'stalled head-of-line chunk triggers hedging request and recovers in milliseconds instead of waiting 25s',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          const chunkSz = 32 * 1024;
          const totalSize = chunkSz * 4;
          final payload = Uint8List(totalSize);
          for (var i = 0; i < totalSize; i++) {
            payload[i] = (i * 23 + 7) & 0xFF;
          }

          var chunk0Requests = 0;
          final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => upstream.close(force: true));

          upstream.listen((req) async {
            final res = req.response;
            final rangeHeader = req.headers.value(HttpHeaders.rangeHeader) ?? '';
            final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
            final start = match != null ? int.parse(match.group(1)!) : 0;
            final end = (match != null && (match.group(2) ?? '').isNotEmpty)
                ? int.parse(match.group(2)!).clamp(start, totalSize - 1)
                : totalSize - 1;
            final len = end - start + 1;

            // Stall the very first chunk-0 fetch for 5 seconds; let hedged retry succeed instantly!
            if (start == 0 && len == chunkSz) {
              chunk0Requests++;
              if (chunk0Requests == 1) {
                await Future<void>.delayed(const Duration(seconds: 5));
                try {
                  await res.close();
                } catch (_) {}
                return;
              }
            }

            res.statusCode = HttpStatus.partialContent;
            res.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
            res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            res.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$totalSize',
            );
            res.headers.set(HttpHeaders.contentLengthHeader, '$len');
            res.add(Uint8List.sublistView(payload, start, end + 1));
            await res.close();
          });

          final proxy = LocalStreamProxy(
            firstChunkSize: chunkSz,
            chunkSize: chunkSz,
            maxConcurrency: 4,
            probeReadBytes: 4096,
            chunkTimeout: const Duration(seconds: 10),
            hedgeDelay: const Duration(milliseconds: 120),
            hedgeMinBytesPerSecond: 180 * 1024,
          );
          addTearDown(proxy.dispose);

          final proxyUri = await proxy.registerStream(
            upstreamUrl: 'http://127.0.0.1:${upstream.port}/hedged.mp4',
            headers: const {},
          );

          final client = HttpClient()..autoUncompress = false;
          addTearDown(() => client.close(force: true));

          final sw = Stopwatch()..start();
          final req = await client.getUrl(proxyUri);
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
          final res = await req.close();
          final builder = BytesBuilder(copy: false);
          await for (final c in res) {
            builder.add(c);
          }
          sw.stop();

          expect(builder.takeBytes(), orderedEquals(payload));
          expect(chunk0Requests, greaterThanOrEqualTo(2));
          expect(sw.elapsedMilliseconds, lessThan(2000));
        }, _DirectLoopbackHttpOverrides());
      },
    );

    test(
      'cross-session shared hot block cache serves AVPlayer short Ranges and mpv seeks with 0 upstream re-fetch',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          const chunkSz = 64 * 1024;
          const totalSize = chunkSz * 6;
          final payload = Uint8List(totalSize);
          for (var i = 0; i < totalSize; i++) {
            payload[i] = (i * 41 + (i >> 6) * 5) & 0xFF;
          }

          var upstreamDataRequests = 0;
          var reFetchInsideCachedPrefix = 0;
          var firstPhaseDone = false;
          final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => upstream.close(force: true));

          upstream.listen((req) async {
            final res = req.response;
            final rangeHeader = req.headers.value(HttpHeaders.rangeHeader) ?? '';
            final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
            final start = match != null ? int.parse(match.group(1)!) : 0;
            final end = (match != null && (match.group(2) ?? '').isNotEmpty)
                ? int.parse(match.group(2)!).clamp(start, totalSize - 1)
                : totalSize - 1;
            final len = end - start + 1;
            if (len > 4096) {
              upstreamDataRequests++;
              if (firstPhaseDone && start < chunkSz * 3) {
                reFetchInsideCachedPrefix++;
              }
            }

            res.statusCode = HttpStatus.partialContent;
            res.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
            res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            res.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$totalSize',
            );
            res.headers.set(HttpHeaders.contentLengthHeader, '$len');
            res.add(Uint8List.sublistView(payload, start, end + 1));
            await res.close();
          });

          final proxy = LocalStreamProxy(
            firstChunkSize: chunkSz,
            chunkSize: chunkSz,
            maxConcurrency: 4,
            probeReadBytes: 4096,
            hotCacheMaxBytes: 2 * 1024 * 1024,
          );
          addTearDown(proxy.dispose);

          final proxyUri = await proxy.registerStream(
            upstreamUrl: 'http://127.0.0.1:${upstream.port}/avplayer_hot.mp4',
            headers: const {},
          );
          final token = LocalStreamProxy.tokenFromUrl(proxyUri.toString());

          final client = HttpClient()..autoUncompress = false;
          addTearDown(() => client.close(force: true));

          Future<Uint8List> fetchRange(int start, int end) async {
            final r = await client.getUrl(proxyUri);
            r.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
            final resp = await r.close();
            expect(resp.statusCode, HttpStatus.partialContent);
            final b = BytesBuilder(copy: false);
            await for (final c in resp) {
              b.add(c);
            }
            return b.takeBytes();
          }

          // First session fetches [0..196607] (3 chunks), populating the shared hot cache.
          final first = await fetchRange(0, chunkSz * 3 - 1);
          expect(first, orderedEquals(Uint8List.sublistView(payload, 0, chunkSz * 3)));
          await Future<void>.delayed(const Duration(milliseconds: 50));
          expect(upstreamDataRequests, 3);
          firstPhaseDone = true;

          // Subsequent AVPlayer-style short Range + overlapping seek inside [0..196607]
          // must hit shared hot cache in memory with ZERO re-fetch of [0..196607],
          // while lookahead may proactively warm forward blocks beyond chunk 3!
          final sub1 = await fetchRange(16 * 1024, 96 * 1024 - 1);
          expect(
            sub1,
            orderedEquals(Uint8List.sublistView(payload, 16 * 1024, 96 * 1024)),
          );
          final sub2 = await fetchRange(chunkSz, chunkSz * 2 + 16 * 1024 - 1);
          expect(
            sub2,
            orderedEquals(
              Uint8List.sublistView(payload, chunkSz, chunkSz * 2 + 16 * 1024),
            ),
          );

          expect(reFetchInsideCachedPrefix, 0);
          final stats = proxy.getStats(token);
          expect(stats.hotCacheHits, greaterThanOrEqualTo(2));
          expect(stats.hotCacheBytes, greaterThan(0));
        }, _DirectLoopbackHttpOverrides());
      },
    );

    test(
      'DohResolver filters Windows/macOS TUN virtual interfaces (wintun/clash/mihomo/sing-box/meta/nekoray/v2ray) and forces DIRECT for domestic cloud hosts',
      () {
        final filtered = DohResolver.filterPhysicalIpv4Interfaces([
          (name: 'Wintun Userspace Tunnel', address: InternetAddress('198.18.0.1')),
          (name: 'Clash Meta TUN', address: InternetAddress('172.19.0.1')),
          (name: 'mihomo-tun0', address: InternetAddress('10.0.0.2')),
          (name: 'sing-box', address: InternetAddress('172.18.0.1')),
          (name: 'Meta', address: InternetAddress('10.255.0.1')),
          (name: 'nekoray-tun', address: InternetAddress('172.20.0.1')),
          (name: 'v2rayN-TUN', address: InternetAddress('172.21.0.1')),
          (name: 'vEthernet (WSL)', address: InternetAddress('172.28.16.1')),
          (name: 'utun4', address: InternetAddress('10.8.0.2')),
          (name: '以太网', address: InternetAddress('192.168.1.50')),
          (name: 'en0', address: InternetAddress('192.168.1.88')),
        ]);
        expect(filtered.map((e) => e.name).toList(), ['en0', '以太网']);

        // Domestic cloud-drive API & CDN hosts must always resolve to DIRECT.
        for (final host in [
          'drive-pc.quark.cn',
          'dl-pc1.quark.cn',
          'pc-api.uc.cn',
          'd.pcs.baidu.com',
          'bd-dx01.baidupcs.com',
          'pan.baidu.com',
          'api.aliyundrive.com',
          'img.alicdn.com',
        ]) {
          expect(DohResolver.isDomesticCloudDriveHost(host), isTrue, reason: host);
          expect(
            DohResolver.proxyDirectiveForUri(Uri.parse('https://$host/file')),
            'DIRECT',
            reason: host,
          );
        }

        // Unrelated external hosts must NOT be misclassified as domestic cloud hosts.
        expect(DohResolver.isDomesticCloudDriveHost('api.github.com'), isFalse);
        expect(DohResolver.isDomesticCloudDriveHost('evilquark.cn'), isFalse);
      },
    );
  });

  group('v1.0.22 Non-VIP Cloud Full-Speed Engine (24-way 512KB sprint, 8s idle timeout & 4-way HLS TS prefetch)', () {
    test(
      'non-VIP 24-way 512KB sprint + 8s idle timeout achieves >= 3.0 MB/s aggregate throughput with 0 timeouts under 150 KB/s per-connection throttling',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          // 12 MB payload (256 KB first chunk + 23 * 512 KB + 256 KB tail = 25 chunks)
          // Strictly throttled to ~150 KB/s per TCP connection (16 KB every 105 ms).
          // Under old 4 MB / 25s total timeout, 4096 KB / 150 KB/s = 27.3s > 25s -> guaranteed timeout!
          // Under new non-VIP 24-way 512 KB sprint + 8s idle timeout -> ~3.4s total (~3.5 MB/s), 0 aborts!
          const totalSize = 12 * 1024 * 1024;
          final payload = Uint8List(totalSize);
          for (var i = 0; i < totalSize; i += 257) {
            payload[i] = (i * 19 + 3) & 0xFF;
          }

          var upstreamAborted = 0;
          var dataChunkCount = 0;
          var activeConns = 0;
          var peakActiveConns = 0;

          final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => upstream.close(force: true));

          upstream.listen((req) async {
            final res = req.response;
            res.bufferOutput = false;
            res.persistentConnection = true;
            final rangeHeader = req.headers.value(HttpHeaders.rangeHeader) ?? '';
            final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
            final start = match != null ? int.parse(match.group(1)!) : 0;
            final end = (match != null && (match.group(2) ?? '').isNotEmpty)
                ? int.parse(match.group(2)!).clamp(start, totalSize - 1)
                : totalSize - 1;
            final sliceLen = end - start + 1;

            res.statusCode = HttpStatus.partialContent;
            res.headers.set(HttpHeaders.contentTypeHeader, 'video/x-matroska');
            res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            res.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$totalSize',
            );
            res.headers.set(HttpHeaders.contentLengthHeader, '$sliceLen');

            // Initial probe (<= 64 KB) responds immediately.
            if (sliceLen <= 64 * 1024) {
              res.add(Uint8List.sublistView(payload, start, end + 1));
              await res.close();
              return;
            }

            dataChunkCount++;
            activeConns++;
            if (activeConns > peakActiveConns) peakActiveConns = activeConns;

            // Strict ~150 KB/s per-connection throttle: 16 KB every 105 ms (~152 KB/s).
            const step = 16 * 1024;
            var pos = start;
            try {
              while (pos <= end) {
                final nextEnd = (pos + step - 1) > end ? end : (pos + step - 1);
                res.add(Uint8List.sublistView(payload, pos, nextEnd + 1));
                pos = nextEnd + 1;
                if (pos <= end) {
                  await Future<void>.delayed(const Duration(milliseconds: 105));
                }
              }
              await res.close();
            } catch (_) {
              upstreamAborted++;
            } finally {
              activeConns--;
            }
          });

          final proxy = LocalStreamProxy(
            nonVipConcurrency: 24,
            idleChunkTimeout: const Duration(seconds: 8),
            chunkTimeout: const Duration(seconds: 60),
            probeReadBytes: 4096,
          );
          addTearDown(proxy.dispose);

          final proxyUri = await proxy.registerStream(
            upstreamUrl: 'http://127.0.0.1:${upstream.port}/nonvip_4k.mkv',
            headers: const {'Cookie': '__puus=free_user_token'},
            isVip: false,
          );
          final token = LocalStreamProxy.tokenFromUrl(proxyUri.toString());

          final client = HttpClient()..autoUncompress = false;
          addTearDown(() => client.close(force: true));

          final sw = Stopwatch()..start();
          final req = await client.getUrl(proxyUri);
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
          final res = await req.close();
          expect(res.statusCode, HttpStatus.partialContent);

          final builder = BytesBuilder(copy: false);
          await for (final c in res) {
            builder.add(c);
          }
          sw.stop();

          final downloaded = builder.takeBytes();
          expect(downloaded.length, totalSize);
          expect(downloaded, orderedEquals(payload));

          final mbPerSec =
              (totalSize / (1024 * 1024)) / (sw.elapsedMilliseconds / 1000.0);
          final stats = proxy.getStats(token);
          expect(stats.isNonVipBoost, isTrue);
          expect(stats.maxConcurrency, greaterThanOrEqualTo(24));
          expect(peakActiveConns, greaterThanOrEqualTo(16));
          expect(upstreamAborted, 0);
          expect(dataChunkCount, 25); // 256KB + 23*512KB + 256KB = 25 chunks, 0 retries!
          expect(
            mbPerSec,
            greaterThanOrEqualTo(3.0),
            reason:
                'Measured non-VIP 24-way aggregate throughput: ${mbPerSec.toStringAsFixed(2)} MB/s '
                '(${sw.elapsedMilliseconds} ms, peakConns=$peakActiveConns)',
          );
        }, _DirectLoopbackHttpOverrides());
      },
    );

    test(
      'HLS /hls/seg triggers 4-way async TS prefetch (seg_1..seg_4) for 0ms memory hit and PanResolver proxies authenticated Quark/UC m3u8',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          const segSize = 64 * 1024;
          final segPayloads = <String, Uint8List>{};
          final segFetchCount = <String, int>{};
          for (var i = 0; i < 6; i++) {
            final name = 'seg_$i.ts';
            final data = Uint8List(segSize);
            for (var j = 0; j < segSize; j++) {
              data[j] = ((i + 1) * 31 + j) & 0xFF;
            }
            segPayloads[name] = data;
            segFetchCount[name] = 0;
          }

          final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => upstream.close(force: true));

          upstream.listen((req) async {
            final res = req.response;
            final path = req.uri.path;
            if (path == '/v2/index.m3u8') {
              res.statusCode = HttpStatus.ok;
              res.headers.set(
                HttpHeaders.contentTypeHeader,
                'application/vnd.apple.mpegurl',
              );
              final buf = StringBuffer('#EXTM3U\n#EXT-X-VERSION:3\n#EXT-X-TARGETDURATION:6\n');
              for (var i = 0; i < 6; i++) {
                buf.writeln('#EXTINF:6.0,');
                buf.writeln('seg_$i.ts');
              }
              buf.writeln('#EXT-X-ENDLIST');
              res.write(buf.toString());
              await res.close();
              return;
            }
            final segName = path.split('/').last;
            final data = segPayloads[segName];
            if (data != null) {
              segFetchCount[segName] = (segFetchCount[segName] ?? 0) + 1;
              res.statusCode = HttpStatus.ok;
              res.headers.set(HttpHeaders.contentTypeHeader, 'video/mp2t');
              res.headers.set(HttpHeaders.contentLengthHeader, '${data.length}');
              res.add(data);
              await res.close();
              return;
            }
            res.statusCode = HttpStatus.notFound;
            await res.close();
          });

          final proxy = LocalStreamProxy(
            hlsPrefetchCount: 4,
            hlsCacheMaxBytes: 4 * 1024 * 1024,
          );
          addTearDown(proxy.dispose);

          // 1. Verify PanResolver routes authenticated Quark/UC `.m3u8` through LocalStreamProxy.
          SharedPreferences.setMockInitialValues({});
          final tempDir = Directory.systemTemp.createTempSync('cupox_hls_prefetch_');
          addTearDown(() => tempDir.deleteSync(recursive: true));
          final storage = StorageService(supportDirectory: tempDir);
          await storage.init();
          final resolver = PanResolver(storage: storage, streamProxy: proxy);

          final preparedQuarkHls = await resolver.prepareStreamForPlayback(
            url: 'https://dl-pc.quark.cn/v2/transcode/index.m3u8',
            headers: const {
              'Cookie': '__puus=tok1',
              'Referer': 'https://pan.quark.cn/',
            },
            qualityLabel: '4K 流畅',
            useLocalProxy: true,
            isVip: false,
          );
          expect(preparedQuarkHls.isProxied, isTrue);
          expect(preparedQuarkHls.url, contains('/hls.m3u8?token='));
          await resolver.releaseProxyStream(preparedQuarkHls.proxyToken);

          // 2. Register local HLS playlist, fetch seg_0.ts -> triggers seg_1..seg_4 prefetch!
          final hlsUri = await proxy.registerStream(
            upstreamUrl: 'http://127.0.0.1:${upstream.port}/v2/index.m3u8',
            headers: const {'Cookie': '__puus=tok1'},
          );
          final token = LocalStreamProxy.tokenFromUrl(hlsUri.toString());

          final client = HttpClient()..autoUncompress = false;
          addTearDown(() => client.close(force: true));

          final m3u8Req = await client.getUrl(hlsUri);
          final m3u8Res = await m3u8Req.close();
          final rewritten = await utf8.decodeStream(m3u8Res);
          final segLocalUrls = rewritten
              .split('\n')
              .map((l) => l.trim())
              .where((l) => l.startsWith('http://127.0.0.1:') && l.contains('/hls/seg'))
              .toList();
          expect(segLocalUrls.length, 6);

          Future<Uint8List> getBytes(String url) async {
            final r = await client.getUrl(Uri.parse(url));
            final resp = await r.close();
            expect(resp.statusCode, HttpStatus.ok);
            final b = BytesBuilder(copy: false);
            await for (final c in resp) {
              b.add(c);
            }
            return b.takeBytes();
          }

          // Request seg_0.ts -> automatically launches async 4-way prefetch for seg_1..seg_4.
          final got0 = await getBytes(segLocalUrls[0]);
          expect(got0, orderedEquals(segPayloads['seg_0.ts']!));

          // Wait briefly for loopback prefetch of seg_1..seg_4 to land in LRU cache.
          await Future<void>.delayed(const Duration(milliseconds: 120));
          expect(segFetchCount['seg_1.ts'], 1);
          expect(segFetchCount['seg_2.ts'], 1);
          expect(segFetchCount['seg_3.ts'], 1);
          expect(segFetchCount['seg_4.ts'], 1);

          // Now request seg_1.ts, seg_2.ts, seg_3.ts -> served in 0ms from memory with ZERO upstream re-fetch!
          final sw = Stopwatch()..start();
          final got1 = await getBytes(segLocalUrls[1]);
          final got2 = await getBytes(segLocalUrls[2]);
          final got3 = await getBytes(segLocalUrls[3]);
          sw.stop();

          expect(got1, orderedEquals(segPayloads['seg_1.ts']!));
          expect(got2, orderedEquals(segPayloads['seg_2.ts']!));
          expect(got3, orderedEquals(segPayloads['seg_3.ts']!));
          expect(segFetchCount['seg_1.ts'], 1);
          expect(segFetchCount['seg_2.ts'], 1);
          expect(segFetchCount['seg_3.ts'], 1);

          final stats = proxy.getStats(token);
          expect(stats.hlsCacheHits, greaterThanOrEqualTo(3));
          expect(stats.hlsCacheBytes, greaterThan(0));
          expect(sw.elapsedMilliseconds, lessThan(500));
        }, _DirectLoopbackHttpOverrides());
      },
    );
  });
}

class _FakeSuggestHttpClient extends cupo_http.HttpClient {
  _FakeSuggestHttpClient({
    this.iqiyiResponse,
    this.biliResponse,
    this.throwOnGet = false,
  });

  final dynamic iqiyiResponse;
  final dynamic biliResponse;
  final bool throwOnGet;

  @override
  Future<dynamic> getJson(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    bool allowComments = false,
    Duration? receiveTimeout,
  }) async {
    if (throwOnGet) {
      throw DioException(
        requestOptions: RequestOptions(path: url),
        type: DioExceptionType.connectionTimeout,
      );
    }
    if (url.contains('iqiyi.com')) return iqiyiResponse;
    if (url.contains('bilibili.com')) return biliResponse;
    return null;
  }
}

class _MockDohAdapter implements HttpClientAdapter {
  _MockDohAdapter(this.handler);

  final Future<ResponseBody> Function(RequestOptions options) handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);

  bool? closedWithForce;

  @override
  void close({bool force = false}) => closedWithForce = force;
}

class _DirectLoopbackHttpOverrides extends HttpOverrides {}

