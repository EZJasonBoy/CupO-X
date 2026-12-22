import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:cupo_x/core/cloud/local_stream_proxy.dart';
import 'package:flutter_test/flutter_test.dart';

const _prefixes = {
  'png': [0x89, 0x50, 0x4e, 0x47, 13, 10, 26, 10],
  'jpeg': [0xff, 0xd8, 0xff, 0xe0, 0, 16, 0x4a, 0x46, 0x49, 0x46],
  'bmp': [0x42, 0x4d, 0x36, 0, 0, 0],
};

Uint8List _ts(int packets) {
  final bytes = Uint8List(packets * 188);
  for (var i = 0; i < packets; i++) {
    bytes[i * 188] = 0x47;
    bytes[i * 188 + 3] = 0x10 | (i % 16);
    bytes[i * 188 + 187] = i % 256;
  }
  return bytes;
}

String _rewrite(
  String body, {
  String base = 'https://example.invalid/v/main.m3u8',
}) => LocalStreamProxy.rewriteM3u8Playlist(
  body,
  Uri.parse(base),
  token: 'test',
  port: 8090,
);

String _target(String local, String route) {
  final uri = Uri.parse(local);
  expect(uri.origin, 'http://127.0.0.1:8090');
  expect(uri.path, route);
  expect(uri.queryParameters['token'], 'test');
  return utf8.decode(base64Url.decode(uri.queryParameters['u']!));
}

List<String> _urls(String body) => const LineSplitter()
    .convert(body)
    .where((l) => l.startsWith('http'))
    .toList();

void main() {
  group('HLS playlist rewriting', () {
    test(
      'resolves image extensions and extensionless segments with queries',
      () {
        const names = [
          'a.jpg',
          'b.jpeg',
          'c.png',
          'd.webp',
          'e.bmp',
          'f.gif',
          'g?q=1',
        ];
        final output = _rewrite(['#EXTM3U', ...names].join('\n'));
        expect(
          _urls(output).map((url) => _target(url, '/hls/seg')),
          names.map((name) => 'https://example.invalid/v/$name'),
        );
      },
    );

    test(
      'resolves successive masters, protocol-relative and absolute URLs',
      () {
        final master = _rewrite('''#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=2000
//cdn.example.invalid/dir/child.m3u8''');
        final child = _target(_urls(master).single, '/hls.m3u8');
        expect(child, 'https://cdn.example.invalid/dir/child.m3u8');
        final nested = _rewrite(
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000\n../low/list',
          base: child,
        );
        final media = _target(_urls(nested).single, '/hls.m3u8');
        expect(media, 'https://cdn.example.invalid/low/list');
        final output = _rewrite(
          '#EXTM3U\n1.ts\nhttp://example.invalid/2.ts',
          base: media,
        );
        expect(_urls(output).map((url) => _target(url, '/hls/seg')), [
          'https://cdn.example.invalid/low/1.ts',
          'http://example.invalid/2.ts',
        ]);
      },
    );

    test('keeps discontinuities and sequence for ordinary content', () {
      final output = _rewrite('''#EXTM3U
#EXT-X-MEDIA-SEQUENCE:10
#EXTINF:2,
one.ts
#EXT-X-DISCONTINUITY
#EXTINF:9,
two.ts''');
      expect(output, contains('#EXT-X-MEDIA-SEQUENCE:10'));
      expect(output, contains('\n#EXT-X-DISCONTINUITY\n'));
      expect(_urls(output).map((url) => _target(url, '/hls/seg')), [
        'https://example.invalid/v/one.ts',
        'https://example.invalid/v/two.ts',
      ]);
    });

    test('removing two ads advances only an existing valid sequence', () {
      for (final tag in ['', '10', '0', '-1', 'bad']) {
        final header = tag.isEmpty ? '' : '#EXT-X-MEDIA-SEQUENCE:$tag\n';
        final output = _rewrite('''#EXTM3U
$header#EXTINF:2,
/ads/one.jpg
#EXTINF:3,
/ad/two.ts
#EXT-X-DISCONTINUITY
#EXTINF:8,
show.ts''');
        expect(
          _target(_urls(output).single, '/hls/seg'),
          'https://example.invalid/v/show.ts',
        );
        expect(output, isNot(contains('DISCONTINUITY')));
        if (tag.isEmpty) {
          expect(output, isNot(contains('MEDIA-SEQUENCE')));
        } else {
          final expected = const {'10': '12', '0': '2'}[tag] ?? tag;
          expect(output, contains('#EXT-X-MEDIA-SEQUENCE:$expected\n'));
        }
      }
    });

    test('only rewrites HTTP(S) KEY, MAP and MEDIA attributes', () {
      const inline = '''#EXTM3U
#EXT-X-KEY:METHOD=AES-128,URI="data:text/plain;base64,QUJDRA=="
#EXT-X-MAP:URI="data:application/octet-stream;base64,QQ=="
#EXT-X-MEDIA:TYPE=AUDIO,URI="skd://example.invalid/audio"''';
      expect(_rewrite(inline), inline);
      final output = _rewrite('''#EXTM3U
#EXT-X-KEY:METHOD=AES-128,URI="key"
#EXT-X-MAP:URI="http://example.invalid/init.mp4"
#EXT-X-MEDIA:TYPE=AUDIO,URI="//example.invalid/audio"''');
      final urls = RegExp(r'URI="([^"]+)"')
          .allMatches(output)
          .map((m) => m[1]!)
          .toList();
      expect(_target(urls[0], '/hls/seg'), 'https://example.invalid/v/key');
      expect(_target(urls[1], '/hls/seg'), 'http://example.invalid/init.mp4');
      expect(_target(urls[2], '/hls.m3u8'), 'https://example.invalid/audio');
    });
  });

  group('TS prefix detection', () {
    test(
      'accepts four complete packets and checks the fifth sync if present',
      () {
        for (final prefix in _prefixes.values) {
          for (final count in [4, 5, 40]) {
            final ts = _ts(count);
            final raw = Uint8List.fromList([...prefix, ...ts]);
            final result = LocalStreamProxy.stripCamouflageTsSegment(raw);
            expect(result.strippedBytes, prefix.length);
            expect(result.bytes, orderedEquals(ts));
          }
        }
      },
    );

    test(
      'keeps normal TS, keys, fMP4, ciphertext and false syncs untouched',
      () {
        final random = Random(31);
        for (final bytes in [
          _ts(32),
          Uint8List(16),
          Uint8List.fromList([
            0,
            0,
            0,
            16,
            ...ascii.encode('ftypisom'),
            0,
            0,
            0,
            0,
            ..._ts(6),
          ]),
          Uint8List.fromList(List.generate(8192, (_) => random.nextInt(256))),
          Uint8List.fromList([1, ..._ts(4), 0]),
          Uint8List.fromList([1, ..._ts(3), 0x47]),
        ]) {
          final result = LocalStreamProxy.stripCamouflageTsSegment(bytes);
          expect(result.strippedBytes, 0);
          expect(result.bytes, same(bytes));
        }
      },
    );
  });

  for (final image in _prefixes.entries) {
    final type = image.key;
    test(
      '$type first segment streams and second comes from prefetch',
      () async {
        final first = _ts(type == 'bmp' ? 4 : 80);
        final second = _ts(36);
        final requests = <String, int>{};
        final fixture = await _serve(['first.$type', 'second.$type'], (
          request,
        ) async {
          final name = request.uri.pathSegments.last;
          requests.update(name, (n) => n + 1, ifAbsent: () => 1);
          final body = name == 'first.$type' ? first : second;
          final response = request.response;
          response.headers.set(HttpHeaders.contentTypeHeader, 'image/$type');
          response.contentLength = image.value.length + body.length;
          response.add(image.value);
          await response.flush();
          response.add(body);
        });

        Future<void> check(int index, Uint8List expected) async {
          final response = await fixture.get(index);
          expect(response.statusCode, HttpStatus.ok);
          expect(response.headers.contentType?.mimeType, 'video/mp2t');
          expect(response.contentLength, expected.length);
          expect(await _read(response), orderedEquals(expected));
        }

        await check(0, first);
        expect(fixture.stats.hlsCacheHits, 0);
        // Wait for the cache insertion itself, so the next GET cannot join an in-flight transfer.
        final deadline = Stopwatch()..start();
        while (fixture.stats.hlsCacheBytes == 0 &&
            deadline.elapsed < const Duration(seconds: 3)) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
        expect(fixture.stats.hlsCacheBytes, second.length);
        await check(1, second);
        expect(fixture.stats.hlsCacheHits, 1);
        expect(requests, {'first.$type': 1, 'second.$type': 1});
      },
    );
  }

  test('without cache, only plain GET 200 strips a TS prefix', () async {
    final ts = _ts(50);
    final raw = [..._prefixes['png']!, ...ts];
    final fixture = await _serve(['a.png', 'error.png', 'key'], (
      request,
    ) async {
      final response = request.response;
      final name = request.uri.pathSegments.last;
      final key = name == 'key';
      if (name == 'error.png') response.statusCode = HttpStatus.notFound;
      final bytes = key ? Uint8List(16) : raw;
      response.headers.set(
        HttpHeaders.contentTypeHeader,
        key ? 'application/octet-stream' : 'image/png',
      );
      response.contentLength = bytes.length;
      response.add(bytes);
    }, cacheBytes: 0);

    final plain = await fixture.get(0);
    expect(plain.contentLength, ts.length);
    expect(await _read(plain), orderedEquals(ts));
    // Upstream may ignore Range and send 200. Preserve the requested byte layout.
    final range = await fixture.get(0, range: 'bytes=0-');
    expect(range.headers.contentType?.mimeType, 'image/png');
    expect(await _read(range), orderedEquals(raw));
    final head = await fixture.get(0, method: 'HEAD');
    expect(head.contentLength, raw.length);
    expect(head.headers.contentType?.mimeType, 'image/png');
    expect(await _read(head), isEmpty);
    final error = await fixture.get(1);
    expect(error.statusCode, HttpStatus.notFound);
    expect(await _read(error), orderedEquals(raw));
    final key = await fixture.get(2);
    expect(key.headers.contentType?.mimeType, 'application/octet-stream');
    expect(await _read(key), orderedEquals(Uint8List(16)));
  });
}

Future<Uint8List> _read(HttpClientResponse response) async {
  final builder = BytesBuilder(copy: false);
  await for (final chunk in response) {
    builder.add(chunk);
  }
  return builder.takeBytes();
}

class _Fixture {
  _Fixture(this.proxy, this.playlist, this.client, this.segments);
  final LocalStreamProxy proxy;
  final Uri playlist;
  final HttpClient client;
  final List<String> segments;

  ProxyStreamStats get stats =>
      proxy.getStats(playlist.queryParameters['token']);

  Future<HttpClientResponse> get(
    int index, {
    String method = 'GET',
    String? range,
  }) async {
    final request = await client.openUrl(method, Uri.parse(segments[index]));
    if (range != null) request.headers.set(HttpHeaders.rangeHeader, range);
    return request.close();
  }
}

Future<_Fixture> _serve(
  List<String> names,
  Future<void> Function(HttpRequest) serveSegment, {
  int? cacheBytes,
}) async {
  final upstream = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
  addTearDown(() => upstream.close(force: true));
  upstream.listen((request) async {
    if (request.uri.path == '/index.m3u8') {
      request.response.writeln('#EXTM3U');
      for (final name in names) {
        request.response.writeln('#EXTINF:4,\n$name');
      }
      request.response.writeln('#EXT-X-ENDLIST');
    } else {
      await serveSegment(request);
    }
    await request.response.close();
  });
  final proxy = LocalStreamProxy(hlsCacheMaxBytes: cacheBytes);
  addTearDown(proxy.dispose);
  final playlist = await proxy.registerStream(
    upstreamUrl: 'http://127.0.0.1:${upstream.port}/index.m3u8',
    headers: const {'User-Agent': 'HLS offline test'},
  );
  expect(playlist.path, '/hls.m3u8');
  final client = HttpClient()..findProxy = (_) => 'DIRECT';
  addTearDown(() => client.close(force: true));
  final response = await (await client.getUrl(playlist)).close();
  expect(response.statusCode, HttpStatus.ok);
  final urls = _urls(await utf8.decodeStream(response));
  expect(urls, hasLength(names.length));
  for (final url in urls) {
    expect(Uri.parse(url).path, '/hls/seg');
  }
  return _Fixture(proxy, playlist, client, urls);
}
