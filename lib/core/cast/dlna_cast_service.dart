import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:xml/xml.dart';

import '../cloud/local_stream_proxy.dart';
import '../utils/doh_resolver.dart';

enum CastDeliveryMode {
  direct('直连投屏中 · 可放心锁屏或退出', '电视正在独立拉流播放，锁屏、切后台或退出本页不会中断观看。'),
  lanRelay('局域网中转投屏中 · 请保持本页在前台', '当前为网盘/防盗链片源，需由本机实时转发数据；锁屏、切后台或退出本页将中断电视播放。');

  const CastDeliveryMode(this.bannerTitle, this.bannerSubtitle);
  final String bannerTitle;
  final String bannerSubtitle;
  bool get requiresForeground => this == lanRelay;
}

class DlnaDevice {
  const DlnaDevice({
    required this.friendlyName,
    required this.host,
    required this.port,
    required this.locationUrl,
    required this.avTransportControlUrl,
    this.udn = '',
    this.modelName = '',
    this.manufacturer = '',
    this.renderingControlUrl,
  });

  final String udn,
      friendlyName,
      modelName,
      manufacturer,
      host,
      locationUrl,
      avTransportControlUrl;
  final int port;
  final String? renderingControlUrl;
  bool get supportsVolume => renderingControlUrl?.isNotEmpty == true;
  String get dedupKey => udn.isEmpty ? '$host|$avTransportControlUrl' : udn;
}

class DlnaPositionInfo {
  DlnaPositionInfo(this.relTime, this.trackDuration);
  final String relTime, trackDuration;
  Duration get position => _parse(relTime);
  Duration get duration => _parse(trackDuration);

  static Duration _parse(String value) {
    final parts = value.split(':');
    if (parts.length != 3) return Duration.zero;
    final hours = int.tryParse(parts.first);
    final minutes = int.tryParse(parts[1]);
    final seconds = double.tryParse(parts.last);
    if (hours == null ||
        minutes == null ||
        seconds == null ||
        !seconds.isFinite) {
      return Duration.zero;
    }
    return Duration(
      hours: hours,
      minutes: minutes,
      milliseconds: (seconds * 1000).round(),
    );
  }
}

class DlnaTransportInfo {
  const DlnaTransportInfo(this.state, this.status);
  final String state, status;
}

class DlnaCastService {
  static const _protectedHeaders = {
    'cookie',
    'authorization',
    'referer',
    'origin',
    'user-agent',
  };
  static bool _http(Uri? uri) =>
      uri != null &&
      uri.host.isNotEmpty &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.port > 0 &&
      uri.port <= 65535;

  static CastDeliveryMode classifyDeliveryMode({
    required String streamUrl,
    Map<String, String> headers = const {},
    bool useLocalProxy = false,
  }) {
    final uri = Uri.tryParse(streamUrl);
    if (useLocalProxy ||
        uri == null ||
        !_http(uri) ||
        uri.userInfo.isNotEmpty ||
        uri.host.startsWith('127.') ||
        const {'localhost', '::1', '0.0.0.0'}.contains(uri.host) ||
        LocalStreamProxy.isQuarkOrUcStream(streamUrl, headers) ||
        DohResolver.isDomesticCloudDriveHost(uri.host) ||
        headers.entries.any(
          (e) =>
              e.value.trim().isNotEmpty &&
              _protectedHeaders.contains(e.key.toLowerCase()),
        )) {
      return CastDeliveryMode.lanRelay;
    }
    return CastDeliveryMode.direct;
  }

  static String selectBestLanIpv4ForTarget(
    List<({String interfaceName, String address})> candidates, {
    String? targetHost,
  }) {
    final target = InternetAddress.tryParse(targetHost ?? '')?.rawAddress;
    var best = '127.0.0.1';
    var bestScore = -1;
    for (final item in candidates) {
      final ip = item.address.trim();
      final bytes = InternetAddress.tryParse(ip)?.rawAddress;
      if (bytes == null ||
          bytes.length != 4 ||
          bytes[0] == 127 ||
          bytes[0] == 0 ||
          ip.startsWith('169.254.') ||
          ip.startsWith('198.18.') ||
          ip.startsWith('198.19.')) {
        continue;
      }
      final name = item.interfaceName.toLowerCase();
      final virtual = const [
        'utun',
        'tun',
        'tap',
        'docker',
        'vmnet',
        'bridge',
        'awdl',
        'llw',
        'pdp_ip',
      ].any(name.startsWith);
      var score = ip.startsWith('192.168.')
          ? 300
          : bytes[0] == 10
          ? 240
          : bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31
          ? 200
          : 100;
      if (virtual) {
        score -= 220;
      } else {
        if (target != null &&
            target.length == 4 &&
            bytes[0] == target[0] &&
            bytes[1] == target[1]) {
          if (bytes[2] == target[2]) {
            score += 500;
          } else if (score > 100) {
            score += 150;
          }
        }
        if (const {'en0', 'wlan0', 'eth0'}.contains(name)) score += 20;
      }
      if (score > bestScore) {
        bestScore = score;
        best = ip;
      }
    }
    return best;
  }

  static Future<String> detectLocalLanIpv4ForTarget(String? targetHost) async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    return selectBestLanIpv4ForTarget([
      for (final interface in interfaces)
        for (final ip in interface.addresses)
          (interfaceName: interface.name, address: ip.address),
    ], targetHost: targetHost);
  }

  static String _text(XmlNode node, String name) =>
      node.descendantElements
          .where((e) => e.name.local == name)
          .firstOrNull
          ?.innerText
          .trim() ??
      '';

  static DlnaDevice? parseDeviceDescriptionXml(
    String xmlText,
    Uri locationUri,
  ) {
    try {
      final doc = XmlDocument.parse(xmlText);
      final urlBase = Uri.tryParse(_text(doc, 'URLBase'));
      final base = _http(urlBase) ? urlBase! : locationUri;
      String? av, rendering;
      for (final service in doc.descendantElements.where(
        (e) => e.name.local == 'service',
      )) {
        final type = _text(service, 'serviceType');
        final path = _text(service, 'controlURL');
        if (path.isEmpty) continue;
        final url = base.resolve(path);
        if (!_http(url)) continue;
        if (type.contains('AVTransport')) av ??= url.toString();
        if (type.contains('RenderingControl')) rendering ??= url.toString();
      }
      if (av == null) return null;
      final name = _text(doc, 'friendlyName');
      return DlnaDevice(
        udn: _text(doc, 'UDN'),
        friendlyName: name.isEmpty ? locationUri.host : name,
        modelName: _text(doc, 'modelName'),
        manufacturer: _text(doc, 'manufacturer'),
        host: locationUri.host,
        port: locationUri.port,
        locationUrl: locationUri.toString(),
        avTransportControlUrl: av,
        renderingControlUrl: rendering,
      );
    } on XmlException {
      return null;
    } on FormatException {
      return null;
    }
  }

  RawDatagramSocket? _socket;
  Timer? _retry, _finish;
  int _scan = 0;
  bool _disposed = false;
  final _probes = <HttpClient>{};
  final _controls = <HttpClient>{};

  // Each request can be aborted individually, including stalled response bodies.
  Future<String> _request(
    Uri url, {
    String? action,
    String? body,
    Duration timeout = const Duration(seconds: 3),
  }) async {
    if (_disposed) throw const HttpException('投屏会话已关闭');
    final clients = action == null ? _probes : _controls;
    final client = HttpClient()..findProxy = (_) => 'DIRECT';
    clients.add(client);
    Future<String> send() async {
      final req = await client.openUrl(action == null ? 'GET' : 'POST', url);
      if (action != null) {
        req.headers.set('SOAPACTION', '"$action"');
        req.headers.set(
          HttpHeaders.contentTypeHeader,
          'text/xml; charset="utf-8"',
        );
        final bytes = utf8.encode(body!);
        req.contentLength = bytes.length;
        req.add(bytes);
      }
      final response = await req.close();
      if (response.statusCode ~/ 100 != 2) {
        throw HttpException('电视返回 ${response.statusCode}');
      }
      return utf8.decoder.bind(response).join();
    }

    try {
      return await send().timeout(timeout);
    } finally {
      clients.remove(client);
      client.close(force: true);
    }
  }

  Future<DlnaDevice?> _probe(
    Uri uri, {
    Duration timeout = const Duration(seconds: 3),
  }) async {
    try {
      return parseDeviceDescriptionXml(
        await _request(uri, timeout: timeout),
        uri,
      );
    } on IOException {
      return null;
    } on TimeoutException {
      return null;
    } on FormatException {
      return null;
    }
  }

  Future<void> discover({
    required void Function(DlnaDevice) onDevice,
    required void Function(String) onHint,
  }) async {
    stopDiscovery();
    final scan = _scan;
    final locations = <String>{};
    final seen = <String>{};
    void unavailable() {
      if (_scan != scan) return;
      stopDiscovery();
      onHint('无法使用局域网组播，请手动输入电视 IP 或描述地址');
    }

    try {
      final socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      if (_disposed || scan != _scan) {
        socket.close();
        return;
      }
      _socket = socket;
      socket.listen((event) async {
        if (event != RawSocketEvent.read || _scan != scan) return;
        final packet = socket.receive();
        if (packet == null) return;
        final reply = latin1.decode(packet.data);
        final location = RegExp(
          r'^location:\s*([^\s]+)',
          multiLine: true,
          caseSensitive: false,
        ).firstMatch(reply)?.group(1);
        if (location == null || !locations.add(location)) return;
        final uri = Uri.tryParse(location);
        if (!_http(uri)) return;
        final device = await _probe(uri!);
        if (_scan == scan && device != null && seen.add(device.dedupKey)) {
          onDevice(device);
        }
      }, onError: (Object _) => unavailable());
      void search() {
        try {
          for (final st in [
            'device:MediaRenderer:1',
            'service:AVTransport:1',
          ]) {
            final message =
                'M-SEARCH * HTTP/1.1\r\nHOST: 239.255.255.250:1900\r\n'
                'MAN: "ssdp:discover"\r\nMX: 2\r\nST: urn:schemas-upnp-org:$st\r\n\r\n';
            if (socket.send(
                  ascii.encode(message),
                  InternetAddress('239.255.255.250'),
                  1900,
                ) ==
                0) {
              unavailable();
              return;
            }
          }
        } on SocketException {
          unavailable();
        }
      }

      _retry = Timer(const Duration(milliseconds: 850), search);
      _finish = Timer(const Duration(seconds: 6), () {
        stopDiscovery();
        onHint(seen.isEmpty ? '未发现电视，可手动输入 IP 或描述地址' : '请选择电视');
      });
      search();
    } on SocketException {
      unavailable();
    }
  }

  Future<DlnaDevice?> probeManualTarget(String rawInput) async {
    stopDiscovery();
    final input = rawInput.trim();
    final full = input.contains('://');
    final uri = Uri.tryParse(full ? input : 'http://$input');
    if (uri == null || !_http(uri)) return null;
    if (full || uri.path.isNotEmpty) return _probe(uri);
    if (InternetAddress.tryParse(uri.host)?.type != InternetAddressType.IPv4) {
      return null;
    }
    final ports = uri.hasPort || input.contains(':')
        ? [uri.port]
        : [49152, 49153, 49154, 49200, 38400, 1400, 8200, 9197];
    const paths = [
      '/description.xml',
      '/dmr/description.xml',
      '/upnp/renderdesc.xml',
      '/dlna/RenderDescription.xml',
      '/MediaRenderer/desc.xml',
      '/rootDesc.xml',
    ];
    final result = Completer<DlnaDevice?>();
    var remaining = paths.length * ports.length;
    final scan = _scan;
    for (final port in ports) {
      for (final path in paths) {
        _probe(
          uri.replace(port: port, path: path),
          timeout: const Duration(milliseconds: 1500),
        ).then((device) {
          remaining--;
          if (result.isCompleted) return;
          if (scan != _scan || device != null || remaining == 0) {
            result.complete(scan == _scan ? device : null);
            if (scan == _scan) stopDiscovery();
          }
        });
      }
    }
    return result.future;
  }

  void stopDiscovery() {
    _scan++;
    _retry?.cancel();
    _finish?.cancel();
    _socket?.close();
    _socket = null;
    for (final client in _probes) {
      client.close(force: true);
    }
  }

  void dispose() {
    _disposed = true;
    stopDiscovery();
    for (final client in _controls) {
      client.close(force: true);
    }
  }

  static String xmlEscape(String input) => input
      .replaceAll('&', '&amp;')
      .replaceAll('<', '&lt;')
      .replaceAll('>', '&gt;')
      .replaceAll('"', '&quot;')
      .replaceAll("'", '&apos;');

  Future<XmlDocument> _soap(
    DlnaDevice device,
    String action, {
    Map<String, String> args = const {},
    bool rendering = false,
  }) async {
    final url = rendering
        ? device.renderingControlUrl!
        : device.avTransportControlUrl;
    final service =
        'urn:schemas-upnp-org:service:${rendering ? 'RenderingControl' : 'AVTransport'}:1';
    final arguments = {
      'InstanceID': '0',
      if (rendering) 'Channel': 'Master',
      ...args,
    };
    final body =
        '<?xml version="1.0" encoding="utf-8"?>'
        '<s:Envelope xmlns:s="http://schemas.xmlsoap.org/soap/envelope/" s:encodingStyle="http://schemas.xmlsoap.org/soap/encoding/">'
        '<s:Body><u:$action xmlns:u="$service">'
        '${arguments.entries.map((e) => '<${e.key}>${xmlEscape(e.value)}</${e.key}>').join()}'
        '</u:$action></s:Body></s:Envelope>';
    final response = await _request(
      Uri.parse(url),
      action: '$service#$action',
      body: body,
    );
    final doc = XmlDocument.parse(response.trim().isEmpty ? '<ok/>' : response);
    if (doc.descendantElements.any((e) => e.name.local == 'Fault')) {
      throw const HttpException('电视不支持此操作');
    }
    return doc;
  }

  Future<void> setAvTransportUri(
    DlnaDevice device,
    String mediaUrl, {
    required String title,
    String mimeType = 'video/mp4',
  }) async {
    final didl =
        '<DIDL-Lite xmlns="urn:schemas-upnp-org:metadata-1-0/DIDL-Lite/" xmlns:dc="http://purl.org/dc/elements/1.1/" xmlns:upnp="urn:schemas-upnp-org:metadata-1-0/upnp/">'
        '<item id="0" parentID="-1" restricted="1"><dc:title>${xmlEscape(title)}</dc:title>'
        '<upnp:class>object.item.videoItem</upnp:class>'
        '<res protocolInfo="http-get:*:${xmlEscape(mimeType)}:*">${xmlEscape(mediaUrl)}</res></item></DIDL-Lite>';
    await _soap(
      device,
      'SetAVTransportURI',
      args: {'CurrentURI': mediaUrl, 'CurrentURIMetaData': didl},
    );
  }

  Future<void> play(DlnaDevice device) =>
      _soap(device, 'Play', args: const {'Speed': '1'});
  Future<void> pause(DlnaDevice device) => _soap(device, 'Pause');
  Future<void> stop(DlnaDevice device) => _soap(device, 'Stop');
  Future<void> seek(DlnaDevice device, Duration position) {
    final time = [
      position.inHours,
      position.inMinutes % 60,
      position.inSeconds % 60,
    ].map((n) => n.toString().padLeft(2, '0')).join(':');
    return _soap(device, 'Seek', args: {'Unit': 'REL_TIME', 'Target': time});
  }

  Future<DlnaPositionInfo> getPositionInfo(DlnaDevice device) async {
    final doc = await _soap(device, 'GetPositionInfo');
    return DlnaPositionInfo(_text(doc, 'RelTime'), _text(doc, 'TrackDuration'));
  }

  Future<DlnaTransportInfo> getTransportInfo(DlnaDevice device) async {
    final doc = await _soap(device, 'GetTransportInfo');
    return DlnaTransportInfo(
      _text(doc, 'CurrentTransportState'),
      _text(doc, 'CurrentTransportStatus'),
    );
  }

  Future<int?> getVolume(DlnaDevice device) async {
    if (!device.supportsVolume) return null;
    return int.tryParse(
      _text(await _soap(device, 'GetVolume', rendering: true), 'CurrentVolume'),
    );
  }

  Future<void> setVolume(DlnaDevice device, int volume) async {
    if (device.supportsVolume) {
      await _soap(
        device,
        'SetVolume',
        rendering: true,
        args: {'DesiredVolume': volume.clamp(0, 100).toString()},
      );
    }
  }
}
