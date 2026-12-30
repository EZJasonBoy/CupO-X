import 'dart:io';

import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/episode_version_grouper.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _b581Url = 'https://pan.quark.cn/s/b581d5e5171e';
const _share6969Url = 'https://pan.quark.cn/s/6969e3a069f6';

PlayEpisode _episode(String fileName, String path, {String url = _b581Url}) {
  return PlayEpisode(
    name: fileName,
    url: url,
    panProvider: 'quark',
    panFid: 'fid-$url-$path',
    panFileName: fileName,
    panPath: path,
  );
}

/// The real 22 S05 video files inside Quark share b581 (8 x 4K, 6 x 1080P,
/// 8 x MP4), in the arbitrary order returned by directory traversal.
List<PlayEpisode> _b581S05Episodes() {
  final result = <PlayEpisode>[];
  for (var n = 1; n <= 8; n++) {
    final ep = n.toString().padLeft(2, '0');
    result.add(
      _episode(
        'Clarksons.Farm.S05E$ep.2160p.AMZN.WEB-DL.H.265.DDP5.1.mkv',
        'Clarksons.Farm.S05E$ep.2160p.AMZN.WEB-DL.H.265.DDP5.1.mkv',
      ),
    );
  }
  for (var n = 1; n <= 6; n++) {
    final ep = n.toString().padLeft(2, '0');
    result.add(
      _episode(
        'Clarksons.Farm.S05E$ep.1080p.WEB.h26.mkv',
        'Clarksons.Farm.S05E$ep.1080p.WEB.h26.mkv',
      ),
    );
  }
  for (var n = 1; n <= 8; n++) {
    final ep = n.toString().padLeft(2, '0');
    final path = n <= 4 ? 'S05【内嵌中字】/S05E$ep.mp4' : 'S05E$ep.mp4';
    result.add(_episode('S05E$ep.mp4', path));
  }
  return result;
}

/// The complete 8-episode 1080P release from the other Quark share (6969).
List<PlayEpisode> _share6969S05Episodes() {
  return [
    for (var n = 1; n <= 8; n++)
      _episode('0$n.mp4', 'K 克拉克森的农场S05.1080英语中英字幕2026/0$n.mp4', url: _share6969Url),
  ];
}

List<int> _episodeNumbers(List<PlayEpisode> episodes) => episodes
    .map((episode) => EpisodeVersionGrouper.episodeNumberFor(episode)!)
    .toList();

void main() {
  group('EpisodeVersionGrouper', () {
    test('reads quality labels and episode numbers from share files', () {
      final fourK = _episode(
        'Clarksons.Farm.2026.S05E01.2160p.AMZN.WEB-DL.DDP5.1.HDR10P.H.265.mkv',
        'Clarksons.Farm.2026.S05E01.2160p.AMZN.WEB-DL.DDP5.1.HDR10P.H.265.mkv',
      );
      final noHdr = _episode(
        'Clarksons.Farm.S05E05.2160p.AMZN.WEB-DL.H.265.DDP5.1.Atmos.mkv',
        'Clarksons.Farm.S05E05.2160p.AMZN.WEB-DL.H.265.DDP5.1.Atmos.mkv',
      );
      final p1080 = _episode(
        'Clarksons.Farm.S05E05.1080p.WEB.h26.mkv',
        'Clarksons.Farm.S05E05.1080p.WEB.h26.mkv',
      );
      final mp4 = _episode('S05E01.mp4', 'S05【内嵌中字】/S05E01.mp4');
      final short1080 = _episode(
        '01.mp4',
        'K 克拉克森的农场S05.1080英语中英字幕2026/01.mp4',
        url: _share6969Url,
      );
      final chinese = _episode('第3集.mkv', '剧集/第3集.mkv');

      expect(EpisodeVersionGrouper.versionLabelFor(fourK), '4K 2160P');
      expect(EpisodeVersionGrouper.versionLabelFor(noHdr), '4K 2160P');
      expect(EpisodeVersionGrouper.versionLabelFor(p1080), '1080P');
      expect(EpisodeVersionGrouper.versionLabelFor(mp4), 'MP4');
      expect(EpisodeVersionGrouper.versionLabelFor(short1080), '1080P');
      expect(EpisodeVersionGrouper.episodeNumberFor(fourK), 1);
      expect(EpisodeVersionGrouper.episodeNumberFor(noHdr), 5);
      expect(EpisodeVersionGrouper.episodeNumberFor(p1080), 5);
      expect(EpisodeVersionGrouper.episodeNumberFor(mp4), 1);
      expect(EpisodeVersionGrouper.episodeNumberFor(short1080), 1);
      expect(EpisodeVersionGrouper.episodeNumberFor(chinese), 3);

      expect(
        EpisodeVersionGrouper.episodeNumberFor(
          _episode('tvshow.nfo', '花絮/tvshow.nfo'),
        ),
        isNull,
      );
      expect(
        EpisodeVersionGrouper.episodeNumberFor(
          _episode('预告片.mp4', '花絮/预告片.mp4'),
        ),
        isNull,
      );
    });

    test('splits the 22-file S05 share into 3 ordered quality tiers', () {
      final episodes = _b581S05Episodes();
      expect(episodes, hasLength(22));

      final groups = EpisodeVersionGrouper.groupSource(
        PlaySource(name: '夸克网盘', episodes: episodes),
      );

      expect(groups.map((g) => g.name).toList(), [
        '夸克网盘 · 4K 2160P',
        '夸克网盘 · 1080P',
        '夸克网盘 · MP4',
      ]);
      expect(groups.map((g) => g.episodes.length).toList(), [8, 6, 8]);
      expect(_episodeNumbers(groups[0].episodes), [1, 2, 3, 4, 5, 6, 7, 8]);
      expect(_episodeNumbers(groups[1].episodes), [1, 2, 3, 4, 5, 6]);
      expect(_episodeNumbers(groups[2].episodes), [1, 2, 3, 4, 5, 6, 7, 8]);
      for (final group in groups) {
        final numbers = _episodeNumbers(group.episodes);
        expect(numbers.toSet(), hasLength(numbers.length));
        expect(numbers, orderedEquals([...numbers]..sort()));
      }
    });

    test(
      'prefers the complete 8-episode 1080P share over a partial 6-episode one',
      () {
        final merged = [..._b581S05Episodes(), ..._share6969S05Episodes()];

        final groups = EpisodeVersionGrouper.groupSource(
          PlaySource(name: '夸克网盘', episodes: merged),
        );

        expect(groups, hasLength(3));
        expect(groups.map((g) => g.episodes.length).toList(), [8, 8, 8]);
        final p1080 = groups[1];
        expect(p1080.name, '夸克网盘 · 1080P');
        for (final episode in p1080.episodes) {
          expect(episode.url, _share6969Url);
        }
        expect(_episodeNumbers(p1080.episodes), [1, 2, 3, 4, 5, 6, 7, 8]);
        expect(groups[0].episodes.every((e) => e.url == _b581Url), isTrue);
        expect(groups[2].episodes.every((e) => e.url == _b581Url), isTrue);
      },
    );

    test(
      'does not touch a source without duplicate episodes and is idempotent',
      () {
        final unique = PlaySource(
          name: '夸克网盘',
          episodes: [_b581S05Episodes().first, _b581S05Episodes()[4]],
        );
        final untouched = EpisodeVersionGrouper.groupSource(unique);
        expect(untouched, hasLength(1));
        expect(identical(untouched.single, unique), isTrue);

        final grouped = EpisodeVersionGrouper.groupSource(
          PlaySource(name: '夸克网盘', episodes: _b581S05Episodes()),
        );
        for (final group in grouped) {
          final again = EpisodeVersionGrouper.groupSource(group);
          expect(again, hasLength(1));
          expect(identical(again.single, group), isTrue);
        }
      },
    );

    test(
      'keeps unnumbered extras in a separate source when a split happens',
      () {
        final episodes = [
          ..._b581S05Episodes(),
          _episode('预告片.mp4', '花絮/预告片.mp4'),
        ];
        final groups = EpisodeVersionGrouper.groupSource(
          PlaySource(name: '夸克网盘', episodes: episodes),
        );
        expect(groups.map((g) => g.name).toList().last, '夸克网盘 · 其他');
        expect(groups.last.episodes.single.name, '预告片.mp4');
      },
    );

    test(
      'locateEpisode maps a saved episode name to its new route/episode',
      () {
        final grouped = EpisodeVersionGrouper.groupSource(
          PlaySource(name: '夸克网盘', episodes: _b581S05Episodes()),
        );
        final vod = VodItem(
          id: '125975',
          siteKey: 'wogg_4k',
          siteName: '玩偶哥哥',
          title: '克拉克森的农场 第五季',
          playSources: grouped,
        );

        final located = EpisodeVersionGrouper.locateEpisode(
          vod,
          'Clarksons.Farm.S05E05.1080p.WEB.h26.mkv',
        );
        expect(located, isNotNull);
        expect(located!.routeIndex, 1);
        expect(located.episodeIndex, 4);
        expect(EpisodeVersionGrouper.locateEpisode(vod, '不存在的集'), isNull);
        expect(EpisodeVersionGrouper.locateEpisode(vod, ''), isNull);
      },
    );

    test(
      'loadDetail returns grouped PlaySources for expanded shares',
      () async {
        SharedPreferences.setMockInitialValues({});
        final tempDir = Directory.systemTemp.createTempSync('cupox_version_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final storage = StorageService(supportDirectory: tempDir);
        await storage.init();
        final manager = SourceManager(storage: storage);
        addTearDown(manager.dispose);

        final item = VodItem(
          id: '125975',
          siteKey: 'wogg_4k',
          siteName: '玩偶哥哥',
          title: '克拉克森的农场 第五季',
          playSources: [PlaySource(name: '夸克网盘', episodes: _b581S05Episodes())],
        );

        final detailed = await manager.loadDetail(item);
        expect(detailed.playSources.map((s) => s.name).toList(), [
          '夸克网盘 · 4K 2160P',
          '夸克网盘 · 1080P',
          '夸克网盘 · MP4',
        ]);
        expect(detailed.playSources.map((s) => s.episodes.length).toList(), [
          8,
          6,
          8,
        ]);
      },
    );
  });
}
