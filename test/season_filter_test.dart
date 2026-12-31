import 'dart:io';

import 'package:cupo_x/core/cloud/pan_resolver.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/episode_version_grouper.dart';
import 'package:cupo_x/core/utils/season_matcher.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  group('Season filter for expanded cloud shares', () {
    PlayEpisode episode(String name, String path) => PlayEpisode(
          name: name,
          url: 'https://pan.example.invalid/s/demo1111aaaa',
          panProvider: 'quark',
          panFid: 'fid-$name',
          panFileName: name,
          panPath: path,
        );

    test('SeasonMatcher reads only an explicit single season from titles', () {
      const expectations = <String, int?>{
        '克拉克森的农场 第五季': 5,
        '克拉克森的农场 第 12 季': 12,
        '克拉克森的农场 第十二季': 12,
        '克拉克森的农场 第二十一季': 21,
        'Clarksons Farm S05': 5,
        'Clarksons.Farm.2021.S05E01.2160p': 5,
        'Clarkson&#39;s Farm S01E03 - 第 3 集': 1,
        'The Show Season 3': 3,
        'The Show season.02': 2,
        '克拉克森的农场': null,
        '克拉克森的农场 1-4季': null,
        '克拉克森的农场 第1季~第4季': null,
        'Clarksons Farm S01-S04': null,
        'Season 1-4': null,
        'Show.S2024.E01': null,
      };
      expectations.forEach((title, season) {
        expect(
          SeasonMatcher.seasonOfTitle(title),
          season,
          reason: 'title=$title',
        );
      });
    });

    test('SeasonMatcher reads the deepest explicit marker from share paths', () {
      const expectations = <String, int?>{
        '1-4季，4K/第 1 季 - 2160p WEB HDR H265 DDP 5.1/Clarksons.Farm.S01E03.mkv':
            1,
        '1-4季，4K/第 3 季 - 2160p WEB-DL HDR H265 DDP 5.1/Clarkson&#39;s Farm S03E02 - 第 2 集 - 2160p.mkv':
            3,
        '1-4季，4K/第 3 季 - 2160p WEB-DL HDR H265 DDP 5.1/tvshow.nfo':
            3,
        'S05【内嵌中字】/S05E01.mp4': 5,
        'Clarksons.Farm.2026.S05E05.2160p.AMZN.WEB-DL.DDP5.1.HDR10P.H.265.mkv':
            5,
        '1-4季，4K/tvshow.nfo': null,
        '1-4季，4K/第 1 季 - 2160p WEB HDR H265 DDP 5.1/season.nfo': 1,
        '花絮/采访.mp4': null,
        'S01E01 第2季.mkv': null,
        '第 1 季~第 4 季/tvshow.nfo': null,
        'Show/第 5 季/extras/tvshow.nfo': 5,
        '': null,
      };
      expectations.forEach((path, season) {
        expect(
          SeasonMatcher.seasonOfPath(path),
          season,
          reason: 'path=$path',
        );
      });
    });

    test('filter keeps the target season and unmarked files, with safe fallback',
        () {
      final episodes = [
        episode(
          'S01E01 1080p',
          '1-4季，4K/第 1 季 - 2160p WEB HDR H265 DDP 5.1/Clarksons.Farm.S01E01.1080p.mkv',
        ),
        episode(
          'S04E08 2160p',
          '1-4季，4K/第 4 季 - 2160p WEB-DL HDR H265 DDP 5.1/Clarksons.Farm.S04E08.2160p.mkv',
        ),
        episode(
          'S05E05 2160p',
          'Clarksons.Farm.2026.S05E05.2160p.AMZN.WEB-DL.DDP5.1.HDR10P.H.265.mkv',
        ),
        episode('S05E01 内嵌中字', 'S05【内嵌中字】/S05E01.mp4'),
        episode('预告片', '花絮/预告片.mp4'),
      ];

      final filtered = PanResolver.filterEpisodesBySeason(episodes, 5);
      expect(
        filtered.map((e) => e.name).toList(),
        ['S05E05 2160p', 'S05E01 内嵌中字', '预告片'],
      );
      expect(PanResolver.filterEpisodesBySeason(episodes, 3), same(episodes));
      expect(PanResolver.filterEpisodesBySeason(episodes, null), same(episodes));
      expect(
        PlayEpisode.fromJson(episodes.first.toJson()).panPath,
        episodes.first.panPath,
      );
    });

    test('filters expanded 115 paths by season before grouping quality', () {
      final files = [
        for (final season in [4, 5])
          for (final quality in ['1080p', '2160p'])
            for (final n in [2, 1])
              PlayEpisode(
                name: '0$n',
                url: 'https://cloud115.example.invalid/s/demo1111aaaa',
                panProvider: 'cloud115',
                panFid: '$season-$quality-$n',
                panFileName: '0$n.mp4',
                panPath: '合集/第$season季/$quality/EP01-24/0$n.mp4',
              ),
      ];
      final filtered = PanResolver.filterEpisodesBySeason(files, 5);
      expect(filtered, hasLength(4));
      final groups = EpisodeVersionGrouper.groupSource(
        PlaySource(name: '115', episodes: filtered),
      );
      expect(groups.map((group) => group.name), [
        '115 · 4K 2160P',
        '115 · 1080P',
      ]);
      expect(groups.expand((group) => group.episodes).map((e) => e.panFid), [
        '5-2160p-1',
        '5-2160p-2',
        '5-1080p-1',
        '5-1080p-2',
      ]);
    });

    test('loadDetail applies the title season after merging expanded shares',
        () async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_season_');
      addTearDown(() => tempDir.deleteSync(recursive: true));
      final storage = StorageService(supportDirectory: tempDir);
      await storage.init();
      final manager = SourceManager(storage: storage);
      addTearDown(manager.dispose);

      final episodes = [
        episode(
          'S01E01 1080p',
          '1-4季，4K/第 1 季 - 2160p WEB HDR H265 DDP 5.1/Clarksons.Farm.S01E01.1080p.mkv',
        ),
        episode(
          'S04E08 2160p',
          '1-4季，4K/第 4 季 - 2160p WEB-DL HDR H265 DDP 5.1/Clarksons.Farm.S04E08.2160p.mkv',
        ),
        episode(
          'S05E05 2160p',
          'Clarksons.Farm.2026.S05E05.2160p.AMZN.WEB-DL.DDP5.1.HDR10P.H.265.mkv',
        ),
        episode('S05E01 内嵌中字', 'S05【内嵌中字】/S05E01.mp4'),
        episode('预告片', '花絮/预告片.mp4'),
      ];
      final item = VodItem(
        id: 'demo-season-5',
        siteKey: 'demo_pan_site',
        siteName: '测试网盘站',
        title: '克拉克森的农场 第五季',
        playSources: [
          PlaySource(name: '夸克网盘', episodes: episodes),
        ],
      );

      final detailed = await manager.loadDetail(item);
      expect(
        detailed.playSources.single.episodes.map((e) => e.name).toList(),
        ['S05E05 2160p', 'S05E01 内嵌中字', '预告片'],
      );

      final untitled =
          await manager.loadDetail(item.copyWith(title: '克拉克森的农场'));
      expect(untitled.playSources.single.episodes.length, episodes.length);
    });
  });
}
