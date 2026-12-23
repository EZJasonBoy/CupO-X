import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cupo_x/core/cloud/baidu_drive.dart';
import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:cupo_x/core/cloud/pan_resolver.dart';
import 'package:cupo_x/core/cloud/quark_drive.dart';
import 'package:cupo_x/core/cloud/uc_drive.dart';
import 'package:cupo_x/core/models/playback_models.dart';
import 'package:cupo_x/core/models/site_config.dart';
import 'package:cupo_x/core/models/vod_item.dart';
import 'package:cupo_x/core/player/subtitle_support.dart';
import 'package:cupo_x/core/sources/catvod_js_engine.dart';
import 'package:cupo_x/core/sources/source_manager.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:cupo_x/core/utils/gbk_decoder.dart';
import 'package:cupo_x/core/utils/http_client.dart' as cupo_http;
import 'package:dio/dio.dart';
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

class _StubCatVodEngine extends CatVodJsEngine {
  _StubCatVodEngine(this.result);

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

class _StubPanResolver extends PanResolver {
  _StubPanResolver({
    required super.storage,
    required this.streamToReturn,
  });

  final PlayableStream streamToReturn;

  @override
  Future<PlayableStream> resolvePlayableStream(
    PlayEpisode episode, {
    bool forceRefresh = false,
  }) async =>
      streamToReturn;
}

List<int> _encodeUtf16LeWithBom(String text) {
  final out = <int>[0xFF, 0xFE];
  for (final unit in text.codeUnits) {
    out
      ..add(unit & 0xFF)
      ..add((unit >> 8) & 0xFF);
  }
  return out;
}

List<int> _encodeUtf16BeWithBom(String text) {
  final out = <int>[0xFE, 0xFF];
  for (final unit in text.codeUnits) {
    out
      ..add((unit >> 8) & 0xFF)
      ..add(unit & 0xFF);
  }
  return out;
}

void main() {
  group('1. Bitmap subtitle detection & mutually-exclusive hybrid routing', () {
    test('classifies bitmap codecs and extensions accurately', () {
      expect(
        SubtitleSupport.isBitmapSubtitle(codec: 'hdmv_pgs_subtitle'),
        isTrue,
      );
      expect(SubtitleSupport.isBitmapSubtitle(codec: 'pgssub'), isTrue);
      expect(SubtitleSupport.isBitmapSubtitle(codec: 'dvd_subtitle'), isTrue);
      expect(SubtitleSupport.isBitmapSubtitle(codec: 'dvb_subtitle'), isTrue);
      expect(SubtitleSupport.isBitmapSubtitle(codec: 'xsub'), isTrue);
      expect(
        SubtitleSupport.isBitmapSubtitle(
          sourceUrl: 'http://127.0.0.1:9000/sub/tok/movie.sup',
        ),
        isTrue,
      );
      expect(SubtitleSupport.isBitmapSubtitle(isImage: true), isTrue);

      for (final textCodec in [
        'subrip',
        'ass',
        'ssa',
        'webvtt',
        'mov_text',
        'hdmv_text_subtitle',
      ]) {
        expect(
          SubtitleSupport.isBitmapSubtitle(
            codec: textCodec,
            title: 'Converted PGS',
          ),
          isFalse,
          reason: '$textCodec must always be classified as text',
        );
      }
    });

    test('mpv sub-visibility and Flutter SubtitleView are always mutually exclusive', () {
      final bitmapSupported = SubtitleSupport.decideRenderMode(
        isOff: false,
        isBitmap: true,
        isPgs: true,
        supportsPgsDecoder: true,
      );
      expect(bitmapSupported.mode, SubtitleRenderMode.mpvNativeBitmap);
      expect(bitmapSupported.mpvSubVisibility, 'yes');
      expect(bitmapSupported.mpvSubAss, 'no');
      expect(bitmapSupported.flutterSubtitleVisible, isFalse);
      expect(bitmapSupported.isPgs, isTrue);
      expect(bitmapSupported.isUnsupportedPgs, isFalse);

      final bitmapUnsupportedPgs = SubtitleSupport.decideRenderMode(
        isOff: false,
        isBitmap: true,
        isPgs: true,
        supportsPgsDecoder: false,
      );
      expect(bitmapUnsupportedPgs.mode, SubtitleRenderMode.mpvNativeBitmap);
      expect(bitmapUnsupportedPgs.mpvSubVisibility, 'yes');
      expect(bitmapUnsupportedPgs.flutterSubtitleVisible, isFalse);
      expect(bitmapUnsupportedPgs.isUnsupportedPgs, isTrue);

      final textOverlay = SubtitleSupport.decideRenderMode(
        isOff: false,
        isBitmap: false,
      );
      expect(textOverlay.mode, SubtitleRenderMode.flutterOverlay);
      expect(textOverlay.mpvSubVisibility, 'no');
      expect(textOverlay.mpvSubAss, 'no');
      expect(textOverlay.flutterSubtitleVisible, isTrue);

      final off = SubtitleSupport.decideRenderMode(
        isOff: true,
        isBitmap: true,
        isPgs: true,
      );
      expect(off.mode, SubtitleRenderMode.off);
      expect(off.mpvSubVisibility, 'no');
      expect(off.mpvSubAss, 'no');
      expect(off.flutterSubtitleVisible, isFalse);
    });
  });

  group('2. Runtime PGS decoder detection', () {
    test('parses JSON and text decoder lists with conservative fallback', () {
      expect(SubtitleSupport.hasPgsDecoderInList(''), isTrue);
      expect(SubtitleSupport.hasPgsDecoderInList('   '), isTrue);
      expect(SubtitleSupport.hasPgsDecoderInList('{invalid-json'), isTrue);
      expect(
        SubtitleSupport.hasPgsDecoderInList(
          '[{"codec":"hdmv_pgs_subtitle","driver":"pgssub"}]',
        ),
        isTrue,
      );
      expect(
        SubtitleSupport.hasPgsDecoderInList(
          '[{"codec":"dvd_subtitle","driver":"dvdsub"},{"codec":"subrip","driver":"subrip"}]',
        ),
        isFalse,
      );
      expect(
        SubtitleSupport.hasPgsDecoderInList('dvdsub,dvbsub,subrip,ass,webvtt'),
        isFalse,
      );
      expect(
        SubtitleSupport.hasPgsDecoderInList('dvdsub,pgssub,subrip'),
        isTrue,
      );
    });
  });

  group('3. Chinese-first automatic track selection', () {
    test('ranks Simplified > Bilingual/General Chinese > Traditional > English', () {
      const tracks = [
        SubtitleTrackDescriptor(id: '1', title: 'English', language: 'eng', codec: 'subrip'),
        SubtitleTrackDescriptor(id: '2', title: '繁体中文', language: 'zh-Hant', codec: 'subrip'),
        SubtitleTrackDescriptor(id: '3', title: '中英双语', language: 'chi', codec: 'ass'),
        SubtitleTrackDescriptor(id: '4', title: '简体中文', language: 'zh-Hans', codec: 'subrip'),
      ];
      expect(SubtitleSupport.pickPreferredSubtitleIndex(tracks), 3);

      final noSimp = tracks.sublist(0, 3);
      expect(SubtitleSupport.pickPreferredSubtitleIndex(noSimp), 2);

      final tradAndEng = tracks.sublist(0, 2);
      expect(SubtitleSupport.pickPreferredSubtitleIndex(tradAndEng), 1);
    });

    test('prefers full dialogue Chinese over forced and commentary tracks', () {
      const tracks = [
        SubtitleTrackDescriptor(
          id: '1',
          title: '简体中文 强制字幕',
          language: 'zh-Hans',
          codec: 'subrip',
          isDefault: true,
        ),
        SubtitleTrackDescriptor(
          id: '2',
          title: '简体中文 导演评论',
          language: 'zh-Hans',
          codec: 'subrip',
        ),
        SubtitleTrackDescriptor(
          id: '3',
          title: '简体中文',
          language: 'zh-Hans',
          codec: 'subrip',
        ),
      ];
      expect(SubtitleSupport.pickPreferredSubtitleIndex(tracks), 2);
    });

    test('bypasses unsupported PGS in favor of decodable text/external Chinese', () {
      const tracks = [
        SubtitleTrackDescriptor(
          id: '1',
          title: '简体中文 PGS',
          language: 'zh-Hans',
          codec: 'hdmv_pgs_subtitle',
          isDefault: true,
        ),
        SubtitleTrackDescriptor(
          id: '2',
          title: '奥本海默.中英双语.ass',
          language: 'zh',
          codec: 'ass',
          isExternal: true,
        ),
        SubtitleTrackDescriptor(
          id: '3',
          title: 'English',
          language: 'eng',
          codec: 'subrip',
        ),
      ];
      expect(
        SubtitleSupport.pickPreferredSubtitleIndex(
          tracks,
          supportsPgsDecoder: true,
        ),
        0,
      );
      expect(
        SubtitleSupport.pickPreferredSubtitleIndex(
          tracks,
          supportsPgsDecoder: false,
        ),
        1,
      );
    });

    test('still picks best Chinese PGS track when all tracks are PGS', () {
      const allPgs = [
        SubtitleTrackDescriptor(
          id: '1',
          title: 'English',
          language: 'eng',
          codec: 'hdmv_pgs_subtitle',
        ),
        SubtitleTrackDescriptor(
          id: '2',
          title: '简体中文',
          language: 'zh-Hans',
          codec: 'hdmv_pgs_subtitle',
        ),
      ];
      expect(
        SubtitleSupport.pickPreferredSubtitleIndex(
          allPgs,
          supportsPgsDecoder: false,
        ),
        1,
      );
      expect(SubtitleSupport.pickPreferredSubtitleIndex(const []), -1);
    });
  });

  group('4. Track label formatting', () {
    test('formats ISO language names, codec badges, unsupported PGS, external, and dedups', () {
      expect(
        SubtitleSupport.formatTrackLabel(
          const SubtitleTrackDescriptor(
            id: '1',
            title: '简体中文',
            language: 'zh-Hans',
            codec: 'hdmv_pgs_subtitle',
          ),
          supportsPgsDecoder: true,
        ),
        '简体中文 · PGS',
      );
      expect(
        SubtitleSupport.formatTrackLabel(
          const SubtitleTrackDescriptor(
            id: '1',
            title: '简体中文',
            language: 'chi',
            codec: 'hdmv_pgs_subtitle',
          ),
          supportsPgsDecoder: false,
        ),
        '简体中文 · PGS(内核不支持)',
      );
      expect(
        SubtitleSupport.formatTrackLabel(
          const SubtitleTrackDescriptor(
            id: '2',
            title: '特效双语',
            language: 'zh',
            codec: 'ass',
            isExternal: true,
          ),
        ),
        '特效双语 · ASS · 外挂',
      );
      expect(
        SubtitleSupport.formatTrackLabel(
          const SubtitleTrackDescriptor(
            id: '3',
            language: 'jpn',
            codec: 'dvd_subtitle',
          ),
        ),
        '日语 · VobSub',
      );
      expect(
        SubtitleSupport.formatTrackLabel(
          const SubtitleTrackDescriptor(
            id: '4',
            language: 'fre',
            codec: 'webvtt',
          ),
        ),
        '法语 · VTT',
      );
    });
  });

  group('5. Text encoding & external payload normalization', () {
    test('decodes UTF-8, UTF-8 BOM, UTF-16 LE/BE BOM (with surrogates), and GBK', () {
      expect(CupoTextDecoder.decodeBytes(utf8.encode('奥本海默 4K')), '奥本海默 4K');
      expect(
        CupoTextDecoder.decodeBytes([0xEF, 0xBB, 0xBF, ...utf8.encode('中文字幕')]),
        '中文字幕',
      );
      const sampleWithEmoji = '奥本海默 🎬 简体中文';
      expect(
        CupoTextDecoder.decodeBytes(_encodeUtf16LeWithBom(sampleWithEmoji)),
        sampleWithEmoji,
      );
      expect(
        CupoTextDecoder.decodeBytes(_encodeUtf16BeWithBom(sampleWithEmoji)),
        sampleWithEmoji,
      );
      // GBK bytes for "中文" (0xD6 0xD0 0xCE 0xC4) + "字幕" (0xD7 0xD6 0xC4 0xBB)
      const gbkBytes = [0xD6, 0xD0, 0xCE, 0xC4, 0xD7, 0xD6, 0xC4, 0xBB];
      expect(CupoTextDecoder.decodeBytes(gbkBytes), '中文字幕');

      final normalizedGbk = SubtitleSupport.normalizeExternalSubtitlePayload(
        fileName: 'movie.chs.srt',
        bytes: gbkBytes,
      );
      expect(normalizedGbk.isBinary, isFalse);
      expect(normalizedGbk.contentType, 'text/plain; charset=utf-8');
      expect(utf8.decode(normalizedGbk.bytes), '中文字幕');

      final normalizedVtt = SubtitleSupport.normalizeExternalSubtitlePayload(
        fileName: 'movie.vtt',
        bytes: utf8.encode('WEBVTT\n\n00:00:01.000 --> 00:00:03.000\n你好'),
      );
      expect(normalizedVtt.contentType, 'text/vtt; charset=utf-8');
    });

    test('passes binary PGS .sup untouched and rejects HTML/JSON error payloads', () {
      const pgsBytes = [0x50, 0x47, 0x00, 0x01, 0x02, 0x00, 0x16, 0x00, 0x00];
      expect(
        SubtitleSupport.isBinarySubtitlePayload(fileName: 'track.sup', bytes: pgsBytes),
        isTrue,
      );
      final normalizedSup = SubtitleSupport.normalizeExternalSubtitlePayload(
        fileName: 'track.sup',
        bytes: pgsBytes,
      );
      expect(normalizedSup.isBinary, isTrue);
      expect(normalizedSup.contentType, 'application/octet-stream');
      expect(normalizedSup.bytes, orderedEquals(pgsBytes));

      // UTF-16 LE BOM contains many NUL bytes for ASCII, must NOT be misclassified as binary.
      final utf16Ascii = _encodeUtf16LeWithBom('1\n00:00:01,000 --> 00:00:02,000\nHello');
      expect(
        SubtitleSupport.isBinarySubtitlePayload(fileName: 'en.srt', bytes: utf16Ascii),
        isFalse,
      );

      expect(
        SubtitleSupport.looksLikeHtmlOrJsonErrorPayload(
          utf8.encode('<!DOCTYPE html><html><body>403 Forbidden</body></html>'),
        ),
        isTrue,
      );
      expect(
        SubtitleSupport.looksLikeHtmlOrJsonErrorPayload(
          utf8.encode('{"code":403,"message":"blocked"}'),
        ),
        isTrue,
      );
      expect(
        SubtitleSupport.looksLikeHtmlOrJsonErrorPayload(
          utf8.encode('1\n00:00:01,000 --> 00:00:02,000\n正常字幕'),
        ),
        isFalse,
      );
    });
  });

  group('6. LocalStreamProxy /sub end-to-end offline proxy tests', () {
    late HttpServer upstream;
    late LocalStreamProxy proxy;
    late HttpClient client;
    final upstreamHits = <String, int>{};
    String? lastCookie;
    String? lastReferer;
    String? lastUa;

    setUp(() async {
      upstreamHits.clear();
      lastCookie = null;
      lastReferer = null;
      lastUa = null;
      upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      upstream.listen((req) async {
        final path = req.uri.path;
        upstreamHits[path] = (upstreamHits[path] ?? 0) + 1;
        lastCookie = req.headers.value(HttpHeaders.cookieHeader);
        lastReferer = req.headers.value(HttpHeaders.refererHeader);
        lastUa = req.headers.value(HttpHeaders.userAgentHeader);

        if (path == '/redirect.srt') {
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(HttpHeaders.locationHeader, '/gbk.srt');
          await req.response.close();
          return;
        }
        if (path == '/gbk.srt') {
          // "1\n00:00:01,000 --> 00:00:03,000\n中文字幕" in GBK
          final payload = <int>[
            ...ascii.encode('1\n00:00:01,000 --> 00:00:03,000\n'),
            0xD6, 0xD0, 0xCE, 0xC4, 0xD7, 0xD6, 0xC4, 0xBB,
          ];
          req.response.statusCode = HttpStatus.ok;
          req.response.add(payload);
          await req.response.close();
          return;
        }
        if (path == '/utf16.ass') {
          req.response.statusCode = HttpStatus.ok;
          req.response.add(_encodeUtf16LeWithBom('[Script Info]\nTitle: 奥本海默'));
          await req.response.close();
          return;
        }
        if (path == '/gzip.srt') {
          req.response.statusCode = HttpStatus.ok;
          req.response.headers.set(HttpHeaders.contentEncodingHeader, 'gzip');
          req.response.add(gzip.encode(utf8.encode('压缩字幕内容')));
          await req.response.close();
          return;
        }
        if (path == '/pgs.sup') {
          req.response.statusCode = HttpStatus.ok;
          req.response.add([0x50, 0x47, 0x00, 0x00, 0x16, 0xAA, 0xBB]);
          await req.response.close();
          return;
        }
        if (path == '/blocked.srt') {
          req.response.statusCode = HttpStatus.ok;
          req.response.write('<!DOCTYPE html><html><body>WAF Blocked</body></html>');
          await req.response.close();
          return;
        }
        if (path == '/vobsub/movie.idx') {
          req.response.statusCode = HttpStatus.ok;
          req.response.write('# VobSub index file, v7\nsize: 1920x1080\n');
          await req.response.close();
          return;
        }
        if (path == '/vobsub/movie.sub') {
          req.response.statusCode = HttpStatus.ok;
          req.response.add([0x00, 0x00, 0x01, 0xBA, 0x44, 0x00, 0x04, 0x99]);
          await req.response.close();
          return;
        }
        if (path == '/cross-redirect.srt') {
          final target = req.uri.queryParameters['to'] ?? '';
          req.response.statusCode = HttpStatus.found;
          req.response.headers.set(HttpHeaders.locationHeader, target);
          await req.response.close();
          return;
        }
        req.response.statusCode = HttpStatus.notFound;
        await req.response.close();
      });

      proxy = LocalStreamProxy();
      client = HttpClient();
    });

    tearDown(() async {
      client.close(force: true);
      await proxy.dispose();
      await upstream.close(force: true);
    });

    test('forwards Cookie/Referer/UA across 302, transcodes GBK -> UTF-8, supports HEAD/Range/cache/cleanup', () async {
      final subUri = await proxy.registerSubtitle(
        upstreamUrl: 'http://127.0.0.1:${upstream.port}/redirect.srt',
        headers: const {
          'Cookie': 'sid=test-cookie',
          'Referer': 'https://pan.quark.cn/',
          'User-Agent': 'CupO-X-Test/1.0',
        },
        fileName: '奥本海默.chs.srt',
      );
      expect(subUri.path, endsWith('.srt'));
      final token = LocalStreamProxy.subtitleTokenFromUrl(subUri.toString());
      expect(token, isNotNull);

      // First GET: follows 302, forwards headers, decodes GBK -> UTF-8
      final req1 = await client.getUrl(subUri);
      final res1 = await req1.close();
      final body1 = await utf8.decoder.bind(res1).join();
      expect(res1.statusCode, HttpStatus.ok);
      expect(res1.headers.value(HttpHeaders.contentTypeHeader), contains('utf-8'));
      expect(body1, contains('中文字幕'));
      expect(lastCookie, 'sid=test-cookie');
      expect(lastReferer, 'https://pan.quark.cn/');
      expect(lastUa, 'CupO-X-Test/1.0');
      expect(upstreamHits['/redirect.srt'], 1);
      expect(upstreamHits['/gbk.srt'], 1);

      // HEAD hits memory cache with 0 extra upstream requests
      final headReq = await client.headUrl(subUri);
      final headRes = await headReq.close();
      await headRes.drain<void>();
      expect(headRes.statusCode, HttpStatus.ok);
      expect(headRes.headers.value(HttpHeaders.acceptRangesHeader), 'bytes');
      expect(headRes.contentLength, utf8.encode(body1).length);
      expect(upstreamHits['/gbk.srt'], 1);

      // Range request returns 206 Partial Content from cache
      final rangeReq = await client.getUrl(subUri);
      rangeReq.headers.set(HttpHeaders.rangeHeader, 'bytes=0-9');
      final rangeRes = await rangeReq.close();
      final rangeBytes = await rangeRes.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(rangeRes.statusCode, HttpStatus.partialContent);
      expect(rangeBytes.length, 10);
      expect(upstreamHits['/gbk.srt'], 1);

      // Unregister returns 404
      await proxy.unregisterSubtitle(token);
      final afterReq = await client.getUrl(subUri);
      final afterRes = await afterReq.close();
      await afterRes.drain<void>();
      expect(afterRes.statusCode, HttpStatus.notFound);
    });

    test('transcodes UTF-16 LE .ass, decodes gzip, passes binary .sup, rejects HTML with 502', () async {
      final assUri = await proxy.registerSubtitle(
        upstreamUrl: 'http://127.0.0.1:${upstream.port}/utf16.ass',
        fileName: 'movie.ass',
      );
      final assRes = await (await client.getUrl(assUri)).close();
      expect(assRes.statusCode, HttpStatus.ok);
      expect(await utf8.decoder.bind(assRes).join(), '[Script Info]\nTitle: 奥本海默');

      final gzUri = await proxy.registerSubtitle(
        upstreamUrl: 'http://127.0.0.1:${upstream.port}/gzip.srt',
        fileName: 'gz.srt',
      );
      final gzRes = await (await client.getUrl(gzUri)).close();
      expect(gzRes.statusCode, HttpStatus.ok);
      expect(await utf8.decoder.bind(gzRes).join(), '压缩字幕内容');

      final supUri = await proxy.registerSubtitle(
        upstreamUrl: 'http://127.0.0.1:${upstream.port}/pgs.sup',
        fileName: 'movie.sup',
      );
      final supRes = await (await client.getUrl(supUri)).close();
      final supBytes = await supRes.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(supRes.statusCode, HttpStatus.ok);
      expect(supRes.headers.value(HttpHeaders.contentTypeHeader), 'application/octet-stream');
      expect(supBytes, [0x50, 0x47, 0x00, 0x00, 0x16, 0xAA, 0xBB]);

      final blockedUri = await proxy.registerSubtitle(
        upstreamUrl: 'http://127.0.0.1:${upstream.port}/blocked.srt',
        fileName: 'blocked.srt',
      );
      final blockedRes = await (await client.getUrl(blockedUri)).close();
      await blockedRes.drain<void>();
      expect(blockedRes.statusCode, HttpStatus.badGateway);
    });

    test('serves paired VobSub .idx and sibling .sub under the same token and 404s unknown filenames', () async {
      final idxUri = await proxy.registerSubtitle(
        upstreamUrl: 'http://127.0.0.1:${upstream.port}/vobsub/movie.idx',
        headers: const {'Cookie': 'sid=idx-cookie'},
        fileName: '奥本海默.chs.idx',
        companionSubUrl: 'http://127.0.0.1:${upstream.port}/vobsub/movie.sub',
        companionSubHeaders: const {'Cookie': 'sid=sub-cookie'},
      );
      expect(idxUri.path, endsWith('.idx'));

      final idxRes = await (await client.getUrl(idxUri)).close();
      final idxText = await utf8.decoder.bind(idxRes).join();
      expect(idxRes.statusCode, HttpStatus.ok);
      expect(idxText, contains('# VobSub index file, v7'));
      expect(lastCookie, 'sid=idx-cookie');

      // mpv requests sibling <base>.sub in the same /sub/<token>/ directory.
      final siblingSubUri = idxUri.replace(
        path: '${idxUri.path.substring(0, idxUri.path.length - 4)}.sub',
      );
      final subRes = await (await client.getUrl(siblingSubUri)).close();
      final subBytes = await subRes.fold<List<int>>([], (a, b) => a..addAll(b));
      expect(subRes.statusCode, HttpStatus.ok);
      expect(
        subRes.headers.value(HttpHeaders.contentTypeHeader),
        'application/octet-stream',
      );
      expect(subBytes, [0x00, 0x00, 0x01, 0xBA, 0x44, 0x00, 0x04, 0x99]);
      expect(lastCookie, 'sid=sub-cookie');

      // Mismatched sibling filename under the same token must 404 (never return idx).
      final unknownUri = idxUri.resolve('other.sub');
      final unknownRes = await (await client.getUrl(unknownUri)).close();
      await unknownRes.drain<void>();
      expect(unknownRes.statusCode, HttpStatus.notFound);
    });

    test('strips Cookie, Authorization and custom auth headers on cross-origin 302 redirects', () async {
      final crossOrigin = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      String? leakedCookie;
      String? leakedAuth;
      String? leakedApiKey;
      String? forwardedUa;
      String? forwardedReferer;
      crossOrigin.listen((req) async {
        leakedCookie = req.headers.value(HttpHeaders.cookieHeader);
        leakedAuth = req.headers.value(HttpHeaders.authorizationHeader);
        leakedApiKey = req.headers.value('x-api-key');
        forwardedUa = req.headers.value(HttpHeaders.userAgentHeader);
        forwardedReferer = req.headers.value(HttpHeaders.refererHeader);
        req.response.statusCode = HttpStatus.ok;
        req.response.write('1\n00:00:01,000 --> 00:00:02,000\nCross-origin ok');
        await req.response.close();
      });

      try {
        final targetUrl = 'http://127.0.0.1:${crossOrigin.port}/target.srt';
        final subUri = await proxy.registerSubtitle(
          upstreamUrl:
              'http://127.0.0.1:${upstream.port}/cross-redirect.srt?to=${Uri.encodeQueryComponent(targetUrl)}',
          headers: const {
            'Cookie': 'sid=top-secret-cookie',
            'Authorization': 'Bearer top-secret-token',
            'X-Api-Key': 'top-secret-key',
            'User-Agent': 'CupO-X-Test/1.0',
            'Referer': 'https://pan.quark.cn/',
          },
          fileName: 'cross.srt',
        );
        final res = await (await client.getUrl(subUri)).close();
        final body = await utf8.decoder.bind(res).join();
        expect(res.statusCode, HttpStatus.ok);
        expect(body, contains('Cross-origin ok'));
        expect(leakedCookie, isNull);
        expect(leakedAuth, isNull);
        expect(leakedApiKey, isNull);
        expect(forwardedUa, 'CupO-X-Test/1.0');
        expect(forwardedReferer, 'https://pan.quark.cn/');
      } finally {
        await crossOrigin.close(force: true);
      }
    });
  });

  group('7. Cloud sibling subtitle discovery & passthrough', () {
    test('matchSiblingSubtitles matches 4K movie Subs/ folder and multi-episode series accurately', () {
      final movieSubs = SubtitleSupport.matchSiblingSubtitles(
        videoFileName: 'Oppenheimer.2023.2160p.UHD.BluRay.REMUX.mkv',
        videoParentDir: 'Oppenheimer 4K',
        totalVideoCountInDir: 1,
        totalVideoCountInShare: 1,
        subtitles: const [
          ShareSubtitleCandidate(
            fid: 's1',
            fileName: 'English.srt',
            parentDir: 'Oppenheimer 4K/Subs',
          ),
          ShareSubtitleCandidate(
            fid: 's2',
            fileName: '奥本海默.简体中英.ass',
            parentDir: 'Oppenheimer 4K',
          ),
          ShareSubtitleCandidate(
            fid: 's3',
            fileName: '繁体中文.srt',
            parentDir: 'Oppenheimer 4K/Subs',
          ),
        ],
      );
      expect(movieSubs.map((s) => s.fid).toList(), ['s2', 's3', 's1']);

      final ep1Subs = SubtitleSupport.matchSiblingSubtitles(
        videoFileName: 'Show.S01E01.2160p.mkv',
        videoParentDir: 'Show',
        totalVideoCountInDir: 10,
        totalVideoCountInShare: 10,
        subtitles: const [
          ShareSubtitleCandidate(
            fid: 'e1_zh',
            fileName: 'Show.S01E01.chs.ass',
            parentDir: 'Show',
          ),
          ShareSubtitleCandidate(
            fid: 'e2_zh',
            fileName: 'Show.S01E02.chs.ass',
            parentDir: 'Show',
          ),
          ShareSubtitleCandidate(
            fid: 'e1_en',
            fileName: 'Show.S01E01.eng.srt',
            parentDir: 'Show/Subs',
          ),
        ],
      );
      expect(ep1Subs.map((s) => s.fid).toList(), ['e1_zh', 'e1_en']);
      expect(
        SubtitleSupport.inferLanguageFromFileName('Oppenheimer.2023.2160p.srt'),
        isEmpty,
      );
    });

    test('QuarkDriveEngine discovers sibling subtitles and attaches download links', () async {
      final dio = Dio()
        ..httpClientAdapter = _MockAdapter((options) async {
          final url = options.uri.toString();
          if (url.contains('share/sharepage/detail') && url.contains('pdir_fid=0')) {
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'data': {
                  'list': [
                    {
                      'fid': 'vid_1',
                      'file_name': 'Oppenheimer.4K.mkv',
                      'share_fid_token': 'tok_v1',
                      'size': 50000000000,
                      'file_type': 1,
                      'dir': false,
                    },
                    {
                      'fid': 'dir_subs',
                      'file_name': 'Subs',
                      'share_fid_token': '',
                      'size': 0,
                      'file_type': 0,
                      'dir': true,
                    },
                  ],
                },
              }),
              200,
              headers: {Headers.contentTypeHeader: ['application/json']},
            );
          }
          if (url.contains('share/sharepage/detail') &&
              url.contains('pdir_fid=dir_subs')) {
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'data': {
                  'list': [
                    {
                      'fid': 'sub_1',
                      'file_name': 'Oppenheimer.chs.ass',
                      'share_fid_token': 'tok_s1',
                      'size': 120000,
                      'file_type': 1,
                      'dir': false,
                    },
                  ],
                },
              }),
              200,
              headers: {Headers.contentTypeHeader: ['application/json']},
            );
          }
          if (url.contains('file/sort') && url.contains('pdir_fid=0')) {
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'data': {
                  'list': [
                    {'fid': 'temp_dir', 'file_name': 'CupO-X_Temp', 'dir': true},
                  ],
                },
              }),
              200,
              headers: {Headers.contentTypeHeader: ['application/json']},
            );
          }
          if (url.contains('file/sort') && url.contains('pdir_fid=temp_dir')) {
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'data': {
                  'list': [
                    {'fid': 'saved_vid', 'file_name': 'Oppenheimer.4K.mkv', 'dir': false},
                  ],
                },
              }),
              200,
              headers: {Headers.contentTypeHeader: ['application/json']},
            );
          }
          if (url.contains('account/info')) {
            return ResponseBody.fromString(
              jsonEncode({
                'success': true,
                'data': {'nickname': 'Tester'},
              }),
              200,
              headers: {Headers.contentTypeHeader: ['application/json']},
            );
          }
          if (url.contains('clouddrive/member')) {
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'data': {'member_type': 'SVIP', 'exp_at': 4102444800000},
              }),
              200,
              headers: {Headers.contentTypeHeader: ['application/json']},
            );
          }
          if (url.contains('share/sharepage/save')) {
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'data': {'task_id': 'task_sub_1'},
              }),
              200,
              headers: {Headers.contentTypeHeader: ['application/json']},
            );
          }
          if (url.contains('clouddrive/task')) {
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'data': {
                  'status': 2,
                  'save_as': {
                    'save_as_top_fids': ['saved_sub_1'],
                  },
                },
              }),
              200,
              headers: {Headers.contentTypeHeader: ['application/json']},
            );
          }
          if (url.contains('file/download')) {
            final rawData = options.data;
            final body = rawData is Map
                ? rawData
                : (rawData is String && rawData.isNotEmpty
                    ? jsonDecode(rawData) as Map
                    : null);
            final fids = (body?['fids'] as List?)?.map((e) => '$e').toList() ?? [];
            if (fids.contains('saved_sub_1')) {
              return ResponseBody.fromString(
                jsonEncode({
                  'status': 200,
                  'data': [
                    {
                      'fid': 'saved_sub_1',
                      'file_name': 'Oppenheimer.chs.ass',
                      'download_url': 'https://dl.quark.example/sub/Oppenheimer.chs.ass',
                    },
                  ],
                }),
                200,
                headers: {Headers.contentTypeHeader: ['application/json']},
              );
            }
            return ResponseBody.fromString(
              jsonEncode({
                'status': 200,
                'data': [
                  {
                    'fid': 'saved_vid',
                    'download_url': 'https://dl.quark.example/video/Oppenheimer.4K.mkv',
                  },
                ],
              }),
              200,
              headers: {Headers.contentTypeHeader: ['application/json']},
            );
          }
          if (url.contains('file/v2/play')) {
            return ResponseBody.fromString(
              jsonEncode({'status': 200, 'data': {'video_list': []}}),
              200,
              headers: {Headers.contentTypeHeader: ['application/json']},
            );
          }
          return ResponseBody.fromString('{}', 404);
        });

      final engine = QuarkDriveEngine(
        httpClient: cupo_http.HttpClient(dio: dio),
        transcodeRetryDelay: Duration.zero,
      );
      final media = await engine.listShareMedia('pwd123', 'stk123');
      expect(media.videos, hasLength(1));
      expect(media.subtitles, hasLength(1));
      expect(media.subtitles.single.parentDir, 'Subs');

      final stream = await engine.resolveDirectStreamWithSubtitles(
        pwdId: 'pwd123',
        passcode: '',
        fid: 'vid_1',
        shareFidToken: 'tok_v1',
        fileName: 'Oppenheimer.4K.mkv',
        cookie: '__pus=abc; __puus=def',
        stoken: 'stk123',
        siblingSubtitles: media.subtitles,
      );
      expect(stream.subtitles, hasLength(1));
      expect(stream.subtitles.single.title, 'Oppenheimer.chs.ass');
      expect(stream.subtitles.single.language, 'zh-Hans');
      expect(
        stream.subtitles.single.url,
        'https://dl.quark.example/sub/Oppenheimer.chs.ass',
      );
      expect(stream.subtitles.single.headers['Cookie'], contains('__puus=def'));
    });

    test('UcDriveEngine and BaiduDriveEngine collect share subtitles and buildDualChannelStream preserves them', () async {
      final ucDio = Dio()
        ..httpClientAdapter = _MockAdapter((options) async {
          return ResponseBody.fromString(
            jsonEncode({
              'status': 200,
              'data': {
                'list': [
                  {
                    'fid': 'uv1',
                    'file_name': 'Dune.4K.mkv',
                    'share_fid_token': 'ut1',
                    'file_type': 1,
                    'dir': false,
                  },
                  {
                    'fid': 'us1',
                    'file_name': 'Dune.chs.srt',
                    'share_fid_token': 'uts1',
                    'file_type': 1,
                    'dir': false,
                  },
                ],
              },
            }),
            200,
            headers: {Headers.contentTypeHeader: ['application/json']},
          );
        });
      final uc = UcDriveEngine(httpClient: cupo_http.HttpClient(dio: ucDio));
      final ucMedia = await uc.listShareMedia('ucpwd', 'ucstk');
      expect(ucMedia.videos, hasLength(1));
      expect(ucMedia.subtitles.single.fileName, 'Dune.chs.srt');

      const baiduHtml = '''
        <script>
          locals.mset({"shareid":"77","uk":"88","file_list":[
            {"fs_id":1,"server_filename":"Movie.4K.mkv","path":"/Movie/Movie.4K.mkv","isdir":0},
            {"fs_id":2,"server_filename":"Movie.chs.ass","path":"/Movie/Movie.chs.ass","isdir":0}
          ]});
        </script>
      ''';
      final parsedBaidu = BaiduDriveEngine.parseInlineSharePageHtml(baiduHtml);
      expect(parsedBaidu.files, hasLength(1));
      expect(parsedBaidu.subtitles, hasLength(1));
      expect(parsedBaidu.subtitles.single.fileName, 'Movie.chs.ass');

      final builtBaidu = BaiduDriveEngine.buildDualChannelStream(
        title: 'Movie.4K.mkv',
        vipType: 2,
        originalUrl: 'https://d.pcs.baidu.example/movie.mkv',
        cookie: 'BDUSS=test',
        hlsCandidates: const [],
        subtitles: const [
          SubtitleTrack(
            title: 'Movie.chs.ass',
            url: 'https://d.pcs.baidu.example/movie.ass',
            language: 'zh-Hans',
            headers: {'Cookie': 'BDUSS=test'},
          ),
        ],
      );
      expect(builtBaidu.subtitles.single.title, 'Movie.chs.ass');
    });

    test('SourceManager preserves CatVod spider subtitles when play() returns a cloud share link', () async {
      SharedPreferences.setMockInitialValues({});
      final tmpDir = await Directory.systemTemp.createTemp('cupox_sub_test_');
      try {
        final storage = StorageService(supportDirectory: tmpDir);
        await storage.init();
        const site = SiteConfig(
          key: 'cat_sub_site',
          name: 'CatVod Test',
          apiUrl: 'https://spider.example/index.js',
          type: SiteType.catvodJs,
        );
        await storage.saveSites(const [site]);

        final panResolver = _StubPanResolver(
          storage: storage,
          streamToReturn: const PlayableStream(
            url: 'https://pan.example/video.mkv',
            title: '奥本海默',
            subtitles: [
              SubtitleTrack(
                title: 'pan.chs.srt',
                url: 'https://pan.example/sub1.srt',
                language: 'zh-Hans',
              ),
            ],
          ),
        );
        final catVod = _StubCatVodEngine(
          const CatVodPlayResult(
            url: 'https://pan.quark.cn/s/abc123456',
            subtitles: [
              SubtitleTrack(
                title: 'spider.ass',
                url: 'https://sub.example/spider.ass',
                language: 'zh-Hans',
                headers: {'Referer': 'https://sub.example/'},
              ),
              SubtitleTrack(
                title: 'duplicate.srt',
                url: 'https://pan.example/sub1.srt',
              ),
            ],
          ),
        );

        final manager = SourceManager(
          storage: storage,
          panResolver: panResolver,
          catvodJsEngine: catVod,
        );
        await manager.init();
        final resolved = await manager.resolveEpisodeStream(
          const PlayEpisode(
            name: '正片',
            url: 'vod_id_1',
            siteKey: 'cat_sub_site',
            playFlag: '夸克',
          ),
        );
        expect(resolved.subtitles, hasLength(2));
        expect(
          resolved.subtitles.map((s) => s.url).toList(),
          ['https://pan.example/sub1.srt', 'https://sub.example/spider.ass'],
        );
        expect(resolved.subtitles.last.headers['Referer'], 'https://sub.example/');
      } finally {
        await tmpDir.delete(recursive: true);
      }
    });
  });
}
