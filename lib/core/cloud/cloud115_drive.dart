import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:dio/dio.dart';

import '../models/playback_models.dart';
import '../player/subtitle_support.dart';
import '../utils/http_client.dart';
import 'local_stream_proxy.dart';
import 'quark_drive.dart';

/// 115 的请求和响应使用不同的外层 XOR 密钥，均用服务端公钥运算。
class M115Crypto {
  M115Crypto({BigInt? modulus, BigInt? exponent})
    : _n = modulus ?? _rsaN,
      _e = exponent ?? BigInt.from(65537);

  final BigInt _n, _e;
  final _random = Random.secure();
  int get _blockSize => (_n.bitLength + 7) ~/ 8;

  static final _rsaN = BigInt.parse(
    '8686980c0f5a24c4b9d43020cd2c22703ff3f450756529058b1cf88f09b86021'
    '36477198a6e2683149659bd122c33592fdb5ad47944ad1ea4d36c6b172aad633'
    '8c3bb6ac6227502d010993ac967d1aef00f0c8e038de2e4d3bc2ec368af2e9f1'
    '0a6f1eda4f7262f136420c07c331b871bf139f74f3010e3c4fe57df3afb71683',
    radix: 16,
  );
  // dart format off
  static const List<int> xorKeySeed = [
    0xf0, 0xe5, 0x69, 0xae, 0xbf, 0xdc, 0xbf, 0x8a,
    0x1a, 0x45, 0xe8, 0xbe, 0x7d, 0xa6, 0x73, 0xb8,
    0xde, 0x8f, 0xe7, 0xc4, 0x45, 0xda, 0x86, 0xc4,
    0x9b, 0x64, 0x8b, 0x14, 0x6a, 0xb4, 0xf1, 0xaa,
    0x38, 0x01, 0x35, 0x9e, 0x26, 0x69, 0x2c, 0x86,
    0x00, 0x6b, 0x4f, 0xa5, 0x36, 0x34, 0x62, 0xa6,
    0x2a, 0x96, 0x68, 0x18, 0xf2, 0x4a, 0xfd, 0xbd,
    0x6b, 0x97, 0x8f, 0x4d, 0x8f, 0x89, 0x13, 0xb7,
    0x6c, 0x8e, 0x93, 0xed, 0x0e, 0x0d, 0x48, 0x3e,
    0xd7, 0x2f, 0x88, 0xd8, 0xfe, 0xfe, 0x7e, 0x86,
    0x50, 0x95, 0x4f, 0xd1, 0xeb, 0x83, 0x26, 0x34,
    0xdb, 0x66, 0x7b, 0x9c, 0x7e, 0x9d, 0x7a, 0x81,
    0x32, 0xea, 0xb6, 0x33, 0xde, 0x3a, 0xa9, 0x59,
    0x34, 0x66, 0x3b, 0xaa, 0xba, 0x81, 0x60, 0x48,
    0xb9, 0xd5, 0x81, 0x9c, 0xf8, 0x6c, 0x84, 0x77,
    0xff, 0x54, 0x78, 0x26, 0x5f, 0xbe, 0xe8, 0x1e,
    0x36, 0x9f, 0x34, 0x80, 0x5c, 0x45, 0x2c, 0x9b,
    0x76, 0xd5, 0x1b, 0x8f, 0xcc, 0xc3, 0xb8, 0xf5,
  ];
  static const List<int> xorClientKey = [
    0x78, 0x06, 0xad, 0x4c, 0x33, 0x86, 0x5d, 0x18,
    0x4c, 0x01, 0x3f, 0x46,
  ];

  // dart format on
  static Uint8List xorDeriveKey(Uint8List seed, int size) {
    final key = Uint8List(size);
    for (var i = 0; i < size; i++) {
      key[i] =
          ((seed[i] + xorKeySeed[size * i]) & 255) ^
          xorKeySeed[size * (size - i - 1)];
    }
    return key;
  }

  static void xorTransform(Uint8List data, List<int> key) {
    final mod = data.length % 4;
    for (var i = 0; i < data.length; i++) {
      data[i] ^= key[(i < mod ? i : i - mod) % key.length];
    }
  }

  static void reverseBytes(Uint8List data) {
    for (int i = 0, j = data.length - 1; i < j; i++, j--) {
      final tmp = data[i];
      data[i] = data[j];
      data[j] = tmp;
    }
  }

  Uint8List _rsa(Uint8List block) {
    var value = BigInt.zero;
    for (final byte in block) {
      value = (value << 8) | BigInt.from(byte);
    }
    value = value.modPow(_e, _n);
    final out = Uint8List(_blockSize);
    for (var i = out.length - 1; i >= 0; i--) {
      out[i] = value.toUnsigned(8).toInt();
      value >>= 8;
    }
    return out;
  }

  String encode(Uint8List input, Uint8List key16) {
    if (key16.length != 16) throw ArgumentError('m115 密钥长度必须为 16');
    final payload = Uint8List.fromList(input);
    xorTransform(payload, xorDeriveKey(key16, 4));
    reverseBytes(payload);
    xorTransform(payload, xorClientKey);
    final buf = Uint8List.fromList([...key16, ...payload]);
    final encrypted = BytesBuilder(copy: false);
    final step = _blockSize - 11;
    if (step <= 0) throw ArgumentError('m115 RSA 模数过短');
    for (var offset = 0; offset < buf.length; offset += step) {
      final count = min(step, buf.length - offset);
      final block = Uint8List(_blockSize)..[1] = 2;
      for (var i = 2; i < block.length - count - 1; i++) {
        block[i] = _random.nextInt(255) + 1;
      }
      block.setRange(block.length - count, block.length, buf, offset);
      encrypted.add(_rsa(block));
    }
    return base64Encode(encrypted.takeBytes());
  }

  Uint8List decode(String base64Input, Uint8List key16) {
    if (key16.length != 16) throw ArgumentError('m115 密钥长度必须为 16');
    final raw = base64Decode(base64Input.trim());
    if (raw.length % _blockSize != 0) {
      throw const FormatException('m115 块长度错误');
    }
    final data = BytesBuilder(copy: false);
    for (var i = 0; i < raw.length; i += _blockSize) {
      final ret = _rsa(Uint8List.sublistView(raw, i, i + _blockSize));
      final first = ret.indexWhere((b) => b != 0);
      final sep = ret.indexOf(0, first + 1);
      if (first < 0 || sep < 0) throw const FormatException('m115 填充错误');
      data.add(Uint8List.sublistView(ret, sep + 1));
    }
    if (data.length < 16) throw const FormatException('m115 解密数据长度不足');
    final bytes = data.takeBytes();
    final output = Uint8List.sublistView(bytes, 16);
    xorTransform(output, xorDeriveKey(bytes, 12));
    reverseBytes(output);
    xorTransform(output, xorDeriveKey(key16, 4));
    return output;
  }
}

enum Cloud115QrApp {
  alipaymini('支付宝小程序（推荐）'),
  wechatmini('微信小程序'),
  tv('电视端'),
  qandroid('115 管理'),
  web('网页端');

  const Cloud115QrApp(this.label);
  final String label;
}

enum Cloud115QrStatus { pending, scanned, confirmed, expired, error }

class Cloud115QrSession {
  const Cloud115QrSession({
    required this.uid,
    required this.time,
    required this.sign,
    required this.qrUrl,
    required this.app,
  });
  final String uid, sign, qrUrl;
  final int time;
  final Cloud115QrApp app;
}

class Cloud115QrPollResult {
  const Cloud115QrPollResult(
    this.status, {
    this.cookie = '',
    this.message = '',
  });
  final Cloud115QrStatus status;
  final String cookie, message;
}

class Cloud115AccountInfo extends CloudAccountInfo {
  const Cloud115AccountInfo({
    required super.nickname,
    required super.isVip,
    required super.vipType,
    required super.totalBytes,
    required super.usedBytes,
    required this.userId,
    required this.expire,
  }) : super(vipResolved: true);
  final String userId;
  final int expire;
}

class Cloud115ShareFile extends CloudShareFile {
  const Cloud115ShareFile({
    required super.fid,
    required super.fileName,
    super.parentDir,
    super.size,
    this.pickCode = '',
  }) : super(shareFidToken: '');
  final String pickCode;
}

class Cloud115PersonalFile {
  const Cloud115PersonalFile({
    required this.fid,
    required this.fileName,
    required this.pickCode,
    required this.isDir,
    required this.size,
  });
  final String fid, fileName, pickCode;
  final bool isDir;
  final int size;
}

class Cloud115DriveException implements Exception {
  const Cloud115DriveException(this.message, {this.code = 0});
  final String message;
  final int code;
  @override
  String toString() => message;
}

typedef _Json = Map<String, dynamic>;
typedef _Reply = ({_Json json, List<String>? cookies});
typedef Cloud115CookieUpdate = Future<void> Function(String cookie);

int _int(Object? v) => v is num ? v.toInt() : int.tryParse('$v') ?? 0;
bool _yes(Object? v) => v == true || _int(v) > 0;
_Json _map(Object? v) => v is _Json ? v : const {};
bool _isDir(_Json f) => f['fc'] != null
    ? '${f['fc']}' == '0'
    : (f['fid'] ?? '').toString().isEmpty && f['cid'] != null;

class Cloud115DriveEngine {
  Cloud115DriveEngine({HttpClient? httpClient, M115Crypto? crypto})
    : _http = httpClient ?? HttpClient(),
      _crypto = crypto ?? M115Crypto();

  final HttpClient _http;
  final M115Crypto _crypto;
  final _rng = Random.secure();
  static const tempFolderName = 'CupO-X_Temp';
  static const _web = 'https://webapi.115.com';
  static const _qr = 'https://qrcodeapi.115.com';
  static const _maxDirDepth = 6, _maxVisitedDirs = 40, _maxTempFiles = 8;
  static const downloadUserAgent = 'Mozilla/5.0 115Browser/27.0.5.7';
  static const _keys = ['UID', 'CID', 'SEID', 'KID'];
  static final _share = RegExp(
    r'^(?:push://)?(?:(?:https?:)?//)?(?:www\.)?(?:115\.com|115cdn\.com|anxia\.com)/s/([a-z0-9]+)(?=[/?#\s]|$)',
    caseSensitive: false,
  );
  static final _pass = RegExp(r'^[a-zA-Z0-9]{4,8}$');

  static ({String shareCode, String passcode})? parseShareUrl(String url) {
    final clean = url
        .trim()
        .replaceAll(r'\/', '/')
        .replaceAll(RegExp(r'\\u002f|%2f', caseSensitive: false), '/');
    final match = _share.firstMatch(clean);
    if (match == null) return null;
    final uri = Uri.tryParse(clean);
    if (uri == null) return null;
    final q = uri.queryParameters;
    final pass = [
      q['password'],
      q['pwd'],
      q['receive_code'],
      uri.fragment,
    ].whereType<String>().firstWhere(_pass.hasMatch, orElse: () => '');
    return (shareCode: match[1]!, passcode: pass);
  }

  static String normalizeCookieInput(String raw) {
    final pairs = <String, String>{};
    for (final pair
        in raw
            .replaceFirst(RegExp(r'^\s*cookie\s*:', caseSensitive: false), '')
            .split(RegExp(r'[;\r\n]'))) {
      final i = pair.indexOf('=');
      if (i < 1) continue;
      final key = pair.substring(0, i).trim().toUpperCase();
      final value = pair.substring(i + 1).trim();
      if (_keys.contains(key) && value.isNotEmpty) pairs[key] = value;
    }
    return [
      for (final key in _keys)
        if (pairs.containsKey(key)) '$key=${pairs[key]}',
    ].join('; ');
  }

  static bool hasRequiredCookies(String cookie) {
    final names = normalizeCookieInput(cookie)
        .split('; ')
        .map((e) => e.split('=').first)
        .toSet();
    return names.containsAll(_keys.take(3));
  }

  static Map<String, String> playbackHeadersFor(String cookie) => {
    'User-Agent': downloadUserAgent,
    'Referer': 'https://115.com/',
    if (cookie.isNotEmpty) 'Cookie': cookie,
  };

  static Map<String, String> _mediaHeaders(String url, String cookie) =>
      playbackHeadersFor(
        LocalStreamProxy.cloud115MediaCookie(cookie, Uri.parse(url).host),
      );

  static int get _now => DateTime.now().millisecondsSinceEpoch ~/ 1000;

  static Cloud115DriveException _failure(_Json json) {
    final code = _int(
      json['errno'] ?? json['errNo'] ?? json['code'] ?? json['errcode'],
    );
    final message = switch (code) {
      99 || 990001 || 40101032 || 40101035 || 40101037 => '115 网盘登录已失效，请重新扫码登录',
      4100008 || 4100009 || 4100010 || 4100018 || 4100026 => '115 分享已失效或提取码错误',
      50028 => '115 文件过大，无法转存',
      70005 || 231011 => '115 文件不存在',
      _ => '115 网盘请求失败，请检查权限或稍后重试',
    };
    return Cloud115DriveException(message, code: code);
  }

  Future<_Reply> _request(
    String url, {
    String cookie = '',
    _Json? query,
    _Json? form,
    String? referer,
    bool poll = false,
    bool check = true,
  }) async {
    try {
      final response = await _http.dio.request<dynamic>(
        url,
        queryParameters: query,
        data: form,
        options: Options(
          method: form == null ? 'GET' : 'POST',
          contentType: form == null ? null : Headers.formUrlEncodedContentType,
          followRedirects: false,
          responseType: ResponseType.plain,
          receiveTimeout: poll ? const Duration(seconds: 4) : null,
          headers: {
            ...playbackHeadersFor(cookie),
            'Accept': 'application/json;charset=UTF-8',
            'Referer': ?referer,
          },
        ),
      );
      final body = response.data;
      final json = body is String ? jsonDecode(body) : body;
      if (json is! _Json) throw const FormatException();
      if (check &&
          ((json.containsKey('state') && !_yes(json['state'])) ||
              _int(json['errno']) != 0)) {
        throw _failure(json);
      }
      return (json: json, cookies: response.headers['set-cookie']);
    } on DioException catch (e) {
      if (poll && e.type == DioExceptionType.receiveTimeout) {
        return (
          json: <String, dynamic>{
            'state': 1,
            'data': {'status': 0},
          },
          cookies: null,
        );
      }
      throw const Cloud115DriveException('115 网盘连接失败，请检查网络', code: -1);
    } on FormatException {
      throw const Cloud115DriveException('115 网盘响应格式错误', code: -1);
    }
  }

  Future<Cloud115QrSession> createQrLoginSession({
    Cloud115QrApp app = Cloud115QrApp.alipaymini,
  }) async {
    final res = await _request('$_qr/api/1.0/web/1.0/token');
    final data = _map(res.json['data']);
    if ([
      'uid',
      'time',
      'sign',
      'qrcode',
    ].any((k) => (data[k] ?? '').toString().isEmpty)) {
      throw const Cloud115DriveException('115 二维码生成失败');
    }
    return Cloud115QrSession(
      uid: '${data['uid']}',
      time: _int(data['time']),
      sign: '${data['sign']}',
      qrUrl: '${data['qrcode']}',
      app: app,
    );
  }

  Future<Cloud115QrPollResult> pollQrLogin(Cloud115QrSession session) async {
    try {
      final res = await _request(
        '$_qr/get/status/',
        poll: true,
        check: false,
        query: {
          'uid': session.uid,
          'time': session.time,
          'sign': session.sign,
          '_': _now,
        },
      );
      final json = res.json;
      if (!_yes(json['state'])) {
        if (_int(json['code']) == 40199002 ||
            RegExp(
              '过期|失效|取消',
            ).hasMatch('${json['message'] ?? json['msg'] ?? json['error']}')) {
          return const Cloud115QrPollResult(Cloud115QrStatus.expired);
        }
        throw _failure(json);
      }
      switch (_int(_map(json['data'])['status'])) {
        case 0:
          return const Cloud115QrPollResult(Cloud115QrStatus.pending);
        case 1:
          return const Cloud115QrPollResult(Cloud115QrStatus.scanned);
        case -1:
        case -2:
          return const Cloud115QrPollResult(Cloud115QrStatus.expired);
        case 2:
          final app = session.app.name;
          final path = '/app/1.0/$app/1.0/login/qrcode';
          final form = {'account': session.uid, 'app': app};
          _Reply login;
          try {
            login = await _request(
              'https://passportapi.115.com$path',
              form: form,
            );
          } on Cloud115DriveException catch (e) {
            if (e.code != -1) rethrow;
            login = await _request('$_qr$path/', form: form);
          }
          if (!_yes(login.json['state'])) throw _failure(login.json);
          final fields = _map(_map(login.json['data'])['cookie']);
          final cookie = normalizeCookieInput(
            HttpClient.mergeSetCookieHeaders(
              login.cookies,
              existingCookie: fields.entries
                  .where((e) => e.value != null)
                  .map((e) => '${e.key}=${e.value}')
                  .join('; '),
            ),
          );
          if (!hasRequiredCookies(cookie)) {
            throw const Cloud115DriveException('登录信息不完整，请重新扫码');
          }
          return Cloud115QrPollResult(
            Cloud115QrStatus.confirmed,
            cookie: cookie,
          );
        default:
          throw const Cloud115DriveException('115 扫码状态异常');
      }
    } on Cloud115DriveException catch (e) {
      return Cloud115QrPollResult(Cloud115QrStatus.error, message: e.message);
    }
  }

  Future<Cloud115AccountInfo?> verifyCookie(String cookie) async {
    final clean = normalizeCookieInput(cookie);
    if (!hasRequiredCookies(clean)) return null;
    final _Reply nav;
    try {
      nav = await _request(
        'https://my.115.com/',
        cookie: clean,
        query: {'ct': 'ajax', 'ac': 'nav'},
      );
    } on Cloud115DriveException {
      return null;
    }
    final data = _map(nav.json['data']);
    if (!_yes(nav.json['state']) || data.isEmpty) return null;
    final forever = _yes(data['forever']);
    final vip =
        forever ||
        _yes(data['vip']) ||
        _yes(data['is_privilege']) ||
        _yes(_map(data['privilege'])['state']);
    _Json space = const {};
    try {
      final info = await _request('$_web/files/index_info', cookie: clean);
      space = _map(_map(info.json['data'])['space_info']);
    } on Cloud115DriveException {
      // 部分通道不返回容量，不影响登录判断。
    }
    return Cloud115AccountInfo(
      userId: (data['user_id'] ?? '').toString(),
      expire: _int(data['expire']),
      nickname: (data['user_name'] ?? '115 用户').toString(),
      isVip: vip,
      vipType: forever ? 2 : (vip ? 1 : 0),
      totalBytes: _int(_map(space['all_total'])['size']),
      usedBytes: _int(_map(space['all_use'])['size']),
    );
  }

  static String _referer(String code, String passcode) =>
      'https://115cdn.com/s/$code?password=${Uri.encodeQueryComponent(passcode)}&';

  Future<({List<Cloud115ShareFile> videos, List<Cloud115ShareFile> subtitles})>
  listShareMedia(
    String shareCode, {
    String passcode = '',
    String cookie = '',
  }) async {
    final clean = normalizeCookieInput(cookie);
    final videos = <Cloud115ShareFile>[];
    final subtitles = <Cloud115ShareFile>[];
    final visited = <String>{};
    final referer = _referer(shareCode, passcode);
    Future<void> walk(String cid, String path, int depth) async {
      if (depth > _maxDirDepth ||
          visited.length >= _maxVisitedDirs ||
          !visited.add(cid)) {
        return;
      }
      var offset = 0;
      while (offset < 1000) {
        final query = {
          'share_code': shareCode,
          'receive_code': passcode,
          'cid': cid,
          'offset': offset,
          'limit': min(100, 1000 - offset),
          'asc': 0,
          'format': 'json',
        };
        Future<_Reply> snap(String base) => _request(
          '$base/share/snap',
          cookie: clean,
          query: query,
          referer: referer,
        );
        _Reply res;
        try {
          res = await snap('https://115cdn.com/webapi');
        } on Cloud115DriveException {
          res = await snap(_web);
        }
        final data = _map(res.json['data']);
        final rows = data['list'];
        if (rows is! List || rows.isEmpty) break;
        for (final item in rows.take(1000 - offset).whereType<_Json>()) {
          final name = (item['n'] ?? '').toString();
          if (name.isEmpty) continue;
          if (_isDir(item)) {
            final id = (item['cid'] ?? '').toString();
            if (id.isNotEmpty) {
              await walk(id, path.isEmpty ? name : '$path/$name', depth + 1);
            }
            continue;
          }
          final fid = (item['fid'] ?? '').toString();
          if (fid.isEmpty) continue;
          final file = Cloud115ShareFile(
            fid: fid,
            fileName: name,
            parentDir: path,
            size: _int(item['s']),
            pickCode: (item['pc'] ?? '').toString(),
          );
          if (QuarkDriveEngine.isVideoFileName(name)) {
            videos.add(file);
          } else if (SubtitleSupport.isSubtitleFileName(name)) {
            subtitles.add(file);
          }
        }
        offset += rows.length;
        final total = _int(data['count'] ?? res.json['count']);
        if (total > 0 ? offset >= total : rows.length < 100) break;
      }
    }

    await walk('0', '', 0);
    return (videos: videos, subtitles: subtitles);
  }

  Stream<Cloud115PersonalFile> _files(String cid, String cookie) async* {
    var offset = 0;
    while (true) {
      final res = await _request(
        '$_web/files',
        cookie: cookie,
        query: {
          'aid': 1,
          'cid': cid,
          'o': 'user_ptime',
          'asc': 0,
          'offset': offset,
          'limit': 100,
          'show_dir': 1,
          'fc_mix': 0,
          'format': 'json',
        },
      );
      final data = res.json['data'];
      final rows = data is List ? data : _map(data)['list'];
      if (rows is! List || rows.isEmpty) break;
      for (final row in rows.whereType<_Json>()) {
        final dir = _isDir(row);
        final id = (row[dir ? 'cid' : 'fid'] ?? '').toString();
        if (id.isEmpty || id == '0') continue;
        yield Cloud115PersonalFile(
          fid: id,
          fileName: (row['n'] ?? '').toString(),
          pickCode: (row['pc'] ?? '').toString(),
          isDir: dir,
          size: _int(row['s']),
        );
      }
      offset += rows.length;
      final total = _int(res.json['count'] ?? _map(data)['count']);
      if (total > 0 ? offset >= total : rows.length < 100) break;
    }
  }

  Future<List<Cloud115PersonalFile>> listPersonalFiles(
    String cid,
    String cookie,
  ) => _files(cid, normalizeCookieInput(cookie)).toList();

  // 只缓存当前绑定账号的临时目录，不缓存有时效的播放链接。
  String _tempOwner = '', _tempCid = '';
  Future<String> _tempFolder(
    String cookie, {
    required bool create,
    bool forceRefresh = false,
  }) async {
    if (!forceRefresh && cookie == _tempOwner && _tempCid.isNotEmpty) {
      return _tempCid;
    }
    String id = '';
    try {
      final res = await _request(
        '$_web/files/getid',
        cookie: cookie,
        query: {'path': tempFolderName},
      );
      id = (res.json['id'] ?? '').toString();
    } on Cloud115DriveException catch (e) {
      if (e.code == 99 || e.code == 990001) rethrow;
    }
    if (id.isEmpty || id == '0') {
      id = '';
      await for (final entry in _files('0', cookie)) {
        if (entry.isDir && entry.fileName == tempFolderName) {
          id = entry.fid;
          break;
        }
      }
    }
    if (id.isEmpty && create) {
      final res = await _request(
        '$_web/files/add',
        cookie: cookie,
        form: {'pid': '0', 'cname': tempFolderName},
      );
      id = (res.json['cid'] ?? res.json['file_id'] ?? '').toString();
      if (id.isEmpty || id == '0') {
        throw const Cloud115DriveException('115 临时目录创建失败');
      }
    }
    _tempOwner = cookie;
    return _tempCid = id;
  }

  Future<void> _delete(String cookie, List<Cloud115PersonalFile> files) async {
    if (files.isEmpty) return;
    await _request(
      '$_web/rb/delete',
      cookie: cookie,
      form: {
        for (var i = 0; i < files.length; i++) 'fid[$i]': files[i].fid,
        'ignore_warn': 1,
      },
    );
  }

  Future<int> clearTempFolder(String cookie) async {
    final clean = normalizeCookieInput(cookie);
    final cid = await _tempFolder(clean, create: false, forceRefresh: true);
    if (cid.isEmpty) return 0;
    final files = await _files(cid, clean).where((f) => !f.isDir).toList();
    await _delete(clean, files);
    return files.length;
  }

  Future<Map<String, Cloud115PersonalFile>> _receive({
    required String shareCode,
    required String passcode,
    required String cookie,
    required Map<String, String> targets,
    required bool forceRefresh,
  }) async {
    final cid = await _tempFolder(
      cookie,
      create: true,
      forceRefresh: forceRefresh,
    );
    try {
      await _request(
        '$_web/share/receive',
        cookie: cookie,
        referer: _referer(shareCode, passcode),
        form: {
          'share_code': shareCode,
          'receive_code': passcode,
          'file_id': targets.values.join(','),
          'cid': cid,
        },
      );
    } on Cloud115DriveException catch (e) {
      if (e.code != 4100024) rethrow;
    }
    final files = await _files(cid, cookie).where((f) => !f.isDir).toList();
    final saved = <String, Cloud115PersonalFile>{};
    for (final f in files) {
      if (targets.containsKey(f.fileName)) {
        saved.putIfAbsent(f.fileName, () => f);
      }
    }
    if (files.length > _maxTempFiles && saved.isNotEmpty) {
      final keep = saved.values.map((f) => f.fid).toSet();
      final oldest = files.reversed
          .where((f) => !keep.contains(f.fid))
          .take(files.length - _maxTempFiles)
          .toList();
      try {
        await _delete(cookie, oldest);
      } on Cloud115DriveException {
        // 清理失败不阻塞已转存文件的播放，设置页仍可手动清理。
      }
    }
    return saved;
  }

  Future<PlayableStream> resolvePersonalFileStream(
    String pickCode,
    String fileName,
    String cookie, {
    Cloud115CookieUpdate? onCookieUpdated,
  }) => _resolve(
    pickCode: pickCode,
    fileName: fileName,
    cookie: normalizeCookieInput(cookie),
    onCookieUpdated: onCookieUpdated,
  );

  Future<PlayableStream> resolveDirectStream({
    required String shareCode,
    String passcode = '',
    required String fid,
    required String fileName,
    required String cookie,
    bool forceRefresh = false,
    List<Cloud115ShareFile> siblingSubtitles = const [],
    Cloud115CookieUpdate? onCookieUpdated,
  }) async {
    final clean = normalizeCookieInput(cookie);
    final subs = siblingSubtitles.take(4);
    Map<String, Cloud115PersonalFile> saved = const {};
    Cloud115DriveException? failure;
    try {
      saved = await _receive(
        shareCode: shareCode,
        passcode: passcode,
        cookie: clean,
        forceRefresh: forceRefresh,
        targets: {fileName: fid, for (final sub in subs) sub.fileName: sub.fid},
      );
    } on Cloud115DriveException catch (e) {
      failure = e;
    }
    return _resolve(
      pickCode: saved[fileName]?.pickCode ?? '',
      fileName: fileName,
      cookie: clean,
      onCookieUpdated: onCookieUpdated,
      receiveError: failure,
      share: {
        'share_code': shareCode,
        'receive_code': passcode,
        'file_id': fid,
      },
      subtitles: [for (final sub in subs) ?saved[sub.fileName]],
    );
  }

  Future<({String url, List<String>? cookies})> _download(
    String endpoint,
    _Json payload,
    String cookie,
  ) async {
    final key = Uint8List.fromList(List.generate(16, (_) => _rng.nextInt(256)));
    final res = await _request(
      'https://proapi.115.com/app/$endpoint/downurl',
      cookie: cookie,
      query: {'t': _now},
      form: {'data': _crypto.encode(utf8.encode(jsonEncode(payload)), key)},
    );
    final encoded = res.json['data'];
    if (encoded is! String) throw const Cloud115DriveException('115 未返回原画链接');
    try {
      final decoded = _map(
        jsonDecode(utf8.decode(_crypto.decode(encoded, key))),
      );
      final data = endpoint == 'share'
          ? _map(decoded['data'] ?? decoded)
          : _map(decoded.values.firstOrNull);
      final url = _mediaUrl(_map(data['url'])['url']);
      return (url: url, cookies: res.cookies);
    } on FormatException {
      throw const Cloud115DriveException('115 原画链接解析失败');
    }
  }

  static String _mediaUrl(Object? value) {
    if (value is! String || value.isEmpty) return '';
    final url = value.startsWith('//') ? 'https:$value' : value;
    final uri = Uri.tryParse(url);
    if (uri == null ||
        !['https', 'http'].contains(uri.scheme) ||
        uri.host.isEmpty) {
      return '';
    }
    return url;
  }

  static List<StreamVariant> _variants(_Json json, String cookie) {
    final rows = json['video_url'] ?? _map(json['data'])['video_url'];
    if (rows is! List) return [];
    final sorted = <({int height, String url})>[];
    for (final row in rows.whereType<_Json>()) {
      final url = _mediaUrl(row['url'] ?? row['video_url']);
      if (url.isEmpty) continue;
      final def = (row['definition'] ?? '').toString().toUpperCase();
      final height = _int(row['height']);
      final resolution = switch (def) {
        '4K' || '5' => 2160,
        '4' => 1080,
        '3' => 720,
        '2' => 480,
        _ => _int(def.replaceAll('P', '')),
      };
      sorted.add((height: height > 0 ? height : resolution, url: url));
    }
    sorted.sort((a, b) => b.height.compareTo(a.height));
    return sorted.map((v) {
      final quality = v.height >= 2160
          ? '4K'
          : v.height >= 720
          ? '${v.height}P'
          : '标清';
      return StreamVariant(
        label: '云端转码 $quality',
        url: v.url,
        headers: _mediaHeaders(v.url, cookie),
        isTranscoded: true,
        useLocalProxy: true,
      );
    }).toList();
  }

  Future<PlayableStream> _resolve({
    required String pickCode,
    required String fileName,
    required String cookie,
    _Json? share,
    Cloud115CookieUpdate? onCookieUpdated,
    Cloud115DriveException? receiveError,
    List<Cloud115PersonalFile> subtitles = const [],
  }) async {
    var account = cookie;
    var effective = account;
    final initial = account;
    Cloud115DriveException? failure = receiveError;
    String merge(List<String>? cookies) {
      final merged = HttpClient.mergeSetCookieHeaders(
        cookies,
        existingCookie: account,
      );
      final refreshed = normalizeCookieInput(merged);
      if (hasRequiredCookies(refreshed)) account = refreshed;
      return merged;
    }

    Future<String> download(String endpoint, _Json payload) async {
      try {
        final res = await _download(endpoint, payload, account);
        effective = merge(res.cookies);
        return res.url;
      } on Cloud115DriveException catch (e) {
        if (failure == null || failure!.code <= 0) failure = e;
        return '';
      }
    }

    var url = '';
    if (pickCode.isNotEmpty) {
      url = await download('chrome', {'pickcode': pickCode});
    }
    if (url.isEmpty && share != null) url = await download('share', share);
    final direct = url.isEmpty
        ? null
        : PlayableStream(
            url: url,
            title: fileName,
            headers: _mediaHeaders(url, effective),
            qualityLabel: '原画',
            useLocalProxy: true,
          );
    List<StreamVariant> variants = const [];
    if (pickCode.isNotEmpty) {
      try {
        final res = await _request(
          '$_web/files/video',
          cookie: account,
          query: {'pickcode': pickCode, 'share_id': 0, 'local': 0},
        );
        variants = _variants(res.json, merge(res.cookies));
      } on Cloud115DriveException catch (e) {
        failure ??= e;
      }
    }
    if (direct == null && variants.isEmpty) {
      throw failure ?? const Cloud115DriveException('115 未找到可播放的原画或云端转码');
    }
    final tracks = <SubtitleTrack>[];
    for (final file in subtitles) {
      if (file.pickCode.isEmpty) continue;
      final link = await download('chrome', {'pickcode': file.pickCode});
      if (link.isEmpty) continue;
      tracks.add(
        SubtitleTrack(
          title: file.fileName,
          url: link,
          language: SubtitleSupport.inferLanguageFromFileName(file.fileName),
          headers: _mediaHeaders(link, effective),
        ),
      );
    }
    if (initial != account) await onCookieUpdated?.call(account);
    return QuarkDriveEngine.buildDualChannelStream(
      title: fileName,
      isVip: null,
      direct: direct,
      transcodedVariants: variants,
      subtitles: tracks,
      emptyErrorMessage: '115 未找到可播放的资源',
    );
  }
}
