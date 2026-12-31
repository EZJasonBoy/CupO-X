import 'dart:io';

import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/episode_version_grouper.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _demoShareAUrl = 'https://pan.example.invalid/s/demo1111aaaa';
const _demoShareBUrl = 'https://pan.example.invalid/s/demo2222bbbb';

PlayEpisode _episode(
  String fileName,
  String path, {
  String url = _demoShareAUrl,
}) {
  return PlayEpisode(
    name: fileName,
    url: url,
    panProvider: 'quark',
    panFid: 'fid-$url-$path',
    panFileName: fileName,
    panPath: path,
  );
}

/// Demo share A contains 22 S05 files (8 x 4K, 6 x 1080P,
/// 8 x MP4), in the arbitrary order returned by directory traversal.
List<PlayEpisode> _demoShareAEpisodes() {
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

/// The complete 8-episode 1080P release from demo share B.
List<PlayEpisode> _demoShareBEpisodes() {
  return [
    for (var n = 1; n <= 8; n++)
      _episode(
        '0$n.mp4',
        'K 克拉克森的农场S05.1080英语中英字幕2026/0$n.mp4',
        url: _demoShareBUrl,
      ),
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
        url: _demoShareBUrl,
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

    test('uses the basename before collection ranges and keeps extras', () {
      const folders = [
        'S05E01-E08 1080p',
        'EP01-24',
        '第1集-第24集',
        '01-24',
        '全24集',
      ];
      final episodes = <PlayEpisode>[];
      for (final folder in folders) {
        for (var n = 2; n <= 6; n++) {
          final file = _episode('0$n.mp4', '$folder/0$n.mp4');
          expect(
            EpisodeVersionGrouper.episodeNumberFor(file),
            n,
            reason: file.panPath,
          );
          if (folder == folders.first) episodes.add(file);
        }
        final trailer = _episode('预告片.mp4', '$folder/预告片.mp4');
        expect(
          EpisodeVersionGrouper.episodeNumberFor(trailer),
          isNull,
          reason: folder,
        );
      }
      final extras = [
        _episode('预告片.mp4', 'S05E01-E08 1080p/预告片.mp4'),
        _episode('花絮.mp4', '全24集/花絮.mp4'),
      ];
      final groups = EpisodeVersionGrouper.groupSource(
        PlaySource(
          name: '测试',
          episodes: [
            ...episodes,
            _episode('S05E02.2160p.mkv', 'S05E02.2160p.mkv'),
            ...extras,
          ],
        ),
      );
      expect(groups.map((g) => g.name), [
        '测试 · 4K 2160P',
        '测试 · 1080P',
        '测试 · 其他',
      ]);
      expect(groups[1].episodes, episodes);
      expect(groups.last.episodes, extras);
    });

    test('only falls back to an unambiguous parent episode', () {
      final number = EpisodeVersionGrouper.episodeNumberFor;
      expect(number(_episode('video.mp4', '第3集/video.mp4')), 3);
      expect(number(_episode('video.mp4', r'第7集\EP01 EP02\video.mp4')), 7);
      expect(number(_episode('video.mp4', '第3集/EP06/video.mp4')), 6);
      expect(number(_episode('video.mp4', '03/video.mp4')), isNull);
      expect(
        number(
          _episode('EP01-24/05.mp4', 'EP01-24/05.mp4').copyWith(name: '第1集'),
        ),
        5,
      );
      expect(
        number(_episode('video.mp4', '第3集/video.mp4').copyWith(name: 'EP.05')),
        5,
      );
      for (final name in [
        'WALL-E.2008.2160p.mkv',
        'WALL-E 2008 1080p.mkv',
        'WALL-E02.mkv',
        'EP.2008.mkv',
        '2008.mp4',
        '1080p.mkv',
        'EP2160p.mkv',
        'E.04.mp4',
      ]) {
        expect(number(_episode(name, name)), isNull, reason: name);
      }
      expect(number(_episode('E-04.mp4', 'E-04.mp4')), 4);
      expect(number(_episode('EP2008.mp4', 'EP2008.mp4')), 2008);
    });

    test(
      'keeps variety show parts and extras in order within each quality',
      () {
        List<PlayEpisode> files(String quality) => [
          for (final suffix in [
            '加更',
            '(下)',
            '纯享版',
            ' Pt.B',
            '【中】',
            ' Part1',
            '(上)',
            '',
          ])
            _episode('第1期$suffix.$quality.mkv', '第1期$suffix.$quality.mkv'),
        ];
        final single = PlaySource(name: '综艺', episodes: files('1080p'));
        expect(EpisodeVersionGrouper.groupSource(single).single, same(single));
        final groups = EpisodeVersionGrouper.groupSource(
          single.copyWith(episodes: [...single.episodes, ...files('2160p')]),
        );
        expect(groups.map((g) => g.name), ['综艺 · 4K 2160P', '综艺 · 1080P']);
        for (final group in groups) {
          expect(
            group.episodes.map((e) => e.name.split(RegExp(r'\.\d+p')).first),
            [
              '第1期',
              '第1期(上)',
              '第1期【中】',
              '第1期(下)',
              '第1期 Part1',
              '第1期 Pt.B',
              '第1期加更',
              '第1期纯享版',
            ],
          );
        }
      },
    );

    test('normalizes equivalent parts without losing distinct extras', () {
      final episodes = [
        for (final suffix in [
          '上',
          ' 中',
          '-下',
          '特别篇',
          '花絮',
          '未播花絮',
          '特辑',
          '番外篇',
          '先导片',
        ])
          _episode('第2期$suffix.mp4', '第2期$suffix.mp4'),
      ];
      final grouped = EpisodeVersionGrouper.groupSource(
        PlaySource(
          name: '综艺',
          episodes: [
            ...episodes,
            _episode('EP02(上).mp4', 'EP02(上).mp4'),
            _episode('第2期特别版.mp4', '第2期特别版.mp4'),
          ],
        ),
      );
      expect(grouped.single.episodes, episodes);
    });

    test('keeps distinct audio and dynamic ranges without regrouping', () {
      for (final (a, b) in [
        ('DV', 'SDR'),
        ('HDR10P', 'SDR'),
        ('国语', '粤语'),
        ('中配', '原声'),
      ]) {
        final first = _episode('S01E01.$a.2160p.mkv', 'S01E01.$a.2160p.mkv');
        final second = _episode(
          'S01E01.2160p.mkv',
          '$b/S01E01.2160p.mkv',
          url: _demoShareBUrl,
        );
        final source = PlaySource(name: '测试', episodes: [first, second]);
        expect(
          EpisodeVersionGrouper.groupSource(source).single,
          same(source),
          reason: '$a vs $b',
        );
        final deduped = EpisodeVersionGrouper.groupSource(
          source.copyWith(episodes: [first, second, first]),
        ).single;
        expect(deduped.episodes, [first, second]);
        expect(
          EpisodeVersionGrouper.groupSource(deduped).single,
          same(deduped),
        );
      }
    });

    test(
      'uses filename tags first and keeps unmarked variants in one share',
      () {
        final files = [
          _episode('EP01.国语.杜比.mkv', '粤语/EP01.国语.杜比.mkv'),
          _episode('EP01.粤语.DV.mkv', 'EP01.粤语.DV.mkv'),
          _episode('EP01.国语.mkv', 'EP01.国语.mkv'),
        ];
        final group = EpisodeVersionGrouper.groupSource(
          PlaySource(
            name: '测试',
            episodes: [
              ...files,
              _episode('EP01.国语.杜比全景声.mkv', 'EP01.国语.杜比全景声.mkv'),
            ],
          ),
        ).single;
        expect(group.episodes, files);
        expect(EpisodeVersionGrouper.groupSource(group).single, same(group));
        final pair = group.copyWith(episodes: [files.first, files.last]);
        expect(EpisodeVersionGrouper.groupSource(pair).single, same(pair));
      },
    );

    test('retains both variants after a subtitled copy changes shares', () {
      final dv = _episode('EP01.DV.mkv', 'EP01.DV.mkv');
      final plain = _episode('EP01.mkv', 'EP01.mkv');
      final subtitled = _episode(
        'EP01.DV.mkv',
        'EP01.DV.mkv',
        url: _demoShareBUrl,
      ).copyWith(panSubtitles: const [PanSubtitleRef(fileName: 'EP01.srt')]);
      final group = EpisodeVersionGrouper.groupSource(
        PlaySource(name: '测试', episodes: [dv, plain, subtitled]),
      ).single;
      expect(group.episodes, [subtitled, plain]);
      expect(EpisodeVersionGrouper.groupSource(group).single, same(group));
    });

    test('prefers a subtitled file even from a less complete share', () {
      final a1 = _episode('EP01.mp4', 'EP01.mp4');
      final a2 = _episode('EP02.mp4', 'EP02.mp4');
      final b1 = _episode(
        'EP01.mp4',
        'EP01.mp4',
        url: _demoShareBUrl,
      ).copyWith(panSubtitles: const [PanSubtitleRef(fileName: 'EP01.ass')]);
      final b2 = _episode('EP02.mp4', 'EP02.mp4', url: _demoShareBUrl);
      final source = PlaySource(name: '测试', episodes: [a1, a2, b1]);
      final chosen = EpisodeVersionGrouper.groupSource(source).single.episodes;
      expect(chosen, [b1, a2]);
      expect(chosen.first.panSubtitles.single.fileName, 'EP01.ass');
      final tied = source.copyWith(episodes: [...source.episodes, b2]);
      expect(EpisodeVersionGrouper.groupSource(tied).single.episodes, [b1, b2]);
    });

    test('splits the 22-file S05 share into 3 ordered quality tiers', () {
      final episodes = _demoShareAEpisodes();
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
        final merged = [..._demoShareAEpisodes(), ..._demoShareBEpisodes()];

        final groups = EpisodeVersionGrouper.groupSource(
          PlaySource(name: '夸克网盘', episodes: merged),
        );

        expect(groups, hasLength(3));
        expect(groups.map((g) => g.episodes.length).toList(), [8, 8, 8]);
        final p1080 = groups[1];
        expect(p1080.name, '夸克网盘 · 1080P');
        for (final episode in p1080.episodes) {
          expect(episode.url, _demoShareBUrl);
        }
        expect(_episodeNumbers(p1080.episodes), [1, 2, 3, 4, 5, 6, 7, 8]);
        expect(
          groups[0].episodes.every((e) => e.url == _demoShareAUrl),
          isTrue,
        );
        expect(
          groups[2].episodes.every((e) => e.url == _demoShareAUrl),
          isTrue,
        );
      },
    );

    test(
      'does not touch a source without duplicate episodes and is idempotent',
      () {
        final unique = PlaySource(
          name: '夸克网盘',
          episodes: [_demoShareAEpisodes().first, _demoShareAEpisodes()[4]],
        );
        final untouched = EpisodeVersionGrouper.groupSource(unique);
        expect(untouched, hasLength(1));
        expect(identical(untouched.single, unique), isTrue);

        final grouped = EpisodeVersionGrouper.groupSource(
          PlaySource(name: '夸克网盘', episodes: _demoShareAEpisodes()),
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
          ..._demoShareAEpisodes(),
          _episode('预告片.mp4', '花絮/预告片.mp4'),
        ];
        final groups = EpisodeVersionGrouper.groupSource(
          PlaySource(name: '夸克网盘', episodes: episodes),
        );
        expect(groups.map((g) => g.name).toList().last, '夸克网盘 · 其他');
        expect(groups.last.episodes.single.name, '预告片.mp4');
      },
    );

    test('prefers the original route and gives direct URLs priority', () {
      final vod = VodItem(
        id: 'demo',
        siteKey: 'demo_pan_site',
        siteName: '测试网盘站',
        title: '测试',
        playSources: [
          for (final route in ['A', 'B'])
            PlaySource(
              name: route,
              episodes: [
                for (final n in [1, 2])
                  PlayEpisode(name: '第0$n集', url: 'demo://$route/$n'),
              ],
            ),
        ],
      );
      final locate = EpisodeVersionGrouper.locateEpisode;
      expect(locate(vod, '第02集', preferredRouteIndex: 1), (
        routeIndex: 1,
        episodeIndex: 1,
      ));
      expect(
        locate(vod, '第01集', preferredRouteIndex: 1, episodeUrl: 'demo://B/2'),
        (routeIndex: 1, episodeIndex: 1),
      );
      expect(locate(vod, '', episodeUrl: 'demo://B/1'), (
        routeIndex: 1,
        episodeIndex: 0,
      ));
      expect(locate(vod, '第02集', preferredRouteIndex: 9), (
        routeIndex: 0,
        episodeIndex: 1,
      ));
    });

    test(
      'normalizes names on the saved route and never trusts a share URL alone',
      () {
        final vod = VodItem(
          id: 'demo',
          siteKey: 'demo_pan_site',
          siteName: '测试网盘站',
          title: '测试',
          playSources: [
            PlaySource(name: 'A', episodes: [_episode('S05E05', 'S05E05.mp4')]),
            PlaySource(
              name: 'B',
              episodes: [
                _episode('Show   S05E04.MKV', 'Show   S05E04.MKV'),
                _episode('S05E05.mkv', 'S05E05.mkv').copyWith(name: '第5集'),
              ],
            ),
          ],
        );
        final locate = EpisodeVersionGrouper.locateEpisode;
        expect(locate(vod, 'S05E05', preferredRouteIndex: 1), (
          routeIndex: 1,
          episodeIndex: 1,
        ));
        expect(locate(vod, ' show s05e04.mp4 ', preferredRouteIndex: 1), (
          routeIndex: 1,
          episodeIndex: 0,
        ));
        expect(
          locate(
            vod,
            's05e05',
            preferredRouteIndex: 1,
            episodeUrl: _demoShareAUrl,
          ),
          (routeIndex: 1, episodeIndex: 1),
        );
        expect(locate(vod, 'S05E09', episodeUrl: _demoShareAUrl), isNull);
      },
    );

    test(
      'locateEpisode maps a saved episode name to its new route/episode',
      () {
        final grouped = EpisodeVersionGrouper.groupSource(
          PlaySource(name: '夸克网盘', episodes: _demoShareAEpisodes()),
        );
        final vod = VodItem(
          id: 'demo-season-5',
          siteKey: 'demo_pan_site',
          siteName: '测试网盘站',
          title: '克拉克森的农场 第五季',
          playSources: grouped,
        );

        final located = EpisodeVersionGrouper.locateEpisode(
          vod,
          'Clarksons.Farm.S05E05.1080p.WEB.h26.mkv',
          preferredRouteIndex: 0,
          episodeUrl: _demoShareAUrl,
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
          id: 'demo-season-5',
          siteKey: 'demo_pan_site',
          siteName: '测试网盘站',
          title: '克拉克森的农场 第五季',
          playSources: [
            PlaySource(name: '夸克网盘', episodes: _demoShareAEpisodes()),
          ],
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
