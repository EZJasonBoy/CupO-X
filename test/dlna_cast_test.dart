import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cupo_x/core/cast/dlna_cast_service.dart';
import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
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

void main() {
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
      service.stopDiscovery();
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
          Key(relay ? 'dlna_mode_banner_lan_relay' : 'dlna_mode_banner_direct'),
        ),
        findsOneWidget,
      );
      expect(
        find.text(relay ? '局域网中转投屏中 · 请保持本页在前台' : '直连投屏中 · 可放心锁屏或退出'),
        findsOneWidget,
      );
      expect(
        find.text(
          relay
              ? '当前为网盘/防盗链片源，需由本机实时转发数据；锁屏、切后台或退出本页将中断电视播放。'
              : '电视正在独立拉流播放，锁屏、切后台或退出本页不会中断观看。',
        ),
        findsOneWidget,
      );
      expect(find.byType(Slider), relay ? findsOneWidget : findsNothing);
      expect(find.text(relay ? '选集' : '切台/换线'), findsOneWidget);
      expect(find.text('电视音量'), findsOneWidget);
    }
  });
}
