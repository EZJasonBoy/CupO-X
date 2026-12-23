import 'dart:async';
import 'dart:io';

import 'package:cupo_x/core/models/live_models.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/player/live_channel_navigator.dart';
import 'package:cupo_x/core/player/mpv_error_classifier.dart';
import 'package:cupo_x/core/player/player_device_controls.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/device_profile.dart';
import 'package:cupo_x/ui/pages/player_page.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:cupo_x/ui/widgets/episode_picker_widgets.dart';
import 'package:cupo_x/ui/widgets/player_touch_gesture_layer.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart' as mk;
import 'package:shared_preferences/shared_preferences.dart';

const _groups = [
  LiveGroup(
    name: 'A',
    channels: [
      LiveChannel(name: '一', urls: ['one']),
    ],
  ),
  LiveGroup(name: 'empty'),
  LiveGroup(
    name: 'B',
    channels: [
      LiveChannel(name: '二', urls: ['two']),
    ],
  ),
];

const _vod = VodItem(
  id: 'sample',
  title: '离线',
  siteKey: 'local',
  siteName: 'local',
  playSources: [
    PlaySource(
      name: 'A',
      episodes: [
        PlayEpisode(name: '第一集', url: 'one'),
        PlayEpisode(name: '第二集', url: 'two'),
      ],
    ),
  ],
);

class _TestMpv extends Fake implements mk.NativePlayer {
  final pendingSeek = Completer<void>();
  int chapterReads = 0;
  final fallbackSeeks = <Duration>[];

  @override
  bool disposed = false;

  @override
  Future<String> getProperty(
    String property, {
    bool waitForInitialization = true,
  }) async {
    expect(property, 'chapter-list');
    if (++chapterReads == 1) throw AssertionError('property unavailable');
    return '[{"title":"正片","time":15}]';
  }

  @override
  Future<void> command(
    List<String> command, {
    bool waitForInitialization = true,
  }) => pendingSeek.future;

  @override
  Future<void> seek(Duration duration, {bool synchronized = true}) async {
    fallbackSeeks.add(duration);
  }

  @override
  Future<void> stop({
    bool open = false,
    bool notify = true,
    bool synchronized = true,
  }) async {}

  @override
  Future<void> dispose({bool synchronized = true}) async {
    disposed = true;
  }
}

class _OfflineSource extends SourceManager {
  _OfflineSource({required super.storage});
  final calls = <String>[];
  bool failPrefetch = false;

  @override
  Future<PlayableStream> resolveEpisodeStream(
    PlayEpisode episode, {
    String? siteKey,
    String? playFlag,
  }) async {
    calls.add(episode.url);
    if (failPrefetch && calls.length == 2) throw const HttpException('offline');
    return PlayableStream(url: 'file:///${episode.url}.mp4');
  }
}

Future<StorageService> _storage() async {
  SharedPreferences.setMockInitialValues({});
  return StorageService(
    preferences: await SharedPreferences.getInstance(),
    supportDirectory: Directory.systemTemp,
  );
}

Future<void> _showPlayer(WidgetTester tester, PlayerPage page) async {
  tester.view.physicalSize = const Size(1440, 900);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  addTearDown(page.sourceManager.dispose);
  await tester.pumpWidget(MaterialApp(theme: CupoTheme.build(), home: page));
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 200));
}

void main() {
  test('skip settings persist per show, merge, clamp, clear and evict the least recently updated', () async {
    final storage = await _storage();
    await storage.setVodSkipSettings('a', introSec: 800, outroSec: -1);
    expect(storage.getVodSkipSettings('a'), (introSec: 600, outroSec: 0));
    await storage.setVodSkipSettings('a', outroSec: 120);
    await storage.setVodSkipSettings('b', introSec: 25);
    final reopened = StorageService(
      preferences: await SharedPreferences.getInstance(),
    );
    expect(reopened.getVodSkipSettings('a'), (introSec: 600, outroSec: 120));
    await storage.clearVodSkipSettings('a');
    expect(storage.getVodSkipSettings('a'), (introSec: 0, outroSec: 0));
    expect(storage.getVodSkipSettings('b').introSec, 25);
    for (var i = 0; i < 119; i++) {
      await storage.setVodSkipSettings('item$i', introSec: 1);
    }
    await storage.setVodSkipSettings('b', outroSec: 800);
    await storage.setVodSkipSettings('last', outroSec: 9);
    expect(storage.getVodSkipSettings('item0').introSec, 0);
    expect(storage.getVodSkipSettings('item1').introSec, 1);
    expect(storage.getVodSkipSettings('b'), (introSec: 25, outroSec: 600));
  });

  test('intro respects resume and short clips, outro fires once for a following episode', () {
    int? intro(int pending, int duration) =>
        SkipIntroOutroPlanner.resolveAutoIntroSeekMs(
          introSec: 45,
          pendingSeekMs: pending,
          durationMs: duration,
        );
    expect(intro(2000, 60001), 45000);
    expect(intro(70000, 180000), isNull);
    expect(intro(0, 60000), isNull);
    bool outro(int pos, {bool next = true, bool done = false}) =>
        SkipIntroOutroPlanner.shouldTriggerOutroCountdown(
          outroSec: 20,
          positionMs: pos,
          durationMs: 90000,
          hasNextEpisode: next,
          alreadyTriggeredForEpisode: done,
        );
    expect(outro(69999), isFalse);
    expect(outro(70000), isTrue);
    expect(outro(80000, done: true), isFalse);
    expect(outro(90000, next: false), isFalse);
  });

  testWidgets(
    'chapter parsing keeps equal times in source order and drawer returns the chosen chapter',
    (tester) async {
      for (final raw in [null, '', '[', '{}']) {
        expect(MediaChapter.parseMpvChapterList(raw), isEmpty);
      }
      final chapters = MediaChapter.parseMpvChapterList(
        '[{"time":12.345,"title":"正片"},{"time":0},{"time":-2},{"time":1e999},{"time":12.345,"title":"同刻"}]',
      );
      expect(chapters.map((c) => (c.index, c.title, c.startMs)), [
        (1, '章节 2', 0),
        (0, '正片', 12345),
        (4, '同刻', 12345),
      ]);
      MediaChapter? chosen;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: PlayerEpisodeSheet(
              source: _vod.playSources.first,
              currentEpisodeIndex: 0,
              onSelectEpisode: (_) {},
              chapters: chapters,
              onSelectChapter: (chapter) => chosen = chapter,
            ),
          ),
        ),
      );
      await tester.tap(find.textContaining('正片'));
      expect(chosen?.startMs, 12345);
    },
  );

  test('prefetch accepts either threshold and ignores short clips, repeats and final episodes', () {
    bool start(int pos, int total, {bool next = true, bool started = false}) =>
        NextEpisodePrefetchState.shouldStartPrefetch(
          positionMs: pos,
          durationMs: total,
          hasNextEpisode: next,
          alreadyStartedForCurrent: started,
        );
    expect(start(0, 29999), isFalse);
    expect(start(149999, 300000), isFalse);
    expect(start(150000, 300000), isTrue);
    expect(start(1700000, 2000000), isTrue);
    expect(start(1699999, 2000000), isFalse);
    expect(start(150000, 300000, started: true), isFalse);
    expect(start(150000, 300000, next: false), isFalse);
  });

  test('prefetch ignores late success/failure and consumes only a matching route, episode and URL', () {
    final state = NextEpisodePrefetchState<String>();
    int? begin() =>
        state.beginPrefetch(routeIndex: 1, episodeIndex: 2, episodeUrl: 'ep');
    bool finish(int generation, [String url = 'ep']) => state.completePrefetch(
      generation: generation,
      routeIndex: 1,
      episodeIndex: 2,
      episodeUrl: url,
      value: 'ready',
    );
    String? take([int route = 1, int episode = 2, String url = 'ep']) =>
        state.takeIfMatches(
          routeIndex: route,
          episodeIndex: episode,
          episodeUrl: url,
        );
    final old = begin()!;
    expect(begin(), isNull);
    state.clear();
    final current = begin()!;
    expect(finish(old), isFalse);
    state.failPrefetch(generation: old);
    expect(finish(current, 'other'), isFalse);
    expect(finish(current), isTrue);
    expect(begin(), isNull);
    expect(take(0), isNull);
    expect(take(1, 3), isNull);
    expect(take(1, 2, 'other'), isNull);
    expect(take(), 'ready');
    expect(take(), isNull);
    state.failPrefetch(generation: begin()!);
    expect(take(), isNull);
    expect(begin(), isNotNull);
  });

  test('held arrows accelerate at repeats 5 and 10 and reset on release', () {
    final stepper = SeekRepeatAccelerator();
    expect(stepper.nextStepSeconds(isRepeat: false), 10);
    expect(List.generate(11, (_) => stepper.nextStepSeconds(isRepeat: true)), [
      10,
      10,
      10,
      10,
      20,
      20,
      20,
      20,
      20,
      30,
      30,
    ]);
    stepper.reset();
    expect(stepper.nextStepSeconds(isRepeat: true), 10);
  });

  testWidgets(
    'live digits handle keypad, one-based groups, timeout, OK, overflow and Back',
    (tester) async {
      expect(LiveChannelNavigator.digitFromKey(LogicalKeyboardKey.digit0), 0);
      expect(LiveChannelNavigator.digitFromKey(LogicalKeyboardKey.numpad9), 9);
      expect(
        LiveChannelNavigator.digitFromKey(LogicalKeyboardKey.keyA),
        isNull,
      );
      expect(LiveChannelNavigator.findByChannelNumber(_groups, 0), isNull);
      expect(
        LiveChannelNavigator.findByChannelNumber(_groups, 2)?.groupIndex,
        2,
      );
      expect(LiveChannelNavigator.findByChannelNumber(_groups, 3), isNull);
      final numbers = <int>[];
      final buffer = LiveDigitInputBuffer(onCommit: numbers.add);
      buffer.pushDigit(1);
      await tester.pump(const Duration(seconds: 1));
      buffer.pushDigit(2);
      expect(buffer.digits, '12');
      await tester.pump(const Duration(milliseconds: 1199));
      expect(numbers, isEmpty);
      await tester.pump(const Duration(milliseconds: 1));
      expect(numbers, [12]);
      for (final digit in [1, 2, 3, 4, 5]) {
        buffer.pushDigit(digit);
      }
      expect(buffer.commitNow(), 5);
      buffer.pushDigit(8);
      buffer.clear();
      await tester.pump(const Duration(seconds: 2));
      expect(numbers, [12, 5]);
      expect(buffer.hasDigits, isFalse);
      buffer.dispose();
    },
  );

  testWidgets(
    'locked mobile layer handles only taps, long press restores on release, cancellation and dispose',
    (tester) async {
      CupoDeviceProfile.debugOverrideIsMobileTouch = true;
      addTearDown(() => CupoDeviceProfile.debugOverrideIsMobileTouch = null);
      final events = <String>[];
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(PlayerDeviceControls.defaultChannel, (
        call,
      ) async {
        if (call.method.startsWith('set')) events.add(call.method);
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(
          PlayerDeviceControls.defaultChannel,
          null,
        ),
      );
      Widget layer(bool locked) => MaterialApp(
        home: Scaffold(
          body: PlayerTouchGestureLayer(
            locked: locked,
            allowLongPressSpeed: true,
            allowHorizontalSeek: true,
            totalDuration: const Duration(minutes: 5),
            onLongPressSpeedStart: () => events.add('start'),
            onLongPressSpeedEnd: () => events.add('end'),
            onTap: () => events.add('tap'),
            onDoubleTapDown: (_) => events.add('double'),
            onHorizontalSeekCommit: (_) => events.add('seek'),
          ),
        ),
      );
      await tester.pumpWidget(layer(true));
      const point = Offset(200, 250);
      await tester.tapAt(point);
      await tester.tapAt(point);
      await tester.dragFrom(point, const Offset(150, 0));
      await tester.dragFrom(point, const Offset(0, -120));
      await tester.dragFrom(const Offset(600, 250), const Offset(0, -120));
      await tester.longPressAt(point);
      expect(events, isNotEmpty);
      expect(events, everyElement('tap'));
      events.clear();
      await tester.pumpWidget(layer(false));
      await tester.longPressAt(const Offset(200, 12));
      expect(events, isEmpty);
      final capsule = find.byKey(const Key('player_long_press_speed_capsule'));
      for (final action in ['release', 'cancel', 'dispose']) {
        final gesture = await tester.startGesture(point);
        await tester.pump(const Duration(milliseconds: 600));
        expect(capsule, findsOneWidget);
        expect(events, ['start']);
        if (action == 'release') {
          await gesture.up();
        } else if (action == 'cancel') {
          await gesture.cancel();
        } else {
          await tester.pumpWidget(const SizedBox.shrink());
          await gesture.up();
        }
        await tester.pump();
        expect(capsule, findsNothing);
        expect(events, ['start', 'end']);
        events.clear();
      }
    },
  );

  test(
    'mpv distinguishes precise and fast seeks and reports the active decoder',
    () {
      expect(
        MpvNativeConfig.buildSeekCommand(
          const Duration(milliseconds: 12345),
          exact: true,
        ),
        ['seek', '12.345', 'absolute+exact'],
      );
      expect(
        MpvNativeConfig.buildSeekCommand(
          const Duration(seconds: 10),
          exact: false,
        ),
        ['seek', '10.000', 'absolute+keyframes'],
      );
      expect(
        MpvNativeConfig.buildSeekCommand(
          const Duration(seconds: -1),
          exact: true,
        )[1],
        '0.000',
      );
      for (final backend in [null, '', 'no', 'none', 'auto']) {
        expect(MpvNativeConfig.formatHwdecBadge(backend), '软解');
      }
      for (final backend in [
        'videotoolbox',
        'mediacodec',
        'd3d11va',
        'vaapi',
      ]) {
        expect(MpvNativeConfig.formatHwdecBadge(backend), '硬解');
      }
    },
  );

  testWidgets(
    'audio focus uses the controls channel and removes the loss handler on exit',
    (tester) async {
      const controls = PlayerDeviceControls();
      const channel = PlayerDeviceControls.defaultChannel;
      final messenger = tester.binding.defaultBinaryMessenger;
      final calls = <String>[];
      final losses = <bool>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call.method);
        return call.method == 'requestAudioFocus' ? true : null;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      controls.setAudioFocusLostHandler(
        ({required isTransient}) => losses.add(isTransient),
      );
      expect(await controls.requestAudioFocus(), isTrue);
      Future<void> lost(Object? args) async {
        await messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall('onAudioFocusLost', args)),
          (_) {},
        );
      }

      await lost({'transient': true});
      await lost({'transient': false});
      await lost(null);
      await lost('unexpected');
      controls.setAudioFocusLostHandler(null);
      await lost(null);
      await controls.abandonAudioFocus();
      expect(losses, [true, false, false, false]);
      expect(calls, ['requestAudioFocus', 'abandonAudioFocus']);
    },
  );

  testWidgets(
    'mobile lock fades, a tap reveals unlock and restores the controls',
    (tester) async {
      CupoDeviceProfile.debugOverrideIsMobileTouch = true;
      addTearDown(() => CupoDeviceProfile.debugOverrideIsMobileTouch = null);
      await _showPlayer(
        tester,
        PlayerPage.vod(
          sourceManager: _OfflineSource(storage: await _storage()),
          vod: _vod,
          testDisableNativePlayer: true,
        ),
      );
      final layer = find.byType(PlayerTouchGestureLayer);
      await tester.tap(find.byKey(const Key('player_lock_btn')));
      await tester.pump();
      expect(tester.widget<PlayerTouchGestureLayer>(layer).locked, isTrue);
      final unlock = find.byKey(const Key('player_unlock_btn')).hitTestable();
      expect(unlock, findsOneWidget);
      await tester.pump(const Duration(seconds: 3));
      await tester.pump(const Duration(milliseconds: 200));
      expect(unlock, findsNothing);
      await tester.tap(layer);
      await tester.pump();
      await tester.tap(unlock);
      await tester.pump();
      expect(tester.widget<PlayerTouchGestureLayer>(layer).locked, isFalse);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'intro decision survives duration updates and desktop controls change speed and delay',
    (tester) async {
      final storage = await _storage();
      await storage.setVodSkipSettings(_vod.vodKey, introSec: 60);
      await _showPlayer(
        tester,
        PlayerPage.vod(
          sourceManager: _OfflineSource(storage: storage),
          vod: _vod,
          testDisableNativePlayer: true,
        ),
      );
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugPlayback(state, duration: const Duration(minutes: 5));
      await tester.pump();
      expect(find.text('已跳过片头 01:00'), findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      PlayerPage.debugPlayback(state, duration: const Duration(seconds: 301));
      await tester.pump();
      expect(find.text('已跳过片头 01:00'), findsNothing);
      await tester.sendKeyEvent(LogicalKeyboardKey.bracketRight);
      await tester.pump();
      expect(find.text('倍速 1.25x'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyZ);
      await tester.pump();
      expect(find.text('字幕延迟 -0.5s'), findsOneWidget);
      await tester.tap(find.text('1.25x'));
      await tester.pumpAndSettle();
      expect(find.text('片头 01:00'), findsOneWidget);
      await tester.tap(find.text('清除'));
      await tester.pumpAndSettle();
      expect(storage.getVodSkipSettings(_vod.vodKey).introSec, 0);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'unknown duration cannot save an outro and an empty subtitle list stays off',
    (tester) async {
      final storage = await _storage();
      await _showPlayer(
        tester,
        PlayerPage.vod(
          sourceManager: _OfflineSource(storage: storage),
          vod: _vod,
          testDisableNativePlayer: true,
        ),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.keyS);
      await tester.pump();
      expect(find.text('无可用字幕轨'), findsOneWidget);
      await tester.tap(find.text('1.0x'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('设片尾'));
      await tester.pumpAndSettle();
      expect(find.text('请等待视频时长加载'), findsOneWidget);
      expect(storage.getVodSkipSettings(_vod.vodKey).outroSec, 0);
      PlayerPage.debugPlayback(
        tester.state(find.byType(PlayerPage)),
        duration: const Duration(minutes: 2),
        position: const Duration(seconds: 89),
      );
      await tester.tap(find.text('1.0x'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('设片尾'));
      await tester.pumpAndSettle();
      expect(storage.getVodSkipSettings(_vod.vodKey).outroSec, 31);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'mpv retries chapters once, refreshes the open drawer and drops a late seek failure',
    (tester) async {
      await _showPlayer(
        tester,
        PlayerPage.vod(
          sourceManager: _OfflineSource(storage: await _storage()),
          vod: _vod,
          testDisableNativePlayer: true,
        ),
      );
      final mpv = _TestMpv();
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugPlayback(
        state,
        player: mk.Player(platformPlayer: mpv),
        duration: const Duration(minutes: 5),
      );
      await tester.pump();
      await tester.tap(find.byKey(const Key('player_osd_drawer_btn')));
      await tester.pumpAndSettle();
      expect(find.textContaining('正片'), findsNothing);
      PlayerPage.debugPlayback(state, position: const Duration(seconds: 1));
      await tester.pumpAndSettle();
      PlayerPage.debugPlayback(state, position: const Duration(seconds: 2));
      await tester.pump();
      expect(mpv.chapterReads, 2);
      await tester.tap(find.textContaining('正片'));
      await tester.pumpAndSettle();
      await tester.pumpWidget(const SizedBox.shrink());
      expect(mpv.disposed, isTrue);
      mpv.pendingSeek.completeError(AssertionError('disposed'));
      await tester.pump();
      expect(mpv.fallbackSeeks, isEmpty);
    },
  );

  for (final mode in ['confirm', 'cancel', 'timeout after failed prefetch']) {
    testWidgets('VOD prefetch and outro countdown: $mode', (tester) async {
      final storage = await _storage();
      await storage.setVodSkipSettings(_vod.vodKey, outroSec: 15);
      final manager = _OfflineSource(storage: storage)
        ..failPrefetch = mode.startsWith('timeout');
      await _showPlayer(
        tester,
        PlayerPage.vod(
          sourceManager: manager,
          vod: _vod,
          testDisableNativePlayer: true,
        ),
      );
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugPlayback(
        state,
        duration: const Duration(minutes: 5),
        position: const Duration(seconds: 150),
      );
      await tester.pump();
      expect(manager.calls, ['one', 'two']);
      expect(find.text('立即播放'), findsNothing);
      PlayerPage.debugPlayback(state, position: const Duration(seconds: 285));
      await tester.pump();
      expect(find.text('5s 后播放下一集：第二集'), findsOneWidget);
      if (mode == 'cancel') {
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        PlayerPage.debugPlayback(state, position: const Duration(seconds: 290));
        await tester.pump();
        expect(find.text('立即播放'), findsNothing);
        PlayerPage.debugPlayback(state, completed: true);
        await tester.pump();
        expect(find.text('5s 后播放下一集：第二集'), findsOneWidget);
        await tester.pump(const Duration(seconds: 1));
        PlayerPage.debugPlayback(state, completed: true);
        await tester.pump();
        expect(find.text('4s 后播放下一集：第二集'), findsOneWidget);
        await tester.tap(find.text('取消'));
        PlayerPage.debugPlayback(state, completed: true);
      } else if (mode == 'confirm') {
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      } else {
        await tester.pump(const Duration(seconds: 4));
        expect(find.text('1s 后播放下一集：第二集'), findsOneWidget);
      }
      await tester.pump(const Duration(seconds: 5));
      await tester.pump();
      expect(find.text('立即播放'), findsNothing);
      expect(
        find.text(mode == 'cancel' ? '离线 · 第一集' : '离线 · 第二集'),
        findsOneWidget,
      );
      expect(manager.calls, ['one', 'two', if (manager.failPrefetch) 'two']);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  for (final error in [true, false]) {
    testWidgets('live digits respect ${error ? "error card" : "OSD"} focus', (
      tester,
    ) async {
      final opened = <String>[];
      await _showPlayer(
        tester,
        PlayerPage.live(
          sourceManager: _OfflineSource(storage: await _storage()),
          liveGroups: _groups,
          testDisableNativePlayer: true,
          testOnLiveOpen: (url) async {
            opened.add(url);
            if (error) throw const HttpException('offline');
          },
        ),
      );
      if (error) {
        expect(find.byKey(const Key('player_error_card')), findsOneWidget);
      } else {
        for (final key in [
          LogicalKeyboardKey.keyA,
          LogicalKeyboardKey.keyS,
          LogicalKeyboardKey.keyZ,
        ]) {
          await tester.sendKeyEvent(key);
          await tester.pump();
          expect(find.text('无可用音轨'), findsNothing);
          expect(find.text('无可用字幕轨'), findsNothing);
          expect(find.text('字幕已关闭'), findsNothing);
          expect(find.textContaining('字幕延迟'), findsNothing);
        }
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      }
      await tester.pumpAndSettle();
      final focus = FocusManager.instance.primaryFocus!;
      expect(focus.debugLabel, isNot('PlayerRoot'));
      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      await tester.pump();
      expect(FocusManager.instance.primaryFocus, same(focus));
      expect(find.byKey(const Key('player_live_digit_osd')), findsNothing);
      await tester.pump(const Duration(milliseconds: 1200));
      expect(opened, ['one']);
      await tester.pumpWidget(const SizedBox.shrink());
    });
  }

  testWidgets(
    'live player displays digits, cancels on back and switches immediately on OK',
    (tester) async {
      final opened = <String>[];
      await _showPlayer(
        tester,
        PlayerPage.live(
          sourceManager: _OfflineSource(storage: await _storage()),
          liveGroups: _groups,
          testDisableNativePlayer: true,
          testOnLiveOpen: (url) async => opened.add(url),
        ),
      );
      await tester.sendKeyEvent(LogicalKeyboardKey.digit2);
      await tester.pump();
      expect(find.text('CH 2'), findsOneWidget);
      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.pump(const Duration(seconds: 2));
      expect(find.byKey(const Key('player_live_digit_osd')), findsNothing);
      expect(opened, ['one']);
      await tester.sendKeyEvent(LogicalKeyboardKey.numpad2);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(opened, ['one', 'two']);
      await tester.sendKeyEvent(LogicalKeyboardKey.digit9);
      await tester.pump(const Duration(milliseconds: 1200));
      expect(find.text('未找到频道 9'), findsOneWidget);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
