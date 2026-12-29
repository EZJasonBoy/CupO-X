import 'dart:async';
import 'dart:collection';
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
  DlnaCastService({
    this.ssdpPort = 1900,
    this.unicastTargetsProvider,
    this.multicastSender,
    this.multicastFallbackDelay = const Duration(milliseconds: 1200),
    this.unicastResendDelay = const Duration(milliseconds: 3500),
    this.discoveryTimeout = const Duration(seconds: 6),
    this.unicastDiscoveryTimeout = const Duration(seconds: 8),
  });

  final int ssdpPort;
  final Duration multicastFallbackDelay, unicastResendDelay;
  final Duration discoveryTimeout, unicastDiscoveryTimeout;
  final Future<List<String>> Function()? unicastTargetsProvider;
  final int Function(RawDatagramSocket, List<int>, InternetAddress, int)?
  multicastSender;

  static const _multicastHost = '239.255.255.250:1900';
  static const _unicastSearchTargets = [
    'urn:schemas-upnp-org:device:MediaRenderer:1',
    'urn:schemas-upnp-org:service:AVTransport:1',
    'ssdp:all',
  ];

  static String buildMSearchPayload({
    required String hostHeader,
    required String searchTarget,
  }) =>
      'M-SEARCH * HTTP/1.1\r\nHOST: $hostHeader\r\n'
      'MAN: "ssdp:discover"\r\nMX: 2\r\nST: $searchTarget\r\n\r\n';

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
  }) => _selectLanIpv4(candidates, targetHost: targetHost) ?? '127.0.0.1';

  static String? _selectLanIpv4(
    List<({String interfaceName, String address})> candidates, {
    String? targetHost,
    bool physicalLanOnly = false,
  }) {
    final target = InternetAddress.tryParse(targetHost ?? '')?.rawAddress;
    String? best;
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
        'ppp',
        'docker',
        'vmnet',
        'bridge',
        'awdl',
        'llw',
        'pdp_ip',
      ].any(name.startsWith);
      if (virtual || name.startsWith('lo')) continue;
      var score = ip.startsWith('192.168.')
          ? 300
          : bytes[0] == 10
          ? 240
          : bytes[0] == 172 && bytes[1] >= 16 && bytes[1] <= 31
          ? 200
          : bytes[0] == 100 && bytes[1] >= 64 && bytes[1] <= 127
          ? 180
          : 100;
      if (physicalLanOnly && score == 100) continue;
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
      if (score > bestScore) {
        bestScore = score;
        best = ip;
      }
    }
    return best;
  }

  static List<String> buildLanUnicastTargets(
    List<({String interfaceName, String address})> candidates,
  ) {
    final ip = _selectLanIpv4(candidates, physicalLanOnly: true);
    if (ip == null) return const [];
    final prefix = ip.substring(0, ip.lastIndexOf('.') + 1);
    final local = candidates.map((item) => item.address.trim()).toSet();
    return [
      for (var i = 1; i <= 254; i++)
        if (!local.contains('$prefix$i')) '$prefix$i',
    ];
  }

  static Future<List<({String interfaceName, String address})>>
  _interfaces() async {
    final interfaces = await NetworkInterface.list(
      type: InternetAddressType.IPv4,
    );
    return [
      for (final interface in interfaces)
        for (final ip in interface.addresses)
          (interfaceName: interface.name, address: ip.address),
    ];
  }

  static Future<String> detectLocalLanIpv4ForTarget(String? targetHost) async =>
      selectBestLanIpv4ForTarget(await _interfaces(), targetHost: targetHost);

  static Future<List<String>> detectLocalUnicastTargets() async =>
      buildLanUnicastTargets(await _interfaces());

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
  Completer<DlnaDevice?>? _manualProbeCompleter;
  bool get hasActiveDiscoverySocket => _socket != null;
  int get activeProbeCount => _probes.length;
  Timer? _retry, _finish, _fallbackTimer, _resendTimer;
  StreamSubscription<String>? _knownHosts;
  void Function(String)? _probeHost;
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

  static final _locationHeader = RegExp(
    r'^location:[ \t]*(\S+)',
    multiLine: true,
    caseSensitive: false,
  );

  Future<RawDatagramSocket?> _openSearchSocket(
    int scan,
    void Function(Uri) onLocation, {
    void Function()? onError,
  }) async {
    final RawDatagramSocket socket;
    try {
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
    } on SocketException {
      return null;
    }
    if (_scan != scan) {
      socket.close();
      return null;
    }
    _socket = socket;
    socket.listen(
      (event) {
        if (event != RawSocketEvent.read) return;
        while (_scan == scan && _socket == socket) {
          final packet = socket.receive();
          if (packet == null) break;
          final location = _locationHeader
              .firstMatch(latin1.decode(packet.data))
              ?.group(1);
          if (location == null) continue;
          final uri = Uri.tryParse(location);
          if (_http(uri)) onLocation(uri!);
        }
      },
      onError: (Object error) {
        if (_socket != socket) return;
        // Dart closes the datagram socket after delivering a stream error.
        _socket = null;
        socket.close();
        onError?.call();
      },
    );
    return socket;
  }

  void _sendUnicast(
    RawDatagramSocket socket,
    InternetAddress address,
    String host,
  ) {
    for (final st in _unicastSearchTargets) {
      final data = ascii.encode(
        buildMSearchPayload(hostHeader: host, searchTarget: st),
      );
      try {
        socket.send(data, address, ssdpPort);
      } on SocketException {
        // One unreachable destination must not abort the rest of the batch.
      }
    }
  }

  static Iterator<Uri> _descriptionUrls(Uri uri, {bool explicitPort = false}) {
    final ports = explicitPort
        ? [uri.port]
        : const [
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
          ];
    const paths = [
      '/description.xml',
      '/dmr/description.xml',
      '/upnp/renderdesc.xml',
      '/dlna/RenderDescription.xml',
      '/dlna/device.xml',
      '/MediaRenderer/desc.xml',
      '/rootDesc.xml',
    ];
    return paths
        .expand(
          (path) => ports.map((port) => uri.replace(port: port, path: path)),
        )
        .iterator;
  }

  static bool isValidKnownHost(String ip) {
    final bytes = InternetAddress.tryParse(ip)?.rawAddress;
    return bytes != null &&
        bytes.length == 4 &&
        bytes[0] != 0 &&
        bytes[0] < 224 &&
        !(bytes[0] == 169 && bytes[1] == 254) &&
        !(bytes[0] == 198 && (bytes[1] == 18 || bytes[1] == 19));
  }

  void probeKnownHosts(Iterable<String> hosts) {
    for (final host in hosts) {
      _probeHost?.call(host.trim());
    }
  }

  Future<void> discover({
    required void Function(DlnaDevice) onDevice,
    required void Function(String) onHint,
    Stream<String>? knownHosts,
  }) async {
    stopDiscovery();
    if (_disposed) return;
    final scan = _scan;
    final locations = <Uri>{};
    final seen = <String>{};
    final probedKnownHosts = <String>{};
    final resolvedHosts = <String>{};
    var unicast = false;

    void report(DlnaDevice? device) {
      if (_scan != scan || device == null) return;
      resolvedHosts.add(device.host);
      if (seen.add(device.dedupKey)) onDevice(device);
    }

    void onLocation(Uri uri) async {
      if (!locations.add(uri)) return;
      _fallbackTimer?.cancel();
      report(await _probe(uri));
    }

    // Round-robin across Bonjour hosts, with one shared pool per scan.
    final descriptions = Queue<Iterator<Uri>>();
    var workers = 0;
    Future<void> worker() async {
      workers++;
      while (_scan == scan && descriptions.isNotEmpty) {
        final urls = descriptions.removeFirst();
        if (!urls.moveNext() || resolvedHosts.contains(urls.current.host)) {
          continue;
        }
        final url = urls.current;
        descriptions.addLast(urls);
        report(await _probe(url, timeout: const Duration(milliseconds: 1500)));
      }
      workers--;
    }

    void bindFailed() {
      if (_scan != scan) return;
      stopDiscovery();
      onHint('无法访问局域网，请在系统设置中允许本地网络权限，或手动输入电视/投影 IP');
    }

    void startWindow(Duration timeout) {
      _finish = Timer(timeout, () {
        stopDiscovery();
        onHint(
          seen.isEmpty
              ? '未发现投屏设备，请确认电视/投影已开启自带投屏（无需安装 CupO-X）且在同一 Wi-Fi，也可手动输入 IP'
              : '请选择要投屏的电视或投影',
        );
      });
    }

    late Future<RawDatagramSocket?> Function() searchSocket;
    Future<void> fallback() async {
      if (unicast || _scan != scan) return;
      unicast = true;
      _fallbackTimer?.cancel();
      _retry?.cancel();
      _finish?.cancel();
      startWindow(unicastDiscoveryTimeout);
      onHint('正在局域网扫描投屏设备…');
      List<String> targets;
      try {
        targets = await (unicastTargetsProvider ?? detectLocalUnicastTargets)();
      } on SocketException {
        targets = const [];
      }
      if (_scan != scan) return;
      if (targets.isEmpty) {
        onHint('未检测到局域网 Wi-Fi，请确认与电视/投影在同一 Wi-Fi，或手动输入 IP');
        return;
      }

      var next = 0;
      var round = 0;
      Future<void> batch() async {
        if (_scan != scan) return;
        final socket = await searchSocket();
        if (_scan != scan) return;
        if (socket == null) return bindFailed();
        final end = next + 16;
        while (next < targets.length && next < end) {
          final ip = targets[next++];
          final address = InternetAddress(ip);
          if (round != 1) _sendUnicast(socket, address, '$ip:$ssdpPort');
          if (round != 0) _sendUnicast(socket, address, _multicastHost);
        }
        if (next < targets.length) {
          _retry = Timer(const Duration(milliseconds: 25), batch);
        } else if (round == 0) {
          round++;
          next = 0;
          _retry = Timer(const Duration(milliseconds: 250), batch);
        } else if (round == 1 && seen.isEmpty) {
          round++;
          next = 0;
          _resendTimer = Timer(unicastResendDelay, () {
            if (seen.isEmpty) unawaited(batch());
          });
        }
      }

      _retry = Timer(Duration.zero, batch);
    }

    // Share even the in-flight bind with hosts arriving during startup.
    Future<RawDatagramSocket?>? binding;
    searchSocket = () => binding ??= _openSearchSocket(
      scan,
      onLocation,
      onError: () {
        binding = null;
        unawaited(fallback());
      },
    );
    _probeHost = (ip) async {
      if (!isValidKnownHost(ip) || !probedKnownHosts.add(ip)) return;
      descriptions.add(_descriptionUrls(Uri.http(ip, '/')));
      while (workers < 16 && descriptions.isNotEmpty) {
        unawaited(worker());
      }
      final socket = await searchSocket();
      if (_scan != scan || socket == null) return;
      final address = InternetAddress(ip);
      _sendUnicast(socket, address, '$ip:$ssdpPort');
      _sendUnicast(socket, address, _multicastHost);
    };
    _knownHosts = knownHosts?.listen((ip) => probeKnownHosts([ip]));
    final socket = await searchSocket();
    if (socket == null) return bindFailed();
    if (_scan != scan) return;
    final group = InternetAddress('239.255.255.250');
    void search() {
      for (final st in _unicastSearchTargets.take(2)) {
        final data = ascii.encode(
          buildMSearchPayload(hostHeader: _multicastHost, searchTarget: st),
        );
        try {
          final sent =
              multicastSender?.call(socket, data, group, ssdpPort) ??
              socket.send(data, group, ssdpPort);
          if (sent > 0) continue;
        } on SocketException {
          // Multicast may be restricted even when LAN unicast is available.
        }
        unawaited(fallback());
        return;
      }
    }

    _retry = Timer(const Duration(milliseconds: 850), search);
    startWindow(discoveryTimeout);
    _fallbackTimer = Timer(multicastFallbackDelay, () {
      if (_scan == scan && seen.isEmpty && locations.isEmpty) {
        unawaited(fallback());
      }
    });
    search();
  }

  Future<DlnaDevice?> probeManualTarget(String rawInput) async {
    stopDiscovery();
    if (_disposed) return null;
    final input = rawInput.trim();
    final full = input.contains('://');
    final uri = Uri.tryParse(full ? input : 'http://$input');
    if (uri == null || !_http(uri)) return null;
    final direct = full || uri.path.isNotEmpty;
    final address = InternetAddress.tryParse(uri.host);
    if (!direct && address?.type != InternetAddressType.IPv4) return null;

    final result = _manualProbeCompleter = Completer<DlnaDevice?>();
    final scan = _scan;
    // Count the UDP window, each LOCATION download and each HTTP worker.
    // A refused HTTP connection cannot end the UDP window or a slow download.
    var pending = 0;
    void done(DlnaDevice? device) {
      if (result.isCompleted) return;
      pending--;
      if (device == null && pending != 0) return;
      result.complete(device);
      stopDiscovery();
    }

    void track(Future<DlnaDevice?> probe) {
      pending++;
      probe.then(done);
    }

    if (direct) {
      track(_probe(uri));
      return result.future;
    }

    final explicitPort = uri.hasPort || input.contains(':');
    Future<void> search() async {
      final locations = <Uri>{};
      final socket = await _openSearchSocket(scan, (location) {
        if (locations.add(location)) track(_probe(location));
      });
      if (result.isCompleted) return;
      if (socket == null) return done(null);
      void send() {
        _sendUnicast(socket, address!, '${uri.host}:$ssdpPort');
        _sendUnicast(socket, address, _multicastHost);
      }

      _retry = Timer(const Duration(milliseconds: 800), send);
      _finish = Timer(const Duration(milliseconds: 2500), () {
        _closeSearchSocket();
        done(null);
      });
      send();
    }

    if (!explicitPort) {
      pending++;
      unawaited(search());
    }

    final urls = _descriptionUrls(uri, explicitPort: explicitPort);
    Future<DlnaDevice?> worker() async {
      while (!result.isCompleted && urls.moveNext()) {
        final device = await _probe(
          urls.current,
          timeout: const Duration(milliseconds: 1500),
        );
        if (device != null) return device;
      }
      return null;
    }

    for (var i = 0; i < (explicitPort ? 7 : 16); i++) {
      track(worker());
    }
    return result.future;
  }

  void _closeSearchSocket() {
    _retry?.cancel();
    _finish?.cancel();
    _fallbackTimer?.cancel();
    _resendTimer?.cancel();
    _retry = _finish = _fallbackTimer = _resendTimer = null;
    _probeHost = null;
    unawaited(_knownHosts?.cancel());
    _knownHosts = null;
    _socket?.close();
    _socket = null;
  }

  void stopDiscovery() {
    _scan++;
    _closeSearchSocket();
    for (final client in _probes.toList()) {
      client.close(force: true);
    }
    _probes.clear();
    final result = _manualProbeCompleter;
    _manualProbeCompleter = null;
    if (result != null && !result.isCompleted) result.complete(null);
  }

  void dispose() {
    _disposed = true;
    stopDiscovery();
    for (final client in _controls.toList()) {
      client.close(force: true);
    }
    _controls.clear();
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
