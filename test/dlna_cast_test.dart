import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cupo_x/core/cast/dlna_cast_service.dart';
import 'package:cupo_x/core/cast/ios_native_cast_bridge.dart';
import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:flutter/services.dart';
import 'package:cupo_x/ui/theme/cupo_theme.dart';
import 'package:cupo_x/ui/widgets/dlna_cast_widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:xml/xml.dart';

class _Loopback extends HttpOverrides {}

String _description({String base = '', bool volume = true}) =>
    '''
<root xmlns="urn:schemas-upnp-org:device-1-0">
  <URLBase>$base</URLBase><device>
  <friendlyName>客厅 &amp; TV</friendlyName><modelName>Test</modelName>
  <manufacturer>Fixture</manufacturer><UDN>uuid:local</UDN>
  <deviceList><device><serviceList>
  <service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
  <controlURL>transport</controlURL></service>
  ${volume ? '<service><serviceType>urn:schemas-upnp-org:service:RenderingControl:1</serviceType><controlURL>/volume</controlURL></service>' : ''}
  </serviceList></device></deviceList></device>
</root>''';

Future<HttpServer> _server() async {
  final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => server.close(force: true));
  return server;
}

Future<RawDatagramSocket> _udp() async {
  final socket = await RawDatagramSocket.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(socket.close);
  return socket;
}

Future<({int port, String location, List<String> packets})> _renderer({
  bool waitForRetry = false,
  bool dropFirstRound = false,
}) async {
  const commonPorts = {
    49152,
    49153,
    49154,
    49595,
    56789,
    49200,
    38400,
    9958,
    8200,
    9197,
    1400,
  };
  var tv = await _server();
  while (commonPorts.contains(tv.port)) {
    tv = await _server();
  }
  final path = '/dev/${tv.port}/desc.xml';
  final location = 'http://127.0.0.1:${tv.port}$path';
  var downloads = 0;
  tv.listen((request) async {
    final response = request.response;
    if (request.uri.path == path) {
      downloads++;
      // Keep this download alive beyond the 2.5 s UDP receive window.
      if (waitForRetry) {
        await Future<void>.delayed(const Duration(milliseconds: 1850));
      }
      response.headers.contentType = ContentType(
        'text',
        'xml',
        charset: 'utf-8',
      );
      response.write(_description());
    } else {
      response.statusCode = 404;
    }
    await response.close();
  });
  addTearDown(() => expect(downloads, 1));

  final udp = await _udp();
  final packets = <String>[];
  var rounds = 0;
  udp.listen((event) {
    if (event != RawSocketEvent.read) return;
    final packet = udp.receive()!;
    final message = ascii.decode(packet.data);
    packets.add(message);
    if (!message.contains('HOST: 239.255.255.250:1900\r\n') ||
        !message.contains('ST: ssdp:all\r\n')) {
      return;
    }
    rounds++;
    if ((waitForRetry || dropFirstRound) && rounds == 1) return;
    final reply = ascii.encode(
      'HTTP/1.1 200 OK\r\nLoCaTiOn: $location\r\n\r\n',
    );
    udp.send(reply, packet.address, packet.port);
    udp.send(reply, packet.address, packet.port);
  });
  return (port: udp.port, location: location, packets: packets);
}

class _PickerService extends DlnaCastService {
  final result = Completer<DlnaDevice?>();
  String? target;
  bool disposed = false;

  @override
  Future<void> discover({
    required void Function(DlnaDevice) onDevice,
    required void Function(String) onHint,
    Stream<String>? knownHosts,
  }) async {}

  @override
  Future<DlnaDevice?> probeManualTarget(String rawInput) {
    target = rawInput;
    return result.future;
  }

  @override
  void dispose() {
    disposed = true;
    super.dispose();
  }
}

void main() {
  test(
    'unicast scans only a physical private /24 and skips local addresses',
    () {
      final excluded = [
        for (final name in [
          'utun4',
          'tun0',
          'TAP1',
          'ppp0',
          'docker0',
          'vmnet2',
          'bridge0',
          'awdl0',
          'llw0',
          'pdp_ip0',
          'lo0',
        ])
          (interfaceName: name, address: '192.168.9.1'),
        for (final ip in [
          '127.0.0.1',
          '0.1.2.3',
          '169.254.2.4',
          '198.18.1.2',
          '198.19.1.2',
          for (final second in [63, 128]) '100.$second.0.1',
          '::1',
          'invalid',
        ])
          (interfaceName: 'en0', address: ip),
      ];
      final build = DlnaCastService.buildLanUnicastTargets;
      expect(build(excluded), isEmpty);
      final targets = build([
        ...excluded,
        (interfaceName: 'eth0', address: '172.16.1.8'),
        (interfaceName: 'wlan0', address: '10.1.1.5'),
        (interfaceName: 'en1', address: '192.168.8.4'),
        (interfaceName: 'en0', address: '192.168.1.30'),
      ]);
      expect(targets, hasLength(253));
      expect(targets.first, '192.168.1.1');
      expect(targets.last, '192.168.1.254');
      expect(targets, isNot(contains('192.168.1.30')));
    },
  );

  test('hotel CGNAT addresses require a physical LAN interface', () {
    final build = DlnaCastService.buildLanUnicastTargets;
    final select = DlnaCastService.selectBestLanIpv4ForTarget;
    const hotel = (interfaceName: 'en0', address: '100.64.12.34');
    for (final name in ['utun0', 'ppp0', 'pdp_ip0', 'tun0', 'bridge0']) {
      final virtual = [(interfaceName: name, address: hotel.address)];
      expect(build(virtual), isEmpty);
      expect(select(virtual), '127.0.0.1');
    }
    const candidates = [hotel, (interfaceName: 'utun4', address: '198.18.0.5')];
    expect(select(candidates), hotel.address);
    expect(build(candidates), [
      for (var i = 1; i <= 254; i++)
        if (i != 34) '100.64.12.$i',
    ]);
    expect(
      build([(interfaceName: 'wlan0', address: '100.127.1.9')]),
      hasLength(253),
    );
  });

  test(
    'silent multicast falls back and resends after dropped permission-window packets',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final tv = await _renderer(dropFirstRound: true);
      final service = DlnaCastService(
        ssdpPort: tv.port,
        multicastSender: (_, data, _, _) => data.length,
        unicastTargetsProvider: () async => ['127.0.0.1'],
        multicastFallbackDelay: const Duration(milliseconds: 50),
        unicastResendDelay: const Duration(milliseconds: 60),
      );
      addTearDown(service.dispose);
      final found = Completer<DlnaDevice>();
      final hints = <String>[];
      await service.discover(onDevice: found.complete, onHint: hints.add);
      expect(hints, isEmpty);
      expect(
        (await found.future.timeout(const Duration(seconds: 3))).locationUrl,
        tv.location,
      );
      expect(hints.single, '正在局域网扫描投屏设备…');
      expect(tv.packets, hasLength(12));
      service.stopDiscovery();
      expect(service.hasActiveDiscoverySocket, isFalse);
      expect(service.activeProbeCount, 0);
    }, _Loopback()),
  );

  test(
    'Bonjour hosts feed a running search once per IPv4, independent of /24',
    () => HttpOverrides.runWithHttpOverrides(() async {
      expect(DlnaCastService.isValidKnownHost('10.10.3.20'), isTrue);
      for (final host in [
        '0.0.0.0',
        '198.18.0.2',
        '198.19.1.1',
        '169.254.1.2',
        '::1',
        'invalid',
      ]) {
        expect(DlnaCastService.isValidKnownHost(host), isFalse);
      }
      final tv = await _renderer();
      final hosts = StreamController<String>.broadcast(sync: true);
      addTearDown(hosts.close);
      final service = DlnaCastService(
        ssdpPort: tv.port,
        multicastSender: (_, data, _, _) => data.length,
        unicastTargetsProvider: () async => fail('unexpected subnet scan'),
        multicastFallbackDelay: const Duration(milliseconds: 400),
      );
      addTearDown(service.dispose);
      final found = Completer<DlnaDevice>();
      final search = service.discover(
        knownHosts: hosts.stream,
        onDevice: found.complete,
        onHint: fail,
      );
      hosts.add(' 127.0.0.1 ');
      await search;
      service.probeKnownHosts(['127.0.0.1', 'invalid']);
      expect(
        (await found.future.timeout(const Duration(seconds: 3))).locationUrl,
        tv.location,
      );
      expect(tv.packets, hasLength(6));
      expect(service.hasActiveDiscoverySocket, isTrue);
      service.stopDiscovery();
      expect(hosts.hasListener, isFalse);
      service.probeKnownHosts(['127.0.0.1']);
      expect(service.hasActiveDiscoverySocket, isFalse);
      expect(service.activeProbeCount, 0);
    }, _Loopback()),
  );

  test('AirPlay keeps compatible streams and prefers MP4 or HLS over MKV', () {
    const mkv = StreamVariant(
      label: '原画',
      url: 'https://example.org/film.MKV?q=.mp4',
    );
    const mp4 = StreamVariant(
      label: '高清',
      url: 'https://example.org/film.mp4?q=.mkv',
    );
    const hls = StreamVariant(
      label: '转码',
      url: 'https://example.org/film.m3u8',
      isTranscoded: true,
    );
    const opaque = StreamVariant(label: '原画', url: 'https://example.org/play');
    final select = AirPlayVariantSelector.selectForAirPlay;
    for (final video in [mp4, hls]) {
      final kept = select([mkv, video], selectedIndex: 1);
      expect(kept.variant, video);
      expect(kept.switched, isFalse);
      final switched = select(
        [mkv, opaque, video],
        selectedIndex: 0,
        fileName: 'film.mkv',
      );
      expect(switched.index, 2);
      expect(switched.switched, isTrue);
      expect(switched.unsupportedMkv, isFalse);
    }
    for (final name in ['Movie #1.mkv', ' Movie ?2.MKV ']) {
      expect(AirPlayVariantSelector.isMkvStream('', fileName: name), isTrue);
      expect(
        select([opaque], selectedIndex: 0, fileName: name).unsupportedMkv,
        isTrue,
      );
      expect(select([opaque, mp4], selectedIndex: 0, fileName: name).index, 1);
    }
    final unsupported = select(
      [mkv, opaque],
      selectedIndex: 0,
      fileName: 'film.MKV',
    );
    expect(unsupported.variant, isNull);
    expect(unsupported.unsupportedMkv, isTrue);
    expect(unsupported.hint, contains('DLNA'));
    expect(
      select(
        [mkv, opaque.copyWith(isTranscoded: true)],
        selectedIndex: 0,
        fileName: 'film.mkv',
      ).index,
      1,
    );
  });

  testWidgets('AirPlay picker and native bridge lifecycle', (t) async {
    const channel = MethodChannel('test.cupox.cast');
    final messenger = t.binding.defaultBinaryMessenger;
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return null;
    });
    final bridge = IosNativeCastBridge(channel: channel);
    addTearDown(() => channel.setMethodCallHandler(null));
    final service = _PickerService();
    addTearDown(service.dispose);
    var taps = 0;
    await t.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: DlnaDevicePickerSheet(
            service: service,
            iosCastBridge: bridge,
            showAirPlayOption: true,
            onAirPlayTap: () => taps++,
          ),
        ),
      ),
    );
    expect(calls.single.method, 'startBonjourDiscovery');
    final card = find.text('Apple AirPlay 投屏（推荐 · 酒店/投影直连）');
    expect(card, findsOneWidget);
    await t.tap(card);
    expect(taps, 1);
    final host = bridge.bonjourHosts.first;
    final state = bridge.airPlayStates.first;
    Future<void> emit(String method, Map<String, Object> args) =>
        messenger.handlePlatformMessage(
          channel.name,
          channel.codec.encodeMethodCall(MethodCall(method, args)),
          null,
        );
    await emit('onBonjourHost', {
      'host': '10.10.3.20',
      'name': '投影',
      'type': '_airplay._tcp.',
    });
    expect((await host).host, '10.10.3.20');
    await emit('onAirPlayState', {
      'active': true,
      'playing': true,
      'positionMs': 12345,
      'durationMs': 90000,
      'routeName': '投影',
    });
    final playing = await state;
    expect(playing.active && playing.playing, isTrue);
    expect(playing.routeName, '投影');
    expect(playing.position.inMilliseconds, 12345);
    expect(playing.duration.inSeconds, 90);
    await t.pumpWidget(const SizedBox.shrink());
    expect(calls.last.method, 'stopBonjourDiscovery');
    await bridge.startAirPlay(
      url: 'https://example.org/video.mp4',
      position: playing.position,
    );
    expect(calls.last.arguments['positionMs'], 12345);
    await bridge.airPlaySeek(const Duration(seconds: 20));
    expect(calls.last.arguments['positionMs'], 20000);
    await bridge.airPlayStop();
    expect(calls.last.method, 'airPlayStop');
  });

  test('successful multicast keeps both renderer searches and retry', () async {
    final packets = <String>[];
    final retried = Completer<void>();
    final service = DlnaCastService(
      multicastSender: (socket, data, address, port) {
        expect(address.address, '239.255.255.250');
        expect(port, 1900);
        packets.add(ascii.decode(data));
        if (packets.length == 4) retried.complete();
        return data.length;
      },
      unicastTargetsProvider: () async => fail('unexpected unicast'),
    );
    addTearDown(service.dispose);
    await service.discover(onDevice: (_) {}, onHint: fail);
    await retried.future.timeout(const Duration(seconds: 3));
    expect(
      packets[0],
      contains('ST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n'),
    );
    expect(
      packets[1],
      contains('ST: urn:schemas-upnp-org:service:AVTransport:1\r\n'),
    );
    expect(packets.skip(2), packets.take(2));
  });

  test(
    'multicast failure discovers a loopback renderer by unicast',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final tv = await _renderer();
      final service = DlnaCastService(
        ssdpPort: tv.port,
        multicastSender: (_, _, _, _) => throw const SocketException('denied'),
        unicastTargetsProvider: () async => ['127.0.0.1'],
      );
      addTearDown(service.dispose);
      final hints = <String>[];
      final found = Completer<DlnaDevice>();
      await service.discover(onDevice: found.complete, onHint: hints.add);
      final device = await found.future.timeout(const Duration(seconds: 4));
      expect(device.locationUrl, tv.location);
      expect(device.friendlyName, '客厅 & TV');
      expect(hints, ['正在局域网扫描投屏设备…']);
      expect(hints.join(), isNot(contains('无法使用局域网组播')));
      expect(tv.packets, hasLength(6));
      expect(
        tv.packets.first,
        'M-SEARCH * HTTP/1.1\r\nHOST: 127.0.0.1:${tv.port}\r\n'
        'MAN: "ssdp:discover"\r\nMX: 2\r\nST: urn:schemas-upnp-org:device:MediaRenderer:1\r\n\r\n',
      );
    }, _Loopback()),
  );

  test(
    'manual IP retries both HOST formats and finishes a late LOCATION download',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final tv = await _renderer(waitForRetry: true);
      final service = DlnaCastService(ssdpPort: tv.port);
      addTearDown(service.dispose);
      final device = await service.probeManualTarget('127.0.0.1');
      expect(device?.locationUrl, tv.location);
      expect(
        device?.avTransportControlUrl,
        tv.location.replaceFirst('desc.xml', 'transport'),
      );
      expect(tv.packets, hasLength(12));
      for (final host in ['127.0.0.1:${tv.port}', '239.255.255.250:1900']) {
        final messages = tv.packets.where((p) => p.contains('HOST: $host\r\n'));
        expect(messages, hasLength(6));
        for (final st in [
          'device:MediaRenderer:1',
          'service:AVTransport:1',
          'ssdp:all',
        ]) {
          expect(
            messages.where((p) => p.contains('$st\r\n\r\n')),
            hasLength(2),
          );
        }
      }
      expect(service.hasActiveDiscoverySocket, isFalse);
      expect(service.activeProbeCount, 0);
    }, _Loopback()),
  );

  for (final manual in [false, true]) {
    test(
      'cancel silent unicast ${manual ? 'manual IP' : 'discovery'}',
      () => HttpOverrides.runWithHttpOverrides(() async {
        final udp = await _udp();
        final received = Completer<void>();
        udp.listen((event) {
          if (event != RawSocketEvent.read) return;
          if (udp.receive() != null && !received.isCompleted) {
            received.complete();
          }
        });
        final service = DlnaCastService(
          ssdpPort: udp.port,
          multicastSender: (_, _, _, _) => 0,
          unicastTargetsProvider: () async => ['127.0.0.1'],
        );
        addTearDown(service.dispose);
        Future<DlnaDevice?>? result;
        if (manual) {
          result = service.probeManualTarget('127.0.0.1');
        } else {
          await service.discover(
            onDevice: (_) => fail('unexpected device'),
            onHint: (_) {},
          );
        }
        await received.future.timeout(const Duration(seconds: 2));
        expect(service.hasActiveDiscoverySocket, isTrue);
        if (manual) {
          service.dispose();
          expect(
            await result!.timeout(const Duration(milliseconds: 300)),
            isNull,
          );
        } else {
          service.stopDiscovery();
        }
        expect(service.hasActiveDiscoverySocket, isFalse);
        expect(service.activeProbeCount, 0);
      }, _Loopback()),
    );
  }

  testWidgets('picker shows empty input, connection progress and failure', (
    t,
  ) async {
    final service = _PickerService();
    addTearDown(service.dispose);
    await t.pumpWidget(
      MaterialApp(
        theme: CupoTheme.build(),
        home: Scaffold(body: DlnaDevicePickerSheet(service: service)),
      ),
    );
    expect(find.text('投屏到电视 / 投影'), findsOneWidget);
    expect(find.textContaining('电视/投影无需安装 CupO-X'), findsOneWidget);
    await t.tap(find.text('连接'));
    await t.pump();
    expect(find.text('请输入电视/投影的局域网 IP 或描述地址'), findsOneWidget);
    expect(service.target, isNull);
    await t.enterText(find.byType(TextField), ' 192.168.1.88 ');
    await t.tap(find.text('连接'));
    await t.pump();
    expect(service.target, '192.168.1.88');
    expect(find.text('正在连接 192.168.1.88…'), findsOneWidget);
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('连接中…'), findsOneWidget);
    expect(t.widget<FilledButton>(find.byType(FilledButton)).onPressed, isNull);
    service.result.complete(null);
    await t.pumpAndSettle();
    final failure = find.text(
      '未发现该 IP 的 DLNA 投屏服务，请确认电视/投影已开启自带投屏（无需安装 CupO-X）且与手机在同一 Wi-Fi',
    );
    expect(t.widget<Text>(failure).style?.color, CupoColors.gold);
    expect(find.byType(CircularProgressIndicator), findsNothing);
    expect(find.text('连接'), findsOneWidget);
    await t.pumpWidget(const SizedBox.shrink());
    expect(service.disposed, isFalse);
  });

  test(
    'device description resolves nested services and optional volume',
    () async {
      final location = Uri.parse('http://127.0.0.1:1234/a/root.xml');
      final device = DlnaCastService.parseDeviceDescriptionXml(
        _description(base: 'http://127.0.0.1:4567/b/'),
        location,
      )!;
      expect(device.avTransportControlUrl, 'http://127.0.0.1:4567/b/transport');
      expect(device.renderingControlUrl, 'http://127.0.0.1:4567/volume');
      expect(device.dedupKey, 'uuid:local');
      expect(device.manufacturer, 'Fixture');
      expect(device.modelName, 'Test');
      final basic = DlnaCastService.parseDeviceDescriptionXml(
        _description(volume: false),
        location,
      )!;
      expect(basic.avTransportControlUrl, 'http://127.0.0.1:1234/a/transport');
      expect(basic.supportsVolume, isFalse);
      final service = DlnaCastService();
      addTearDown(service.dispose);
      expect(await service.probeManualTarget('127.0.0.1:70000'), isNull);
      expect(await service.getVolume(basic), isNull);
      await service.setVolume(basic, 42);
      expect(
        DlnaCastService.parseDeviceDescriptionXml('<root/>', location),
        isNull,
      );
      expect(
        DlnaCastService.parseDeviceDescriptionXml('<html>', location),
        isNull,
      );
      expect(DlnaPositionInfo('NOT_IMPLEMENTED', '').position, Duration.zero);
    },
  );

  test(
    'manual description and IP:port connect to a real SOAP renderer',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final tv = await _server();
      final base = 'http://127.0.0.1:${tv.port}';
      final requests = <String, XmlDocument>{};
      final paths = <String, String>{};
      final types = <String, String>{};
      tv.listen((req) async {
        final res = req.response;
        res.headers.contentType = ContentType('text', 'xml', charset: 'utf-8');
        if (req.method == 'GET') {
          if (req.uri.path == '/dmr/description.xml') {
            res.write(_description());
          } else {
            res.statusCode = 404;
          }
        } else {
          final header = req.headers.value('soapaction')!;
          final action = header.split('#').last.replaceAll('"', '');
          final body = XmlDocument.parse(await utf8.decoder.bind(req).join());
          requests[action] = body;
          paths[action] = req.uri.path;
          types[action] = header;
          final payload = switch (action) {
            'GetPositionInfo' => '<RelTime>1:02:03.250</RelTime><TrackDuration>02:30:00</TrackDuration>',
            'GetTransportInfo' => '<CurrentTransportState>PLAYING</CurrentTransportState><CurrentTransportStatus>OK</CurrentTransportStatus>',
            'GetVolume' => '<CurrentVolume>42</CurrentVolume>',
            _ => '',
          };
          res.write(
            '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/"><s:Body><u:${action}Response xmlns:u="urn:fixture">$payload</u:${action}Response></s:Body></s:Envelope>',
          );
        }
        await res.close();
      });
      final service = DlnaCastService();
      addTearDown(service.dispose);
      final device = (await service.probeManualTarget(
        '$base/dmr/description.xml',
      ))!;
      expect(device.friendlyName, '客厅 & TV');
      expect(
        (await service.probeManualTarget('127.0.0.1:${tv.port}'))?.dedupKey,
        device.dedupKey,
      );
      const url = 'http://127.0.0.1:51234/hls.m3u8?track=1&u=2';
      const title = '''甲"乙' <电影> & 特别篇''';
      expect(
        DlnaCastService.xmlEscape(title),
        '甲&quot;乙&apos; &lt;电影&gt; &amp; 特别篇',
      );
      await service.setAvTransportUri(
        device,
        url,
        title: title,
        mimeType: 'application/vnd.apple.mpegurl',
      );
      await service.play(device);
      await service.pause(device);
      await service.seek(device, const Duration(seconds: 3723));
      final pos = await service.getPositionInfo(device);
      expect(pos.position, const Duration(seconds: 3723, milliseconds: 250));
      expect(pos.duration, const Duration(minutes: 150));
      final info = await service.getTransportInfo(device);
      expect((info.state, info.status), ('PLAYING', 'OK'));
      expect(await service.getVolume(device), 42);
      await service.setVolume(device, 120);
      await service.stop(device);
      expect(requests.keys, [
        'SetAVTransportURI',
        'Play',
        'Pause',
        'Seek',
        'GetPositionInfo',
        'GetTransportInfo',
        'GetVolume',
        'SetVolume',
        'Stop',
      ]);
      for (final action in requests.keys) {
        final volume = action.endsWith('Volume');
        expect(paths[action], volume ? '/volume' : '/dmr/transport');
        expect(
          types[action],
          '"urn:schemas-upnp-org:service:${volume ? 'RenderingControl' : 'AVTransport'}:1#$action"',
        );
        expect(
          requests[action]!.findAllElements('InstanceID').single.innerText,
          '0',
        );
      }
      String arg(String action, String name) =>
          requests[action]!.findAllElements(name).single.innerText;
      expect(arg('SetAVTransportURI', 'CurrentURI'), url);
      final metadata = XmlDocument.parse(
        arg('SetAVTransportURI', 'CurrentURIMetaData'),
      );
      expect(
        metadata.descendantElements
            .singleWhere((e) => e.name.local == 'title')
            .innerText,
        title,
      );
      final resource = metadata.findAllElements('res').single;
      expect(resource.innerText, url);
      expect(
        resource.getAttribute('protocolInfo'),
        'http-get:*:application/vnd.apple.mpegurl:*',
      );
      expect(arg('Seek', 'Target'), '01:02:03');
      expect(arg('Seek', 'Unit'), 'REL_TIME');
      expect(arg('SetVolume', 'DesiredVolume'), '100');
      expect(arg('GetVolume', 'Channel'), 'Master');
    }, _Loopback()),
  );

  test(
    'closing discovery aborts an unfinished description download',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final tv = await _server();
      final started = Completer<void>();
      tv.listen((request) async {
        final response = request.response;
        response.write('<root>');
        await response.flush();
        started.complete();
      });
      final service = DlnaCastService();
      addTearDown(service.dispose);
      final probe = service.probeManualTarget(
        'http://127.0.0.1:${tv.port}/description.xml',
      );
      await started.future;
      expect(service.activeProbeCount, 1);
      service.stopDiscovery();
      expect(service.activeProbeCount, 0);
      expect(await probe.timeout(const Duration(seconds: 1)), isNull);
    }, _Loopback()),
  );

  test('delivery policy and physical subnet selection', () {
    const public = 'https://media.example.org/movie.mp4';
    final classify = DlnaCastService.classifyDeliveryMode;
    expect(classify(streamUrl: public), CastDeliveryMode.direct);
    expect(
      classify(streamUrl: public, useLocalProxy: true),
      CastDeliveryMode.lanRelay,
    );
    for (final header in [
      'Cookie',
      'authorization',
      'REFERER',
      'Origin',
      'User-Agent',
    ]) {
      expect(
        classify(streamUrl: public, headers: {header: 'fixture'}),
        CastDeliveryMode.lanRelay,
      );
      expect(
        classify(streamUrl: public, headers: {header: ''}),
        CastDeliveryMode.direct,
      );
    }
    for (final url in [
      'file:///movie.mp4',
      'http://127.0.0.1/',
      'http://localhost/',
      'http://[::1]/',
      'http://0.0.0.0/',
      'https://pan.quark.cn/',
      'https://drive.uc.cn/',
      'https://pcs.baidu.com/',
    ]) {
      expect(classify(streamUrl: url), CastDeliveryMode.lanRelay);
    }
    const candidates = [
      (interfaceName: 'utun4', address: '198.18.0.5'),
      (interfaceName: 'en0', address: '192.168.1.30'),
      (interfaceName: 'docker0', address: '10.20.3.1'),
      (interfaceName: 'eth1', address: '169.254.2.4'),
      (interfaceName: 'wlan0', address: '10.20.3.7'),
    ];
    final select = DlnaCastService.selectBestLanIpv4ForTarget;
    expect(select(candidates, targetHost: '10.20.3.40'), '10.20.3.7');
    expect(select(candidates, targetHost: '10.20.4.40'), '10.20.3.7');
    expect(select(candidates, targetHost: '198.18.0.3'), '192.168.1.30');
  });

  test(
    'LAN relay isolates the selected stream, rewrites playlists and closes its port',
    () => HttpOverrides.runWithHttpOverrides(() async {
      final upstream = await _server();
      final origin = 'http://127.0.0.1:${upstream.port}';
      const headers = {
        'Cookie': 'fixture=private-a',
        'Referer': 'https://example.invalid/private-b',
        'User-Agent': 'private-c',
        'Authorization': 'private-d',
      };
      var passed = 0;
      upstream.listen((req) async {
        final res = req.response;
        if (!headers.entries.every(
          (e) => req.headers.value(e.key) == e.value,
        )) {
          res.statusCode = 403;
        } else {
          passed++;
          res.headers.set('Set-Cookie', 'fixture=private-a');
          res.headers.set('Referer', headers['Referer']!);
          if (req.uri.path.endsWith('.m3u8')) {
            res.headers.contentType = ContentType(
              'application',
              'vnd.apple.mpegurl',
            );
            res.write(
              req.uri.path == '/main.m3u8'
                  ? '#EXTM3U\n#EXTVLCOPT:http-referrer=private-b\n#EXT-X-STREAM-INF:BANDWIDTH=2000\nchild.m3u8\n'
                  : '#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key.bin"\n#EXT-X-MAP:URI="init.mp4"\n#EXTINF:8,\nclip.ts\n',
            );
          } else {
            res.headers.contentType = ContentType('video', 'mp4');
            res.add(utf8.encode('video-bytes'));
          }
        }
        await res.close();
      });
      final proxy = LocalStreamProxy(hlsPrefetchCount: 0);
      addTearDown(proxy.dispose);
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      addTearDown(() => client.close(force: true));
      Future<String> read(Uri url, {int status = 200, bool lan = true}) async {
        final res = await (await client.getUrl(url)).close();
        final body = await utf8.decoder.bind(res).join();
        expect(res.statusCode, status);
        if (lan && status == 200) {
          expect(res.headers.value('transfermode.dlna.org'), 'Streaming');
        }
        expect('$url ${res.headers} $body'.contains('private-'), isFalse);
        return body;
      }

      expect(proxy.isLanRelayRunning, isFalse);
      final local = await proxy.registerStream(
        upstreamUrl: '$origin/movie.mp4',
        headers: headers,
      );
      final token = LocalStreamProxy.tokenFromUrl(local.toString())!;
      const host = '127.0.0.1';
      final relay = await proxy.startLanRelay(
        lanHost: host,
        existingStreamToken: token,
      );
      expect(proxy.lanRelayPort, relay.port);
      expect(relay.castToken == token, isFalse);
      expect(await read(relay.url), 'video-bytes');
      for (final path in [
        '/img',
        '/sub/${relay.castToken}/a.vtt',
        '/s/$token/media.mp4',
        '/s/wrong/media.mp4',
        '/hls.m3u8',
        '/hls/seg?token=wrong',
      ]) {
        await read(relay.url.resolve(path), status: 403);
      }
      final playlist = await proxy.startLanRelay(
        lanHost: host,
        upstreamUrl: '$origin/main.m3u8',
        headers: headers,
      );
      await read(
        playlist.url.replace(queryParameters: {'token': relay.castToken}),
        status: 403,
      );
      expect(await read(local, lan: false), 'video-bytes');
      final main = await read(playlist.url);
      final child = Uri.parse(const LineSplitter().convert(main).last);
      expect(child.origin, playlist.url.origin);
      expect(child.path, '/hls.m3u8');
      final media = await read(child);
      final resources = RegExp(r'http://[^"\s]+')
          .allMatches(media)
          .map((m) => Uri.parse(m[0]!))
          .toList();
      expect(resources, hasLength(3));
      for (final uri in resources) {
        expect(uri.origin, playlist.url.origin);
        expect(uri.path, '/hls/seg');
        expect(uri.queryParameters['token'] == playlist.castToken, isTrue);
        expect(await read(uri), 'video-bytes');
      }
      final before = passed;
      await read(
        resources.last.replace(
          queryParameters: {
            'token': playlist.castToken,
            'u': base64Url.encode(utf8.encode('$origin/other')),
          },
        ),
        status: 400,
      );
      expect(passed, before);
      await proxy.stopLanRelay();
      expect(proxy.lanRelayPort, isNull);
      expect(proxy.isLanRelayRunning, isFalse);
      await expectLater(
        Socket.connect(host, playlist.port),
        throwsA(isA<SocketException>()),
      );
      expect(await read(local, lan: false), 'video-bytes');
      final last = await proxy.startLanRelay(
        lanHost: host,
        upstreamUrl: '$origin/movie.mp4',
        headers: headers,
      );
      await proxy.dispose();
      await expectLater(
        Socket.connect(host, last.port),
        throwsA(isA<SocketException>()),
      );
    }, _Loopback()),
  );

  testWidgets('remote view shows mode-specific guidance and live controls', (
    t,
  ) async {
    final device = DlnaCastService.parseDeviceDescriptionXml(
      _description(),
      Uri.parse('http://127.0.0.1/d.xml'),
    )!;
    var switches = 0;
    for (final airPlay in [false, true]) {
      for (final mode in CastDeliveryMode.values) {
        final relay = mode == CastDeliveryMode.lanRelay;
        expect(mode.requiresForeground, relay);
        await t.pumpWidget(
          MaterialApp(
            theme: CupoTheme.build(),
            home: Scaffold(
              body: DlnaCastRemoteView(
                device: device,
                mode: mode,
                isAirPlay: airPlay,
                onSwitchAirPlayRoute: () => switches++,
                title: '电影',
                quality: '1080P',
                isLive: !relay,
                playing: true,
                position: Duration.zero,
                duration: const Duration(minutes: 60),
                onSeek: (_) {},
                onVolume: (_) {},
                onToggle: () {},
                onEpisodes: () {},
                onQuality: () {},
                onResumeLocal: () {},
                onStop: () {},
              ),
            ),
          ),
        );
        expect(
          find.byKey(
            Key(
              relay ? 'dlna_mode_banner_lan_relay' : 'dlna_mode_banner_direct',
            ),
          ),
          findsOneWidget,
        );
        expect(
          find.text(
            '${airPlay ? "AirPlay " : ""}${relay ? "局域网中转投屏中 · 请保持本页在前台" : "直连投屏中 · 可放心锁屏或退出"}',
          ),
          findsOneWidget,
        );
        if (!airPlay || relay) {
          expect(
            find.text(
              relay
                  ? '当前为网盘/防盗链片源，需由本机实时转发数据；锁屏、切后台或退出本页将中断电视播放。'
                  : '电视正在独立拉流播放，锁屏、切后台或退出本页不会中断观看。',
            ),
            findsOneWidget,
          );
        }
        expect(find.byType(Slider), relay ? findsOneWidget : findsNothing);
        expect(find.text(relay ? '选集' : '切台/换线'), findsOneWidget);
        expect(find.text('电视音量'), airPlay ? findsNothing : findsOneWidget);
        expect(find.text('切换设备'), airPlay ? findsOneWidget : findsNothing);
        if (airPlay) await t.tap(find.text('切换设备'));
      }
      expect(switches, airPlay ? 2 : 0);
    }
  });
}
