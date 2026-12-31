import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/cloud/quark_drive.dart';
import 'package:cupo_x/core/cloud/uc_drive.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/player/stream_throttle_guard.dart';
import 'package:cupo_x/core/sources/catvod_js_engine.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/doh_resolver.dart';
import 'package:cupo_x/core/utils/http_client.dart' as cupo_http;
import 'package:dio/dio.dart';
import 'package:flutter/foundation.dart' show debugPrint;
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _MockAdapter implements HttpClientAdapter {
  _MockAdapter(this.handler);

  final Future<ResponseBody> Function(RequestOptions options) handler;

  @override
  Future<ResponseBody> fetch(
    RequestOptions options,
    Stream<Uint8List>? requestStream,
    Future<void>? cancelFuture,
  ) =>
      handler(options);

  @override
  void close({bool force = false}) {}
}

class _DirectLoopbackHttpOverrides extends HttpOverrides {}

class _StubCatVodDirectPanEngine extends CatVodJsEngine {
  _StubCatVodDirectPanEngine(this.result);

  final CatVodPlayResult result;

  @override
  Future<CatVodPlayResult> resolvePlay(
    SiteConfig site, {
    required String flag,
    required String id,
    List<String> flags = const [],
  }) async =>
      result;
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  for (final uc in [false, true]) {
    test('${uc ? 'UC' : 'Quark'} verification, video and batch subtitle endpoints', () async {
      final requests = <RequestOptions>[];
      final downloads = <String>[];
      final refreshed = <bool>[];
      final attempts = <bool>[];
      final dio = Dio()
        ..httpClientAdapter = _MockAdapter((request) async {
          requests.add(request);
          final uri = request.uri;
          ResponseBody data(Object value) =>
              ResponseBody.fromString(jsonEncode({'data': value}), 200);
          if (uri.path == '/account/info') {
            return uc ? ResponseBody.fromString('{}', 401) : data({'nickname': ''});
          }
          if (uri.path.endsWith('/member')) {
            return data({'total_capacity': 42, 'member_type': 'VIP'});
          }
          if (uri.path.endsWith('/save')) {
            final body = jsonDecode(request.data as String);
            attempts.add(body['stoken'] == 'renewed' && body['fid_token_list'].single == 'renewed');
            return attempts.length == 1
                ? ResponseBody.fromString('{"code":41020}', 403)
                : data({'task_id': 'task'});
          }
          if (uri.path.endsWith('/token')) return data({'stoken': 'renewed'});
          if (uri.path.endsWith('/detail')) {
            return data({
              'list': [
                {
                  'fid': 'video',
                  'file_name': 'movie.mp4',
                  'file_type': 1,
                  'share_fid_token': 'renewed',
                },
              ],
            });
          }
          if (uri.path.endsWith('/task')) {
            return data({
              'status': 2,
              'save_as': {
                'save_as_top_fids': ['video'],
              },
            });
          }
          if (uri.path.endsWith('/sort')) {
            return data({
              'list': uri.queryParameters['pdir_fid'] == '0'
                  ? [
                      {'fid': 'dir', 'file_name': 'CupO-X_Temp', 'dir': true},
                    ]
                  : [
                      if (!uc) {'fid': 'video', 'file_name': 'movie.mp4'},
                      {'fid': 'sub', 'file_name': 'movie.srt'},
                    ],
            });
          }
          if (uri.path.endsWith('/download')) {
            final fid = jsonDecode(request.data as String)['fids'].single as String;
            downloads.add(uri.toString());
            if (uc && uri.queryParameters['entry'] == 'ft') {
              return ResponseBody.fromString(
                '{"data":[]}',
                fid == 'video' ? 403 : 200,
                headers: {
                  'set-cookie': ['__puus=$fid; Path=/'],
                },
              );
            }
            if (uc) {
              refreshed.add(request.headers['Cookie'].toString().contains('__puus=$fid'));
              if (!uri.path.endsWith('/v2/download')) return data([]);
            }
            return data([
              {'fid': fid, 'download_url': 'https://example.org/$fid'},
            ]);
          }
          return data({'video_list': []});
        });
      final http = cupo_http.HttpClient(dio: dio);
      final quark = QuarkDriveEngine(httpClient: http, transcodeRetryDelay: Duration.zero);
      final browser = UcDriveEngine(httpClient: http, transcodeRetryDelay: Duration.zero);
      final engine = uc ? browser : quark;
      final account = await engine.verifyCookie('fixture');
      expect(account?.nickname, uc ? 'UC 网盘用户' : null);
      expect(requests.length, uc ? 2 : 1);
      expect(requests.first.uri.host, uc ? 'drive.uc.cn' : 'pan.quark.cn');
      await expectLater(
        engine.clearTempFolder(''),
        throwsA(uc ? isA<UcDriveException>() : isA<QuarkDriveException>()),
      );
      final resolve = uc ? browser.resolveDirectStream : quark.resolveDirectStreamWithSubtitles;
      final stream = await resolve(
        pwdId: 'share',
        passcode: '',
        fid: 'video',
        shareFidToken: 'fixture',
        fileName: 'movie.mp4',
        cookie: 'fixture',
        stoken: 'fixture',
        siblingSubtitles: const [
          CloudShareFile(fid: 'sub', fileName: 'movie.srt', shareFidToken: ''),
        ],
      );
      expect(stream.url, 'https://example.org/video');
      expect(stream.subtitles.single.url, 'https://example.org/sub');
      final endpoints = uc
          ? [
              'https://pc-api.uc.cn/1/clouddrive/file/download?pr=UCBrowser&fr=pc&uc_param_str=&entry=ft',
              'https://pc-api.uc.cn/1/clouddrive/file/download?pr=UCBrowser&fr=pc&uc_param_str=',
              'https://pc-api.uc.cn/1/clouddrive/file/v2/download?pr=UCBrowser&fr=pc&uc_param_str=',
            ]
          : ['https://drive-pc.quark.cn/1/clouddrive/file/download?pr=ucpro&fr=pc&uc_param_str='];
      expect(downloads, [...endpoints, ...endpoints]);
      expect(attempts, uc ? [false, true] : isEmpty);
      if (uc) {
        expect(refreshed, [true, true, true, true]);
        expect(stream.headers['Cookie']!.contains('__puus=video'), isTrue);
        expect(stream.subtitles.single.headers['Cookie']!.contains('__puus=sub'), isTrue);
      }
      for (final request in requests) {
        expect(request.headers.containsKey('Origin'), isFalse);
        expect(request.headers['Referer'], uc ? 'https://drive.uc.cn/' : 'https://pan.quark.cn/');
        expect(
          request.headers['User-Agent'],
          contains(uc ? 'uc-cloud-drive/' : 'quark-cloud-drive/'),
        );
        if (request.uri.path.startsWith('/1/clouddrive/')) {
          expect(request.uri.host, uc ? 'pc-api.uc.cn' : 'drive-pc.quark.cn');
          expect(request.uri.queryParameters['pr'], uc ? 'UCBrowser' : 'ucpro');
        }
      }
    });
  }

  group('v1.0.27 Quark/UC VIP expiry verification & cache key stability', () {
    final fixedNow = DateTime.utc(2026, 12, 16, 12, 0, 0);
    final pastSec =
        fixedNow.subtract(const Duration(days: 3)).millisecondsSinceEpoch ~/
            1000;
    final pastMs =
        fixedNow.subtract(const Duration(hours: 2)).millisecondsSinceEpoch;
    final futureSec =
        fixedNow.add(const Duration(days: 30)).millisecondsSinceEpoch ~/ 1000;
    final futureMs =
        fixedNow.add(const Duration(days: 30)).millisecondsSinceEpoch;

    test('expired VIP/SVIP/UNPAID/88VIP tri-state membership rules never veto active VIPs', () {
      // Confirmed non-VIP: NORMAL, expired timestamps (sec/ms), or explicit EXPIRED status.
      expect(
        QuarkDriveEngine.resolveVipMemberStatus(
          {'member_type': 'NORMAL'},
          now: fixedNow,
        ),
        isFalse,
      );
      expect(
        QuarkDriveEngine.resolveVipMemberStatus(
          {'member_type': 'VIP', 'vip_expired_at': pastSec},
          now: fixedNow,
        ),
        isFalse,
      );
      expect(
        QuarkDriveEngine.resolveVipMemberStatus(
          {'member_type': 'SUPER_VIP', 'member_expired_at': pastMs},
          now: fixedNow,
        ),
        isFalse,
      );
      expect(
        QuarkDriveEngine.resolveVipMemberStatus(
          {'member_type': 'SVIP', 'svip_exp_at': pastSec},
          now: fixedNow,
        ),
        isFalse,
      );
      expect(
        QuarkDriveEngine.resolveVipMemberStatus(
          {'member_type': 'EXP_SVIP', 'super_vip_exp_at': pastMs},
          now: fixedNow,
        ),
        isFalse,
      );
      expect(
        QuarkDriveEngine.resolveVipMemberStatus(
          {
            'member_type': 'SUPER_VIP',
            'member_status': {'NORMAL': 'EXPIRED', 'SUPER_VIP': 'EXPIRED'},
          },
          now: fixedNow,
        ),
        isFalse,
      );

      // Ambiguous payloads without expiry timestamp return `null` (never demote real VIP).
      expect(
        QuarkDriveEngine.resolveVipMemberStatus(
          {
            'member_type': 'SUPER_VIP',
            'member_status': {'NORMAL': 'UNPAID', 'SUPER_VIP': 'UNPAID'},
          },
          now: fixedNow,
        ),
        isNull,
      );
      expect(
        QuarkDriveEngine.resolveVipMemberStatus(
          {'member_type': 'EXP_SVIP'},
          now: fixedNow,
        ),
        isNull,
      );
      expect(
        QuarkDriveEngine.resolveVipMemberStatus(const {}, now: fixedNow),
        isNull,
      );

      // P0-1: 88VIP / EXP_SVIP with future `exp_at > now` MUST be true even
      // when `member_status` carries `UNPAID` / `FREE` / `TRIAL`.
      expect(
        QuarkDriveEngine.resolveVipMemberStatus(
          {
            'member_type': 'EXP_SVIP',
            'member_status': {'NORMAL': 'UNPAID', 'SUPER_VIP': 'UNPAID'},
            'super_vip_exp_at': futureMs,
          },
          now: fixedNow,
        ),
        isTrue,
      );
      expect(
        QuarkDriveEngine.resolveVipMemberStatus(
          {
            'member_type': '88VIP',
            'member_status': {'VIP': 'FREE'},
            'vip_expired_at': futureSec,
          },
          now: fixedNow,
        ),
        isTrue,
      );
      expect(
        QuarkDriveEngine.resolveVipMemberStatus(
          {
            'member_type': 'SUPER_VIP',
            'member_status': {'SUPER_VIP': 'TRIAL'},
            'member_exp_at': futureSec,
          },
          now: fixedNow,
        ),
        isTrue,
      );
      expect(
        QuarkDriveEngine.isVipMemberData(
          {
            'member_type': 'SUPER_VIP',
            'super_vip_exp_at': futureMs,
            'member_status': {'SUPER_VIP': 'PAID'},
          },
          now: fixedNow,
        ),
        isTrue,
      );
      expect(
        QuarkDriveEngine.isVipMemberData(
          {'member_type': 'VIP', 'vip_expired_at': futureSec},
          now: fixedNow,
        ),
        isTrue,
      );
    });

    test('UC parseVerifyResponse rejects expired VIPs and marks empty identity payloads unresolved', () {
      final parsed = UcDriveEngine.parseVerifyResponse(
        infoJson: {
          'success': true,
          'data': {'nickname': 'ExpiredUcUser'},
        },
        memberJson: {
          'status': 200,
          'code': 0,
          'data': {
            'member_type': 'SUPER_VIP',
            'member_expired_at': 1700000000000, // 2023 -> expired
            'total_capacity': 1024 * 1024,
            'use_capacity': 1024,
          },
        },
      );
      expect(parsed, isNotNull);
      expect(parsed!.isVip, isFalse);
      expect(parsed.vipResolved, isTrue);

      final emptyIdentity = UcDriveEngine.parseVerifyResponse(
        infoJson: {
          'success': true,
          'data': {'nickname': 'NoMemberTypeUc'},
        },
        memberJson: {
          'status': 200,
          'code': 0,
          'data': {'total_capacity': 1024 * 1024},
        },
      );
      expect(emptyIdentity, isNotNull);
      expect(emptyIdentity!.vipResolved, isFalse);
    });

    test('P0-2: anomalous HTTP 200 error body or empty data:{} never pollutes 30-min VIP cache', () async {
      final futureMs =
          DateTime.now().add(const Duration(days: 60)).millisecondsSinceEpoch;
      var memberCalls = 0;
      final dio = Dio()
        ..httpClientAdapter = _MockAdapter((options) async {
          final u = options.uri.toString();
          if (u.contains('pan.quark.cn/account/info')) {
            return ResponseBody.fromString(
              jsonEncode({
                'success': true,
                'data': {'nickname': 'RealVipUser'},
              }),
              200,
            );
          }
          if (u.contains('/1/clouddrive/member')) {
            memberCalls++;
            if (memberCalls == 1) {
              // HTTP 200 with error status/code and empty data
              return ResponseBody.fromString(
                jsonEncode({'status': 401, 'code': 41001, 'data': {}}),
                200,
              );
            }
            if (memberCalls == 2) {
              // HTTP 200 OK but empty data: {}
              return ResponseBody.fromString(
                jsonEncode({'status': 200, 'code': 0, 'data': {}}),
                200,
              );
            }
            // Third call succeeds with real active VIP
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'code': 0,
                'data': {
                  'member_type': 'SUPER_VIP',
                  'super_vip_exp_at': futureMs,
                  'member_status': {'SUPER_VIP': 'PAID'},
                },
              }),
              200,
            );
          }
          return ResponseBody.fromString('{"status":200,"code":0}', 200);
        });

      final engine = QuarkDriveEngine(
        httpClient: cupo_http.HttpClient(dio: dio),
        transcodeRetryDelay: Duration.zero,
      );
      const cookie = '__pus=real_vip_cookie_01; __puus=tok1';

      final first = await engine.verifyCookie(cookie);
      expect(first, isNotNull);
      expect(first!.vipResolved, isFalse);

      final second = await engine.verifyCookie(cookie);
      expect(second, isNotNull);
      expect(second!.vipResolved, isFalse);

      // Must NOT have cached false from calls 1 & 2 -> call 3 resolves real VIP!
      final third = await engine.verifyCookie(cookie);
      expect(third, isNotNull);
      expect(third!.vipResolved, isTrue);
      expect(third.isVip, isTrue);
      expect(memberCalls, 3);
    });

    test('P1-2: vipCacheKeyFor filters empty identity values and prevents __puus-only cross-account collisions', () {
      // Stable non-empty `__pus` ignores rotating `__puus`.
      final k1 = QuarkDriveEngine.vipCacheKeyFor(
        '__pus=stable_user_abc; __puus=token_v1; other=1',
      );
      final k2 = QuarkDriveEngine.vipCacheKeyFor(
        '__pus=stable_user_abc; __puus=token_v2; other=1',
      );
      expect(k1, k2);

      // Empty `b-user-id` falls through to non-empty `ctoken`.
      final c1 = QuarkDriveEngine.vipCacheKeyFor(
        'b-user-id= ; ctoken=ct_999; __puus=rot1',
      );
      final c2 = QuarkDriveEngine.vipCacheKeyFor(
        'b-user-id=; ctoken=ct_999; __puus=rot2',
      );
      expect(c1, 'ctoken=ct_999');
      expect(c1, c2);

      // Empty `__pus=` with only `__puus` differing MUST NOT collide across accounts!
      final emptyPusA = QuarkDriveEngine.vipCacheKeyFor(
        '__pus=; __puus=account_A; lang=zh',
      );
      final emptyPusB = QuarkDriveEngine.vipCacheKeyFor(
        '__pus=; __puus=account_B; lang=zh',
      );
      expect(emptyPusA, isNot(emptyPusB));

      // Pure `__puus`-only UC/Quark cookies MUST NOT collide across accounts!
      final puusOnlyA = QuarkDriveEngine.vipCacheKeyFor('__puus=uc_acc_1; path=/');
      final puusOnlyB = QuarkDriveEngine.vipCacheKeyFor('__puus=uc_acc_2; path=/');
      expect(puusOnlyA, isNot(puusOnlyB));
    });
  });

  group('v1.0.27 Quark dual-channel ordering, 21002 retry & play/project fallback', () {
    Dio buildMockQuarkDio({
      required Map<String, dynamic>? memberData,
      required List<Map<String, dynamic>> playResponses,
      Map<String, dynamic>? projectResponse,
      int memberStatus = 200,
    }) {
      var playCallIdx = 0;
      return Dio()
        ..httpClientAdapter = _MockAdapter((options) async {
          final u = options.uri.toString();
          if (u.contains('pan.quark.cn/account/info')) {
            return ResponseBody.fromString(
              jsonEncode({
                'success': true,
                'data': {'nickname': 'TestQuark'},
              }),
              200,
            );
          }
          if (u.contains('/1/clouddrive/member')) {
            if (memberStatus != 200 || memberData == null) {
              return ResponseBody.fromString('{"status":500}', memberStatus);
            }
            return ResponseBody.fromString(
              jsonEncode({'status': 200, 'code': 0, 'data': memberData}),
              200,
            );
          }
          if (u.contains('/1/clouddrive/file/sort')) {
            if (u.contains('pdir_fid=0')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': {
                    'list': [
                      {
                        'fid': 'dir_temp',
                        'file_name': QuarkDriveEngine.tempFolderName,
                        'dir': true,
                      },
                    ],
                  },
                }),
                200,
              );
            }
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'code': 0,
                'data': {
                  'list': [
                    {
                      'fid': 'saved_fid_01',
                      'pdir_fid': 'dir_temp',
                      'file_name': 'Movie.4K.mkv',
                      'dir': false,
                    },
                  ],
                },
              }),
              200,
            );
          }
          if (u.contains('/1/clouddrive/file/download')) {
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'code': 0,
                'data': [
                  {
                    'download_url':
                        'https://dl-pc-zb.pds.quark.cn/file/original_4k.mkv',
                  },
                ],
              }),
              200,
            );
          }
          if (u.contains('/1/clouddrive/file/v2/play/project')) {
            return ResponseBody.fromString(
              jsonEncode(projectResponse ?? {'status': 200, 'code': 0, 'data': {'video_list': []}}),
              200,
            );
          }
          if (u.contains('/1/clouddrive/file/v2/play')) {
            final idx = playCallIdx < playResponses.length
                ? playCallIdx
                : playResponses.length - 1;
            playCallIdx++;
            return ResponseBody.fromString(
              jsonEncode(playResponses[idx]),
              200,
            );
          }
          return ResponseBody.fromString('{"status":200,"code":0}', 200);
        });
    }

    test(
      'non-VIP restores original lossless stream at index 0 (PG 32/16x64KB) with transcoded variants behind for auto-fallback',
      () async {
        final dio = buildMockQuarkDio(
          memberData: {'member_type': 'NORMAL', 'total_capacity': 1024},
          playResponses: [
            {
              'status': 200,
              'code': 0,
              'data': {
                'video_list': [
                  {
                    'resolution': 'high',
                    'video_info': {
                      'url': 'https://cdn.quark.cn/v2/high/index.m3u8',
                    },
                  },
                  {
                    'resolution': 'normal',
                    'video_info': {
                      'url': 'https://cdn.quark.cn/v2/normal/index.m3u8',
                    },
                  },
                ],
              },
            },
          ],
        );
        final engine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: dio),
          transcodeRetryDelay: Duration.zero,
        );
        final stream = await engine.resolveDirectStream(
          pwdId: 'pwd01',
          passcode: '',
          fid: 'f01',
          shareFidToken: 'tok01',
          fileName: 'Movie.4K.mkv',
          cookie: '__pus=free_user_1',
          stoken: 'st01',
        );

        expect(stream.isVip, isFalse);
        expect(
          stream.url,
          'https://dl-pc-zb.pds.quark.cn/file/original_4k.mkv',
        );
        expect(stream.qualityLabel, contains('原画'));
        expect(stream.useLocalProxy, isTrue);
        expect(stream.variants.first.isOriginalDownload, isTrue);
        expect(stream.variants.first.isTranscoded, isFalse);
        expect(stream.variants.first.isVip, isFalse);
        expect(stream.variants[1].isTranscoded, isTrue);
        expect(
          stream.variants[1].url,
          'https://cdn.quark.cn/v2/high/index.m3u8',
        );
        expect(stream.variants[2].isTranscoded, isTrue);

        // Verify 6s cumulative throttling auto-fallback selects the highest
        // transcoded variant right behind index 0!
        final guard = AccountThrottleAutoSwitchGuard();
        var triggered = false;
        for (var i = 1; i <= 12; i++) {
          triggered = guard.recordSample(
            isBuffering: true,
            speedBps: 300 * 1024,
            activeWorkers: 16,
            timestampMs: i * 500,
          );
        }
        expect(triggered, isTrue);
        final fallbackIdx =
            AccountThrottleAutoSwitchGuard.findTranscodedFallbackIndex(
          stream.variants,
          currentIndex: 0,
        );
        expect(fallbackIdx, 1);
        expect(
          stream.variants[fallbackIdx!].url,
          'https://cdn.quark.cn/v2/high/index.m3u8',
        );
      },
    );

    test(
      'true VIP and unconfirmed (null) accounts keep lossless 4K original at index 0',
      () async {
        final futureMs = DateTime.now()
            .add(const Duration(days: 90))
            .millisecondsSinceEpoch;
        final vipDio = buildMockQuarkDio(
          memberData: {
            'member_type': 'SUPER_VIP',
            'super_vip_exp_at': futureMs,
            'member_status': {'SUPER_VIP': 'PAID'},
          },
          playResponses: [
            {
              'status': 200,
              'code': 0,
              'data': {
                'video_list': [
                  {
                    'resolution': '4k',
                    'video_info': {
                      'url': 'https://cdn.quark.cn/v2/4k/index.m3u8',
                    },
                  },
                ],
              },
            },
          ],
        );
        final vipEngine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: vipDio),
          transcodeRetryDelay: Duration.zero,
        );
        final vipStream = await vipEngine.resolveDirectStream(
          pwdId: 'pwd02',
          passcode: '',
          fid: 'f02',
          shareFidToken: 'tok02',
          fileName: 'Movie.4K.mkv',
          cookie: '__pus=vip_user_1',
          stoken: 'st02',
        );
        expect(vipStream.isVip, isTrue);
        expect(
          vipStream.url,
          'https://dl-pc-zb.pds.quark.cn/file/original_4k.mkv',
        );
        expect(vipStream.variants.first.isOriginalDownload, isTrue);
        expect(vipStream.variants[1].isTranscoded, isTrue);

        // Unconfirmed VIP (`member` API transient 500 -> isVip == null) must NOT demote VIP!
        final unknownDio = buildMockQuarkDio(
          memberData: null,
          memberStatus: 500,
          playResponses: [
            {
              'status': 200,
              'code': 0,
              'data': {
                'video_list': [
                  {
                    'resolution': 'super',
                    'video_info': {
                      'url': 'https://cdn.quark.cn/v2/super/index.m3u8',
                    },
                  },
                ],
              },
            },
          ],
        );
        final unknownEngine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: unknownDio),
          transcodeRetryDelay: Duration.zero,
        );
        final unknownStream = await unknownEngine.resolveDirectStream(
          pwdId: 'pwd03',
          passcode: '',
          fid: 'f03',
          shareFidToken: 'tok03',
          fileName: 'Movie.4K.mkv',
          cookie: '__pus=unknown_user_1',
          stoken: 'st03',
        );
        expect(unknownStream.isVip, isNull);
        expect(
          unknownStream.url,
          'https://dl-pc-zb.pds.quark.cn/file/original_4k.mkv',
        );
        expect(unknownStream.variants.first.isOriginalDownload, isTrue);
      },
    );

    test(
      'retries v2/play on code 21002 transcoding init and falls back to file/v2/play/project',
      () async {
        // Case A: 21002 on attempt 1 -> succeeds on attempt 2.
        final retryDio = buildMockQuarkDio(
          memberData: {'member_type': 'NORMAL'},
          playResponses: [
            {'status': 200, 'code': 21002, 'message': 'video is transcoding'},
            {
              'status': 200,
              'code': 0,
              'data': {
                'video_list': [
                  {
                    'resolution': 'super',
                    'video_info': {
                      'url': 'https://cdn.quark.cn/v2/super_after_retry.m3u8',
                    },
                  },
                ],
              },
            },
          ],
        );
        final retryEngine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: retryDio),
          transcodeRetryDelay: Duration.zero,
        );
        final retryStream = await retryEngine.resolveDirectStream(
          pwdId: 'pwd04',
          passcode: '',
          fid: 'f04',
          shareFidToken: 'tok04',
          fileName: 'Movie.4K.mkv',
          cookie: '__pus=free_retry_1',
          stoken: 'st04',
        );
        expect(
          retryStream.url,
          'https://dl-pc-zb.pds.quark.cn/file/original_4k.mkv',
        );
        expect(retryStream.variants.first.isOriginalDownload, isTrue);
        expect(retryStream.variants[1].isTranscoded, isTrue);
        expect(
          retryStream.variants[1].url,
          'https://cdn.quark.cn/v2/super_after_retry.m3u8',
        );

        // Case B: v2/play returns empty -> falls back to file/v2/play/project.
        final projectDio = buildMockQuarkDio(
          memberData: {'member_type': 'NORMAL'},
          playResponses: [
            {'status': 200, 'code': 0, 'data': {'video_list': []}},
          ],
          projectResponse: {
            'status': 200,
            'code': 0,
            'data': {
              'video_list': [
                {
                  'resolution': 'high',
                  'video_info': {
                    'url': 'https://cdn.quark.cn/v2/project_high.m3u8',
                  },
                },
              ],
            },
          },
        );
        final projectEngine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: projectDio),
          transcodeRetryDelay: Duration.zero,
        );
        final projectStream = await projectEngine.resolveDirectStream(
          pwdId: 'pwd05',
          passcode: '',
          fid: 'f05',
          shareFidToken: 'tok05',
          fileName: 'Movie.4K.mkv',
          cookie: '__pus=free_project_1',
          stoken: 'st05',
        );
        expect(
          projectStream.url,
          'https://dl-pc-zb.pds.quark.cn/file/original_4k.mkv',
        );
        expect(projectStream.variants.first.isOriginalDownload, isTrue);
        expect(projectStream.variants[1].isTranscoded, isTrue);
        expect(
          projectStream.variants[1].url,
          'https://cdn.quark.cn/v2/project_high.m3u8',
        );
      },
    );
  });

  group('v1.0.28 PG R0.java Quark/UC non-VIP 32/24/16 x 64KB engine & hedge suppression', () {
    test(
      'selects PG 64KB micro-chunks & 32/24 off-peak vs 16 evening-peak workers while keeping VIP untouched',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final offPeakTime = DateTime(2026, 12, 16, 14, 30);
          final peakTime = DateTime(2026, 12, 16, 21, 15);

          // 1. Desktop off-peak: 32 workers x 64 KB, 320-chunk (20 MB) window.
          final desktopOffPeak = LocalStreamProxy(
            clock: () => offPeakTime,
            isDesktopOverride: true,
          );
          addTearDown(desktopOffPeak.dispose);
          final dOffUri = await desktopOffPeak.registerStream(
            upstreamUrl: 'https://dl-pc-zb.pds.quark.cn/file/nonvip_4k.mkv',
            headers: const {'Cookie': '__puus=free_tok'},
            isVip: false,
          );
          final dOffStats =
              desktopOffPeak.getStats(LocalStreamProxy.tokenFromUrl(dOffUri.toString()));
          expect(dOffStats.isNonVipBoost, isTrue);
          expect(dOffStats.maxConcurrency, 32);
          expect(dOffStats.chunkSize, 65536);
          expect(dOffStats.maxBufferedChunks, 320);

          // 2. Desktop evening peak (19:00-23:59): 16 workers x 64 KB.
          final desktopPeak = LocalStreamProxy(
            clock: () => peakTime,
            isDesktopOverride: true,
          );
          addTearDown(desktopPeak.dispose);
          final dPeakUri = await desktopPeak.registerStream(
            upstreamUrl: 'https://dl-pc-zb.pds.quark.cn/file/nonvip_peak.mkv',
            headers: const {'Cookie': '__puus=free_tok'},
            isVip: false,
          );
          final dPeakStats =
              desktopPeak.getStats(LocalStreamProxy.tokenFromUrl(dPeakUri.toString()));
          expect(dPeakStats.isNonVipBoost, isTrue);
          expect(dPeakStats.maxConcurrency, 16);
          expect(dPeakStats.chunkSize, 65536);

          // 3. Mobile off-peak: 24 workers x 64 KB, 160-chunk (10 MB) window.
          final mobileOffPeak = LocalStreamProxy(
            clock: () => offPeakTime,
            isDesktopOverride: false,
          );
          addTearDown(mobileOffPeak.dispose);
          final mOffUri = await mobileOffPeak.registerStream(
            upstreamUrl: 'https://dl-pc.uc.cn/file/nonvip_mobile.mkv',
            headers: const {'Cookie': '__puus=free_uc'},
            isVip: false,
          );
          final mOffStats =
              mobileOffPeak.getStats(LocalStreamProxy.tokenFromUrl(mOffUri.toString()));
          expect(mOffStats.isNonVipBoost, isTrue);
          expect(mOffStats.maxConcurrency, 24);
          expect(mOffStats.chunkSize, 65536);
          expect(mOffStats.maxBufferedChunks, 160);

          // 4. Mobile evening peak (19:00-23:59): 16 workers x 64 KB.
          final mobilePeak = LocalStreamProxy(
            clock: () => peakTime,
            isDesktopOverride: false,
          );
          addTearDown(mobilePeak.dispose);
          final mPeakUri = await mobilePeak.registerStream(
            upstreamUrl: 'https://dl-pc.uc.cn/file/nonvip_mobile_peak.mkv',
            headers: const {'Cookie': '__puus=free_uc'},
            isVip: false,
          );
          final mPeakStats =
              mobilePeak.getStats(LocalStreamProxy.tokenFromUrl(mPeakUri.toString()));
          expect(mPeakStats.isNonVipBoost, isTrue);
          expect(mPeakStats.maxConcurrency, 16);
          expect(mPeakStats.chunkSize, 65536);

          // 5. True VIP (isVip == true) & unconfirmed (isVip == null):
          //    100% untouched large 4 MB desktop / 8-worker fast path!
          final vipUri = await desktopOffPeak.registerStream(
            upstreamUrl: 'https://dl-pc-zb.pds.quark.cn/file/vip_4k.mkv',
            headers: const {'Cookie': '__puus=vip_tok'},
            isVip: true,
          );
          final vipStats =
              desktopOffPeak.getStats(LocalStreamProxy.tokenFromUrl(vipUri.toString()));
          expect(vipStats.isNonVipBoost, isFalse);
          expect(vipStats.maxConcurrency, LocalStreamProxy.defaultMaxConcurrency);
          expect(vipStats.chunkSize, LocalStreamProxy.desktopDefaultChunkSize);

          final unknownUri = await desktopOffPeak.registerStream(
            upstreamUrl: 'https://dl-pc-zb.pds.quark.cn/file/unknown_4k.mkv',
            headers: const {'Cookie': '__puus=unk_tok'},
            isVip: null,
          );
          final unknownStats = desktopOffPeak
              .getStats(LocalStreamProxy.tokenFromUrl(unknownUri.toString()));
          expect(unknownStats.isNonVipBoost, isFalse);
          expect(
            unknownStats.maxConcurrency,
            LocalStreamProxy.defaultMaxConcurrency,
          );
          expect(
            unknownStats.chunkSize,
            LocalStreamProxy.desktopDefaultChunkSize,
          );
        }, _DirectLoopbackHttpOverrides());
      },
    );

    test(
      'real local 32-way x 64KB simulation under strict 120 KB/s per-connection throttling hits >= 3.0 MB/s with 0 timeouts & 0 Origin header',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          // 6 MB payload = 96 exact 64 KB chunks; each TCP connection is strictly
          // capped at ~120 KB/s (8 KB every 66 ms). 32 concurrent workers must
          // aggregate >= 3.0 MB/s with zero timeouts and 100% byte fidelity.
          const totalSize = 6 * 1024 * 1024;
          final payload = Uint8List(totalSize);
          for (var i = 0; i < totalSize; i += 211) {
            payload[i] = (i * 29 + 11) & 0xFF;
          }

          var activeConns = 0;
          var peakActiveConns = 0;
          var upstreamAborted = 0;
          var dataChunkCount = 0;
          var maxObservedChunkLen = 0;
          var sawOriginHeader = false;

          final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => upstream.close(force: true));

          upstream.listen((req) async {
            if (req.headers.value('origin') != null) {
              sawOriginHeader = true;
            }
            final res = req.response;
            res.bufferOutput = false;
            res.persistentConnection = true;
            final rangeHeader = req.headers.value(HttpHeaders.rangeHeader) ?? '';
            final match = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
            final start = match != null ? int.parse(match.group(1)!) : 0;
            final end = (match != null && (match.group(2) ?? '').isNotEmpty)
                ? int.parse(match.group(2)!).clamp(start, totalSize - 1)
                : totalSize - 1;
            final sliceLen = end - start + 1;

            res.statusCode = HttpStatus.partialContent;
            res.headers.set(HttpHeaders.contentTypeHeader, 'video/x-matroska');
            res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            res.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$totalSize',
            );
            res.headers.set(HttpHeaders.contentLengthHeader, '$sliceLen');

            // Initial small probe (4 KB) responds immediately.
            if (sliceLen <= 4096) {
              res.add(Uint8List.sublistView(payload, start, end + 1));
              await res.close();
              return;
            }

            dataChunkCount++;
            if (sliceLen > maxObservedChunkLen) maxObservedChunkLen = sliceLen;
            activeConns++;
            if (activeConns > peakActiveConns) peakActiveConns = activeConns;

            // Strict ~120 KB/s per-connection throttle: 8 KB per 66 ms.
            const step = 8 * 1024;
            var pos = start;
            try {
              while (pos <= end) {
                final nextEnd = (pos + step - 1) > end ? end : (pos + step - 1);
                await Future<void>.delayed(const Duration(milliseconds: 66));
                res.add(Uint8List.sublistView(payload, pos, nextEnd + 1));
                pos = nextEnd + 1;
              }
              await res.close();
            } catch (_) {
              upstreamAborted++;
            } finally {
              activeConns--;
            }
          });

          final proxy = LocalStreamProxy(
            clock: () => DateTime(2026, 12, 16, 14, 0), // off-peak -> 32 workers
            isDesktopOverride: true,
            probeReadBytes: 4096,
          );
          addTearDown(proxy.dispose);

          final proxyUri = await proxy.registerStream(
            upstreamUrl: 'http://127.0.0.1:${upstream.port}/quark_nonvip_64k.mkv',
            headers: const {
              'Cookie': '__puus=pg_64k_tok',
              'Referer': 'https://pan.quark.cn/',
              'Origin': 'https://pan.quark.cn', // must be stripped
              'User-Agent': 'quark-cloud-drive/2.5.20',
            },
            isVip: false,
          );
          final token = LocalStreamProxy.tokenFromUrl(proxyUri.toString());

          final client = HttpClient()..autoUncompress = false;
          addTearDown(() => client.close(force: true));

          final sw = Stopwatch()..start();
          final req = await client.getUrl(proxyUri);
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
          final res = await req.close();
          expect(res.statusCode, HttpStatus.partialContent);

          final builder = BytesBuilder(copy: false);
          await for (final c in res) {
            builder.add(c);
          }
          sw.stop();

          final downloaded = builder.takeBytes();
          expect(downloaded.length, totalSize);
          expect(downloaded, orderedEquals(payload));

          final mbPerSec =
              (totalSize / (1024 * 1024)) / (sw.elapsedMilliseconds / 1000.0);
          debugPrint(
            '[v1.0.28 PG 32x64KB Bench] ${mbPerSec.toStringAsFixed(2)} MB/s '
            '(${sw.elapsedMilliseconds} ms, peakConns=$peakActiveConns, chunks=$dataChunkCount)',
          );
          final stats = proxy.getStats(token);
          expect(stats.isNonVipBoost, isTrue);
          expect(stats.maxConcurrency, 32);
          expect(stats.chunkSize, 65536);
          expect(maxObservedChunkLen, 65536);
          expect(dataChunkCount, 96); // 6 MB / 64 KB = 96 chunks, 0 retries!
          expect(peakActiveConns, greaterThanOrEqualTo(24));
          expect(upstreamAborted, 0);
          expect(sawOriginHeader, isFalse);
          expect(
            mbPerSec,
            greaterThanOrEqualTo(3.0),
            reason:
                'Measured PG 32-way x 64KB aggregate throughput: ${mbPerSec.toStringAsFixed(2)} MB/s '
                '(${sw.elapsedMilliseconds} ms, peakConns=$peakActiveConns)',
          );
        }, _DirectLoopbackHttpOverrides());
      },
    );

    test(
      'suppresses HoL duplicate hedging under UID global-bucket throttling (< 750 KB/s) while keeping 100% fidelity',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          // 1.5 MB payload served through a shared account-level ~320 KB/s
          // token bucket across 6 concurrent connections (~53 KB/s per worker).
          // With hedgeDelay=250ms & hedgeMinBytesPerSecond=120 KB/s, naive
          // per-worker hedging would fire on every head chunk; global-bucket
          // suppression must keep hedgeCount == 0!
          const totalSize = 1536 * 1024;
          final payload = Uint8List(totalSize);
          for (var i = 0; i < totalSize; i += 193) {
            payload[i] = (i * 13 + 7) & 0xFF;
          }

          var globalBucketLock = Future<void>.value();
          Future<void> paceGlobalBucket(int bytes) {
            // ~320 KB/s global cap -> 4 KB takes ~12 ms across ALL workers,
            // so every worker receives its first bytes in < 80 ms while
            // per-worker speed stays ~53 KB/s (< 120 KB/s hedge threshold).
            final delayMs = (bytes * 1000 / (320 * 1024)).round();
            final next = globalBucketLock.then(
              (_) => Future<void>.delayed(Duration(milliseconds: delayMs)),
            );
            globalBucketLock = next;
            return next;
          }

          final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => upstream.close(force: true));

          upstream.listen((req) async {
            final res = req.response;
            res.bufferOutput = false;
            final rangeHeader = req.headers.value(HttpHeaders.rangeHeader) ?? '';
            final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
            final start = m != null ? int.parse(m.group(1)!) : 0;
            final end = (m != null && (m.group(2) ?? '').isNotEmpty)
                ? int.parse(m.group(2)!).clamp(start, totalSize - 1)
                : totalSize - 1;
            final len = end - start + 1;

            res.statusCode = HttpStatus.partialContent;
            res.headers.set(HttpHeaders.contentTypeHeader, 'video/x-matroska');
            res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            res.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$totalSize',
            );
            res.headers.set(HttpHeaders.contentLengthHeader, '$len');

            if (len <= 4096) {
              res.add(Uint8List.sublistView(payload, start, end + 1));
              await res.close();
              return;
            }

            const step = 4 * 1024;
            var pos = start;
            try {
              while (pos <= end) {
                final nextEnd = (pos + step - 1) > end ? end : (pos + step - 1);
                final pieceLen = nextEnd - pos + 1;
                await paceGlobalBucket(pieceLen);
                res.add(Uint8List.sublistView(payload, pos, nextEnd + 1));
                pos = nextEnd + 1;
              }
              await res.close();
            } catch (_) {}
          });

          final proxy = LocalStreamProxy(
            nonVipConcurrency: 6,
            firstChunkSize: 256 * 1024,
            chunkSize: 256 * 1024,
            hedgeDelay: const Duration(milliseconds: 300),
            hedgeMinBytesPerSecond: 120 * 1024.0,
            probeReadBytes: 4096,
          );
          addTearDown(proxy.dispose);

          final proxyUri = await proxy.registerStream(
            upstreamUrl: 'http://127.0.0.1:${upstream.port}/uid_bucket.mkv',
            headers: const {'Cookie': '__puus=uid_throttled'},
            isVip: false,
          );
          final token = LocalStreamProxy.tokenFromUrl(proxyUri.toString());

          final client = HttpClient()..autoUncompress = false;
          addTearDown(() => client.close(force: true));

          final req = await client.getUrl(proxyUri);
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
          final res = await req.close();
          expect(res.statusCode, HttpStatus.partialContent);

          final builder = BytesBuilder(copy: false);
          await for (final c in res) {
            builder.add(c);
          }
          expect(builder.takeBytes(), orderedEquals(payload));

          final stats = proxy.getStats(token);
          expect(
            stats.hedgeCount,
            0,
            reason: 'Global UID bucket throttle must suppress duplicate HoL hedging',
          );
        }, _DirectLoopbackHttpOverrides());
      },
    );
  });

  group('v1.0.27 AccountThrottleAutoSwitchGuard sliding window & CatVod proxy takeover', () {
    test(
      'triggers after >= 6s cumulative throttling inside 12s window including speed == 0 stalls and intermittent 1s play blips',
      () {
        final guard = AccountThrottleAutoSwitchGuard();
        var t = 0;
        bool step({
          required bool isBuffering,
          required double speedBps,
          int activeWorkers = 6,
        }) {
          t += 500;
          return guard.recordSample(
            isBuffering: isBuffering,
            speedBps: speedBps,
            activeWorkers: activeWorkers,
            timestampMs: t,
          );
        }

        // 3s buffering at 400 KB/s (6 ticks = 3000ms)
        for (var i = 0; i < 6; i++) {
          expect(step(isBuffering: true, speedBps: 400 * 1024), isFalse);
        }
        // Brief 1s playback blip at 700 KB/s (2 ticks not throttled -> must NOT reset!)
        expect(step(isBuffering: false, speedBps: 700 * 1024), isFalse);
        expect(step(isBuffering: false, speedBps: 700 * 1024), isFalse);
        // 3s total stall at speed == 0 KB/s while buffering (6 ticks = +3000ms -> 6000ms total -> TRIGGER!)
        for (var i = 0; i < 5; i++) {
          expect(step(isBuffering: true, speedBps: 0), isFalse);
        }
        expect(step(isBuffering: true, speedBps: 0), isTrue);

        // Sustained healthy playback (>= 1.2 MB/s for 3 ticks) clears window.
        guard.reset();
        expect(step(isBuffering: true, speedBps: 300 * 1024), isFalse);
        expect(guard.accumulatedThrottledMs, 500);
        for (var i = 0; i < 3; i++) {
          expect(step(isBuffering: false, speedBps: 2.0 * 1024 * 1024), isFalse);
        }
        expect(guard.accumulatedThrottledMs, 0);

        // P1-1: Pause, slider scrub, error, or resolving must gate off sampling.
        expect(
          AccountThrottleAutoSwitchGuard.shouldSamplePlayback(
            isPlaying: false,
            isDraggingSlider: false,
            hasError: false,
            isResolving: false,
          ),
          isFalse,
        );
        expect(
          AccountThrottleAutoSwitchGuard.shouldSamplePlayback(
            isPlaying: true,
            isDraggingSlider: true,
            hasError: false,
            isResolving: false,
          ),
          isFalse,
        );
        expect(
          AccountThrottleAutoSwitchGuard.shouldSamplePlayback(
            isPlaying: true,
            isDraggingSlider: false,
            hasError: true,
            isResolving: false,
          ),
          isFalse,
        );
        expect(
          AccountThrottleAutoSwitchGuard.shouldSamplePlayback(
            isPlaying: true,
            isDraggingSlider: false,
            hasError: false,
            isResolving: false,
          ),
          isTrue,
        );

        // P1-1: Low-bitrate original video with ample forward buffer (e.g. 30s
        // cached -> proxy backpressure slows speed to 300 KB/s) MUST NOT trigger!
        guard.reset();
        for (var i = 0; i < 20; i++) {
          t += 500;
          final trig = guard.recordSample(
            isBuffering: false,
            speedBps: 300 * 1024,
            activeWorkers: 2,
            bufferedAhead: const Duration(seconds: 30),
            timestampMs: t,
          );
          expect(trig, isFalse);
        }
        expect(guard.accumulatedThrottledMs, 0);

        // When forward buffer drops below 4s headroom while active speed stays
        // < 650 KB/s, it still accumulates and triggers at >= 6s.
        guard.reset();
        for (var i = 0; i < 11; i++) {
          t += 500;
          expect(
            guard.recordSample(
              isBuffering: false,
              speedBps: 350 * 1024,
              activeWorkers: 6,
              bufferedAhead: const Duration(seconds: 2),
              timestampMs: t,
            ),
            isFalse,
          );
        }
        t += 500;
        expect(
          guard.recordSample(
            isBuffering: false,
            speedBps: 350 * 1024,
            activeWorkers: 6,
            bufferedAhead: const Duration(seconds: 2),
            timestampMs: t,
          ),
          isTrue,
        );
      },
    );

    test(
      'findTranscodedFallbackIndex covers all resolutions, protects 原画 labels & strictly matches HTTP 429/403',
      () {
        final variants = <StreamVariant>[
          const StreamVariant(
            label: '4K 原画',
            url: 'https://dl-pc-zb.pds.quark.cn/orig.mkv',
            useLocalProxy: true,
            isOriginalDownload: true,
          ),
          const StreamVariant(
            label: '高清',
            url: 'https://cdn.quark.cn/v2/fmp4_high.mp4',
            useLocalProxy: true,
            isTranscoded: true,
          ),
          const StreamVariant(
            label: '标清',
            url: 'https://cdn.quark.cn/v2/fmp4_normal.mp4',
            useLocalProxy: true,
            isTranscoded: true,
          ),
        ];

        expect(
          AccountThrottleAutoSwitchGuard.findTranscodedFallbackIndex(
            variants,
            currentIndex: 0,
          ),
          1,
        );

        // P2: Untagged variants whose label contains `原画` must never be
        // misclassified as transcoded streams.
        expect(
          AccountThrottleAutoSwitchGuard.isTranscodedVariant(
            const StreamVariant(
              label: '1080P 原画',
              url: 'https://dl-pc-zb.pds.quark.cn/orig_1080.mkv',
            ),
          ),
          isFalse,
        );
        expect(
          AccountThrottleAutoSwitchGuard.isTranscodedVariant(
            const StreamVariant(
              label: '4K 原画 流畅',
              url: 'https://dl-pc-zb.pds.quark.cn/orig_4k.m3u8',
            ),
          ),
          isFalse,
        );

        // P2: Strict HTTP/status 429/403 matching (no false matches on ports/timestamps).
        expect(
          AccountThrottleAutoSwitchGuard.isRateLimitError(
            'tcp: HTTP error 429 Too Many Requests',
          ),
          isTrue,
        );
        expect(
          AccountThrottleAutoSwitchGuard.isRateLimitError('HTTP error 403 Forbidden'),
          isTrue,
        );
        expect(
          AccountThrottleAutoSwitchGuard.isRateLimitError('upstream status=429'),
          isTrue,
        );
        expect(
          AccountThrottleAutoSwitchGuard.isRateLimitError('403 Forbidden'),
          isTrue,
        );
        expect(
          AccountThrottleAutoSwitchGuard.isRateLimitError(
            'Failed to recognize file format',
          ),
          isFalse,
        );
        expect(
          AccountThrottleAutoSwitchGuard.isRateLimitError(
            'Socket timeout at 14:03:429 on 127.0.0.1:4030',
          ),
          isFalse,
        );
        expect(
          AccountThrottleAutoSwitchGuard.isRateLimitError(
            'Audio packet pts=429 dropped after 403 ms',
          ),
          isFalse,
        );
      },
    );

    test(
      'CatVod spider returning direct Quark/UC/Baidu cloud CDN URLs automatically enables useLocalProxy = true',
      () async {
        expect(
          SourceManager.isCloudDriveDirectStreamUrl(
            'https://dl-pc-zb.pds.quark.cn/file/movie.mkv',
          ),
          isTrue,
        );
        expect(
          SourceManager.isCloudDriveDirectStreamUrl(
            'https://drive.uc.cn/1/clouddrive/file/abc.mp4',
          ),
          isTrue,
        );
        expect(
          SourceManager.isCloudDriveDirectStreamUrl(
            'https://d.pcs.baidu.com/file/xyz.mkv',
          ),
          isTrue,
        );
        expect(
          SourceManager.isCloudDriveDirectStreamUrl(
            'https://video.example.com/hls/index.m3u8',
          ),
          isFalse,
        );

        SharedPreferences.setMockInitialValues({});
        final tempDir = Directory.systemTemp.createTempSync('cupox_catvod_pan_');
        addTearDown(() => tempDir.deleteSync(recursive: true));
        final storage = StorageService(supportDirectory: tempDir);
        await storage.init();

        const catSite = SiteConfig(
          key: 'cat_quark_direct',
          name: '猫源夸克直出',
          apiUrl: 'https://example.com/spider.js',
          type: SiteType.catvodJs,
        );
        final stubCat = _StubCatVodDirectPanEngine(
          const CatVodPlayResult(
            url: 'https://dl-pc-zb.pds.quark.cn/direct/ep01.mkv',
            headers: {'Cookie': '__puus=cat_tok'},
            variants: [
              StreamVariant(
                label: '原画',
                url: 'https://dl-pc-zb.pds.quark.cn/direct/ep01.mkv',
              ),
              StreamVariant(
                label: '普通源',
                url: 'https://cdn.example.com/normal.m3u8',
              ),
            ],
          ),
        );
        final manager = SourceManager(
          storage: storage,
          catvodJsEngine: stubCat,
        );
        await manager.init();
        await manager.addCustomSite(catSite);

        final resolved = await manager.resolveEpisodeStream(
          const PlayEpisode(
            name: '第01集',
            url: 'vod_id_01',
            siteKey: 'cat_quark_direct',
            playFlag: '夸克',
          ),
        );
        expect(resolved.useLocalProxy, isTrue);
        expect(resolved.variants[0].useLocalProxy, isTrue);
        expect(resolved.variants[1].useLocalProxy, isFalse);
      },
    );
  });

  group('v1.0.28 DoH multi-edge Round-Robin & Quark/UC __puus serialization + clean headers', () {
    test(
      'DohResolver distributes multi-IP edge dials round-robin, fails over on dead IP, handles IPv6 & preserves single-IP behavior',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final dohDio = Dio()
            ..httpClientAdapter = _MockAdapter((options) async {
              final host = options.queryParameters['name']?.toString() ?? '';
              if (host == 'dl-multi.pds.quark.cn') {
                return ResponseBody.fromString(
                  jsonEncode({
                    'Status': 0,
                    'Answer': [
                      {'type': 1, 'data': '114.80.10.1'},
                      {'type': 1, 'data': '114.80.10.2'},
                      {'type': 1, 'data': '114.80.10.3'},
                    ],
                  }),
                  200,
                );
              }
              if (host == 'dl-v6.pds.quark.cn') {
                return ResponseBody.fromString(
                  jsonEncode({
                    'Status': 0,
                    'Answer': [
                      {'type': 28, 'data': '240e:928:1400::1'},
                      {'type': 1, 'data': '114.80.10.9'},
                    ],
                  }),
                  200,
                );
              }
              return ResponseBody.fromString(
                jsonEncode({
                  'Status': 0,
                  'Answer': [
                    {'type': 1, 'data': '114.80.20.1'},
                  ],
                }),
                200,
              );
            });

          // Spin up a local loopback HTTP server with `persistentConnection = false`
          // so each `HttpClient.getUrl` opens a fresh socket via `connectionFactory`.
          final edgeServer =
              await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => edgeServer.close(force: true));
          edgeServer.listen((req) async {
            req.response.persistentConnection = false;
            req.response.statusCode = HttpStatus.ok;
            req.response.write('ok');
            await req.response.close();
          });

          final dialedTargets = <String>[];
          final dialedSources = <({String target, Object? source})>[];
          final deadIps = <String>{};

          final resolver = DohResolver(
            dohDio: dohDio,
            discoverInterfaces: () async => [
              (name: 'en0', address: InternetAddress('192.168.1.50')),
            ],
            socketStartConnect: (host, port, {sourceAddress}) async {
              final target = host.toString();
              dialedTargets.add(target);
              dialedSources.add((target: target, source: sourceAddress));
              if (deadIps.contains(target)) {
                throw SocketException('Simulated timeout/refused on $target');
              }
              return Socket.startConnect(
                InternetAddress.loopbackIPv4,
                edgeServer.port,
              );
            },
          );

          final client = HttpClient();
          addTearDown(() => client.close(force: true));
          resolver.configureDirectHttpClient(client, directAll: true);

          Future<void> fetchOnce(String url) async {
            final req = await client.getUrl(Uri.parse(url));
            req.persistentConnection = false;
            final res = await req.close();
            await res.drain<void>();
            expect(res.statusCode, HttpStatus.ok);
          }

          // 1. Round-Robin across 3 healthy edge IPs over 6 dials -> each hit twice!
          for (var i = 0; i < 6; i++) {
            await fetchOnce('http://dl-multi.pds.quark.cn/file.mkv');
          }
          expect(
            dialedTargets.take(6).toList(),
            [
              '114.80.10.1',
              '114.80.10.2',
              '114.80.10.3',
              '114.80.10.1',
              '114.80.10.2',
              '114.80.10.3',
            ],
          );

          // 2. When 114.80.10.1 fails, automatically switches to next healthy IP
          //    and skips 114.80.10.1 during cooldown!
          dialedTargets.clear();
          deadIps.add('114.80.10.1');
          for (var i = 0; i < 3; i++) {
            await fetchOnce('http://dl-multi.pds.quark.cn/file.mkv');
          }
          // First dial tries 114.80.10.1 (fails) -> switches to 114.80.10.2;
          // subsequent dials skip 114.80.10.1 and alternate 114.80.10.3 / 114.80.10.2.
          expect(dialedTargets.first, '114.80.10.1');
          expect(dialedTargets[1], '114.80.10.2');
          expect(
            dialedTargets.skip(2).every((ip) => ip != '114.80.10.1'),
            isTrue,
          );

          // 3. Single-IP list preserves exact single-IP behavior.
          dialedTargets.clear();
          await fetchOnce('http://dl-single.pds.quark.cn/file.mkv');
          expect(dialedTargets, ['114.80.20.1']);

          // 4. IPv6 edge IP never receives an IPv4 sourceAddress binding.
          dialedSources.clear();
          deadIps.add('114.80.10.9');
          await fetchOnce('http://dl-v6.pds.quark.cn/file.mkv');
          final v6Attempt = dialedSources.firstWhere(
            (e) => e.target == '240e:928:1400::1',
          );
          expect(v6Attempt.source, isNull);
        }, _DirectLoopbackHttpOverrides());
      },
    );

    test(
      'Quark & UC strictly serialize file/download before v2/play (no __puus race) and omit redundant Origin header',
      () async {
        // Static header check: clean PG/OpenList headers without Origin.
        final qHeaders = QuarkDriveEngine.playbackHeadersFor('__pus=u1; __puus=p1');
        expect(
          qHeaders.keys.map((k) => k.toLowerCase()),
          isNot(contains('origin')),
        );
        expect(qHeaders['Referer'], 'https://pan.quark.cn/');
        expect(qHeaders['Cookie'], '__pus=u1; __puus=p1');
        expect(qHeaders['User-Agent'], contains('quark-cloud-drive/2.5.20'));

        final ucHeaders = UcDriveEngine.playbackHeadersFor('__pus=u2; __puus=p2');
        expect(
          ucHeaders.keys.map((k) => k.toLowerCase()),
          isNot(contains('origin')),
        );
        expect(ucHeaders['Referer'], 'https://drive.uc.cn/');
        expect(ucHeaders['Cookie'], '__pus=u2; __puus=p2');

        // Live serialization check on QuarkDriveEngine.resolveDirectStream:
        // `file/download` intentionally takes 35ms and returns `__puus=from_dl`.
        // `v2/play` must NOT start until `file/download` finishes, must send
        // `__puus=from_dl`, and even if `v2/play` rolls `__puus=from_play`,
        // original stream headers keep `__puus=from_dl` without overwrite!
        final callOrder = <String>[];
        String? playRequestCookie;
        bool sawOriginOnAnyCall = false;
        final persistedCookies = <String>[];

        final dio = Dio()
          ..httpClientAdapter = _MockAdapter((options) async {
            if (options.headers.keys.any((k) => k.toLowerCase() == 'origin')) {
              sawOriginOnAnyCall = true;
            }
            final u = options.uri.toString();
            if (u.contains('pan.quark.cn/account/info')) {
              return ResponseBody.fromString(
                jsonEncode({'success': true, 'data': {'nickname': 'SeqUser'}}),
                200,
              );
            }
            if (u.contains('/1/clouddrive/member')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': {'member_type': 'NORMAL'},
                }),
                200,
              );
            }
            if (u.contains('/1/clouddrive/file/sort')) {
              if (u.contains('pdir_fid=0')) {
                return ResponseBody.fromString(
                  jsonEncode({
                    'status': 200,
                    'code': 0,
                    'data': {
                      'list': [
                        {
                          'fid': 'dir_temp',
                          'file_name': QuarkDriveEngine.tempFolderName,
                          'dir': true,
                        },
                      ],
                    },
                  }),
                  200,
                );
              }
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': {
                    'list': [
                      {
                        'fid': 'saved_seq_01',
                        'pdir_fid': 'dir_temp',
                        'file_name': 'SeqMovie.4K.mkv',
                        'dir': false,
                      },
                    ],
                  },
                }),
                200,
              );
            }
            if (u.contains('/1/clouddrive/file/download')) {
              callOrder.add('download:start');
              await Future<void>.delayed(const Duration(milliseconds: 35));
              callOrder.add('download:end');
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': [
                    {
                      'download_url':
                          'https://dl-pc-zb.pds.quark.cn/file/seq_original.mkv',
                    },
                  ],
                }),
                200,
                headers: {
                  'set-cookie': ['__puus=from_dl; Path=/; HttpOnly'],
                },
              );
            }
            if (u.contains('/1/clouddrive/file/v2/play')) {
              callOrder.add('play:start');
              playRequestCookie = options.headers['Cookie']?.toString();
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': {
                    'video_list': [
                      {
                        'resolution': 'high',
                        'video_info': {
                          'url': 'https://cdn.quark.cn/v2/seq_high.m3u8',
                        },
                      },
                    ],
                  },
                }),
                200,
                headers: {
                  'set-cookie': ['__puus=from_play; Path=/; HttpOnly'],
                },
              );
            }
            return ResponseBody.fromString('{"status":200,"code":0}', 200);
          });

        final engine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: dio),
          transcodeRetryDelay: Duration.zero,
        );
        final stream = await engine.resolveDirectStream(
          pwdId: 'pwd_seq',
          passcode: '',
          fid: 'f_seq',
          shareFidToken: 'tok_seq',
          fileName: 'SeqMovie.4K.mkv',
          cookie: '__pus=user_seq; __puus=initial_old',
          stoken: 'st_seq',
          onCookieUpdated: (updated) async {
            persistedCookies.add(updated);
          },
        );

        expect(sawOriginOnAnyCall, isFalse);
        expect(callOrder, ['download:start', 'download:end', 'play:start']);
        expect(playRequestCookie, contains('__puus=from_dl'));
        // Original stream locks `file/download`'s __puus without being overwritten
        // by `v2/play`, while transcoded variant receives `from_play`.
        expect(stream.headers['Cookie'], contains('__puus=from_dl'));
        expect(
          stream.headers.keys.map((k) => k.toLowerCase()),
          isNot(contains('origin')),
        );
        expect(stream.variants.first.headers['Cookie'], contains('__puus=from_dl'));
        expect(stream.variants[1].headers['Cookie'], contains('__puus=from_play'));
        expect(persistedCookies.last, contains('__puus=from_play'));
      },
    );
  });

  group('v1.0.28 Review P1/P2 fixes (64KB AIMD 429 cooldown/2MB, DoH Pass1 budget, VIP 21002 0-retry, 512KB hot lookahead)', () {
    test(
      'P1-1: 64KB micro-chunk AIMD forbids climbing during 429 cooldown, resets on repeat 429 & requires >= 2 MB (32x64KB) post-cooldown to climb',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          // 5 MB payload = 80 exact 64 KB chunks.
          // Chunks 0..3 hit 429 at t=0 (32 -> 16, starts 3s cooldown).
          // While inside cooldown (first 24 clean 64KB chunks = 1.5 MB),
          // effectiveConcurrency MUST stay locked at 16 (zero climb!).
          // Then advance clock past cooldown: next 32 clean 64KB chunks (2 MB)
          // unlock a single +1 climb (16 -> 17), never oscillating back to 32!
          const chunkSz = 64 * 1024;
          const totalSize = chunkSz * 80; // 5 MB
          final payload = Uint8List(totalSize);
          for (var i = 0; i < totalSize; i += 251) {
            payload[i] = (i * 17 + 5) & 0xFF;
          }

          var fakeNow = DateTime(2026, 12, 16, 14, 0, 0);
          var injectedInitial429s = 0;
          var injectedRepeat429 = false;
          var cleanServed = 0;
          int? effAfterCooldownCleanChunks;
          int? effAfterPostCooldown30Chunks;

          final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => upstream.close(force: true));

          late LocalStreamProxy proxy;
          String? streamToken;

          upstream.listen((req) async {
            final res = req.response;
            final rangeHeader = req.headers.value(HttpHeaders.rangeHeader) ?? '';
            final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
            final start = m != null ? int.parse(m.group(1)!) : 0;
            final end = (m != null && (m.group(2) ?? '').isNotEmpty)
                ? int.parse(m.group(2)!).clamp(start, totalSize - 1)
                : totalSize - 1;
            final len = end - start + 1;

            // Initial 4 KB probe succeeds immediately.
            if (len <= 4096) {
              res.statusCode = HttpStatus.partialContent;
              res.headers.set(HttpHeaders.contentTypeHeader, 'video/x-matroska');
              res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
              res.headers.set(
                HttpHeaders.contentRangeHeader,
                'bytes $start-$end/$totalSize',
              );
              res.headers.set(HttpHeaders.contentLengthHeader, '$len');
              res.add(Uint8List.sublistView(payload, start, end + 1));
              await res.close();
              return;
            }

            // First 4 requests get 429 -> drops 32 -> 16 (cooldown 3s).
            if (injectedInitial429s < 4) {
              injectedInitial429s++;
              res.statusCode = HttpStatus.tooManyRequests;
              res.headers.contentType = ContentType.json;
              res.write('{"code":429}');
              await res.close();
              return;
            }

            // Inject another 429 inside cooldown after 10 clean chunks to verify
            // repeat 429 resets progress without double-halving inside cooldown.
            if (!injectedRepeat429 && cleanServed == 10) {
              injectedRepeat429 = true;
              res.statusCode = HttpStatus.tooManyRequests;
              res.headers.contentType = ContentType.json;
              res.write('{"code":429}');
              await res.close();
              return;
            }

            cleanServed++;
            if (cleanServed == 24 && streamToken != null) {
              effAfterCooldownCleanChunks =
                  proxy.getStats(streamToken).effectiveConcurrency;
              // Now advance clock past the 3s cooldown!
              fakeNow = fakeNow.add(const Duration(seconds: 4));
            } else if (cleanServed == 52 && streamToken != null) {
              // 28 chunks post-cooldown (< 32 chunks / 2 MB) -> still 16!
              effAfterPostCooldown30Chunks =
                  proxy.getStats(streamToken).effectiveConcurrency;
            }

            res.statusCode = HttpStatus.partialContent;
            res.headers.set(HttpHeaders.contentTypeHeader, 'video/x-matroska');
            res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            res.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$totalSize',
            );
            res.headers.set(HttpHeaders.contentLengthHeader, '$len');
            res.add(Uint8List.sublistView(payload, start, end + 1));
            await res.close();
          });

          proxy = LocalStreamProxy(
            clock: () => fakeNow,
            isDesktopOverride: true,
            probeReadBytes: 4096,
            backoffCooldown: const Duration(seconds: 3),
          );
          addTearDown(proxy.dispose);

          final proxyUri = await proxy.registerStream(
            upstreamUrl: 'http://127.0.0.1:${upstream.port}/aimd_64k.mkv',
            headers: const {
              'Cookie': '__puus=aimd64k',
              'Referer': 'https://pan.quark.cn/',
            },
            isVip: false,
          );
          streamToken = LocalStreamProxy.tokenFromUrl(proxyUri.toString());

          final client = HttpClient()..autoUncompress = false;
          addTearDown(() => client.close(force: true));

          final req = await client.getUrl(proxyUri);
          req.headers.set(HttpHeaders.rangeHeader, 'bytes=0-');
          final res = await req.close();
          final builder = BytesBuilder(copy: false);
          await for (final c in res) {
            builder.add(c);
          }
          expect(builder.takeBytes(), orderedEquals(payload));

          // During cooldown (even after 24 clean 64KB chunks), MUST NOT climb!
          expect(effAfterCooldownCleanChunks, 16);
          // Before 32 post-cooldown 64KB chunks (2 MB), MUST NOT climb!
          expect(effAfterPostCooldown30Chunks, 16);
          // After 56 post-cooldown 64KB chunks (3.5 MB -> 1 full 2 MB step),
          // climbs gradually by +1 (16 -> 17), never jumping back to 32!
          final finalStats = proxy.getStats(streamToken);
          expect(finalStats.effectiveConcurrency, 17);
          expect(finalStats.maxConcurrency, 32);
        }, _DirectLoopbackHttpOverrides());
      },
    );

    test(
      'P1-2: DoH Pass 1 physical-NIC bind tries at most 2 IPs within <= 5s budget and immediately falls through to Pass 2 unbound',
      () async {
        expect(DohResolver.maxPass1PhysicalBindIps, 2);
        expect(DohResolver.pass1PhysicalBindBudget, const Duration(seconds: 5));

        await HttpOverrides.runWithHttpOverrides(() async {
          final dohDio = Dio()
            ..httpClientAdapter = _MockAdapter((options) async {
              return ResponseBody.fromString(
                jsonEncode({
                  'Status': 0,
                  'Answer': [
                    {'type': 1, 'data': '114.80.30.1'},
                    {'type': 1, 'data': '114.80.30.2'},
                    {'type': 1, 'data': '114.80.30.3'},
                    {'type': 1, 'data': '114.80.30.4'},
                  ],
                }),
                200,
              );
            });

          final edgeServer =
              await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => edgeServer.close(force: true));
          edgeServer.listen((req) async {
            req.response.persistentConnection = false;
            req.response.statusCode = HttpStatus.ok;
            req.response.write('pass2_ok');
            await req.response.close();
          });

          final pass1Dialed = <String>[];
          final pass2Dialed = <String>[];

          final resolver = DohResolver(
            dohDio: dohDio,
            pass1Budget: const Duration(milliseconds: 350),
            edgeDialTimeout: const Duration(milliseconds: 220),
            discoverInterfaces: () async => [
              (name: 'en0', address: InternetAddress('192.168.1.50')),
            ],
            socketStartConnect: (host, port, {sourceAddress}) async {
              final target = host.toString();
              if (sourceAddress != null) {
                pass1Dialed.add(target);
                // Simulate blackholed physical NIC bind that hangs indefinitely
                // until cancelled by the Pass 1 timeout/budget!
                final hung = Completer<Socket>();
                return ConnectionTask.fromSocket(hung.future, () {});
              }
              pass2Dialed.add(target);
              return Socket.startConnect(
                InternetAddress.loopbackIPv4,
                edgeServer.port,
              );
            },
          );

          final client = HttpClient();
          addTearDown(() => client.close(force: true));
          resolver.configureDirectHttpClient(client, directAll: true);

          final sw = Stopwatch()..start();
          final req = await client.getUrl(
            Uri.parse('http://dl-budget.pds.quark.cn/file.mkv'),
          );
          req.persistentConnection = false;
          final res = await req.close();
          final body = await utf8.decodeStream(res);
          sw.stop();

          expect(res.statusCode, HttpStatus.ok);
          expect(body, 'pass2_ok');
          // Pass 1 tried at most 2 IPs and NEVER touched IP 3 or IP 4!
          expect(pass1Dialed.length, lessThanOrEqualTo(2));
          expect(pass1Dialed, ['114.80.30.1', '114.80.30.2']);
          // Pass 2 unbound succeeded immediately on the first candidate!
          expect(pass2Dialed, ['114.80.30.1']);
          // Total wall time stayed tightly bounded near 350ms Pass 1 budget!
          expect(sw.elapsedMilliseconds, lessThan(1200));
        }, _DirectLoopbackHttpOverrides());
      },
    );

    test(
      'P2-1: True VIP with original direct URL skips v2/play 21002 retry with 0 sleep for instant 4K first frame; non-VIP caps at 1 short retry -> play/project',
      () async {
        final futureMs = DateTime.now()
            .add(const Duration(days: 60))
            .millisecondsSinceEpoch;
        var vipPlayCalls = 0;
        var vipProjectCalls = 0;

        final vipDio = Dio()
          ..httpClientAdapter = _MockAdapter((options) async {
            final u = options.uri.toString();
            if (u.contains('pan.quark.cn/account/info')) {
              return ResponseBody.fromString(
                jsonEncode({'success': true, 'data': {'nickname': 'FastVip'}}),
                200,
              );
            }
            if (u.contains('/1/clouddrive/member')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': {
                    'member_type': 'SUPER_VIP',
                    'super_vip_exp_at': futureMs,
                    'member_status': {'SUPER_VIP': 'PAID'},
                  },
                }),
                200,
              );
            }
            if (u.contains('/1/clouddrive/file/sort')) {
              if (u.contains('pdir_fid=0')) {
                return ResponseBody.fromString(
                  jsonEncode({
                    'status': 200,
                    'code': 0,
                    'data': {
                      'list': [
                        {
                          'fid': 'dir_temp',
                          'file_name': QuarkDriveEngine.tempFolderName,
                          'dir': true,
                        },
                      ],
                    },
                  }),
                  200,
                );
              }
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': {
                    'list': [
                      {
                        'fid': 'vip_fid_01',
                        'pdir_fid': 'dir_temp',
                        'file_name': 'VipFast.4K.mkv',
                        'dir': false,
                      },
                    ],
                  },
                }),
                200,
              );
            }
            if (u.contains('/1/clouddrive/file/download')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': [
                    {'download_url': 'https://dl-pc.pds.quark.cn/vip_4k.mkv'},
                  ],
                }),
                200,
              );
            }
            if (u.contains('/1/clouddrive/file/v2/play/project')) {
              vipProjectCalls++;
              return ResponseBody.fromString(
                '{"status":200,"code":0,"data":{"video_list":[]}}',
                200,
              );
            }
            if (u.contains('/1/clouddrive/file/v2/play')) {
              vipPlayCalls++;
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 21002,
                  'message': 'video is transcoding',
                }),
                200,
              );
            }
            return ResponseBody.fromString('{"status":200,"code":0}', 200);
          });

        // Use real 600ms retry delay to prove True VIP waits 0ms!
        final vipEngine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: vipDio),
          transcodeRetryDelay: const Duration(milliseconds: 600),
        );
        final sw = Stopwatch()..start();
        final vipStream = await vipEngine.resolveDirectStream(
          pwdId: 'pwd_vip_fast',
          passcode: '',
          fid: 'f_vip_fast',
          shareFidToken: 'tok_vip_fast',
          fileName: 'VipFast.4K.mkv',
          cookie: '__pus=vip_fast_01',
          stoken: 'st_vip_fast',
        );
        sw.stop();

        expect(vipStream.isVip, isTrue);
        expect(vipStream.url, 'https://dl-pc.pds.quark.cn/vip_4k.mkv');
        expect(vipPlayCalls, 1);
        expect(vipProjectCalls, 0);
        expect(
          sw.elapsedMilliseconds,
          lessThan(300),
          reason: 'True VIP with original URL must not sleep on 21002 retry',
        );

        // Non-VIP with original URL + persistent 21002: at most 1 short retry
        // (capped <= 500ms) then immediate fallback to `v2/play/project`.
        var freePlayCalls = 0;
        var freeProjectCalls = 0;
        final freeDio = Dio()
          ..httpClientAdapter = _MockAdapter((options) async {
            final u = options.uri.toString();
            if (u.contains('pan.quark.cn/account/info')) {
              return ResponseBody.fromString(
                jsonEncode({'success': true, 'data': {'nickname': 'FreeFast'}}),
                200,
              );
            }
            if (u.contains('/1/clouddrive/member')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': {'member_type': 'NORMAL'},
                }),
                200,
              );
            }
            if (u.contains('/1/clouddrive/file/sort')) {
              if (u.contains('pdir_fid=0')) {
                return ResponseBody.fromString(
                  jsonEncode({
                    'status': 200,
                    'code': 0,
                    'data': {
                      'list': [
                        {
                          'fid': 'dir_temp',
                          'file_name': QuarkDriveEngine.tempFolderName,
                          'dir': true,
                        },
                      ],
                    },
                  }),
                  200,
                );
              }
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': {
                    'list': [
                      {
                        'fid': 'free_fid_01',
                        'pdir_fid': 'dir_temp',
                        'file_name': 'FreeFast.4K.mkv',
                        'dir': false,
                      },
                    ],
                  },
                }),
                200,
              );
            }
            if (u.contains('/1/clouddrive/file/download')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': [
                    {'download_url': 'https://dl-pc.pds.quark.cn/free_orig.mkv'},
                  ],
                }),
                200,
              );
            }
            if (u.contains('/1/clouddrive/file/v2/play/project')) {
              freeProjectCalls++;
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 0,
                  'data': {
                    'video_list': [
                      {
                        'resolution': 'high',
                        'video_info': {
                          'url': 'https://cdn.quark.cn/v2/project_fast.m3u8',
                        },
                      },
                    ],
                  },
                }),
                200,
              );
            }
            if (u.contains('/1/clouddrive/file/v2/play')) {
              freePlayCalls++;
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'code': 21002,
                  'message': 'video is transcoding',
                }),
                200,
              );
            }
            return ResponseBody.fromString('{"status":200,"code":0}', 200);
          });

        final freeEngine = QuarkDriveEngine(
          httpClient: cupo_http.HttpClient(dio: freeDio),
          transcodeRetryDelay: const Duration(milliseconds: 50),
        );
        final freeStream = await freeEngine.resolveDirectStream(
          pwdId: 'pwd_free_fast',
          passcode: '',
          fid: 'f_free_fast',
          shareFidToken: 'tok_free_fast',
          fileName: 'FreeFast.4K.mkv',
          cookie: '__pus=free_fast_01',
          stoken: 'st_free_fast',
        );
        expect(freeStream.url, 'https://dl-pc.pds.quark.cn/free_orig.mkv');
        expect(freePlayCalls, 2); // 1 initial + at most 1 short retry
        expect(freeProjectCalls, 1);
        expect(freeStream.variants[1].url, 'https://cdn.quark.cn/v2/project_fast.m3u8');
      },
    );

    test(
      'P2-2: bounded 512 KB Range requests (AVPlayer style) preserve hot lookahead prefetch under 64 KB micro-chunks',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          const totalSize = 2 * 1024 * 1024; // 2 MB
          final payload = Uint8List(totalSize);
          for (var i = 0; i < totalSize; i += 137) {
            payload[i] = (i * 31 + 9) & 0xFF;
          }

          final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
          addTearDown(() => upstream.close(force: true));
          upstream.listen((req) async {
            final res = req.response;
            final rangeHeader = req.headers.value(HttpHeaders.rangeHeader) ?? '';
            final m = RegExp(r'bytes=(\d+)-(\d*)').firstMatch(rangeHeader);
            final start = m != null ? int.parse(m.group(1)!) : 0;
            final end = (m != null && (m.group(2) ?? '').isNotEmpty)
                ? int.parse(m.group(2)!).clamp(start, totalSize - 1)
                : totalSize - 1;
            res.statusCode = HttpStatus.partialContent;
            res.headers.set(HttpHeaders.contentTypeHeader, 'video/mp4');
            res.headers.set(HttpHeaders.acceptRangesHeader, 'bytes');
            res.headers.set(
              HttpHeaders.contentRangeHeader,
              'bytes $start-$end/$totalSize',
            );
            res.headers.set(HttpHeaders.contentLengthHeader, '${end - start + 1}');
            res.add(Uint8List.sublistView(payload, start, end + 1));
            await res.close();
          });

          final proxy = LocalStreamProxy(
            clock: () => DateTime(2026, 12, 16, 14, 0),
            isDesktopOverride: true,
            probeReadBytes: 4096,
          );
          addTearDown(proxy.dispose);

          final proxyUri = await proxy.registerStream(
            upstreamUrl: 'http://127.0.0.1:${upstream.port}/avplayer_64k.mp4',
            headers: const {
              'Cookie': '__puus=avplayer_tok',
              'Referer': 'https://pan.quark.cn/',
            },
            isVip: false,
          );
          final token = LocalStreamProxy.tokenFromUrl(proxyUri.toString());

          final client = HttpClient()..autoUncompress = false;
          addTearDown(() => client.close(force: true));

          Future<Uint8List> fetchSlice(int start, int end) async {
            final req = await client.getUrl(proxyUri);
            req.headers.set(HttpHeaders.rangeHeader, 'bytes=$start-$end');
            final res = await req.close();
            expect(res.statusCode, HttpStatus.partialContent);
            final b = BytesBuilder(copy: false);
            await for (final c in res) {
              b.add(c);
            }
            return b.takeBytes();
          }

          // Fetch first bounded 512 KB slice -> triggers hot lookahead for next 512 KB!
          final slice1 = await fetchSlice(0, 512 * 1024 - 1);
          expect(slice1, orderedEquals(Uint8List.sublistView(payload, 0, 512 * 1024)));

          // Wait briefly for 8 x 64 KB lookahead pieces to populate hot cache.
          await Future<void>.delayed(const Duration(milliseconds: 120));

          // Fetch second bounded 512 KB slice -> MUST hit shared hot cache in <1ms!
          final slice2 = await fetchSlice(512 * 1024, 1024 * 1024 - 1);
          expect(
            slice2,
            orderedEquals(Uint8List.sublistView(payload, 512 * 1024, 1024 * 1024)),
          );
          final stats = proxy.getStats(token);
          expect(stats.chunkSize, 65536);
          expect(stats.hotCacheHits, greaterThanOrEqualTo(1));
        }, _DirectLoopbackHttpOverrides());
      },
    );
  });
}
