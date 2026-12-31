import 'dart:io';

import 'package:cupo_x/core/models/live_models.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/player/live_channel_navigator.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/device_profile.dart';
import 'package:cupo_x/ui/pages/player_page.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:cupo_x/ui/widgets/episode_picker_widgets.dart';
import 'package:cupo_x/ui/widgets/player_touch_gesture_layer.dart';
import 'package:cupo_x/ui/widgets/tv_focusable.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Source extends SourceManager {
  _Source({required super.storage});
  @override
  Future<PlayableStream> resolveEpisodeStream(
    PlayEpisode episode, {
    String? siteKey,
    String? playFlag,
  }) async => PlayableStream(
    url: 'file:///${episode.url}.mp4',
    variants: [
      for (final label in ['1080P', '4K'])
        StreamVariant(label: label, url: 'file:///${episode.url}-$label.mp4'),
    ],
  );
}

const _episodes = [
  PlayEpisode(name: '第一集', url: 'one'),
  PlayEpisode(name: '第二集', url: 'two'),
];
const _vod = VodItem(
  id: 'series',
  title: '离线',
  siteKey: 'local',
  siteName: 'local',
  playSources: [
    PlaySource(name: 'A', episodes: _episodes),
    PlaySource(name: 'B', episodes: _episodes),
  ],
);

Future<void> _open(
  WidgetTester tester, {
  VodItem vod = _vod,
  int index = 0,
  bool live = false,
  bool tv = true,
  bool hide = true,
}) async {
  CupoDeviceProfile.debugOverrideIsTv = tv;
  addTearDown(CupoDeviceProfile.resetForTesting);
  SharedPreferences.setMockInitialValues({});
  final source = _Source(
    storage: StorageService(
      preferences: await SharedPreferences.getInstance(),
      supportDirectory: Directory.systemTemp,
    ),
  );
  addTearDown(source.dispose);
  await tester.pumpWidget(
    MaterialApp(
      theme: CupoTheme.build(),
      home: const Scaffold(body: Text('首页')),
    ),
  );
  Navigator.of(tester.element(find.text('首页'))).push(
    MaterialPageRoute<void>(
      builder: (_) => live
          ? PlayerPage.live(
              sourceManager: source,
              liveGroups: const [
                LiveGroup(
                  name: '本地',
                  channels: [
                    LiveChannel(name: '频道一', urls: ['file:///one.ts']),
                    LiveChannel(name: '频道二', urls: ['file:///two.ts']),
                  ],
                ),
              ],
              testDisableNativePlayer: true,
            )
          : PlayerPage.vod(
              sourceManager: source,
              vod: vod,
              initialEpisodeIndex: index,
              testDisableNativePlayer: true,
            ),
    ),
  );
  await tester.pumpAndSettle();
  if (tv) expect(find.byKey(const Key('player_cast_btn')), findsNothing);
  if (!hide) return;
  tester
      .widget<PlayerTouchGestureLayer>(find.byType(PlayerTouchGestureLayer))
      .onTap();
  await tester.pumpAndSettle();
  expect(find.byKey(const Key('player_tv_remote_hint')), findsNothing);
}

Future<void> _press(WidgetTester t, LogicalKeyboardKey key) async {
  await t.sendKeyEvent(
    key,
    physicalKey: key == LogicalKeyboardKey.goBack
        ? PhysicalKeyboardKey.escape
        : null,
  );
  await t.pumpAndSettle();
}

void _focused(String id) => _focusedKey('player_osd_${id}_btn');

void _focusedKey(String id) {
  final finder = find.byKey(Key(id));
  expect(finder.hitTestable(), findsOneWidget, reason: id);
  final element = finder.evaluate().single;
  expect(
    FocusManager.instance.primaryFocus!.context!
        .findAncestorWidgetOfExactType<FocusTraversalGroup>(),
    isNotNull,
  );
  var focused = false;
  FocusManager.instance.primaryFocus!.context!.visitAncestorElements((
    ancestor,
  ) {
    if (ancestor == element) focused = true;
    return !focused;
  });
  expect(focused, isTrue, reason: id);
}

PlaySource _series(int count, {bool long = false}) => PlaySource(
  name: long ? '长标题' : '短标题',
  episodes: List.generate(
    count,
    (i) => PlayEpisode(
      name: long && i >= 10 ? '第$i期 ${'未播花絮加长版' * (i % 6 + 1)}' : '第$i集',
      url: 'ep$i',
    ),
  ),
);

void _expectEpisode(WidgetTester t, int index, {bool scrolled = true}) {
  final id = 'player_episode_tile_$index';
  _focusedKey(id);
  final tile = find.byKey(Key(id));
  final viewport = t.getRect(find.byType(EpisodeAdaptiveCollection));
  final rect = t.getRect(tile);
  expect(rect.top, greaterThanOrEqualTo(viewport.top - 0.1));
  expect(rect.bottom, lessThanOrEqualTo(viewport.bottom + 0.1));
  final position = Scrollable.of(t.element(tile)).position;
  expect(position.outOfRange, isFalse);
  expect(position.pixels, scrolled ? greaterThan(0) : equals(0));
  expect(t.takeException(), isNull);
}

void main() {
  const left = LogicalKeyboardKey.arrowLeft,
      right = LogicalKeyboardKey.arrowRight,
      up = LogicalKeyboardKey.arrowUp,
      down = LogicalKeyboardKey.arrowDown,
      ok = LogicalKeyboardKey.select,
      back = LogicalKeyboardKey.escape;
  test('VOD D-Pad routes independently of live TV and desktop shortcuts', () {
    VodRemoteAction route(
      LogicalKeyboardKey key, {
      bool tv = true,
      bool focused = false,
      bool repeat = false,
    }) => VodRemoteNavigator.routeVodKey(
      key,
      isTvMode: tv,
      focusedOnOsdChild: focused,
      osdVisible: focused,
      isRepeat: repeat,
    );
    expect(route(up), VodRemoteAction.openEpisodeDrawer);
    expect(route(down), VodRemoteAction.focusOsd);
    expect(route(up, tv: false), VodRemoteAction.volumeUp);
    expect(route(down, tv: false), VodRemoteAction.volumeDown);
    for (final key in [
      LogicalKeyboardKey.info,
      LogicalKeyboardKey.contextMenu,
      LogicalKeyboardKey.tvContentsMenu,
      LogicalKeyboardKey.mediaTopMenu,
    ]) {
      expect(route(key), VodRemoteAction.focusOsd);
      expect(route(key, tv: false), VodRemoteAction.openMenu);
    }
    for (final key in [
      ok,
      LogicalKeyboardKey.enter,
      LogicalKeyboardKey.gameButtonA,
      LogicalKeyboardKey.numpadEnter,
    ]) {
      expect(route(key), VodRemoteAction.playPause);
      expect(route(key, focused: true), VodRemoteAction.ignored);
    }
    for (final key in [
      LogicalKeyboardKey.mediaPlayPause,
      LogicalKeyboardKey.space,
    ]) {
      expect(route(key), VodRemoteAction.playPause);
    }
    for (final repeat in [true, false]) {
      expect(route(left, repeat: repeat), VodRemoteAction.seekLeft);
      expect(route(right, repeat: repeat), VodRemoteAction.seekRight);
      for (final key in [left, right, LogicalKeyboardKey.tab]) {
        expect(
          route(key, repeat: repeat, focused: true),
          VodRemoteAction.ignored,
        );
      }
    }
    expect(route(down, repeat: true), VodRemoteAction.ignored);
    expect(route(up, focused: true), VodRemoteAction.ignored);
    for (final key in [
      back,
      LogicalKeyboardKey.goBack,
      LogicalKeyboardKey.browserBack,
    ]) {
      expect(route(key, focused: true), VodRemoteAction.hideOsd);
      expect(route(key), VodRemoteAction.back);
    }
    for (final focused in [true, false]) {
      for (final key in [
        LogicalKeyboardKey.channelDown,
        LogicalKeyboardKey.mediaTrackNext,
      ]) {
        expect(route(key, focused: focused), VodRemoteAction.nextEpisode);
      }
      for (final key in [
        LogicalKeyboardKey.channelUp,
        LogicalKeyboardKey.mediaTrackPrevious,
      ]) {
        expect(route(key, focused: focused), VodRemoteAction.prevEpisode);
      }
    }
    expect(
      LiveChannelNavigator.routeLiveKey(
        down,
        drawerOpen: false,
        focusedOnOsdChild: false,
      ),
      LiveRemoteAction.zapNext,
    );
    expect(
      LiveChannelNavigator.routeLiveKey(
        up,
        drawerOpen: false,
        focusedOnOsdChild: false,
      ),
      LiveRemoteAction.zapPrev,
    );
  });

  for (final size in [
    const Size(1280, 720),
    const Size(960, 540),
    const Size(480, 320),
  ]) {
    testWidgets('TV OSD crosses both rows and restores focus at $size', (
      t,
    ) async {
      await t.binding.setSurfaceSize(size);
      addTearDown(() => t.binding.setSurfaceSize(null));
      await _open(t);
      PlayerPage.debugPlayback(
        t.state(find.byType(PlayerPage)),
        duration: const Duration(minutes: 4),
        position: const Duration(seconds: 40),
      );
      await _press(t, right);
      expect(find.text('+10s'), findsOneWidget);
      await _press(t, left);
      expect(find.text('-10s'), findsOneWidget);
      await t.pump(const Duration(milliseconds: 1200));
      await _press(t, down);
      _focused('play_pause');
      await _press(t, left);
      _focused('play_pause');
      await _press(t, up);
      _focusedKey('player_back_btn');
      await _press(t, down);
      _focused('play_pause');
      for (final id in [
        'next_ep',
        'quality',
        'speed',
        'dovi',
        'tracks',
        'aspect',
        'drawer',
      ]) {
        await _press(t, right);
        _focused(id);
        expect(find.text('+10s'), findsNothing);
        if (id == 'speed' || id == 'quality') {
          await _press(t, ok);
          expect(
            find.text(id == 'speed' ? '播放倍速' : '清晰度与线路切换'),
            findsOneWidget,
          );
          await t.binding.handlePopRoute();
          await t.pumpAndSettle();
          _focused(id);
        }
      }
      await _press(t, right);
      await _press(t, down);
      _focused('drawer');
      await _press(t, up);
      _focusedKey('player_top_quality_btn');
      await _press(t, ok);
      expect(find.text('清晰度与线路切换'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      _focusedKey('player_top_quality_btn');
      await _press(t, left);
      _focusedKey('player_back_btn');
      await _press(t, down);
      _focused('drawer');
      await _press(t, up);
      await _press(t, up);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'PlayerRoot');
      expect(
        find.byKey(const Key('player_back_btn')).hitTestable(),
        findsNothing,
      );
      await _press(t, LogicalKeyboardKey.info);
      await _press(t, up);
      await _press(t, ok);
      expect(find.text('首页'), findsOneWidget);
    });
  }

  testWidgets('Non-TV keyboard traverses OSD from a focused button', (t) async {
    await _open(t, tv: false, hide: false);
    final play = find.byKey(const Key('player_osd_play_pause_btn'));
    t
        .widget<CupoFocusableBox>(
          find.descendant(of: play, matching: find.byType(CupoFocusableBox)),
        )
        .focusNode!
        .requestFocus();
    await t.pumpAndSettle();
    await _press(t, right);
    _focused('next_ep');
    await _press(t, up);
    _focusedKey('player_back_btn');
    await _press(t, right);
    _focusedKey('player_cast_btn');
    await _press(t, right);
    _focusedKey('player_top_quality_btn');
    await _press(t, down);
    _focused('next_ep');
    await _press(t, back);
    await _press(t, back);
  });

  testWidgets('Live zaps at root and traverses controls before Back exits', (
    t,
  ) async {
    await _open(t, live: true);
    await _press(t, down);
    expect(find.textContaining('频道二'), findsWidgets);
    await _press(t, up);
    expect(find.textContaining('频道一'), findsWidgets);
    await _press(t, right);
    _focused('aspect');
    await _press(t, left);
    _focused('tracks');
    await _press(t, right);
    await _press(t, right);
    _focused('drawer');
    await _press(t, up);
    _focusedKey('player_back_btn');
    await _press(t, down);
    _focused('drawer');
    await _press(t, back);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'PlayerRoot');
    await _press(t, back);
    expect(find.text('首页'), findsOneWidget);
  });

  testWidgets(
    'VOD draggable sheet opens on the playing episode and reopens after switching',
    (t) async {
      await t.binding.setSurfaceSize(const Size(960, 540));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await _open(t, vod: _vod.copyWith(playSources: [_series(60)]), index: 41);
      await _press(t, up);
      expect(find.byType(DraggableScrollableSheet), findsOneWidget);
      _expectEpisode(t, 41);
      await _press(t, left);
      _focusedKey('player_episode_tile_40');
      await _press(t, ok);
      expect(find.byType(PlayerEpisodeSheet), findsNothing);
      await _press(t, down);
      await t.tap(find.byKey(const Key('player_osd_drawer_btn')));
      await t.pumpAndSettle();
      _expectEpisode(t, 40);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );

  for (final size in [const Size(360, 640), const Size(960, 540)]) {
    testWidgets(
      'Episode grid and variable rows follow source and index at $size',
      (t) async {
        await t.binding.setSurfaceSize(size);
        addTearDown(() => t.binding.setSurfaceSize(null));
        Future<void> show(PlaySource source, int index) async {
          await t.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: PlayerEpisodeSheet(
                  source: source,
                  currentEpisodeIndex: index,
                  onSelectEpisode: (_) {},
                ),
              ),
            ),
          );
          await t.pumpAndSettle();
          _expectEpisode(t, index, scrolled: index > 1);
        }

        final grid = _series(60);
        final long = _series(48, long: true);
        await show(grid, 41);
        await show(grid, 0);
        await show(grid, 59);
        await show(long, 34);
        await show(long, 47);
        await show(long, 0);
        await show(_series(3), 1);
      },
    );
  }

  testWidgets(
    'D-Pad visits controls, opens tracks and episodes, Back hides before exit',
    (t) async {
      await t.binding.setSurfaceSize(const Size(480, 320));
      addTearDown(() => t.binding.setSurfaceSize(null));
      await _open(t);
      PlayerPage.debugPlayback(
        t.state(find.byType(PlayerPage)),
        duration: const Duration(minutes: 4),
        position: const Duration(seconds: 15),
      );
      await _press(t, down);
      expect(find.byKey(const Key('player_tv_remote_hint')), findsOneWidget);
      _focused('play_pause');
      for (final id in [
        'next_ep',
        'quality',
        'speed',
        'dovi',
        'tracks',
        'aspect',
        'drawer',
      ]) {
        await _press(t, right);
        _focused(id);
        final button = find.byKey(Key('player_osd_${id}_btn'));
        expect(button.hitTestable(), findsOneWidget, reason: id);
        expect(find.text('+10s'), findsNothing);
      }
      await _press(t, left);
      await _press(t, left);
      _focused('tracks');
      await _press(t, ok);
      expect(find.text('立体声 2.0'), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await _press(t, LogicalKeyboardKey.contextMenu);
      _focused('play_pause');
      for (var i = 0; i < 7; i++) {
        await _press(t, right);
      }
      await _press(t, ok);
      expect(find.byType(PlayerEpisodeSheet), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await _press(t, down);
      await _press(t, back);
      expect(find.byKey(const Key('player_tv_remote_hint')), findsNothing);
      expect(find.byType(PlayerPage), findsOneWidget);
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'PlayerRoot');
      await _press(t, LogicalKeyboardKey.goBack);
      expect(find.text('首页'), findsOneWidget);
    },
  );

  testWidgets(
    'episode shortcuts and accelerated seek work outside the controls',
    (t) async {
      await _open(t);
      await _press(t, up);
      expect(find.byType(PlayerEpisodeSheet), findsOneWidget);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      await _press(t, down);
      await _press(t, right);
      await _press(t, ok);
      expect(find.text('离线 · 第二集'), findsOneWidget);
      for (final key in [
        LogicalKeyboardKey.channelDown,
        LogicalKeyboardKey.mediaTrackNext,
      ]) {
        await _press(t, LogicalKeyboardKey.channelUp);
        expect(find.text('离线 · 第一集'), findsOneWidget);
        await _press(t, key);
        expect(find.text('离线 · 第二集'), findsOneWidget);
      }
      await _press(t, down);
      await t.binding.handlePopRoute();
      await t.pumpAndSettle();
      expect(find.byKey(const Key('player_tv_remote_hint')), findsNothing);
      PlayerPage.debugPlayback(
        t.state(find.byType(PlayerPage)),
        duration: const Duration(minutes: 4),
        position: const Duration(seconds: 40),
      );
      await _press(t, left);
      expect(find.text('-10s'), findsOneWidget);
      await t.sendKeyDownEvent(right);
      for (var i = 0; i < 10; i++) {
        await t.sendKeyRepeatEvent(right);
      }
      await t.sendKeyUpEvent(right);
      await t.pump();
      expect(find.text('+30s'), findsOneWidget);
      await t.pumpWidget(const SizedBox.shrink());
    },
  );
}
