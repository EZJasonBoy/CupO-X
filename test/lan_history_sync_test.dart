import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/sync/lan_history_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Per-device preference stores also let us detect redundant writes.
class _Prefs implements SharedPreferences {
  final values = <String, Object>{};
  int writes = 0;

  @override
  String? getString(String key) => values[key] as String?;
  @override
  bool? getBool(String key) => values[key] as bool?;
  @override
  Future<bool> setString(String key, String value) async {
    writes++;
    values[key] = value;
    return true;
  }

  @override
  Future<bool> setBool(String key, bool value) async {
    // Simulate a store whose cache changes only after the write completes.
    await Future<void>.value();
    values[key] = value;
    return true;
  }

  @override
  dynamic noSuchMethod(Invocation invocation) => super.noSuchMethod(invocation);
}

WatchHistoryItem _item(String id, int time) => WatchHistoryItem(
  vodKey: 'demo::$id',
  siteKey: 'demo',
  siteName: '测试',
  vodId: id,
  title: '剧集$id',
  episodeName: '第5集',
  episodeIndex: 4,
  routeIndex: 2,
  positionMs: 1395000,
  durationMs: 2700000,
  updatedAt: time,
);

final loopback = InternetAddress.loopbackIPv4;

Future<void> _released(int http, int udp) async {
  await expectLater(Socket.connect(loopback, http), throwsA(isA<SocketException>()));
  final rebound = await RawDatagramSocket.bind(
    InternetAddress.anyIPv4,
    udp,
    reuseAddress: false,
  );
  rebound.close();
}

void main() {
  late _Prefs pa, pb;
  late StorageService a, b;
  late LanHistorySync first, second;
  late int now;
  late HttpClient client;

  setUp(() async {
    pa = _Prefs();
    pb = _Prefs();
    a = StorageService(preferences: pa, supportDirectory: Directory.systemTemp);
    b = StorageService(preferences: pb, supportDirectory: Directory.systemTemp);
    first = LanHistorySync(a, discoveryPort: 0, broadcast: false);
    second = LanHistorySync(b, discoveryPort: 0, broadcast: false);
    client = HttpClient()..findProxy = (_) => 'DIRECT';
    addTearDown(() {
      client.close(force: true);
      first.dispose();
      second.dispose();
    });
    now = DateTime.now().millisecondsSinceEpoch - 1000;
    await Future.wait([first.start(), second.start()]);
    expect(first.httpPort, isPositive);
    expect(second.httpPort, isPositive);
    expect(first.announcement['deviceId'], isNot(second.announcement['deviceId']));
  });

  test('history snapshots stay current before writes finish and across LAN merges', () async {
    final original = _item('a', now);
    final write = a.upsertWatchHistory(original);
    final firstRead = a.getWatchHistory();
    expect(firstRead.single, same(original));
    expect(firstRead.clear, throwsUnsupportedError);
    await write;
    expect(a.getWatchHistory(), same(firstRead));
    await a.updateWatchProgress(
      siteKey: 'demo', vodId: 'a', positionMs: 42, durationMs: 100,
    );
    expect(a.getWatchHistory().single.positionMs, 42);
    final remote = _item('a', a.getWatchHistory().single.updatedAt + 1);
    await a.mergeWatchHistory([_item('b', now), remote]);
    expect(a.getWatchHistory().first, same(remote));
    await a.mergeWatchHistory([], remoteTombstones: {remote.vodKey: remote.updatedAt});
    expect(a.getWatchHistory().single.vodId, 'b');
    await a.removeWatchHistory('demo::b');
    expect(a.getWatchHistory(), isEmpty);
    await a.upsertWatchHistory(_item('c', now));
    await a.clearWatchHistory();
    expect(a.getWatchHistory(), isEmpty);

    await pa.setString('cupox.watch_history_json', jsonEncode([original, _item('d', now + 1)]));
    final refreshed = a.getWatchHistory();
    expect(refreshed.first.vodId, 'd');
    expect(a.getWatchHistory(), same(refreshed));
    expect(refreshed.clear, throwsUnsupportedError);
    pa.values.remove('cupox.watch_history_json');
    expect(a.getWatchHistory(), isEmpty);
  });

  test('favorite snapshots reflect sorted replacements, toggles and external writes', () async {
    FavoriteItem item(String id, int time) => FavoriteItem(
      siteKey: 'demo', siteName: 'Demo', vodId: id, vodKey: 'demo::$id',
      title: id, addedAt: time,
    );
    final newest = item('a', 2);
    final write = a.addFavorite(newest);
    final snapshot = a.getFavorites();
    expect(snapshot.single, same(newest));
    expect(snapshot.clear, throwsUnsupportedError);
    await write;
    expect(a.getFavorites(), same(snapshot));
    await a.addFavorite(item('b', 1));
    expect(a.getFavorites().first.vodId, 'a');
    await a.addFavorite(item('b', 3));
    expect(a.getFavorites().map((e) => e.vodId), ['b', 'a']);
    await a.removeFavorite('demo', 'b');
    expect(a.getFavorites().single.vodId, 'a');
    expect(await a.toggleFavorite(newest), isFalse);
    expect(a.getFavorites(), isEmpty);
    expect(await a.toggleFavorite(newest), isTrue);
    expect(a.getFavorites().single, same(newest));
    await pa.setString('cupox.favorites_json', jsonEncode([newest, item('c', 4)]));
    final refreshed = a.getFavorites();
    expect(refreshed.first.vodId, 'c');
    expect(a.getFavorites(), same(refreshed));
    expect(refreshed.clear, throwsUnsupportedError);
    await pa.setString('cupox.favorites_json', '');
    expect(a.getFavorites(), isEmpty);
  });

  test(
    'real UDP discovery pulls episode 5, then debounced local progress pushes back',
    () async {
      final original = _item('5', now);
      await a.upsertWatchHistory(original);
      final arrived = Completer<void>();
      void received() => arrived.complete();
      b.watchHistoryRevision.addListener(received);
      final udp = await RawDatagramSocket.bind(loopback, 0);
      addTearDown(udp.close);
      for (final packet in [
        second.announcement,
        {...first.announcement, 'v': 2, 'deviceId': 'other'},
        {...first.announcement, 'protocol': 'other', 'deviceId': 'invalid'},
        first.announcement,
      ]) {
        udp.send(utf8.encode(jsonEncode(packet)), loopback, second.udpPort);
      }
      await arrived.future.timeout(const Duration(seconds: 3));
      b.watchHistoryRevision.removeListener(received);
      expect(second.onlinePeerCount, 1);
      expect(b.getWatchHistory().single.toJson(), original.toJson());
      final pushed = Completer<void>();
      a.watchHistoryRevision.addListener(() => pushed.complete());
      await b.updateWatchProgress(
        siteKey: 'demo',
        vodId: '5',
        positionMs: 1500000,
        durationMs: original.durationMs,
      );
      await pushed.future.timeout(const Duration(seconds: 5));
      expect(a.getWatchHistory().single.positionMs, 1500000);
      expect(second.lastSyncAt, isNotNull);
    },
  );

  test('two-way LWW and unchanged sync performs no preference writes or revisions', () async {
    await a.mergeWatchHistory([_item('a', now), _item('shared', now)]);
    await b.mergeWatchHistory([
      _item('b', now),
      _item('shared', now + 1).copyWith(positionMs: 1),
    ]);
    expect(await first.syncWithPeer(loopback, second.httpPort), isTrue);
    for (final device in [a, b]) {
      expect(device.getWatchHistory().map((e) => e.vodId), ['shared', 'a', 'b']);
      expect(device.findWatchHistory('demo', 'shared')!.positionMs, 1);
    }
    final before = (
      pa.writes,
      pb.writes,
      a.watchHistoryRevision.value,
      b.watchHistoryRevision.value,
    );
    await a.upsertWatchHistory(_item('shared', now));
    expect(await first.syncNow(), 1);
    expect(await second.syncWithPeer(loopback, first.httpPort), isTrue);
    expect((
      pa.writes,
      pb.writes,
      a.watchHistoryRevision.value,
      b.watchHistoryRevision.value,
    ), before);
  });

  test(
    'remove and clear propagate both ways without resurrection; expiry is persisted',
    () async {
      await a.mergeWatchHistory([_item('a', now), _item('b', now)]);
      await first.syncWithPeer(loopback, second.httpPort);
      await a.removeWatchHistory('demo::a');
      expect(await first.syncNow(), 1);
      expect(b.getWatchHistory().single.vodId, 'b');
      await b.clearWatchHistory();
      await first.syncNow();
      await second.syncWithPeer(loopback, first.httpPort);
      for (final device in [a, b]) {
        expect(device.getWatchHistory(), isEmpty);
        expect(device.getWatchHistoryTombstones().length, 2);
      }
      final deleted = a.getWatchHistoryTombstones()['demo::a']!;
      expect(await a.mergeWatchHistory([_item('a', deleted)]), isFalse);
      await a.upsertWatchHistory(_item('a', deleted + 1));
      expect(a.getWatchHistoryTombstones().keys, ['demo::b']);
      await a.mergeWatchHistory([], nowMs: now + const Duration(days: 31).inMilliseconds);
      expect(a.getWatchHistoryTombstones(nowMs: now), isEmpty);
    },
  );

  test('tie, legacy timestamp, normalized keys and newest 200 are deterministic', () async {
    final legacy = WatchHistoryItem.fromJson(_item('1', now).toJson()..remove('updatedAt'));
    expect(legacy.updatedAt, 0);
    await a.mergeWatchHistory([
      for (var i = 0; i < 201; i++) _item('$i', now + i),
      _item('1', now + 1).copyWith(vodKey: '', positionMs: 1600000),
      legacy,
    ]);
    expect(a.getWatchHistory(), hasLength(200));
    expect(a.getWatchHistory().first.vodId, '200');
    expect(a.getWatchHistory().last.positionMs, 1600000);
    expect(a.findWatchHistory('demo', '0'), isNull);
  });

  test('Pan and CatVod URL IDs, CDN image queries and deletions sync both ways', () async {
    const host = 'http://127.0.0.1';
    final pan = _item(
      '/detail?id=7&route=2',
      now,
    ).copyWith(posterUrl: '$host/p.jpg?imageView2/1/w/320/h/480');
    final cat = _item(
      '$host/show?id=8&name=a@b#part',
      now + 1,
    ).copyWith(posterUrl: '$host/c.jpg?x-oss-process=image/resize,w_320&v=1');
    await a.upsertWatchHistory(pan);
    await b.upsertWatchHistory(cat);
    expect(await first.syncWithPeer(loopback, second.httpPort), isTrue);
    expect(b.findWatchHistory('demo', pan.vodId)?.toJson(), pan.toJson());
    expect(a.findWatchHistory('demo', cat.vodId)?.toJson(), cat.toJson());

    await a.removeWatchHistory(cat.vodKey);
    await b.removeWatchHistory(pan.vodKey);
    expect(await first.syncNow(), 1);
    expect(await second.syncWithPeer(loopback, first.httpPort), isTrue);
    for (final device in [a, b]) {
      expect(device.getWatchHistory(), isEmpty);
      expect(
        device.getWatchHistoryTombstones().keys,
        unorderedEquals([pan.vodKey, cat.vodKey]),
      );
    }
  });

  test('poster sanitization preserves CDN transforms and the rest of the batch', () async {
    const base = 'http://127.0.0.1/image.jpg';
    const transform = 'x-oss-process=image/resize,w_180';
    const marker = 'synthetic-private-marker';
    final mixed = Uri.parse(base).replace(userInfo: marker);
    await a.upsertWatchHistory(
      _item(
        'mixed',
        now,
      ).copyWith(posterUrl: '$mixed?$transform&access_token=$marker&v=2@Referer=$marker'),
    );
    await a.upsertWatchHistory(
      _item('headers', now).copyWith(posterUrl: '$base?@Cookie=$marker'),
    );
    await a.upsertWatchHistory(_item('plain', now));
    expect(await second.syncWithPeer(loopback, first.httpPort), isTrue);
    expect(b.getWatchHistory(), hasLength(3));
    expect(b.findWatchHistory('demo', 'mixed')!.posterUrl, '$base?$transform&v=2');
    expect(b.findWatchHistory('demo', 'headers')!.posterUrl, base);
    expect(jsonEncode(b.getWatchHistory()), isNot(contains(marker)));
  });

  test('announcement and HTTP expose only playback fields and safe tombstones', () async {
    const marker = 'synthetic-private-marker';
    await a.setQuarkCookie(marker);
    await a.setUcCookie(marker);
    await a.setBaiduCookie(marker);
    await a.setTmdbToken(marker);
    await a.setSubscriptionUrl('http://127.0.0.1/$marker');
    await a.upsertWatchHistory(_item('a', now).copyWith(posterUrl: a.subscriptionUrl));
    await a.removeWatchHistory('demo::old');
    await a.removeWatchHistory('demo::${a.subscriptionUrl}');
    final get = await client.get(loopback.address, first.httpPort, '/sync/history');
    final response = await get.close();
    expect(response.statusCode, 200);
    final raw = await utf8.decoder.bind(response).join();
    final body = jsonDecode(raw) as Map;
    expect(body.keys, unorderedEquals(['history', 'tombstones']));
    final row = (body['history'] as List).single as Map;
    expect(
      row.keys,
      unorderedEquals([
        'vodKey',
        'siteKey',
        'siteName',
        'vodId',
        'title',
        'posterUrl',
        'episodeName',
        'episodeIndex',
        'routeIndex',
        'positionMs',
        'durationMs',
        'updatedAt',
      ]),
    );
    expect(row['posterUrl'], isEmpty);
    expect((body['tombstones'] as Map).keys, ['demo::old']);
    expect(
      first.announcement.keys,
      unorderedEquals(['protocol', 'v', 'deviceId', 'deviceName', 'httpPort', 'updatedAt']),
    );
    for (final payload in [raw, jsonEncode(first.announcement)]) {
      expect(payload, isNot(contains(marker)));
      expect(
        payload.toLowerCase(),
        isNot(matches(RegExp('cookie|token|proxy|subscription|password'))),
      );
    }
    expect(jsonEncode(first.announcement), isNot(contains('剧集')));
    expect(await first.syncWithPeer(loopback, second.httpPort), isTrue);
    expect(b.getWatchHistory().single.posterUrl, isEmpty);
    expect(b.getWatchHistoryTombstones().keys, ['demo::old']);
  });

  test('malformed, fixed-length and chunked oversized requests never merge', () async {
    Future<int> post(List<int> bytes, {bool chunked = false}) async {
      final req = await client.post(loopback.address, first.httpPort, '/sync/merge');
      if (!chunked) req.contentLength = bytes.length;
      req.add(bytes);
      final response = await req.close();
      await response.drain<void>();
      return response.statusCode;
    }

    expect(await post(utf8.encode('{"history":[{}],"tombstones":{}}')), 400);
    final valid = _item('a', now).toJson();
    for (final invalid in [
      {...valid, 'vodKey': 'demo::other'},
      {...valid, 'positionMs': -1},
      {...valid, 'updatedAt': 'invalid'},
    ]) {
      expect(
        await post(
          utf8.encode(
            jsonEncode({
              'history': [valid, invalid],
              'tombstones': {},
            }),
          ),
        ),
        400,
      );
    }
    final large = List.filled(1024 * 1024 + 1, 32);
    expect(await post(large), 413);
    expect(await post(large, chunked: true), 413);
    expect(a.watchHistoryRevision.value, 0);
  });

  test('stop cancels timer work and interrupts one shared in-flight peer request', () async {
    await first.stop();
    final timers = <Timer>[];
    await runZoned(
      () async {
        await first.start();
        await a.upsertWatchHistory(_item('a', now));
      },
      zoneSpecification: ZoneSpecification(
        createTimer: (self, parent, zone, delay, callback) {
          final timer = parent.createTimer(zone, delay, callback);
          timers.add(timer);
          return timer;
        },
        createPeriodicTimer: (self, parent, zone, delay, callback) {
          final timer = parent.createPeriodicTimer(zone, delay, callback);
          timers.add(timer);
          return timer;
        },
      ),
    );
    expect(timers.where((timer) => timer.isActive).length, greaterThanOrEqualTo(2));
    final stalled = await HttpServer.bind(loopback, 0);
    addTearDown(() => stalled.close(force: true));
    final arrived = Completer<void>();
    stalled.listen((_) => arrived.complete());
    final pending = first.syncWithPeer(loopback, stalled.port);
    await arrived.future.timeout(const Duration(seconds: 2));
    expect(first.isSyncing, isTrue);
    expect(first.syncWithPeer(loopback, stalled.port), same(pending));
    await first.stop();
    expect(await pending.timeout(const Duration(seconds: 1)), isFalse);
    expect(timers.where((timer) => timer.isActive), isEmpty);
    expect(first.isSyncing, isFalse);
  });

  test('switch, stop, restart and dispose close both ports even with scheduled work', () async {
    final id = first.announcement['deviceId'];
    await first.syncWithPeer(loopback, second.httpPort);
    await a.upsertWatchHistory(_item('a', now));
    final http = first.httpPort, udp = first.udpPort;
    expect(udp, isPositive);
    await first.setEnabled(false);
    expect(a.lanHistorySyncEnabled, isFalse);
    expect(first.onlinePeerCount, 0);
    expect(first.isSyncing, isFalse);
    await _released(http, udp);
    await first.start();
    expect(first.isRunning, isFalse);
    await first.setEnabled(true);
    expect(first.isRunning, isTrue);
    expect(first.announcement['deviceId'], id);
    final nextHttp = first.httpPort, nextUdp = first.udpPort;
    await first.stop();
    await _released(nextHttp, nextUdp);
    final pending = first.start();
    await first.stop();
    await pending;
    expect(first.isRunning, isFalse);
    final disposable = LanHistorySync(a, discoveryPort: 0, broadcast: false);
    await disposable.start();
    final lastHttp = disposable.httpPort, lastUdp = disposable.udpPort;
    disposable.dispose();
    await _released(lastHttp, lastUdp);
  });
}
