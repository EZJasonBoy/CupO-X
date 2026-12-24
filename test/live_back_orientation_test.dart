import 'dart:io';

import 'package:cupo_x/core/models/live_models.dart';
import 'package:cupo_x/core/player/live_channel_navigator.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/device_profile.dart';
import 'package:cupo_x/ui/pages/live_page.dart';
import 'package:cupo_x/ui/pages/player_page.dart';
import 'package:cupo_x/ui/shell/cupo_shell.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

final _back = find.byKey(const ValueKey('player_back_btn'));
final _rotate = find.byKey(const ValueKey('player_osd_rotate_btn'));
final _player = find.byType(PlayerPage);
const _portrait = Size(393, 852);
const _groups = [
  LiveGroup(
    name: '本地',
    channels: [
      LiveChannel(name: '频道一', urls: ['file:///one.ts']),
      LiveChannel(name: '频道二', urls: ['file:///two.ts']),
    ],
  ),
];

Future<SourceManager> _source({Directory? directory}) async {
  SharedPreferences.setMockInitialValues({});
  final manager = SourceManager(
    storage: StorageService(
      preferences: await SharedPreferences.getInstance(),
      supportDirectory: directory ?? Directory.systemTemp,
    ),
  );
  addTearDown(manager.dispose);
  return manager;
}

void _setViewport(WidgetTester tester, Size size) {
  tester.view.devicePixelRatio = 1;
  tester.view.physicalSize = size;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
}

Future<void> _open(WidgetTester tester, {Size size = _portrait}) async {
  final source = await _source();
  _setViewport(tester, size);
  await tester.pumpWidget(
    MaterialApp(
      theme: CupoTheme.build(),
      home: const Scaffold(body: Text('上级页面')),
    ),
  );
  await _pushLive(tester, source);
}

Future<void> _pushLive(WidgetTester tester, SourceManager source) async {
  Navigator.of(tester.element(find.text('上级页面'))).push(
    MaterialPageRoute<void>(
      builder: (_) => PlayerPage.live(
        sourceManager: source,
        liveGroups: _groups,
        testDisableNativePlayer: true,
      ),
    ),
  );
  await tester.pumpAndSettle();
  expect(_player, findsOneWidget);
}

Future<void> _focusOsd(WidgetTester tester) async {
  await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
  await tester.pumpAndSettle();
  expect(FocusManager.instance.primaryFocus?.debugLabel, 'PlayerOsdAspect');
}

Future<void> _goBack(WidgetTester tester) async {
  await tester.sendKeyEvent(
    LogicalKeyboardKey.goBack,
    physicalKey: PhysicalKeyboardKey.escape,
  );
  await tester.pumpAndSettle();
}

List<Object?> _recordChrome(WidgetTester tester) {
  final calls = <Object?>[];
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'SystemChrome.setPreferredOrientations' ||
        call.method == 'SystemChrome.setEnabledSystemUIMode') {
      calls.add(call.arguments);
    }
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return calls;
}

void main() {
  tearDown(() {
    CupoDeviceProfile.resetForTesting();
    PlayerPage.resetOrientationStateForTesting();
  });

  testWidgets('左上角返回一次退出，即使 TV 播控栏已有焦点', (tester) async {
    CupoDeviceProfile.debugOverrideIsTv = true;
    await _open(tester, size: const Size(960, 540));
    await _focusOsd(tester);
    expect(tester.getSize(_back).shortestSide, greaterThanOrEqualTo(44));
    await tester.tap(_back);
    await tester.pumpAndSettle();
    expect(_player, findsNothing);
    expect(find.text('上级页面'), findsOneWidget);
  });

  for (final systemBack in [false, true]) {
    testWidgets('直播自动开播跨过 840dp，${systemBack ? "系统" : "按钮"}返回后留在频道列表', (
      tester,
    ) async {
      CupoDeviceProfile.debugOverrideIsMobileTouch = true;
      CupoDeviceProfile.debugOverrideManagePhoneOrientation = true;
      const portrait = Size(412, 915);
      _setViewport(tester, portrait);
      final directory = Directory('test').createTempSync('.live_rotation_');
      addTearDown(() => directory.deleteSync(recursive: true));
      final source = await _source(directory: directory);
      await tester.runAsync(() async {
        await source.init();
        await source.importLivePlaylistText('''
#EXTM3U
#EXTINF:-1 group-title="本地",频道一
http://example.invalid/one.m3u8
#EXTINF:-1 group-title="本地",频道二
http://example.invalid/two.m3u8
''', name: '离线直播');
      });
      expect(source.storage.liveAutoPlayOnEnter, isTrue);
      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: Builder(
            builder: (context) => CupoShell(
              sourceManager: source,
              onOpenLivePlayer: (groups, group, channel, url) async {
                await Navigator.of(context).push(
                  MaterialPageRoute<void>(
                    builder: (_) => PlayerPage.live(
                      sourceManager: source,
                      liveGroups: groups,
                      initialLiveGroupIndex: group,
                      initialLiveChannelIndex: channel,
                      liveSourceUrl: url,
                      testDisableNativePlayer: true,
                    ),
                  ),
                );
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('直播'));
      await tester.pumpAndSettle();
      expect(tester.widget<PlayerPage>(_player).isLiveMode, isTrue);
      final live = find.byType(LivePage, skipOffstage: false);
      final original = tester.state(live);
      expect(MediaQuery.sizeOf(tester.element(live)), portrait);
      tester.view.physicalSize = const Size(915, 412);
      await tester.pumpAndSettle();
      expect(CupoBreakpoints.isWide(tester.element(live)), isTrue);
      expect(tester.state(live), same(original));
      if (systemBack) {
        await tester.binding.handlePopRoute();
      } else {
        await tester.tap(_back);
      }
      await tester.pumpAndSettle();
      expect(_player, findsNothing);
      tester.view.physicalSize = portrait;
      await tester.pumpAndSettle();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pumpAndSettle();
      expect(tester.state(live), same(original));
      expect(CupoBreakpoints.isWide(tester.element(live)), isFalse);
      expect(find.byType(LivePage), findsOneWidget);
      expect(find.text('频道二'), findsOneWidget);
      expect(_player, findsNothing);
    });
  }

  for (final state in ['显示', '隐藏', '获焦', '切台抽屉']) {
    testWidgets('手机系统返回退出直播，播控栏状态为$state', (tester) async {
      CupoDeviceProfile.debugOverrideIsMobileTouch = true;
      await _open(tester);
      if (state == '获焦') await _focusOsd(tester);
      if (state == '隐藏') {
        await tester.tapAt(tester.getCenter(_player));
        await tester.pump(const Duration(milliseconds: 500));
        await tester.pumpAndSettle();
        expect(_back.hitTestable(), findsNothing);
      }
      if (state == '切台抽屉') {
        final channel = find.byKey(const ValueKey('live_drawer_ch_0_1'));
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
        await tester.pumpAndSettle();
        expect(channel, findsOneWidget);
        await tester.binding.handlePopRoute();
        await tester.pumpAndSettle();
        expect(channel, findsNothing);
        expect(_player, findsOneWidget);
      }
      await tester.binding.handlePopRoute();
      await tester.pumpAndSettle();
      expect(_player, findsNothing);
      expect(find.text('上级页面'), findsOneWidget);
    });
  }

  test('goBack 在直播与点播中仅对可见且获焦的播控栏先收起，直播错误页直接退出', () {
    for (final focused in [true, false]) {
      for (final visible in [true, false]) {
        final live = LiveChannelNavigator.routeLiveKey(
          LogicalKeyboardKey.goBack,
          drawerOpen: false,
          focusedOnOsdChild: focused,
          osdVisible: visible,
        );
        final vod = VodRemoteNavigator.routeVodKey(
          LogicalKeyboardKey.goBack,
          isTvMode: true,
          focusedOnOsdChild: focused,
          osdVisible: visible,
          isRepeat: false,
        );
        expect(
          live,
          focused && visible ? LiveRemoteAction.hideOsd : LiveRemoteAction.back,
        );
        expect(
          vod,
          focused && visible ? VodRemoteAction.hideOsd : VodRemoteAction.back,
        );
      }
    }
    expect(
      LiveChannelNavigator.routeLiveKey(
        LogicalKeyboardKey.goBack,
        drawerOpen: false,
        focusedOnOsdChild: true,
        osdVisible: true,
        errorVisible: true,
      ),
      LiveRemoteAction.back,
    );
  });

  testWidgets('TV 直播 goBack 先收起播控栏并归还焦点，再退出', (tester) async {
    CupoDeviceProfile.debugOverrideIsTv = true;
    await _open(tester, size: const Size(960, 540));
    await _focusOsd(tester);
    await _goBack(tester);
    expect(_player, findsOneWidget);
    expect(_back.hitTestable(), findsNothing);
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'PlayerRoot');
    await _goBack(tester);
    expect(_player, findsNothing);
    expect(find.text('上级页面'), findsOneWidget);
  });

  test('仅手机管理方向，排除 TV、宽屏盒子、平板和桌面', () {
    bool manages(
      Size size, {
      bool tv = false,
      bool ios = false,
      bool android = false,
    }) => CupoDeviceProfile.shouldManagePhoneOrientationForPlatform(
      isTv: tv,
      isIos: ios,
      isAndroid: android,
      viewportSize: size,
    );
    expect(manages(_portrait, android: true), isTrue);
    expect(manages(_portrait, ios: true), isTrue);
    expect(manages(const Size(800, 480), android: true, tv: true), isFalse);
    expect(manages(const Size(839, 480), android: true), isTrue);
    for (final size in [
      const Size(840, 480),
      const Size(960, 540),
      const Size(1280, 720),
      const Size(600, 960),
      const Size(800, 1280),
    ]) {
      expect(manages(size, android: true), isFalse, reason: size.toString());
    }
    expect(manages(const Size(768, 1024), ios: true), isFalse);
    expect(manages(_portrait), isFalse);
  });

  const landscape = [
    'DeviceOrientation.landscapeLeft',
    'DeviceOrientation.landscapeRight',
  ];
  const portraitUp = ['DeviceOrientation.portraitUp'];
  const immersive = 'SystemUiMode.immersiveSticky';
  const edge = 'SystemUiMode.edgeToEdge';

  testWidgets('竖屏进入、手动切换、退出先恢复竖屏再释放方向', (tester) async {
    CupoDeviceProfile.debugOverrideManagePhoneOrientation = true;
    final calls = _recordChrome(tester);
    await _open(tester);
    expect(calls, [immersive, landscape]);
    expect(find.byTooltip('切换竖屏'), findsOneWidget);
    await tester.tap(_rotate);
    await tester.pump();
    expect(find.text('已切换竖屏'), findsOneWidget);
    expect(find.byTooltip('切换横屏'), findsOneWidget);
    await tester.tap(_rotate);
    await tester.pump();
    expect(find.text('已切换横屏'), findsOneWidget);
    expect(calls, [immersive, landscape, portraitUp, landscape]);
    calls.clear();
    await tester.tap(_back);
    await tester.pumpAndSettle();
    expect(_player, findsNothing);
    expect(calls, [edge, portraitUp]);
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, [edge, portraitUp, []]);
  });

  testWidgets('快速重进时旧播放器的延迟释放不会覆盖新方向', (tester) async {
    CupoDeviceProfile.debugOverrideManagePhoneOrientation = true;
    final calls = _recordChrome(tester);
    await _open(tester);
    final source = tester.widget<PlayerPage>(_player).sourceManager;
    await tester.tap(_back);
    await tester.pumpAndSettle();
    expect(calls, [immersive, landscape, edge, portraitUp]);
    calls.clear();
    await _pushLive(tester, source);
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, [immersive, landscape]);
    await tester.tap(_back);
    await tester.pumpAndSettle();
    await tester.pump(const Duration(milliseconds: 400));
    expect(calls, [immersive, landscape, edge, portraitUp, []]);
  });

  testWidgets('窄竖屏显示缓冲速率时仍能点击返回和转屏', (tester) async {
    CupoDeviceProfile.debugOverrideManagePhoneOrientation = true;
    await _open(tester, size: const Size(320, 640));
    PlayerPage.debugProxyBuffering(tester.state(_player), 12500000);
    await tester.pump();
    expect(_back.hitTestable(), findsOneWidget);
    expect(_rotate.hitTestable(), findsOneWidget);
    await tester.tap(_back);
    await tester.pumpAndSettle();
    expect(_player, findsNothing);
    await tester.pump(const Duration(milliseconds: 400));
  });

  for (final toggle in [false, true]) {
    testWidgets('横屏进入不强锁，${toggle ? "手动切换后退出立即释放" : "未切换则不改方向"}', (
      tester,
    ) async {
      CupoDeviceProfile.debugOverrideManagePhoneOrientation = true;
      final calls = _recordChrome(tester);
      await _open(tester, size: const Size(812, 375));
      expect(calls, [immersive]);
      if (toggle) {
        await tester.tap(_rotate);
        await tester.pump();
        expect(calls, [immersive, portraitUp]);
      }
      await tester.tap(_back);
      await tester.pumpAndSettle();
      expect(calls, [immersive, if (toggle) portraitUp, edge, if (toggle) []]);
    });
  }

  for (final tv in [true, false]) {
    testWidgets('${tv ? "TV" : "非标宽屏盒子"}不改方向和系统 UI，不显示转屏键', (tester) async {
      CupoDeviceProfile.debugOverrideIsTv = tv;
      if (!tv) CupoDeviceProfile.debugOverrideManagePhoneOrientation = false;
      final calls = _recordChrome(tester);
      await _open(tester, size: const Size(960, 540));
      expect(_rotate, findsNothing);
      await tester.tap(_back);
      await tester.pumpAndSettle();
      expect(_player, findsNothing);
      expect(calls, isEmpty);
    });
  }
}
