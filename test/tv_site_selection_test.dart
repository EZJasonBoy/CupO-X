import 'dart:convert';
import 'dart:io' as io;

import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/cms_source_engine.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/sources/subscription_loader.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/http_client.dart';
import 'package:cupo_x/ui/pages/settings_page.dart';
import 'package:cupo_x/ui/shell/cupo_shell.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _subscription = 'http://www.示例源.example.test/tv';
const _label = 'xn--fsq196e7jh';

class _OfflineCms extends CmsSourceEngine {
  @override
  Future<HomePageData> fetchHome(SiteConfig site) async => const HomePageData();
}

class _LoopbackClient extends HttpClient {
  _LoopbackClient(this.origin);

  final String origin;
  late String requestedUrl;

  @override
  Future<String> getTextSmartEncoding(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration? receiveTimeout,
  }) {
    requestedUrl = url;
    return super.getTextSmartEncoding('$origin${Uri.parse(url).path}');
  }
}

Future<SourceManager> _manager({HttpClient? client}) async {
  SharedPreferences.setMockInitialValues({});
  final dir = io.Directory('test').createTempSync('tv_sites_');
  addTearDown(() => dir.deleteSync(recursive: true));
  final manager = SourceManager(
    storage: StorageService(supportDirectory: dir),
    cmsEngine: _OfflineCms(),
    httpClient: client,
  );
  await manager.init();
  addTearDown(manager.dispose);
  return manager;
}

Future<SourceManager> _pumpTv(WidgetTester tester, {bool shell = false}) async {
  tester.view.physicalSize = const Size(960, 540);
  tester.view.devicePixelRatio = 1;
  addTearDown(tester.view.resetPhysicalSize);
  addTearDown(tester.view.resetDevicePixelRatio);
  final manager = (await tester.runAsync(() async {
    final manager = await _manager();
    await manager.importSubscriptionText(
      jsonEncode({
        'sites': [
          for (final key in ['a', 'b'])
            {
              'key': key,
              'name': '测试站$key',
              'type': 1,
              'api': 'https://$key.example.test/api.php/provide/vod/',
            },
        ],
      }),
      baseUrl: _subscription,
    );
    return manager;
  }))!;
  expect(manager.activeSite?.key, 'a');
  await tester.pumpWidget(
    MaterialApp(
      theme: CupoTheme.build(),
      home: shell
          ? CupoShell(sourceManager: manager)
          : Scaffold(body: SettingsPage(sourceManager: manager)),
    ),
  );
  await tester.pumpAndSettle();
  return manager;
}

Future<void> _press(WidgetTester tester, LogicalKeyboardKey key) async {
  await tester.sendKeyEvent(key);
  await tester.pumpAndSettle();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test(
    'IDN display round trips only host labels and preserves masked submissions',
    () {
      final stored = HttpClient.normalizeUrl(_subscription);
      expect(stored, 'http://www.$_label.example.test/tv');
      expect(HttpClient.formatUrlForDisplay(stored), _subscription);
      const mixed = 'https://前a后.中文.example.test:8080/$_label?q=%2F#$_label';
      expect(
        HttpClient.formatUrlForDisplay(HttpClient.normalizeUrl(mixed)),
        mixed,
      );
      final sample = String.fromCharCodes([97, 98, 99]);
      final real = HttpClient.normalizeUrl(
        'https://test:$sample@示例源.example.test/tv',
      );
      final display = HttpClient.formatUrlForDisplay(real);
      expect(display == 'https://test:***@示例源.example.test/tv', isTrue);
      for (final input in [display, HttpClient.maskUserInfoForDisplay(real)]) {
        expect(
          SettingsPage.resolveSubmittedSubscriptionUrl(
                inputText: input,
                persistedRealUrl: real,
              ) ==
              real,
          isTrue,
        );
      }
      for (final label in [
        'xn--',
        'xn--abc-',
        'xn--a',
        'xn--!',
        'xn--9999999999',
      ]) {
        final url = 'https://$label.example.test/';
        expect(HttpClient.formatUrlForDisplay(url), url);
      }
      const ipv6 = 'https://[::1]:8080/$_label';
      expect(HttpClient.formatUrlForDisplay(ipv6), ipv6);
    },
  );

  test('JPEG wrapped JAR siteUrl and site_url coexist with JS, live IDN is normalized before fetch and storage', () async {
    final old = io.HttpOverrides.current;
    io.HttpOverrides.global = null;
    addTearDown(() => io.HttpOverrides.global = old);
    final server = await io.HttpServer.bind(io.InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final client = _LoopbackClient('http://127.0.0.1:${server.port}');
    const js = 'https://js.example.test/native.js';
    final body = jsonEncode({
      'sites': [
        {'key': 'closed', 'type': 3, 'api': 'csp_Closed'},
        for (final (key, field) in [('a', 'siteUrl'), ('b', 'site_url')])
          {
            'key': key,
            'type': 3,
            'api': 'csp_Demo',
            'ext': {field: 'https://pan-$key.example.test/'},
          },
        {'key': 'native', 'type': 3, 'api': js},
      ],
    });
    server.listen((req) {
      if (req.uri.path == '/tv') {
        req.response.add([
          0xff,
          0xd8,
          0xff,
          0xe0,
          ...ascii.encode('**${base64.encode(utf8.encode(body))}'),
        ]);
      } else {
        req.response.write(
          '#EXTM3U\n#EXTINF:-1,Demo\nhttps://live.example.test/1.m3u8',
        );
      }
      req.response.close();
    });
    final result = await SubscriptionLoader(httpClient: client)
        .loadFromUrl('${client.origin}/tv');
    expect(result.hasJarCompatibilityApplied, isTrue);
    expect(result.sites.singleWhere((s) => s.apiUrl == js).isCatvodJs, isTrue);
    expect(
      result.sites.map((site) => site.apiUrl),
      unorderedEquals([
        'https://pan-a.example.test',
        'https://pan-b.example.test',
        js,
      ]),
    );

    final manager = await _manager(client: client);
    final live = await manager.importLivePlaylistUrl(
      'http://示例源.example.test/live.m3u',
    );
    const expected = 'http://$_label.example.test/live.m3u';
    expect(client.requestedUrl, expected);
    expect(live.channelCount, 1);
    expect(manager.storage.getLiveSources().single.url, expected);
  });

  testWidgets('TV settings D-Pad enters site cards and keeps delete separate', (
    tester,
  ) async {
    final manager = await _pumpTv(tester);
    expect(find.text(_subscription), findsOneWidget);
    Finder target(String key) => find.byKey(ValueKey('settings_site_$key'));
    void expectFocus(String key) {
      final focus = FocusManager.instance.primaryFocus?.context;
      expect(
        find.descendant(
          of: target(key),
          matching: find.byElementPredicate((element) => element == focus),
        ),
        findsOneWidget,
      );
    }

    for (final label in [
      '手机扫码推送（订阅 / 直播源）',
      '手动添加站源',
      '添加直播 M3U / TXT',
      '粘贴 JSON 导入',
    ]) {
      final button = find.descendant(
        of: find.bySubtype<ButtonStyleButton>(),
        matching: find.text(label),
      );
      await tester.ensureVisible(button);
      Focus.of(tester.element(button)).requestFocus();
      await tester.pumpAndSettle();
      await _press(tester, LogicalKeyboardKey.arrowDown);
      expectFocus('tile_a');
    }
    await _press(tester, LogicalKeyboardKey.select);
    expect(find.text('当前片源已是「测试站a」'), findsOneWidget);
    await _press(tester, LogicalKeyboardKey.arrowDown);
    expectFocus('tile_b');
    await _press(tester, LogicalKeyboardKey.select);
    expect(manager.activeSite?.key, 'b');
    expect(
      find.descendant(of: target('tile_b'), matching: find.text('当前')),
      findsOneWidget,
    );
    expect(find.text('已切换当前片源：测试站b'), findsOneWidget);
    await _press(tester, LogicalKeyboardKey.arrowRight);
    expectFocus('delete_b');
    expect(tester.getSize(target('delete_b')), const Size(40, 40));
    await _press(tester, LogicalKeyboardKey.arrowLeft);
    expectFocus('tile_b');
    await _press(tester, LogicalKeyboardKey.arrowUp);
    expectFocus('tile_a');
    expect(manager.sites, hasLength(2));
    await _press(tester, LogicalKeyboardKey.arrowRight);
    expectFocus('delete_a');
    await _press(tester, LogicalKeyboardKey.select);
    expect(manager.sites.single.key, 'b');
    expect(find.text('已删除站源：测试站a'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'TV rail switcher shows the Chinese subscription and selects a station',
    (tester) async {
      final manager = await _pumpTv(tester, shell: true);
      await _press(tester, LogicalKeyboardKey.arrowLeft);
      for (var i = 0; i < 6; i++) {
        await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
        await tester.pump(const Duration(milliseconds: 40));
      }
      await _press(tester, LogicalKeyboardKey.select);
      final dialog = find.byType(AlertDialog);
      for (final line in [
        '切换当前片源',
        '当前订阅：www.示例源.example.test/tv · 共 2 个可用站源',
        '豆瓣热播',
        '测试站a',
        '测试站b',
      ]) {
        expect(
          find.descendant(of: dialog, matching: find.text(line)),
          findsOneWidget,
        );
      }
      await _press(tester, LogicalKeyboardKey.arrowDown);
      await _press(tester, LogicalKeyboardKey.select);
      expect(dialog, findsNothing);
      expect(manager.activeSite?.key, 'b');
      expect(tester.takeException(), isNull);
    },
  );
}
