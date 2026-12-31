import 'dart:io';

import 'package:cupo_x/core/models/live_models.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/ui/pages/detail_page.dart';
import 'package:cupo_x/ui/pages/live_page.dart';
import 'package:cupo_x/ui/pages/player_page.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ControlledErrorSourceManager extends SourceManager {
  _ControlledErrorSourceManager({
    required super.storage,
    required this.onResolveEpisode,
    this.onLoadDetail,
  });

  final Future<PlayableStream> Function(
    PlayEpisode episode,
    String? playFlag,
  ) onResolveEpisode;

  final Future<VodItem> Function(VodItem item)? onLoadDetail;

  @override
  Future<PlayableStream> resolveEpisodeStream(
    PlayEpisode episode, {
    String? siteKey,
    String? playFlag,
  }) {
    return onResolveEpisode(episode, playFlag);
  }

  @override
  Future<VodItem> loadDetail(
    VodItem item, {
    bool expandPanShares = true,
  }) {
    final handler = onLoadDetail;
    if (handler != null) {
      return handler(item);
    }
    return super.loadDetail(item, expandPanShares: expandPanShares);
  }
}

bool _isKeyDescendantFocused(WidgetTester tester, Key widgetKey) {
  final primary = FocusManager.instance.primaryFocus;
  if (primary == null) return false;
  final finder = find.byKey(widgetKey);
  if (finder.evaluate().isEmpty) return false;
  final targetElement = finder.evaluate().first;
  final focusContext = primary.context;
  if (focusContext == null) return false;
  var matched = identical(focusContext, targetElement);
  if (!matched) {
    focusContext.visitAncestorElements((ancestor) {
      if (identical(ancestor, targetElement)) {
        matched = true;
        return false;
      }
      return true;
    });
  }
  return matched;
}

Future<void> _sendRemoteKey(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  Duration settle = const Duration(milliseconds: 120),
}) async {
  await tester.sendKeyEvent(key);
  await tester.pump();
  await tester.pump(settle);
}

void main() {
  testWidgets(
    'TV 960x540 VOD error overlay: auto-focus, D-Pad switch across SwitchRoute/Retry/Episodes/Back, Enter switches route & restores focus with 0 overflow',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_tv_vod_err_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await tester.runAsync(() => storage.init());

      var route1Attempts = 0;
      var route2Attempts = 0;

      final manager = _ControlledErrorSourceManager(
        storage: storage,
        onResolveEpisode: (ep, playFlag) async {
          if (playFlag == '故障线路A') {
            route1Attempts++;
            throw Exception('订阅源返回 502 Bad Gateway');
          }
          route2Attempts++;
          return PlayableStream(
            url: ep.url,
            qualityLabel: '4K 原画',
            useLocalProxy: false,
          );
        },
      );
      await tester.runAsync(() => manager.init());

      const vod = VodItem(
        id: 'vod_err_1',
        siteKey: 'site_a',
        siteName: '测试影院',
        title: '星际迷航',
        playSources: [
          PlaySource(
            name: '故障线路A',
            episodes: [
              PlayEpisode(name: '第1集', url: 'https://broken.invalid/ep1.m3u8'),
              PlayEpisode(name: '第2集', url: 'https://broken.invalid/ep2.m3u8'),
            ],
          ),
          PlaySource(
            name: '备用极速B',
            episodes: [
              PlayEpisode(name: '第1集', url: 'https://ok.invalid/ep1.m3u8'),
              PlayEpisode(name: '第2集', url: 'https://ok.invalid/ep2.m3u8'),
            ],
          ),
        ],
      );

      // True Android TV 960x540 viewport
      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: PlayerPage.vod(
            sourceManager: manager,
            vod: vod,
            testDisableNativePlayer: true,
            testDisableAutoRouteFailover: true,
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 200));

      // Error overlay appears and auto-focuses the primary "切换线路" action
      expect(find.byKey(const ValueKey('player_error_card')), findsOneWidget);
      expect(find.textContaining('502 Bad Gateway'), findsOneWidget);
      expect(route1Attempts, 1);
      expect(
        _isKeyDescendantFocused(
          tester,
          const ValueKey('vod_error_switch_route_btn'),
        ),
        isTrue,
      );

      // Pure D-Pad right -> focus moves to "重试" (NOT swallowed by seek +10s!)
      await _sendRemoteKey(tester, LogicalKeyboardKey.arrowRight);
      expect(
        _isKeyDescendantFocused(tester, const ValueKey('vod_error_retry_btn')),
        isTrue,
      );

      // Unrelated rebuilds must not take focus back from the retry button.
      final retryFocus = FocusManager.instance.primaryFocus;
      for (var i = 0; i < 3; i++) {
        tester.element(find.byType(PlayerPage)).markNeedsBuild();
        await tester.pump();
        expect(FocusManager.instance.primaryFocus, same(retryFocus));
      }
      expect(route1Attempts, 1);

      // Press TV Select on "重试" -> triggers real retry resolve
      await _sendRemoteKey(tester, LogicalKeyboardKey.select);
      await tester.pump(const Duration(milliseconds: 200));
      expect(route1Attempts, 2);
      expect(find.byKey(const ValueKey('player_error_card')), findsOneWidget);
      // Error re-rendered -> focus remains inside error card
      expect(
        _isKeyDescendantFocused(
          tester,
          const ValueKey('vod_error_switch_route_btn'),
        ) ||
            _isKeyDescendantFocused(
              tester,
              const ValueKey('vod_error_retry_btn'),
            ),
        isTrue,
      );

      // Navigate across all error buttons to "返回" and back to "切换线路"
      while (!_isKeyDescendantFocused(
        tester,
        const ValueKey('vod_error_back_btn'),
      )) {
        await _sendRemoteKey(tester, LogicalKeyboardKey.arrowRight);
      }
      expect(
        _isKeyDescendantFocused(tester, const ValueKey('vod_error_back_btn')),
        isTrue,
      );

      // Move left back to "切换线路"
      while (!_isKeyDescendantFocused(
        tester,
        const ValueKey('vod_error_switch_route_btn'),
      )) {
        await _sendRemoteKey(tester, LogicalKeyboardKey.arrowLeft);
      }
      expect(
        _isKeyDescendantFocused(
          tester,
          const ValueKey('vod_error_switch_route_btn'),
        ),
        isTrue,
      );

      // Press Enter on "切换线路" -> opens quality/route bottom sheet
      await _sendRemoteKey(
        tester,
        LogicalKeyboardKey.enter,
        settle: const Duration(milliseconds: 300),
      );
      expect(find.text('清晰度与线路切换'), findsOneWidget);
      expect(find.byKey(const ValueKey('player_route_pill_0')), findsOneWidget);
      expect(find.byKey(const ValueKey('player_route_pill_1')), findsOneWidget);
      expect(
        _isKeyDescendantFocused(tester, const ValueKey('player_route_pill_0')),
        isTrue,
      );

      // D-Pad right to 备用极速B and press Select -> switches route, clears error!
      await _sendRemoteKey(tester, LogicalKeyboardKey.arrowRight);
      expect(
        _isKeyDescendantFocused(tester, const ValueKey('player_route_pill_1')),
        isTrue,
      );
      await _sendRemoteKey(
        tester,
        LogicalKeyboardKey.select,
        settle: const Duration(milliseconds: 300),
      );

      expect(route2Attempts, 1);
      expect(find.byKey(const ValueKey('player_error_card')), findsNothing);
      // Focus smoothly returned to PlayerRoot once playback recovered
      expect(FocusManager.instance.primaryFocus?.debugLabel, 'PlayerRoot');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'TV 960x540 VOD error overlay: Menu key opens route drawer, Escape restores error focus, and Back button exits cleanly',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_tv_menu_err_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await tester.runAsync(() => storage.init());
      final manager = _ControlledErrorSourceManager(
        storage: storage,
        onResolveEpisode: (_, _) async => throw Exception('源站维护中'),
      );
      await tester.runAsync(() => manager.init());

      const vod = VodItem(
        id: 'vod_err_2',
        siteKey: 'site_a',
        siteName: '测试影院',
        title: '三体',
        playSources: [
          PlaySource(
            name: '主线1',
            episodes: [PlayEpisode(name: '第1集', url: 'https://bad1.invalid/1')],
          ),
          PlaySource(
            name: '备线2',
            episodes: [PlayEpisode(name: '第1集', url: 'https://bad2.invalid/1')],
          ),
        ],
      );

      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      var popped = false;
      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: Builder(
            builder: (ctx) => Scaffold(
              body: Center(
                child: FilledButton(
                  onPressed: () {
                    Navigator.of(ctx)
                        .push<void>(
                          MaterialPageRoute<void>(
                            builder: (_) => PlayerPage.vod(
                              sourceManager: manager,
                              vod: vod,
                              testDisableNativePlayer: true,
                            ),
                          ),
                        )
                        .then((_) => popped = true);
                  },
                  child: const Text('OPEN_PLAYER'),
                ),
              ),
            ),
          ),
        ),
      );

      await tester.tap(find.text('OPEN_PLAYER'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 350));

      expect(find.byKey(const ValueKey('player_error_card')), findsOneWidget);

      // Press TV Menu key (contextMenu) -> directly opens route switcher drawer!
      await _sendRemoteKey(
        tester,
        LogicalKeyboardKey.contextMenu,
        settle: const Duration(milliseconds: 300),
      );
      expect(find.text('清晰度与线路切换'), findsOneWidget);
      expect(find.byKey(const ValueKey('player_route_pill_1')), findsOneWidget);

      // Dismiss drawer with Escape -> focus returns cleanly to error card!
      await _sendRemoteKey(
        tester,
        LogicalKeyboardKey.escape,
        settle: const Duration(milliseconds: 300),
      );
      expect(find.text('清晰度与线路切换'), findsNothing);
      expect(
        _isKeyDescendantFocused(
          tester,
          const ValueKey('vod_error_switch_route_btn'),
        ),
        isTrue,
      );

      // Move right to "返回" (SwitchRoute -> Retry -> Back) and activate with Select
      await _sendRemoteKey(tester, LogicalKeyboardKey.arrowRight);
      expect(
        _isKeyDescendantFocused(tester, const ValueKey('vod_error_retry_btn')),
        isTrue,
      );
      await _sendRemoteKey(tester, LogicalKeyboardKey.arrowRight);
      expect(
        _isKeyDescendantFocused(tester, const ValueKey('vod_error_back_btn')),
        isTrue,
      );
      await _sendRemoteKey(
        tester,
        LogicalKeyboardKey.select,
        settle: const Duration(milliseconds: 350),
      );

      expect(popped, isTrue);
      expect(find.text('OPEN_PLAYER'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'TV 960x540 Live error overlay: auto-focus, D-Pad traversal across line/drawer/retry/next/back, and Menu key opens channel drawer with 0 overflow',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_tv_live_err_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await tester.runAsync(() => storage.init());
      final manager = SourceManager(storage: storage);
      await tester.runAsync(() => manager.init());

      const liveGroups = [
        LiveGroup(
          name: '央视',
          channels: [
            LiveChannel(
              name: 'CCTV-1',
              urls: [
                'http://dead1.invalid/cctv1.m3u8',
                'http://dead2.invalid/cctv1.m3u8',
              ],
            ),
            LiveChannel(
              name: 'CCTV-6',
              urls: ['http://ok.invalid/cctv6.m3u8'],
            ),
          ],
        ),
      ];

      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: PlayerPage.live(
            sourceManager: manager,
            liveGroups: liveGroups,
            testDisableNativePlayer: true,
            testOnLiveOpen: (url) async {
              if (url.contains('dead')) {
                throw Exception('连接超时');
              }
            },
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));

      // After exhausting both dead lines via auto-failover, error card appears & auto-focuses
      expect(find.byKey(const ValueKey('player_error_card')), findsOneWidget);
      expect(
        _isKeyDescendantFocused(
          tester,
          const ValueKey('live_error_next_line_btn'),
        ),
        isTrue,
      );

      // D-Pad right -> "切换线路/选台" -> "重试" -> "切下一频道"
      await _sendRemoteKey(tester, LogicalKeyboardKey.arrowRight);
      expect(
        _isKeyDescendantFocused(tester, const ValueKey('live_error_drawer_btn')),
        isTrue,
      );
      await _sendRemoteKey(tester, LogicalKeyboardKey.arrowRight);
      expect(
        _isKeyDescendantFocused(tester, const ValueKey('live_error_retry_btn')),
        isTrue,
      );

      // Press TV Menu key directly -> opens Live channel/line drawer!
      await _sendRemoteKey(
        tester,
        LogicalKeyboardKey.contextMenu,
        settle: const Duration(milliseconds: 300),
      );
      expect(find.textContaining('切台与换线'), findsOneWidget);
      expect(find.byKey(const ValueKey('live_drawer_ch_0_1')), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'TV 960x540 DetailPage & LivePage error states expose D-Pad focusable retry and alternate-source actions',
    (WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      final tempDir = Directory.systemTemp.createTempSync('cupox_tv_pages_err_');
      addTearDown(() => tempDir.deleteSync(recursive: true));

      final storage = StorageService(supportDirectory: tempDir);
      await tester.runAsync(() => storage.init());

      var detailAttempts = 0;
      final manager = _ControlledErrorSourceManager(
        storage: storage,
        onResolveEpisode: (_, _) async => const PlayableStream(
          url: 'https://ok.invalid/v.m3u8',
          qualityLabel: '直链',
        ),
        onLoadDetail: (item) async {
          detailAttempts++;
          if (detailAttempts == 1) {
            throw Exception('站源接口无响应');
          }
          return item.copyWith(
            playSources: const [
              PlaySource(
                name: '极速线',
                episodes: [PlayEpisode(name: '正片', url: 'https://ok.invalid/v')],
              ),
            ],
          );
        },
      );
      await tester.runAsync(() => manager.init());

      tester.view.physicalSize = const Size(960, 540);
      tester.view.devicePixelRatio = 1.0;
      addTearDown(tester.view.resetPhysicalSize);
      addTearDown(tester.view.resetDevicePixelRatio);

      // 1. DetailPage error card supports D-Pad navigation + Select retry
      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: DetailPage(
            sourceManager: manager,
            initialItem: const VodItem(
              id: 'd_err_1',
              siteKey: 's1',
              siteName: '测试站',
              title: '流浪地球',
            ),
            onSearchSameTitle: (_) {},
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 250));

      expect(
        find.byKey(const ValueKey('detail_empty_error_card')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('detail_error_retry_btn')),
        findsOneWidget,
      );
      expect(
        find.byKey(const ValueKey('detail_error_search_same_btn')),
        findsOneWidget,
      );

      // Navigate with D-Pad down to "重试加载" button and activate via Select
      for (var i = 0; i < 6; i++) {
        if (_isKeyDescendantFocused(
          tester,
          const ValueKey('detail_error_retry_btn'),
        )) {
          break;
        }
        await _sendRemoteKey(tester, LogicalKeyboardKey.arrowDown);
      }
      expect(
        _isKeyDescendantFocused(
          tester,
          const ValueKey('detail_error_retry_btn'),
        ),
        isTrue,
      );
      await _sendRemoteKey(
        tester,
        LogicalKeyboardKey.select,
        settle: const Duration(milliseconds: 250),
      );
      expect(detailAttempts, 2);
      expect(find.text('极速线 (1) · 直连'), findsOneWidget);

      // 2. LivePage load error auto-focuses "重试加载" and D-Pad right reaches "手机扫码换源"
      await tester.runAsync(() async {
        await manager.addCustomLiveSource(
          const LiveSourceConfig(
            name: '失效直播源',
            url: 'file:///nonexistent_tv_focus_test_999.m3u',
          ),
        );
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: Scaffold(
            body: LivePage(
              sourceManager: manager,
              isActiveTab: true,
              onGoSettings: () {},
            ),
          ),
        ),
      );
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 60)),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 150));

      expect(
        _isKeyDescendantFocused(
          tester,
          const ValueKey('live_error_retry_load_btn'),
        ),
        isTrue,
      );
      await _sendRemoteKey(tester, LogicalKeyboardKey.arrowRight);
      expect(
        _isKeyDescendantFocused(tester, const ValueKey('live_error_scan_btn')),
        isTrue,
      );
      expect(tester.takeException(), isNull);
    },
  );
}
