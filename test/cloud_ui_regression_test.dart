import 'dart:async';
import 'dart:io';

import 'package:cupo_x/core/cloud/baidu_drive.dart';
import 'package:cupo_x/core/cloud/cloud115_drive.dart';
import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/cloud/pan_resolver.dart';
import 'package:cupo_x/core/cloud/quark_drive.dart';
import 'package:cupo_x/core/cloud/uc_drive.dart';
import 'package:cupo_x/core/models/live_models.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/lan_push_server.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/ui/pages/player_page.dart';
import 'package:cupo_x/ui/pages/settings_page.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:cupo_x/ui/widgets/episode_picker_widgets.dart';
import 'package:cupo_x/ui/widgets/lan_push_qr_dialog.dart';
import 'package:cupo_x/ui/widgets/poster_card.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

mixin _PendingChecks {
  final checks = <Completer<CloudAccountInfo?>>[];

  Future<CloudAccountInfo?> verifyCookie(String value) {
    final check = Completer<CloudAccountInfo?>();
    checks.add(check);
    return check.future;
  }
}

class _Quark extends QuarkDriveEngine with _PendingChecks {}

class _Uc extends UcDriveEngine with _PendingChecks {}

class _Baidu extends BaiduDriveEngine with _PendingChecks {}

class _QrQuark extends QuarkDriveEngine {
  int polls = 0;

  @override
  Future<QuarkQrSession> createQrLoginSession() async =>
      const QuarkQrSession(token: 'fixture', qrUrl: 'https://example.org/qr');

  @override
  Future<QuarkQrPollResult> pollQrLogin(String token) async {
    polls++;
    return const QuarkQrPollResult(status: QuarkQrStatus.error, message: 'retrying');
  }
}

class _Qr115 extends Cloud115DriveEngine {
  final channels = <Cloud115QrApp>[];
  int polls = 0;

  @override
  Future<Cloud115QrSession> createQrLoginSession({
    Cloud115QrApp app = Cloud115QrApp.alipaymini,
  }) async {
    channels.add(app);
    return Cloud115QrSession(uid: '', time: 0, sign: '', qrUrl: 'https://example.org/qr', app: app);
  }

  @override
  Future<Cloud115QrPollResult> pollQrLogin(Cloud115QrSession session) async {
    polls++;
    return const Cloud115QrPollResult(Cloud115QrStatus.error, message: 'stopped');
  }
}

class _CountingProxy extends LocalStreamProxy {
  int polls = 0;

  @override
  ProxyStreamStats getStats(String? token) {
    polls++;
    return ProxyStreamStats.empty;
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
  testWidgets('Quark retries transient errors and stops polling on every TV back key', (
    tester,
  ) async {
    final storage = await _storage();
    final engine = _QrQuark();
    final manager = SourceManager(
      storage: storage,
      panResolver: PanResolver(storage: storage, quarkDrive: engine),
    );
    addTearDown(manager.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(body: SettingsPage(sourceManager: manager)),
      ),
    );
    final button = find.byKey(const ValueKey('settings_quark_qr_btn'));
    final title = find.text('夸克网盘官方扫码登录');
    for (final key in [
      LogicalKeyboardKey.escape,
      LogicalKeyboardKey.browserBack,
      LogicalKeyboardKey.goBack,
    ]) {
      await tester.ensureVisible(button);
      await tester.pumpAndSettle();
      await tester.tap(button);
      await tester.pumpAndSettle();
      expect(title, findsOneWidget);
      final before = engine.polls;
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(seconds: 2));
      expect(engine.polls, before + 2);
      expect(find.text('刷新二维码'), findsNothing);
      // Android has goBack but no Browser Back mapping in flutter_test.
      await tester.sendKeyEvent(
        key,
        platform: key == LogicalKeyboardKey.browserBack ? 'windows' : 'android',
        physicalKey: key == LogicalKeyboardKey.goBack ? PhysicalKeyboardKey.escape : null,
      );
      await tester.pumpAndSettle();
      expect(title, findsNothing);
      await tester.pump(const Duration(seconds: 3));
      expect(engine.polls, before + 2);
      expect(tester.takeException(), isNull);
    }
  });

  testWidgets('115 channel change restarts the session and poll errors require refresh', (
    tester,
  ) async {
    final storage = await _storage();
    final engine = _Qr115();
    final manager = SourceManager(
      storage: storage,
      panResolver: PanResolver(storage: storage, cloud115Drive: engine),
    );
    addTearDown(manager.dispose);
    await tester.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(body: SettingsPage(sourceManager: manager)),
      ),
    );
    final button = find.byKey(const ValueKey('settings_cloud115_qr_btn'));
    await tester.ensureVisible(button);
    await tester.pumpAndSettle();
    await tester.tap(button);
    await tester.pumpAndSettle();
    expect(find.text('115 网盘官方扫码登录'), findsOneWidget);
    await tester.tap(find.byType(DropdownButton<Cloud115QrApp>));
    await tester.pumpAndSettle();
    await tester.tap(find.text(Cloud115QrApp.tv.label).last);
    await tester.pumpAndSettle();
    expect(engine.channels, [Cloud115QrApp.alipaymini, Cloud115QrApp.tv]);
    await tester.pump(const Duration(seconds: 2));
    await tester.pump(const Duration(seconds: 3));
    expect(engine.polls, 1);
    expect(find.text('stopped'), findsOneWidget);
    expect(find.text('刷新二维码'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('115 网盘官方扫码登录'), findsNothing);
  });

  testWidgets(
    'checks start together and Baidu LAN push replaces stale results',
    (tester) async {
      final storage = await _storage();
      await storage.setQuarkCookie('fixture');
      await storage.setUcCookie('fixture');
      await storage.setBaiduCookie('fixture');
      final quark = _Quark();
      final uc = _Uc();
      final baidu = _Baidu();
      final manager = SourceManager(
        storage: storage,
        panResolver: PanResolver(
          storage: storage,
          quarkDrive: quark,
          ucDrive: uc,
          baiduDrive: baidu,
        ),
      );
      addTearDown(manager.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: Scaffold(body: SettingsPage(sourceManager: manager)),
        ),
      );
      // All three must have started before any of them completes.
      expect(quark.checks, hasLength(1));
      expect(uc.checks, hasLength(1));
      expect(baidu.checks, hasLength(1));
      quark.checks.single.complete(null);
      uc.checks.single.complete(null);
      await tester.tap(find.byKey(const ValueKey('settings_quick_lan_push')));
      // The dialog shows an indeterminate spinner while the LAN server starts.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await storage.setBaiduCookie('replacement');
      tester
          .widget<LanPushQrDialog>(find.byType(LanPushQrDialog))
          .onPushApplied(
            const LanPushPayload(
              type: LanPushType.baiduCookie,
              value: 'replacement',
            ),
            const LanPushResult(ok: true, message: 'ok'),
          );
      expect(baidu.checks, hasLength(2));
      expect(quark.checks, hasLength(1));
      expect(uc.checks, hasLength(1));
      baidu.checks.last.complete(
        const CloudAccountInfo(nickname: 'updated-fixture'),
      );
      await tester.pump();
      baidu.checks.first.complete(
        const CloudAccountInfo(nickname: 'stale-fixture'),
      );
      await tester.pump();
      Navigator.of(tester.element(find.byType(LanPushQrDialog))).pop();
      await tester.pumpAndSettle();
      expect(find.textContaining('updated-fixture'), findsOneWidget);
      expect(find.textContaining('stale-fixture'), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'telemetry restarts poll once per period and stop without a token',
    (tester) async {
      final storage = await _storage();
      final proxy = _CountingProxy();
      final manager = SourceManager(
        storage: storage,
        panResolver: PanResolver(storage: storage, streamProxy: proxy),
      );
      addTearDown(manager.dispose);
      await tester.pumpWidget(
        MaterialApp(
          theme: CupoTheme.build(),
          home: PlayerPage.live(
            sourceManager: manager,
            liveGroups: const [
              LiveGroup(
                name: 'Group',
                channels: [
                  LiveChannel(name: 'Channel', urls: ['file:///live.ts']),
                ],
              ),
            ],
            testDisableNativePlayer: true,
            testOnLiveOpen: (_) async {},
          ),
        ),
      );
      await tester.pump();
      final state = tester.state<State<PlayerPage>>(find.byType(PlayerPage));
      PlayerPage.debugStartProxyTelemetry(state, 'first');
      PlayerPage.debugStartProxyTelemetry(state, 'second');
      await tester.pump(const Duration(milliseconds: 500));
      expect(proxy.polls, 1);
      PlayerPage.debugStartProxyTelemetry(state, null);
      await tester.pump(const Duration(milliseconds: 500));
      expect(proxy.polls, 1);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  test('115 placeholders use file names while episode titles stay intact', () {
    String label(String name) => EpisodePickerHelper.tileLabel(
      PlayEpisode(
        name: name,
        url: 'file:///movie.mp4',
        panFileName: 'movie.mp4',
      ),
    );
    for (final name in ['115网盘', '115 网盘', '115网盘 #1', '115 网盘 #1', '115 #2']) {
      expect(label(name), 'movie.mp4');
    }
    expect(label('第115集'), '第115集');
  });

  testWidgets('poster activates once on numpad enter and space', (
    tester,
  ) async {
    final focus = FocusNode();
    addTearDown(focus.dispose);
    var taps = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: PosterCard(
            title: 'Movie',
            width: 140,
            focusNode: focus,
            onTap: () => taps++,
          ),
        ),
      ),
    );
    focus.requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.numpadEnter);
    expect(taps, 1);
    await tester.sendKeyEvent(LogicalKeyboardKey.space);
    expect(taps, 2);
  });
}
