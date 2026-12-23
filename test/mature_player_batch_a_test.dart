import 'dart:convert';
import 'dart:io';

import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/cloud/pan_resolver.dart';
import 'package:cupo_x/core/cloud/quark_drive.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/player/mpv_error_classifier.dart';
import 'package:cupo_x/core/player/subtitle_support.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/ui/pages/player_page.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Loopback extends HttpOverrides {}

class _OfflineQuark extends QuarkDriveEngine {
  final calls = <(String, String)>[];

  @override
  Future<PlayableStream> resolveDirectStream({
    required String pwdId,
    required String passcode,
    required String fid,
    required String shareFidToken,
    required String fileName,
    required String cookie,
    String stoken = '',
    Future<void> Function(String updatedCookie)? onCookieUpdated,
  }) async {
    calls.add((stoken, shareFidToken));
    return PlayableStream(url: 'https://example.test/$fid/${calls.length}');
  }
}

class _OfflineSource extends SourceManager {
  _OfflineSource({required super.storage});
  final calls = <(PlayEpisode, String?, String?)>[];

  @override
  Future<PlayableStream> resolveEpisodeStream(
    PlayEpisode episode, {
    String? siteKey,
    String? playFlag,
  }) async {
    calls.add((episode, siteKey, playFlag));
    if (playFlag == 'A') throw const HttpException('HTTP error 502');
    return PlayableStream(url: 'https://example.test/${episode.url}.mp4');
  }
}

Future<StorageService> _storage() async {
  SharedPreferences.setMockInitialValues({});
  return StorageService(
    preferences: await SharedPreferences.getInstance(),
    supportDirectory: Directory.systemTemp,
  );
}

void main() {
  test('HLS and DASH use the path and recognize streaming API playlists', () {
    for (final url in ['a.M3U8?q=1', '/api/streaming?type=M3U8_AUTO']) {
      expect(LocalStreamProxy.isHlsPlaylistUrl(url), isTrue);
      expect(LocalStreamProxy.isDashManifestUrl(url), isFalse);
      expect(LocalStreamProxy.isPlaylistUrl(url), isTrue);
    }
    const dash = 'https://example.test/video.MPD?source=x.m3u8';
    expect(LocalStreamProxy.isHlsPlaylistUrl(dash), isFalse);
    expect(LocalStreamProxy.isDashManifestUrl(dash), isTrue);
    expect(LocalStreamProxy.isPlaylistUrl(dash), isTrue);
    expect(LocalStreamProxy.isPlaylistUrl('video.mp4?file=x.mpd'), isFalse);
  });

  test(
    'DASH loopback serves exact XML, rejects HTML and preserves HTTP errors',
    () => HttpOverrides.runWithHttpOverrides(() async {
      const mpd =
          '<?xml version="1.0"?>\n<MPD xmlns="urn:mpeg:dash:schema:mpd:2011"><Period id="一"/></MPD>';
      final origin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      origin.listen((request) async {
        final response = request.response;
        final path = request.uri.path;
        if (path == '/redirect') {
          await response.redirect(request.uri.resolve('/xml.mpd'));
          return;
        }
        if (path == '/gone.mpd') response.statusCode = HttpStatus.gone;
        response.headers.set(HttpHeaders.contentTypeHeader, switch (path) {
          '/html.mpd' => 'text/html',
          '/xml.mpd' => 'application/xml',
          _ => 'application/dash+xml',
        });
        response.add(
          utf8.encode(path == '/html.mpd' ? '<html>error</html>' : mpd),
        );
        await response.close();
      });
      final proxy = LocalStreamProxy();
      addTearDown(proxy.dispose);
      final client = HttpClient();
      addTearDown(() => client.close(force: true));
      for (final (path, status) in const [
        ('dash.mpd', 200),
        ('xml.mpd', 200),
        ('redirect', 200),
        ('html.mpd', 502),
        ('gone.mpd', 410),
      ]) {
        final url = await proxy.registerStream(
          upstreamUrl: 'http://127.0.0.1:${origin.port}/$path',
          headers: const {'Accept': '*/*'},
        );
        if (path.endsWith('.mpd')) {
          expect(url.path, matches(r'^/s/[^/]+/manifest\.mpd$'));
        }
        final response = await (await client.getUrl(url)).close();
        expect(response.statusCode, status, reason: path);
        final bytes = await response.expand((chunk) => chunk).toList();
        if (status == 200) {
          expect(
            response.headers.contentType?.mimeType,
            'application/dash+xml',
          );
          expect(response.headers.value('cache-control'), 'no-store');
          expect(response.contentLength, utf8.encode(mpd).length);
          expect(bytes, utf8.encode(mpd));
        }
      }
    }, _Loopback()),
  );

  test(
    'prepareStreamForPlayback proxies only authenticated enabled playlists',
    () async {
      final resolver = PanResolver(storage: StorageService());
      addTearDown(resolver.streamProxy.dispose);
      for (final ext in ['mpd', 'm3u8']) {
        final url = 'https://example.test/media.$ext';
        for (final (enabled, authenticated) in const [
          (false, true),
          (true, false),
          (true, true),
        ]) {
          final headers = authenticated
              ? {'cookie': 'fixture'}
              : <String, String>{};
          final result = await resolver.prepareStreamForPlayback(
            url: url,
            headers: headers,
            qualityLabel: 'HD',
            useLocalProxy: enabled,
          );
          expect(result.isProxied, enabled && authenticated);
          if (result.isProxied) {
            expect(result.headers, isEmpty);
            expect(result.proxyToken, isNotEmpty);
            expect(
              Uri.parse(result.url).path,
              ext == 'mpd'
                  ? '/s/${result.proxyToken}/manifest.mpd'
                  : '/hls.m3u8',
            );
          } else {
            expect(result.url, url);
            expect(result.headers, headers);
          }
        }
      }
    },
  );

  test(
    'refresh admits startup expiry and mid-stream failures once per episode',
    () {
      final guard = DirectLinkRefreshGuard();
      bool can(
        String error, {
        int pos = 0,
        bool played = false,
        bool resolving = false,
        bool resolvable = true,
      }) => guard.canRefresh(
        error: error,
        isResolvableEpisode: resolvable,
        hasReceivedValidPlayback: played,
        positionMs: pos,
        isRefreshing: resolving,
      );
      for (final error in [
        '401',
        '403',
        '410',
        'unauthorized',
        'forbidden',
        'gone',
        'expired',
        'invalid token',
      ]) {
        expect(can(error), isTrue, reason: error);
      }
      for (final error in [
        'end of file',
        'connection reset',
        'HTTP error 502',
        'server returned 404',
      ]) {
        expect(can(error, pos: 2000), isFalse);
        expect(can(error, pos: 2001), isTrue);
        expect(can(error, played: true), isTrue);
      }
      expect(can('buffering', pos: 5000), isFalse);
      expect(can('403', resolving: true), isFalse);
      expect(can('403', resolvable: false), isFalse);
      guard.markAttempt();
      expect(guard.attempts, 1);
      expect(can('403', pos: 8000), isFalse);
      expect(can('end of file', played: true), isFalse);
      guard.reset();
      expect(can('401'), isTrue);
    },
  );

  test('refresh re-resolves Quark without stale share state and keeps the file reference', () async {
    final storage = await _storage();
    await storage.setQuarkCookie('fixture');
    final quark = _OfflineQuark();
    final manager = SourceManager(
      storage: storage,
      panResolver: PanResolver(storage: storage, quarkDrive: quark),
    );
    addTearDown(manager.dispose);
    const episode = PlayEpisode(
      name: 'demo',
      url: 'https://pan.quark.cn/s/fixture',
      panProvider: 'quark',
      panFid: 'demo',
      panStoken: 'old',
      panFileToken: 'file',
    );
    final initial = await manager.resolveEpisodeStream(episode);
    final fresh = await manager.refreshEpisodeStream(episode);
    expect(fresh.url, isNot(initial.url));
    expect(quark.calls, [('old', 'file'), ('', 'file')]);
  });

  test(
    'site refresh retains Quark/UC file references and clears Baidu share data',
    () async {
      final manager = _OfflineSource(storage: await _storage());
      addTearDown(manager.dispose);
      for (final provider in ['quark', 'uc', 'baidu']) {
        final episode = PlayEpisode(
          name: 'demo',
          url: 'site-id',
          panProvider: provider,
          panFileToken: 'file',
          panStoken: 'old',
        );
        await manager.refreshEpisodeStream(
          episode,
          siteKey: 'site',
          playFlag: 'B',
        );
        final (fresh, site, route) = manager.calls.last;
        expect((site, route), ('site', 'B'));
        expect(fresh.panStoken, isEmpty);
        expect(fresh.panFileToken, provider == 'baidu' ? '' : 'file');
      }
    },
  );

  test(
    'route failover wraps, skips empty routes and resets between episodes',
    () {
      final routes = VodRouteFailoverState()..reset(0);
      int? next(int current, {int? empty}) => routes.nextUntriedRoute(
        totalRoutes: 3,
        currentRouteIndex: current,
        isEligible: (i) => i != empty,
      );
      expect([next(0), next(1), next(2)], [1, 2, null]);
      routes.reset(1);
      expect([next(1), next(2), next(0)], [2, 0, null]);
      routes.reset(0);
      expect(next(0, empty: 1), 2);
      expect(next(2, empty: 1), isNull);
      routes.reset(0);
      routes.markTried(1);
      expect(next(0), 2);
    },
  );

  test('stored player preferences round trip and clamp', () async {
    final storage = await _storage();
    expect(storage.audioChannelMode, 'auto-safe');
    expect(storage.subtitleScale, 1);
    expect(storage.subtitleBottomMargin, 36);
    await storage.setPreferredAudioLang('yue');
    await storage.setPreferredSubtitleLang('en');
    await storage.setAudioChannelMode('stereo');
    await storage.setSubtitleScale(1.25);
    await storage.setSubtitleBottomMargin(64);
    final prefs = await SharedPreferences.getInstance();
    await prefs.reload();
    final saved = StorageService(preferences: prefs);
    expect(
      (saved.preferredAudioLang, saved.preferredSubtitleLang),
      ('yue', 'en'),
    );
    expect(
      (saved.audioChannelMode, saved.subtitleScale, saved.subtitleBottomMargin),
      ('stereo', 1.25, 64.0),
    );
    await storage.setAudioChannelMode('invalid');
    expect(saved.audioChannelMode, 'auto-safe');
    for (final (raw, scale, bottom) in [
      (-1.0, 0.75, 12.0),
      (200.0, 1.5, 120.0),
    ]) {
      await storage.setSubtitleScale(raw);
      await storage.setSubtitleBottomMargin(raw);
      expect(
        (saved.subtitleScale, saved.subtitleBottomMargin),
        (scale, bottom),
      );
    }
  });

  test(
    'language preferences ignore codec titles and avoid unsupported PGS',
    () {
      const subs = [
        SubtitleTrackDescriptor(title: '简体中文'),
        SubtitleTrackDescriptor(language: 'eng', codec: 'subrip'),
        SubtitleTrackDescriptor(language: 'jpn', codec: 'hdmv_pgs_subtitle'),
      ];
      int pick(String lang, {bool pgs = true}) =>
          SubtitleSupport.pickPreferredSubtitleIndex(
            subs,
            preferredLanguage: lang,
            supportsPgsDecoder: pgs,
          );
      expect(pick('en'), 1);
      expect(pick('ja'), 2);
      expect(pick('ja', pgs: false), 0);
      expect(pick('fr'), 0);
      const audio = [
        (id: '1', title: '广东话', language: 'chi'),
        (id: '2', title: '国语', language: 'zh'),
        (id: '3', title: 'AAC 5.1', language: 'eng'),
      ];
      int select(String lang) => SubtitleSupport.pickPreferredAudioIndex(
        audio,
        preferredLanguage: lang,
      );
      expect(
        [select('yue'), select('zh'), select('en'), select(''), select('ko')],
        [0, 1, 2, -1, -1],
      );
      for (final title in ['AAC 5.1', 'DTS-HD', 'Track 1']) {
        expect(SubtitleSupport.canonicalLanguageTag(title: title), isEmpty);
        expect(
          SubtitleSupport.canonicalLanguageTag(language: 'und', title: title),
          isEmpty,
        );
      }
      expect(
        SubtitleSupport.canonicalLanguageTag(language: 'und Track 1'),
        isEmpty,
      );
      expect(SubtitleSupport.canonicalLanguageTag(language: 'FR-fr'), 'fr');
      expect(
        SubtitleSupport.canonicalLanguageTag(language: 'ZH-hAnS'),
        'zh-Hans',
      );
    },
  );

  test('manual subtitles validate both the scheme and its target', () {
    for (final bad in [
      '',
      'sub.srt',
      'ftp://example.test/a',
      'http://',
      'https://',
      'file://',
      'https:///a.srt',
    ]) {
      expect(
        SubtitleSupport.parseManualSubtitleInput(bad).error,
        isNotEmpty,
        reason: bad,
      );
    }
    for (final input in [
      'HTTPS://example.test/a%20b.srt?x=1',
      'FILE:///tmp/a%20b.srt',
      '/tmp/a b.srt',
      r'C:\video\a b.srt',
    ]) {
      final parsed = SubtitleSupport.parseManualSubtitleInput(input);
      expect(parsed.isValid, isTrue);
      expect(parsed.title, 'a b.srt');
    }
    expect(
      SubtitleSupport.parseManualSubtitleInput('HTTPS://example.test/a')
          .uri
          ?.scheme,
      'https',
    );
    expect(
      SubtitleSupport.parseManualSubtitleInput('FILE:///tmp/a').uri?.scheme,
      'file',
    );
  });

  test('volume, delay, scale and mpv subtitle position bounds', () {
    expect([-1.0, 112.0, 160.0].map(SubtitleSupport.clampPlaybackVolume), [
      0,
      112,
      130,
    ]);
    expect([-40.0, 0.26, 40.0].map(SubtitleSupport.clampSubtitleDelay), [
      -30,
      0.3,
      30,
    ]);
    expect([-12.0, -0.16, 12.0].map(SubtitleSupport.clampAudioDelay), [
      -10,
      -0.2,
      10,
    ]);
    expect([0.1, 1.256, 2.0].map(SubtitleSupport.clampSubtitleScale), [
      0.75,
      1.26,
      1.5,
    ]);
    expect(
      [
        0.0,
        12.0,
        36.0,
        120.0,
        200.0,
      ].map(SubtitleSupport.subtitleBottomMarginToMpvSubPos),
      [98, 98, 93, 75, 75],
    );
  });

  test('mpv tuning uses custom values and clamps invalid properties', () {
    Map<String, String> config(String mode, double scale, int pos) =>
        MpvNativeConfig.buildProperties(
          cacheSecs: 60,
          demuxerMaxBytes: 100,
          demuxerBackBytes: 50,
          streamBufferBytes: 10,
          hardwareDecode: true,
          aspectOverride: 'no',
          keepAspect: 'yes',
          panscan: '0',
          audioChannels: mode,
          subtitleScale: scale,
          subtitlePos: pos,
        );
    final custom = config('stereo', 1.25, 85);
    expect(
      [
        custom['volume-max'],
        custom['audio-channels'],
        custom['sub-scale'],
        custom['sub-pos'],
      ],
      ['130', 'stereo', '1.25', '85'],
    );
    final invalid = config('other', 4, 0);
    expect(
      [invalid['audio-channels'], invalid['sub-scale'], invalid['sub-pos']],
      ['auto-safe', '1.50', '70'],
    );
  });

  testWidgets('failed resolution switches once and track tuning stays open', (
    tester,
  ) async {
    final storage = await _storage();
    final manager = _OfflineSource(storage: storage);
    addTearDown(manager.dispose);
    const episodes = [PlayEpisode(name: '第1集', url: 'episode1')];
    const vod = VodItem(
      id: 'vod',
      title: 'demo',
      siteKey: 'site',
      siteName: 'demo',
      playSources: [
        PlaySource(name: 'A', episodes: episodes),
        PlaySource(name: 'B', episodes: episodes),
      ],
    );
    tester.view.physicalSize = const Size(1440, 960);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.resetPhysicalSize);
    addTearDown(tester.view.resetDevicePixelRatio);
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: PlayerPage.vod(
          sourceManager: manager,
          vod: vod,
          testDisableNativePlayer: true,
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 200));
    expect(manager.calls.map((call) => call.$3), ['A', 'B']);
    expect(find.byKey(const ValueKey('player_error_card')), findsNothing);
    await tester.tap(find.byKey(const ValueKey('player_osd_tracks_btn')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 350));
    Future<void> tap(String label) async {
      final target = find.text(label);
      await tester.ensureVisible(target);
      await tester.pump(const Duration(milliseconds: 100));
      await tester.tap(target);
      await tester.pump(const Duration(milliseconds: 100));
    }

    await tap('立体声 2.0');
    expect(storage.audioChannelMode, 'stereo');
    await tap('+0.1s');
    await tap('0.1s · 归零');
    await tap('-10%');
    expect(find.text('90%'), findsOneWidget);
    for (var i = 0; i < 5; i++) {
      await tap('+10%');
    }
    expect(find.text('130%'), findsOneWidget);
    await tap('-0.5s');
    await tap('-0.5s · 归零');
    expect(find.text('0.0s · 归零'), findsNWidgets(2));
    await tap('1.25x');
    await tap('更高');
    expect(storage.subtitleScale, 1.25);
    expect(storage.subtitleBottomMargin, 96);
    expect(find.text('音轨与字幕'), findsOneWidget);
    await tester.pumpWidget(const SizedBox.shrink());
  });
}
