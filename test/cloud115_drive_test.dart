import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:cupo_x/core/cloud/cloud115_drive.dart';
import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/cloud/pan_resolver.dart';
import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/sources/catvod_js_engine.dart';
import 'package:cupo_x/core/sources/cms_source_engine.dart';
import 'package:cupo_x/core/sources/lan_push_server.dart';
import 'package:cupo_x/core/sources/pan_site_engine.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/crash_blackbox.dart';
import 'package:cupo_x/core/utils/doh_resolver.dart';
import 'package:cupo_x/core/utils/http_client.dart';
import 'package:cupo_x/ui/pages/detail_page.dart';
import 'package:cupo_x/ui/widgets/poster_card.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

// Only this offline fixture owns the private exponent. No provider login is used.
final _n = BigInt.parse(
  '9969f7dabee25e330685039a5425d297c0b38d9d05fc65755fffb89d1ab58aaf'
  '4213105a784bff2544a5ae6fd710d06eabf9448217dd25080d4351dddf97c715'
  '05d88181459dad655322d0319254b3aa4a6e5958ca53c257fbc6033d2f5dc355'
  'a2aea4153513c11414898ead983a845518a9af55f1ce679edd11fd537dada46d',
  radix: 16,
);
final _d = BigInt.parse(
  '2f31c336bedc22806df4036cb9903d1dc401388262b20780393d10ccfbc77757'
  '7ceb226fc26c169c9f669ca7f93049fe91d707f541641d9d417f41331132bee2'
  '45c443720e63489a9958fd3f17decdc779475aa12620ce1de384f1bbac22d2df'
  '3ea5f47879f3b081fb58935a25e9a69dd9c6447bb794bac2bdcb0edd6c07611d',
  radix: 16,
);
final _clientCrypto = M115Crypto(modulus: _n, exponent: BigInt.from(65537));
const _cookie = 'UID=fixtureU; CID=fixtureC; SEID=fixtureS';
const _shareUrl = 'https://115cdn.com/s/AbC123';
const _cdn = 'https://cdnfhnfile.115cdn.net';
typedef _Json = Map<String, dynamic>;

Uint8List _privateBlock(List<int> block) {
  final hex = block.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
  final out = BigInt.parse(
    hex,
    radix: 16,
  ).modPow(_d, _n).toRadixString(16).padLeft(256, '0');
  return Uint8List.fromList([
    for (var i = 0; i < 256; i += 2)
      int.parse(out.substring(i, i + 2), radix: 16),
  ]);
}

({Uint8List key, _Json body}) _openRequest(String data) {
  final raw = base64Decode(data);
  final bytes = BytesBuilder();
  for (var i = 0; i < raw.length; i += 128) {
    final block = _privateBlock(raw.sublist(i, i + 128));
    expect(block.take(2), [0, 2]);
    final sep = block.indexOf(0, 2);
    expect(sep, greaterThanOrEqualTo(10));
    bytes.add(block.sublist(sep + 1));
  }
  final plain = bytes.takeBytes();
  final key = plain.sublist(0, 16);
  final payload = plain.sublist(16);
  M115Crypto.xorTransform(payload, M115Crypto.xorClientKey);
  final json = Uint8List.fromList(payload.reversed.toList());
  M115Crypto.xorTransform(json, M115Crypto.xorDeriveKey(key, 4));
  return (key: key, body: jsonDecode(utf8.decode(json)) as _Json);
}

String _serverResponse(_Json body, Uint8List key) {
  final serverKey = Uint8List.fromList(List.generate(16, (i) => 255 - i));
  final payload = utf8.encode(jsonEncode(body));
  M115Crypto.xorTransform(payload, M115Crypto.xorDeriveKey(key, 4));
  final bytes = Uint8List.fromList(payload.reversed.toList());
  M115Crypto.xorTransform(bytes, M115Crypto.xorDeriveKey(serverKey, 12));
  final buf = [...serverKey, ...bytes];
  final result = BytesBuilder();
  for (var i = 0; i < buf.length; i += 117) {
    final slice = buf.skip(i).take(117).toList();
    result.add(
      _privateBlock([
        0,
        1,
        ...List.filled(125 - slice.length, 255),
        0,
        ...slice,
      ]),
    );
  }
  return base64Encode(result.takeBytes());
}

Cloud115DriveEngine _engine(Object Function(RequestOptions request) reply) {
  final dio = Dio();
  dio.interceptors.add(
    InterceptorsWrapper(
      onRequest: (r, h) {
        final result = reply(r);
        if (result is DioException) {
          h.reject(result);
          return;
        }
        if (result is Response) {
          h.resolve(result);
          return;
        }
        h.resolve(
          Response(
            requestOptions: r,
            statusCode: 200,
            data: result is String ? result : jsonEncode(result),
          ),
        );
      },
    ),
  );
  return Cloud115DriveEngine(
    httpClient: HttpClient(dio: dio),
    crypto: _clientCrypto,
  );
}

Response<String> _response(
  RequestOptions r,
  _Json body,
  List<String> cookies,
) => Response(
  requestOptions: r,
  statusCode: 200,
  data: jsonEncode(body),
  headers: Headers.fromMap({'set-cookie': cookies}),
);

Future<StorageService> _storage() async {
  SharedPreferences.setMockInitialValues({});
  return StorageService(
    preferences: await SharedPreferences.getInstance(),
    supportDirectory: io.Directory.systemTemp,
  );
}

class _LoopbackOverrides extends io.HttpOverrides {}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('115 分享域名、转义、提取码、规范化和相邻分享隔离', () {
    for (final url in [
      '115.com/s/AbC123?pwd=aB23',
      '//www.115.com/s/AbC123?password=aB23',
      'https://anxia.com/s/AbC123#aB23',
      'push://$_shareUrl?receive_code=aB23',
      r'https:\/\/115cdn.com\/s\/AbC123?password=aB23',
      r'https:\u002f\u002f115.com\u002fs\u002fAbC123?pwd=aB23',
      'https%3A%2F%2F115.com%2Fs%2FAbC123%3Fpwd%3DaB23',
    ]) {
      expect(PanResolver.detectProvider(url), PanProvider.cloud115);
      final parsed = PanResolver.parsePanUrl(url)!;
      expect(parsed.canonicalUrl, _shareUrl);
      expect(parsed.passcode, 'aB23');
    }
    expect(PanResolver.detectProvider('https://not115.com/s/abc'), isNull);
    final links = PanResolver.extractPanLinksFromText(
      '115.com/s/one  https://anxia.com/s/two 提取码：xy78  115cdn.com/s/three 访问码 4567',
    );
    expect(links.map((l) => l.passcode), ['', 'xy78', '4567']);
  });

  test('站源、MacCMS、猫源、详情页和海报识别相同资源', () {
    const site = SiteConfig(
      key: 'pan',
      name: '网盘',
      type: SiteType.panHtml,
      apiUrl: 'https://example.org',
    );
    final item = PanSiteEngine().parseDetailHtml(
      '<h1>Series</h1><a href="$_shareUrl?password=Ab12">第1集</a>',
      site,
      '1',
    );
    final source = item.playSources.single;
    expect(source.name, '115 网盘');
    expect(source.episodes.single.passcode, 'Ab12');
    expect(
      DetailPage.formatEpisodeChipLabel(source.episodes.single),
      startsWith('[115]'),
    );
    expect(
      PosterCard.resolveSourceBadge(playSources: [source])?.text,
      '网盘 · 115',
    );
    expect(
      const CatVodPlayResult(url: 'push://$_shareUrl').isPanShareUrl,
      isTrue,
    );
    final cms = CmsSourceEngine.parsePlaySources(
      '115',
      r'正片$push://https://115cdn.com/s/AbC123?password=Ab12',
    );
    expect(cms.single.episodes.single.panProvider, 'cloud115');
  });

  test('m115 已知向量、非对齐 XOR 和官方公钥块长度', () {
    expect(M115Crypto.xorDeriveKey(Uint8List(16), 4), [0x8d, 0xa5, 0xa5, 0x8d]);
    final key = Uint8List.fromList(List.generate(16, (i) => i + 1));
    expect(M115Crypto.xorDeriveKey(key, 4), [0x8c, 0xdb, 0xa2, 0x71]);
    for (final n in [4, 7, 13, 120]) {
      final bytes = Uint8List(n);
      M115Crypto.xorTransform(bytes, [1, 2, 3, 4]);
      if (n == 7) expect(bytes, [1, 2, 3, 1, 2, 3, 4]);
      M115Crypto.xorTransform(bytes, [1, 2, 3, 4]);
      expect(bytes, Uint8List(n));
    }
    final crypto = M115Crypto();
    for (final n in [0, 101, 102, 300]) {
      expect(
        base64Decode(crypto.encode(Uint8List(n), key)).length,
        ((n + 16 + 116) ~/ 117) * 128,
      );
    }
    expect(
      () => crypto.encode(Uint8List(0), Uint8List(15)),
      throwsArgumentError,
    );
    expect(() => crypto.decode('', key), throwsFormatException);
  });

  test('m115 多块 RSA 请求、服务端应答和 UTF-8 字节一致', () {
    final key = Uint8List.fromList(List.generate(16, (i) => i * 13));
    final body = {'pickcode': '测试' * 70};
    final input = utf8.encode(jsonEncode(body));
    final request = _openRequest(_clientCrypto.encode(input, key));
    expect(request.key, key);
    expect(request.body, body);
    final reply = {'data': '字幕' * 85};
    expect(
      _clientCrypto.decode(_serverResponse(reply, request.key), key),
      utf8.encode(jsonEncode(reply)),
    );
  });

  test('扫码状态、长轮询超时、默认通道、取消、过期与登录头合并', () async {
    final states = [0, 9, 1, 2, -1, -2, 8].iterator;
    final engine = _engine((r) {
      switch (r.uri.path) {
        case '/api/1.0/web/1.0/token':
          return {
            'state': 1,
            'data': {
              'uid': 'fixture',
              'time': 42,
              'sign': 'mock',
              'qrcode': 'https://115.com/scan/mock',
            },
          };
        case '/get/status/':
          expect(r.receiveTimeout, const Duration(seconds: 4));
          expect(r.queryParameters['time'], 42);
          expect(states.moveNext(), isTrue);
          if (states.current == 9) {
            return DioException(
              requestOptions: r,
              type: DioExceptionType.receiveTimeout,
            );
          }
          if (states.current == 8) return {'state': 0, 'code': 40199002};
          return {
            'state': 1,
            'data': {'status': states.current},
          };
        case '/app/1.0/alipaymini/1.0/login/qrcode':
          expect(r.uri.host, 'passportapi.115.com');
          expect(r.method, 'POST');
          expect(r.contentType, Headers.formUrlEncodedContentType);
          expect(r.data['app'], 'alipaymini');
          return _response(
            r,
            {
              'state': 1,
              'data': {
                'cookie': {
                  'UID': 'fixtureU',
                  'CID': 'fixtureC',
                  'SEID': 'fixtureS',
                },
              },
            },
            ['KID=fixtureK; Path=/'],
          );
        default:
          fail('Unexpected QR path');
      }
    });
    final session = await engine.createQrLoginSession();
    expect(session.app, Cloud115QrApp.alipaymini);
    for (final status in [
      Cloud115QrStatus.pending,
      Cloud115QrStatus.pending,
      Cloud115QrStatus.scanned,
      Cloud115QrStatus.confirmed,
      Cloud115QrStatus.expired,
      Cloud115QrStatus.expired,
      Cloud115QrStatus.expired,
    ]) {
      final result = await engine.pollQrLogin(session);
      expect(result.status, status);
      if (status == Cloud115QrStatus.confirmed) {
        expect(result.cookie == '$_cookie; KID=fixtureK', isTrue);
      }
    }
  });

  test('切换扫码通道，非 JSON 时回退并仅使用 115 官方地址', () async {
    final engine = _engine((r) {
      if (r.uri.path.endsWith('/token')) {
        return {
          'state': 1,
          'data': {'uid': 'fixture', 'time': 1, 'sign': 'x', 'qrcode': 'qr'},
        };
      }
      if (r.uri.path == '/get/status/') {
        return {
          'state': 1,
          'data': {'status': 2},
        };
      }
      if (r.uri.host == 'passportapi.115.com') return '<html>';
      expect(r.uri.host, 'qrcodeapi.115.com');
      expect(r.uri.path, '/app/1.0/tv/1.0/login/qrcode/');
      return _response(r, {'state': 1}, _cookie.split('; '));
    });
    final session = await engine.createQrLoginSession(app: Cloud115QrApp.tv);
    expect(
      (await engine.pollQrLogin(session)).status,
      Cloud115QrStatus.confirmed,
    );
  });

  test('手动规范化、账号有效性、会员类型及空间数值解析', () async {
    expect(
      Cloud115DriveEngine.normalizeCookieInput(
            'Cookie: cid=fixtureC;\n UID = fixtureU; seid=fixtureS',
          ) ==
          _cookie,
      isTrue,
    );
    expect(
      Cloud115DriveEngine.hasRequiredCookies('UID=x; CID=y; SEID='),
      isFalse,
    );
    for (final tier in [0, 1, 2]) {
      final engine = _engine((r) {
        if (r.uri.host == 'my.115.com') {
          expect(r.queryParameters['ac'], 'nav');
          return {
            'state': true,
            'data': {
              'user_name': 'test',
              'privilege': {'state': tier == 1},
              'forever': tier == 2 ? 1 : 0,
            },
          };
        }
        expect(r.uri.path, '/files/index_info');
        return {
          'state': true,
          'data': {
            'space_info': {
              'all_total': {'size': '1000'},
              'all_use': {'size': 42},
            },
          },
        };
      });
      final account = (await engine.verifyCookie(_cookie))!;
      expect(account.vipType, tier);
      expect(account.isVip, tier > 0);
      expect(account.vipResolved, isTrue);
      expect([account.totalBytes, account.usedBytes], [1000, 42]);
    }
  });

  test('公开分享递归、备用接口、分页、循环目录和同集字幕', () async {
    var pages = 0;
    final engine = _engine((r) {
      expect(r.headers.containsKey('Cookie'), isFalse);
      if (r.uri.host == '115cdn.com') return {'state': false};
      expect(r.uri.path, '/share/snap');
      expect(r.queryParameters['receive_code'], 'xy78');
      pages++;
      final q = r.queryParameters;
      final rows = switch (q['cid']) {
        '0' => [
          {'n': 'Season', 'cid': 11, 'fc': '0'},
        ],
        '11' when q['offset'] == 0 => [
          {'n': 'S01E01.mkv', 'fid': 1, 'fc': 1, 's': '1234'},
          {'n': 'S01E01.srt', 'fid': 2},
          {'n': 'Subs', 'cid': 12},
        ],
        '11' => [
          {'n': 'S01E02.mp4', 'fid': 3, 'fc': 1},
        ],
        '12' => [
          {'n': 'S01E01.zh.ass', 'fid': 4},
          {'n': 'S01E02.en.srt', 'fid': 5},
          {'n': 'ignore.txt', 'fid': 6},
          {'n': 'cycle', 'cid': 11},
        ],
        _ => fail('unexpected share directory'),
      };
      return {
        'state': true,
        'data': {'count': q['cid'] == '11' ? 4 : rows.length, 'list': rows},
      };
    });
    final resolver = PanResolver(
      storage: await _storage(),
      cloud115Drive: engine,
    );
    const ep = PlayEpisode(name: 'test', url: _shareUrl, passcode: 'xy78');
    final episodes = await resolver.expandShareEpisodes(ep);
    expect(pages, 4);
    expect(episodes.map((e) => e.panFid), ['1', '3']);
    expect(
      episodes.first.panSubtitles.map((s) => s.fid),
      unorderedEquals(['2', '4']),
    );
    expect(episodes.last.panSubtitles.single.fid, '5');
    await expectLater(
      resolver.resolvePlayableStream(episodes.first),
      throwsA(isA<PanAuthRequiredException>()),
    );
  });

  test('转存、保留本次文件、清理最旧文件、双通道及字幕、强制刷新与个人接口', () async {
    var getId = 0, received = 0, videos = 0;
    final removed = <List<String>>[];
    final storage = await _storage();
    await storage.setCloud115Cookie(_cookie);
    final engine = _engine((r) {
      expect(r.headers['User-Agent'], Cloud115DriveEngine.downloadUserAgent);
      switch (r.uri.path) {
        case '/files/getid':
          return {'state': true, 'id': ++getId == 1 ? '0' : '777'};
        case '/files/add':
          expect(r.data['cname'], 'CupO-X_Temp');
          return {'state': true, 'cid': 777};
        case '/share/receive':
          received++;
          expect(r.data['file_id'], '1,2');
          expect(r.data['cid'], '777');
          return received == 1
              ? {'state': true}
              : {'state': false, 'errno': 4100024};
        case '/files':
          if (r.queryParameters['cid'] == '0') {
            return {'state': true, 'data': []};
          }
          return {
            'state': true,
            'data': [
              {'n': 'folder', 'fc': 0, 'cid': 6},
              for (var i = 0; i < 8; i++)
                {'n': 'old$i', 'fid': 'f$i', 'fc': '1'},
              {'n': 'episode.mkv', 'fid': 99, 'pc': 'video', 's': '999'},
              {'n': 'episode.srt', 'fid': 98, 'pc': 'subtitle'},
            ],
          };
        case '/rb/delete':
          final form = Map<String, dynamic>.from(r.data);
          expect(form.remove('ignore_warn'), 1);
          removed.add(form.values.cast<String>().toList());
          return {'state': true};
        case '/app/chrome/downurl':
          expect(r.uri.host, 'proapi.115.com');
          expect(r.method, 'POST');
          final request = _openRequest(r.data['data']);
          final isVideo = request.body['pickcode'] == 'video';
          if (isVideo) videos++;
          final link = isVideo ? '$_cdn/$videos.mkv' : '$_cdn/sub.srt';
          return _response(
            r,
            {
              'state': true,
              'data': _serverResponse({
                '99': {
                  'url': {'url': link},
                },
              }, request.key),
            },
            [
              'ticket=${isVideo ? 'video' : 'subtitle'}; Path=/',
              if (videos >= 2) 'KID=rotated; Path=/',
            ],
          );
        case '/files/video':
          return _response(
            r,
            {
              'state': true,
              'data': {
                'video_url': [
                  {'definition': 720, 'url': '$_cdn/720.m3u8'},
                  {'height': '1080', 'url': '$_cdn/1080.m3u8'},
                  {'definition': '4K', 'url': '$_cdn/4k.m3u8'},
                ],
              },
            },
            ['hls=variant; Path=/'],
          );
        default:
          fail('unexpected stream path');
      }
    });
    final resolver = PanResolver(storage: storage, cloud115Drive: engine);
    final manager = SourceManager(storage: storage, panResolver: resolver);
    addTearDown(manager.dispose);
    const ep = PlayEpisode(
      name: 'episode',
      url: _shareUrl,
      panFid: '1',
      panProvider: 'cloud115',
      panFileName: 'episode.mkv',
      panSubtitles: [PanSubtitleRef(fid: '2', fileName: 'episode.srt')],
    );
    final stream = await resolver.resolvePlayableStream(ep);
    expect(removed.single, ['f7', 'f6']);
    expect(stream.url, '$_cdn/1.mkv');
    expect(stream.variants.first.isOriginalDownload, isTrue);
    expect(stream.variants.skip(1).map((v) => v.label), [
      '云端转码 4K',
      '云端转码 1080P',
      '云端转码 720P',
    ]);
    expect(
      stream.variants.every(
        (v) =>
            v.useLocalProxy &&
            v.headers['User-Agent'] == Cloud115DriveEngine.downloadUserAgent,
      ),
      isTrue,
    );
    expect(stream.headers['Cookie'] == '$_cookie; ticket=video', isTrue);
    expect(
      stream.variants.last.headers['Cookie']!.contains('hls=variant'),
      isTrue,
    );
    expect(
      stream.subtitles.single.headers['Cookie']!.contains('ticket=subtitle'),
      isTrue,
    );
    expect(stream.subtitles.single.url, '$_cdn/sub.srt');
    expect(storage.cloud115Cookie == _cookie, isTrue);
    final fresh = await manager.refreshEpisodeStream(ep);
    expect(fresh.url, '$_cdn/2.mkv');
    expect(getId, 2);
    expect(storage.cloud115Cookie == '$_cookie; KID=rotated', isTrue);
    final files = await engine.listPersonalFiles('777', storage.cloud115Cookie);
    expect(files.first.isDir, isTrue);
    expect(files.firstWhere((f) => f.fid == '99').size, 999);
    final personal = await engine.resolvePersonalFileStream(
      'video',
      'episode.mkv',
      storage.cloud115Cookie,
    );
    expect(personal.url, '$_cdn/3.mkv');
    expect(await engine.clearTempFolder(storage.cloud115Cookie), 10);
    expect(removed.last, isNot(contains('6')));
  });

  test('转存失败或文件直链为空，免转存兜底，仍可单独走转码', () async {
    for (final mode in ['full', 'falseUrl', 'hls']) {
      final engine = _engine((r) {
        switch (r.uri.path) {
          case '/files/getid':
            return {'id': '777'};
          case '/share/receive':
            return {'state': mode != 'full'};
          case '/files':
            return {
              'data': [
                {'fid': 'x', 'n': 'a.mkv', 'pc': 'p'},
              ],
            };
          case '/app/chrome/downurl':
            final req = _openRequest(r.data['data']);
            return {
              'state': true,
              'data': _serverResponse({
                'x': {'url': false},
              }, req.key),
            };
          case '/app/share/downurl':
            final req = _openRequest(r.data['data']);
            expect(req.body['file_id'], 'vid');
            if (mode == 'hls') return {'state': 0, 'errno': 70005};
            return {
              'state': true,
              'data': _serverResponse({
                'url': {'url': '$_cdn/share.mkv'},
              }, req.key),
            };
          case '/files/video':
            return {
              'video_url': [
                {'url': '$_cdn/hls.m3u8', 'height': 720},
              ],
            };
          default:
            fail('unexpected fallback path');
        }
      });
      final stream = await engine.resolveDirectStream(
        shareCode: 'abc',
        fid: 'vid',
        fileName: 'a.mkv',
        cookie: _cookie,
      );
      expect(stream.url, mode == 'hls' ? '$_cdn/hls.m3u8' : '$_cdn/share.mkv');
      expect(stream.variants.first.isTranscoded, mode == 'hls');
    }
  });

  test('各入口统一规范登录信息，复用临时目录并接受 IP 原画与异域转码', () async {
    final raw = 'Cookie: ${_cookie.replaceAll('; ', ';\r\n ')}';
    const video = 'http://192.0.2.12/episode.mkv';
    const hls = 'https://node.115vod.com/episode.m3u8';
    var lookups = 0;
    final engine = _engine((r) {
      expect(r.headers['Cookie'] == _cookie, isTrue);
      switch (r.uri.path) {
        case '/webapi/share/snap':
          return {
            'data': {'list': []},
          };
        case '/files/getid':
          lookups++;
          return {'id': '777'};
        case '/share/receive':
        case '/rb/delete':
          return {'state': true};
        case '/files':
          return {
            'data': [
              {'fid': 8, 'n': 'episode.mkv', 'pc': 'p'},
            ],
          };
        case '/app/chrome/downurl':
          final req = _openRequest(r.data['data']);
          return _response(
            r,
            {
              'data': _serverResponse({
                '8': {
                  'url': {'url': video},
                },
              }, req.key),
            },
            ['ticket=media; Path=/'],
          );
        case '/files/video':
          return {
            'video_url': [
              {'url': hls, 'height': 720},
              {'url': 'file:///invalid.m3u8'},
              {'url': 'https:///invalid.m3u8'},
            ],
          };
        default:
          fail('unexpected media path');
      }
    });
    await engine.listShareMedia('abc', cookie: raw);
    await engine.listPersonalFiles('777', raw);
    for (final input in [raw, _cookie]) {
      final stream = await engine.resolveDirectStream(
        shareCode: 'abc',
        fid: '1',
        fileName: 'episode.mkv',
        cookie: input,
      );
      expect(stream.variants.map((v) => v.url), [video, hls]);
      expect(stream.headers['Cookie'] == 'ticket=media', isTrue);
      expect(LocalStreamProxy.isCloud115Stream(video, stream.headers), isTrue);
    }
    expect(lookups, 1);
    final personal = await engine.resolvePersonalFileStream(
      'p',
      'episode.mkv',
      raw,
    );
    expect(personal.url, video);
    expect(await engine.clearTempFolder(raw), 1);
  });

  test('登录、分享、文件错误使用本地文案，服务端原文不外泄', () async {
    for (final entry in {
      99: '登录已失效',
      4100009: '提取码',
      50028: '过大',
      231011: '不存在',
    }.entries) {
      final engine = _engine(
        (r) => {'state': false, 'errno': entry.key, 'message': _cookie},
      );
      await expectLater(
        engine.listShareMedia('abc'),
        throwsA(
          isA<Cloud115DriveException>()
              .having(
                (e) => PanResolver.formatErrorMessage(e),
                'message',
                contains(entry.value),
              )
              .having((e) => e.message.contains('fixture'), 'safe', isFalse),
        ),
      );
    }
  });

  test('115 直连与代理并发上限，非会员不加速', () async {
    final proxy = LocalStreamProxy(maxConcurrency: 32, nonVipConcurrency: 24);
    addTearDown(proxy.dispose);
    for (final domain in ['115cdn.net', '115cdn.com', 'anxia.com', '115.com']) {
      final host = 'cdnfhnfile.$domain';
      final url = 'https://$host/file.mkv';
      expect(DohResolver.isDomesticCloudDriveHost(host), isTrue);
      expect(SourceManager.isCloudDriveDirectStreamUrl(url), isTrue);
      expect(LocalStreamProxy.isCloud115Host(url), isTrue);
      expect(proxy.effectiveNonVipConcurrencyFor(url), 4);
      final local = await proxy.registerStream(
        upstreamUrl: url,
        headers: Cloud115DriveEngine.playbackHeadersFor(_cookie),
        isVip: false,
      );
      final stats = proxy.getStats(
        LocalStreamProxy.tokenFromUrl(local.toString()),
      );
      expect(stats.maxConcurrency, 4);
      expect(stats.effectiveConcurrency, 4);
      expect(stats.isNonVipBoost, isFalse);
    }
    expect(
      LocalStreamProxy.isCloud115Host('https://115.com.invalid/a'),
      isFalse,
    );
  });

  test('本地 HLS 请求透传 115 请求头，回环 URL 不含凭证', () async {
    await io.HttpOverrides.runWithHttpOverrides(() async {
      final server = await io.HttpServer.bind(
        io.InternetAddress.loopbackIPv4,
        0,
      );
      addTearDown(() => server.close(force: true));
      final proxy = LocalStreamProxy();
      addTearDown(proxy.dispose);
      final client = io.HttpClient();
      addTearDown(() => client.close(force: true));
      var forwarded = true;
      int active = 0, peak = 0;
      server.listen((request) async {
        active++;
        if (active > peak) peak = active;
        await Future<void>.delayed(const Duration(milliseconds: 20));
        forwarded =
            forwarded &&
            request.headers.value('cookie') == _cookie &&
            request.headers.value('user-agent') ==
                Cloud115DriveEngine.downloadUserAgent &&
            request.headers.value('referer') == 'https://115.com/';
        request.response.write(
          '#EXTM3U\n#EXT-X-TARGETDURATION:5\n#EXTINF:5,\nsegment.ts\n#EXT-X-ENDLIST\n',
        );
        active--;
        await request.response.close();
      });
      await Future.wait(
        List.generate(8, (i) async {
          final local = await proxy.registerStream(
            upstreamUrl: 'http://127.0.0.1:${server.port}/stream$i.m3u8',
            headers: Cloud115DriveEngine.playbackHeadersFor(_cookie),
            isVip: false,
          );
          expect(local.toString().contains('fixture'), isFalse);
          final result = await (await client.getUrl(local)).close();
          expect(result.statusCode, 200);
          expect(await utf8.decoder.bind(result).join(), contains('#EXTM3U'));
        }),
      );
      expect(peak, inInclusiveRange(1, 4));
      expect(forwarded, isTrue);
    }, _LoopbackOverrides());
  });

  test('跨源 302 后保留播放票据，分片使用边缘节点续签的票据', () async {
    await io.HttpOverrides.runWithHttpOverrides(() async {
      final origin = await io.HttpServer.bind(
        io.InternetAddress.loopbackIPv4,
        0,
      );
      final edge = await io.HttpServer.bind(io.InternetAddress.loopbackIPv4, 0);
      addTearDown(() => origin.close(force: true));
      addTearDown(() => edge.close(force: true));
      final proxy = LocalStreamProxy();
      addTearDown(proxy.dispose);
      final client = io.HttpClient();
      addTearDown(() => client.close(force: true));
      origin.listen((r) async {
        r.response.statusCode = 302;
        r.response.headers.set(
          'location',
          'http://127.0.0.1:${edge.port}/index.m3u8',
        );
        await r.response.close();
      });
      final observed = <String, bool>{};
      edge.listen((r) async {
        final playlist = r.uri.path.endsWith('.m3u8');
        observed[r.uri.path] =
            r.headers.value('user-agent') ==
                Cloud115DriveEngine.downloadUserAgent &&
            r.headers.value('referer') == 'https://115.com/' &&
            r.headers.value('cookie') ==
                (playlist ? 'ticket=first' : 'ticket=next');
        if (playlist) {
          r.response.headers.add('set-cookie', 'ticket=next; Path=/');
          r.response.write('#EXTM3U\n#EXTINF:4,\npart.ts\n#EXT-X-ENDLIST\n');
        } else {
          r.response.headers.contentType = io.ContentType('video', 'mp2t');
          r.response.add(List.filled(188, 0x47));
        }
        await r.response.close();
      });
      final local = await proxy.registerStream(
        upstreamUrl: 'http://127.0.0.1:${origin.port}/start.m3u8',
        headers: Cloud115DriveEngine.playbackHeadersFor(
          '$_cookie; ticket=first',
        ),
      );
      final response = await (await client.getUrl(local)).close();
      final body = await utf8.decoder.bind(response).join();
      final segment = const LineSplitter()
          .convert(body)
          .firstWhere((s) => s.startsWith('http'));
      final part = await (await client.getUrl(Uri.parse(segment))).close();
      await part.drain<void>();
      expect(part.statusCode, 200);
      expect(observed, {'/index.m3u8': true, '/part.ts': true});
    }, _LoopbackOverrides());
  });

  test('配对推送只回传状态，日志与黑匣子隐藏所有凭据', () async {
    final manager = SourceManager(storage: await _storage());
    addTearDown(manager.dispose);
    for (final alias in ['cloud115_cookie', '115_cookie', '115']) {
      expect(LanPushType.parse(alias), LanPushType.cloud115Cookie);
    }
    final result = await LanPushServer.applyPayloadToSourceManager(
      manager,
      const LanPushPayload(
        type: LanPushType.cloud115Cookie,
        value: 'Cookie: $_cookie',
      ),
    );
    expect(result.ok, isTrue);
    expect(manager.storage.cloud115Cookie == _cookie, isTrue);
    expect(manager.hasCloudDriveBound, isTrue);
    expect(result.message.contains('fixture'), isFalse);
    for (final sanitize in [
      HttpClient.redactCredentialsInText,
      CrashBlackBox.sanitize,
    ]) {
      for (final text in [
        '$_cookie; KID=fixtureK',
        '{"uid":"fixtureU","Seid":"fixtureS"}',
        'Cookie: ticket=fixtureT; CID=fixtureC',
        'UID%3DfixtureU&kid=fixtureK',
        'BDUSS=fixtureB; STOKEN=fixtureT; __pus=fixtureP; __puus=fixtureQ',
      ]) {
        expect(sanitize(text).contains('fixture'), isFalse);
      }
    }
  });
}
