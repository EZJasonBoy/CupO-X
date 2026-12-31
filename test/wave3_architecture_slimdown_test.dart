import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cupo_x/core/cast/dlna_cast_service.dart';
import 'package:cupo_x/core/cloud/hls_playlist_rewriter.dart';
import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/cloud/stream_media_probe.dart';
import 'package:cupo_x/core/models/live_models.dart';
import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/player/player_backend_controller.dart';
import 'package:cupo_x/core/sources/catvod_js_engine.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/ui/pages/settings_page.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:cupo_x/ui/widgets/player/player_live_channel_sheet.dart';
import 'package:cupo_x/ui/widgets/player/player_overlays.dart';
import 'package:cupo_x/ui/widgets/player/player_quality_route_sheet.dart';
import 'package:cupo_x/ui/widgets/player/player_tracks_sheet.dart';
import 'package:cupo_x/ui/widgets/tv_focusable.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';

class _ScrollController extends ScrollController {
  int animations = 0;

  @override
  ScrollPosition createScrollPosition(
    ScrollPhysics physics,
    ScrollContext context,
    ScrollPosition? oldPosition,
  ) => _Position(
    physics: physics,
    context: context,
    oldPosition: oldPosition,
    onAnimate: () => animations++,
  );
}

class _Position extends ScrollPositionWithSingleContext {
  _Position({
    required super.physics,
    required super.context,
    super.oldPosition,
    required this.onAnimate,
  });
  final VoidCallback onAnimate;
  @override
  Future<void> animateTo(
    double to, {
    required Duration duration,
    required Curve curve,
  }) {
    onAnimate();
    return super.animateTo(to, duration: duration, curve: curve);
  }
}

Future<String> _serve(void Function(HttpRequest) handle) async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  server.listen(handle);
  return 'http://127.0.0.1:${server.port}';
}

Future<void> _sheet(WidgetTester tester, Widget child) async {
  await tester.pumpWidget(
    MaterialApp(theme: CupoTheme.build(), home: const Scaffold()),
  );
  unawaited(
    showModalBottomSheet<void>(
      context: tester.element(find.byType(Scaffold)),
      isScrollControlled: true,
      builder: (_) => child,
    ),
  );
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'Cast isolates mpv and EDR events and restores only unchanged media',
    () {
      const device = DlnaDevice(
        friendlyName: 'TV',
        host: '',
        port: 0,
        locationUrl: '',
        avTransportControlUrl: '',
      );
      final b = PlayerBackendCoordinator();
      expect(b.isMpvActive, isTrue);
      expect(b.acceptsMpvStreamEvents, isTrue);
      expect(b.activateAppleEdr(), isTrue);
      expect(b.isMpvActive, isFalse);
      expect(b.acceptsMpvStreamEvents, isFalse);
      expect(b.acceptsAppleEdrEvents, isTrue);
      b.enterCast(
        device: device,
        mode: CastDeliveryMode.direct,
        isAirPlay: true,
      );
      expect(b.activateAppleEdr(), isFalse);
      expect(b.isCastActive, isTrue);
      expect(b.acceptsAppleEdrEvents || b.acceptsMpvStreamEvents, isFalse);
      b.castBusy = b.castPlaying = true;
      b.castMessage = 'busy';
      expect(b.exitCast(), (
        restoredBackend: ActivePlayerBackend.appleEdr,
        needsLocalReopen: false,
      ));
      expect(b.castBusy || b.castPlaying || b.isAirPlay, isFalse);
      expect(b.castDevice, isNull);
      expect(b.castMessage, isEmpty);
      b.enterCast(device: device, mode: CastDeliveryMode.lanRelay);
      b.markLocalMediaChangedDuringCast();
      b.enterCast(device: device, mode: CastDeliveryMode.direct);
      expect(b.exitCast(), (
        restoredBackend: ActivePlayerBackend.mpv,
        needsLocalReopen: true,
      ));
      expect(b.acceptsMpvStreamEvents, isFalse);
      b.consumeLocalMediaChanged();
      expect(b.acceptsMpvStreamEvents, isTrue);
      b.activateAppleEdr();
      b.enterCast(device: device, mode: CastDeliveryMode.direct);
      b.deactivateAppleEdrToMpv();
      expect(b.isCastActive, isTrue);
      expect(b.exitCast().restoredBackend, ActivePlayerBackend.mpv);
    },
  );

  test('PNG, TS and split Dolby Vision records match proxy delegates', () {
    const png = [137, 80, 78, 71, 13, 10, 26, 10];
    final mp4 = Uint8List.fromList([
      0,
      0,
      0,
      24,
      ...'ftypisom'.codeUnits,
      ...Uint8List(12),
    ]);
    final wrapped = Uint8List.fromList([...png, ...mp4]);
    final detected = StreamMediaProbe.detectCamouflageHeader(wrapped);
    expect(detected.headerOffset, 8);
    expect(detected.contentType, 'video/mp4');
    expect(
      LocalStreamProxy.detectCamouflageHeader(wrapped).headerOffset,
      detected.headerOffset,
    );
    expect(StreamMediaProbe.detectContainerFromNetBytes(mp4), 'mp4');
    expect(LocalStreamProxy.detectContainerFromNetBytes(mp4), 'mp4');
    final ts = Uint8List(188 * 5);
    for (var i = 0; i < ts.length; i += 188) {
      ts[i] = 0x47;
    }
    final segment = Uint8List.fromList([...png, ...ts]);
    expect(StreamMediaProbe.stripCamouflageTsSegment(segment).bytes, ts);
    expect(LocalStreamProxy.stripCamouflageTsSegment(segment).bytes, ts);
    for (final profile in [5, 8]) {
      for (final container in ['mp4', 'mkv']) {
        final record = Uint8List.fromList([
          if (container == 'mp4') ...[
            0,
            0,
            0,
            32,
            ...'dvcC'.codeUnits,
          ] else ...[
            0x41,
            0xed,
            0x98,
          ],
          1,
          0,
          profile << 1,
          0x35,
          ...Uint8List(20),
        ]);
        expect(StreamMediaProbe.detectDoviProfileFromBytes(record), profile);
        expect(LocalStreamProxy.detectDoviProfileFromBytes(record), profile);
        final probe = DoviStreamProbe();
        probe.inspect(0, record.sublist(0, 5), record.length, container);
        expect(probe.profile, isNull);
        probe.inspect(5, record.sublist(5), record.length, container);
        expect(probe.profile, profile);
      }
    }
  });

  test('HLS master and media resolve key, map, segments and skip pre-roll', () {
    final base = Uri.parse('https://example.invalid/v/index.m3u8');
    String rewrite(String content) {
      final result = HlsPlaylistRewriter.rewriteM3u8Playlist(
        content,
        base,
        token: 't',
        port: 9090,
      );
      expect(
        LocalStreamProxy.rewriteM3u8Playlist(
          content,
          base,
          token: 't',
          port: 9090,
        ),
        result,
      );
      return result;
    }

    final master = rewrite(
      '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=12\nlow/child.m3u8',
    );
    final child = master.split('\n').last;
    expect(Uri.parse(child).path, '/hls.m3u8');
    expect(HlsPlaylistRewriter.tokenFromUrl(child), 't');
    expect(LocalStreamProxy.tokenFromUrl(child), 't');
    final media = rewrite('''#EXTM3U
#EXT-X-MEDIA-SEQUENCE:41
#EXTINF:1,
../ads/a.ts
#EXT-X-DISCONTINUITY
#EXT-X-KEY:METHOD=AES-128,URI="../key"
#EXT-X-MAP:URI="init.mp4"
#EXTINF:4,
movie.ts''');
    expect(media, contains('#EXT-X-MEDIA-SEQUENCE:42'));
    expect(media, isNot(contains('DISCONTINUITY')));
    final targets = RegExp(r'http://[^"\s]+').allMatches(media).map((m) {
      final uri = Uri.parse(m[0]!);
      expect(uri.path, '/hls/seg');
      return utf8.decode(base64Url.decode(uri.queryParameters['u']!));
    });
    expect(
      targets,
      ['../key', 'init.mp4', 'movie.ts'].map((p) => base.resolve(p).toString()),
    );
  });

  group('Loopback integration', () {
    setUp(() {
      final previous = HttpOverrides.current;
      HttpOverrides.global = null;
      addTearDown(() => HttpOverrides.global = previous);
    });

    test(
      'Injected clock expires real transfer samples and both failed mirrors',
      () async {
        var now = DateTime.utc(2025);
        final proxy = LocalStreamProxy(
          clock: () => now,
          probeReadBytes: 1024,
          firstChunkSize: 8192,
          chunkSize: 8192,
        );
        addTearDown(proxy.dispose);
        final failures = <String>[];
        final data = Uint8List(16384);
        final host = await _serve((request) async {
          final response = request.response;
          if (request.uri.path != '/ok.mp4') {
            failures.add(request.uri.path);
            response.statusCode = 503;
            response.headers.contentType = ContentType.text;
          } else {
            final range = RegExp(r'bytes=(\d+)-(\d+)')
                .firstMatch(request.headers.value('range')!)!;
            final start = int.parse(range[1]!);
            final end = int.parse(range[2]!).clamp(0, data.length - 1);
            response.statusCode = 206;
            response.headers.set('content-type', 'video/mp4');
            response.headers.set(
              'content-range',
              'bytes $start-$end/${data.length}',
            );
            response.contentLength = end - start + 1;
            response.add(data.sublist(start, end + 1));
          }
          await response.close();
        });
        final failed = await proxy.registerStream(
          upstreamUrl: '$host/a.mp4',
          mirrorUrls: ['$host/b.mp4'],
          headers: const {},
        );
        final id = LocalStreamProxy.tokenFromUrl('$failed')!;
        await proxy.probeStream(id);
        expect(failures, ['/a.mp4', '/b.mp4']);
        expect(proxy.hasHealthyMirror(id), isFalse);
        final ok = await proxy.registerStream(
          upstreamUrl: '$host/ok.mp4',
          headers: const {},
        );
        final client = HttpClient();
        addTearDown(() => client.close(force: true));
        final request = await client.getUrl(ok);
        request.headers.set('range', 'bytes=0-');
        final response = await request.close();
        expect(
          await response.fold<int>(0, (sum, chunk) => sum + chunk.length),
          data.length,
        );
        final token = LocalStreamProxy.tokenFromUrl('$ok');
        expect(proxy.getStats(token).bytesPerSecond, greaterThan(0));
        now = now.add(const Duration(milliseconds: 3001));
        expect(proxy.getStats(token).bytesPerSecond, 0);
        expect(proxy.hasHealthyMirror(id), isFalse);
        now = now.add(const Duration(seconds: 3));
        expect(proxy.hasHealthyMirror(id), isTrue);
      },
    );

    test(
      'LRU releases idle contexts and protects a concurrent spider request',
      () async {
        final started = Completer<void>();
        final finish = Completer<void>();
        addTearDown(() {
          if (!finish.isCompleted) finish.complete();
        });
        final host = await _serve((req) async {
          if (req.uri.path == '/wait') {
            started.complete();
            await finish.future;
            req.response.write('{"list":[]}');
          } else if (req.uri.path.startsWith('/dep')) {
            req.response.write('export function value() { return 1; }');
          } else {
            req.response.write("""
import { value } from './dep${req.uri.path.substring(2)}';
let base = '';
async function init(ext) { base = ext; }
async function search(wd, quick, pg) {
  const r = await req(base + '/wait', {});
  return r.content;
}
export function __JS_SPIDER__() { return { init: init, search: search }; }
""");
          }
          await req.response.close();
        });
        final engine = CatVodJsEngine(
          runtimeMode: CatVodJsRuntimeMode.dartFallback,
          maxSessions: 2,
          maxModuleSourceCacheEntries: 2,
        );
        addTearDown(engine.dispose);
        SiteConfig site(int n) => SiteConfig(
          key: 'S$n',
          name: 'S$n',
          type: SiteType.catvodJs,
          apiUrl: '$host/s$n.js',
          ext: host,
        );
        List<String> keys() =>
            engine.cachedSessionKeys.map((k) => k.split('|').first).toList();
        for (final n in [1, 2, 1, 3]) {
          await engine.ensureInitialized(site(n));
        }
        expect(keys(), ['S1', 'S3']);
        expect(engine.activeSessionCount, 2);
        expect(engine.fallbackContextCount, 2);
        for (final n in [1, 2, 1, 3]) {
          await engine.bundleSpiderScript('$host/dep$n.js');
        }
        expect(engine.cachedModuleSourceKeys, [
          '$host/dep1.js',
          '$host/dep3.js',
        ]);
        expect(engine.moduleSourceCacheCount, 2);
        final pending = engine.search(site(1), 'x');
        await started.future.timeout(const Duration(seconds: 5));
        await engine.ensureInitialized(site(3));
        await engine.ensureInitialized(site(2));
        expect(keys(), ['S1', 'S2']);
        finish.complete();
        expect(await pending, isEmpty);
        expect(engine.fallbackContextCount, 2);
      },
    );
  });

  testWidgets(
    'Track controls repaint immediately and select the requested track',
    (tester) async {
      var volume = 90.0;
      int? selected;
      await _sheet(
        tester,
        PlayerTracksSheet(
          isAppleEdr: false,
          audioTracks: const [(id: 'a', label: 'Original')],
          subTracks: const [],
          activeAudioId: 'a',
          effectiveSubId: null,
          subtitlesDisabled: false,
          readSettings: () => (
            channel: 'stereo',
            audioDelay: 0.0,
            volume: volume,
            subtitleDelay: 0.0,
            scale: 1.0,
            margin: 36.0,
          ),
          onSwitchToGpu: () {},
          onAudio: (i) => selected = i,
          onChannel: (_) {},
          onAudioDelay: (_) {},
          onAdjustVolume: (delta) => volume += delta,
          onDisableSubtitles: () {},
          onSubtitle: (_) {},
          onAttach: (_) async {},
          onSubtitleDelay: (_) {},
          onScale: (_) {},
          onMargin: (_) {},
        ),
      );
      expect(Focus.of(tester.element(find.text('Original'))).hasFocus, isTrue);
      await tester.tap(find.text('+10%'));
      await tester.pump();
      expect(find.text('100%'), findsOneWidget);
      await tester.tap(find.text('Original'));
      await tester.pumpAndSettle();
      expect(selected, 0);
    },
  );

  testWidgets('Quality selection and live group changes preserve TV targets', (
    tester,
  ) async {
    int? quality;
    await _sheet(
      tester,
      PlayerQualityRouteSheet(
        variants: const ['HD', 'UHD'],
        routes: const ['A', 'B'],
        selectedVariantIndex: 1,
        routeIndex: 0,
        onVariant: (i) => quality = i,
        onRoute: (_) {},
      ),
    );
    expect(find.byKey(const ValueKey('player_route_pill_0')), findsOneWidget);
    expect(Focus.of(tester.element(find.text('UHD'))).hasFocus, isTrue);
    await tester.tap(find.byKey(const ValueKey('player_variant_pill_0')));
    await tester.pumpAndSettle();
    expect(quality, 0);
    const channel = LiveChannel(name: 'News', urls: ['a', 'b']);
    (int, int)? selected;
    await _sheet(
      tester,
      PlayerLiveChannelSheet(
        liveGroups: const [
          LiveGroup(name: 'A', channels: [channel]),
          LiveGroup(name: 'B', channels: [channel]),
        ],
        groupIndex: 0,
        channelIndex: 0,
        lineIndex: 0,
        currentChannel: channel,
        onLine: (_) {},
        onChannel: (g, i) => selected = (g, i),
      ),
    );
    expect(find.byKey(const ValueKey('live_drawer_line_1')), findsOneWidget);
    expect(Focus.of(tester.element(find.text('News'))).hasFocus, isTrue);
    await tester.tap(find.byKey(const ValueKey('live_drawer_group_1')));
    await tester.pumpAndSettle();
    await tester.tap(find.byKey(const ValueKey('live_drawer_ch_1_0')));
    await tester.pumpAndSettle();
    expect(selected, (1, 0));
  });

  testWidgets('Error scope isolates retry and accepts remote select', (
    tester,
  ) async {
    final scope = FocusScopeNode();
    final primary = FocusNode();
    addTearDown(scope.dispose);
    addTearDown(primary.dispose);
    var retried = false;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Stack(
            children: [
              PlayerErrorOverlay(
                isLiveMode: false,
                errorMessage: 'Failed',
                needsCloudAuth: false,
                hasBackupLiveLines: false,
                hasLiveDrawer: false,
                showCloudBind: false,
                hasVodSwitchRoute: false,
                hasVodEpisodes: true,
                errorScopeNode: scope,
                errorPrimaryFocusNode: primary,
                onNextLine: () {},
                onLiveDrawer: () {},
                onRetry: () => retried = true,
                onNextChannel: () {},
                onBack: () {},
                onCloudBind: () {},
                onSwitchRoute: () {},
                onEpisodes: () {},
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('player_error_card')), findsOneWidget);
    expect(find.byKey(const ValueKey('vod_error_retry_btn')), findsOneWidget);
    expect(primary.hasPrimaryFocus, isTrue);
    expect(scope.hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump();
    expect(retried, isTrue);
  });

  testWidgets(
    'Standalone settings D-pad reveals ordinary and wrapped controls once',
    (tester) async {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = const Size(1080, 240);
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);
      addTearDown(CupoFocusNavigationTracker.reset);
      final manager = SourceManager(storage: StorageService());
      addTearDown(manager.dispose);
      final scroll = _ScrollController();
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: Scaffold(
            body: PrimaryScrollController(
              controller: scroll,
              automaticallyInheritForPlatforms: TargetPlatform.values.toSet(),
              child: SettingsPage(sourceManager: manager),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final quick = find.byKey(const ValueKey('settings_quick_lan_push'));
      final quickText = find
          .descendant(of: quick, matching: find.byType(Text))
          .first;
      final button = find.text('一键导入');
      Focus.of(tester.element(quickText)).requestFocus();
      await tester.pumpAndSettle();
      expect(tester.getCenter(button).dy, greaterThan(240));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
      await tester.pumpAndSettle();
      expect(Focus.of(tester.element(button)).hasFocus, isTrue);
      expect(tester.getCenter(button).dy, inInclusiveRange(0, 240));
      expect(scroll.animations, 1);
      expect(tester.getCenter(quick).dy, lessThan(0));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await tester.pumpAndSettle();
      expect(Focus.of(tester.element(quickText)).hasFocus, isTrue);
      expect(tester.getCenter(quick).dy, inInclusiveRange(0, 240));
      expect(scroll.animations, 2);
      expect(tester.takeException(), isNull);
    },
  );
}
