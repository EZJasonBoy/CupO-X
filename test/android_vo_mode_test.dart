import 'package:cupo_x/core/player/mpv_error_classifier.dart';
import 'package:cupo_x/core/storage/storage_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';

const _embed = 'mediacodec_embed';

Map<String, String> _properties(
  bool hardware,
  String mode, {
  bool android = true,
}) => MpvNativeConfig.buildProperties(
  cacheSecs: 20,
  demuxerMaxBytes: 32,
  demuxerBackBytes: 8,
  streamBufferBytes: 512,
  hardwareDecode: hardware,
  isAndroid: android,
  androidVideoOutput: mode,
  aspectOverride: '-1',
  keepAspect: 'yes',
  panscan: '0',
);

void main() {
  test(
    'storage persists only exact Android VO values and defaults to GPU',
    () async {
      const key = 'cupox.player.android_video_output_mode';
      SharedPreferences.setMockInitialValues({});
      final prefs = await SharedPreferences.getInstance();
      final storage = StorageService(preferences: prefs);
      expect(storage.androidVideoOutputMode, 'gpu');
      for (final mode in [_embed, 'gpu']) {
        await storage.setAndroidVideoOutputMode(mode);
        await prefs.reload();
        expect(StorageService(preferences: prefs).androidVideoOutputMode, mode);
      }
      await prefs.setString(key, 'unknown');
      expect(storage.androidVideoOutputMode, 'gpu');
      await prefs.setInt(key, 1);
      expect(storage.androidVideoOutputMode, 'gpu');
      await storage.setAndroidVideoOutputMode('invalid');
      expect(prefs.getString(key), 'gpu');
    },
  );

  test('Android VO selection has a safe default and normalizes mpv input', () {
    expect(MpvNativeConfig.preferredVo(isAndroid: true), 'gpu');
    expect(MpvNativeConfig.normalizeAndroidVideoOutput(null), 'gpu');
    expect(
      MpvNativeConfig.preferredVo(isAndroid: true, androidVideoOutput: 'bad'),
      'gpu',
    );
    expect(
      MpvNativeConfig.preferredVo(
        isAndroid: true,
        androidVideoOutput: ' MEDIACODEC_EMBED ',
      ),
      _embed,
    );
  });

  for (final hardware in [true, false]) {
    test(
      'Android GPU uses dumb mode only for software decode (hardware=$hardware)',
      () {
        final gpu = _properties(hardware, 'gpu');
        final expected = hardware ? 'mediacodec,mediacodec-copy' : 'no';
        expect(
          MpvNativeConfig.preferredHwdec(
            hardwareDecode: hardware,
            isAndroid: true,
          ),
          expected,
        );
        expect(gpu['hwdec'], expected);
        for (final key in ['scale', 'dscale', 'cscale']) {
          expect(gpu[key], 'bilinear');
        }
        expect(gpu['dither-depth'], 'no');
        expect(gpu['framedrop'], 'vo');
        expect(gpu['gpu-dumb-mode'], hardware ? isNull : 'yes');
        expect(_properties(hardware, 'invalid'), gpu);
      },
    );

    test('Android direct output requires MediaCodec (hardware=$hardware)', () {
      expect(
        MpvNativeConfig.preferredVo(
          isAndroid: true,
          androidVideoOutput: _embed,
        ),
        _embed,
      );
      expect(
        MpvNativeConfig.preferredHwdec(
          hardwareDecode: hardware,
          isAndroid: true,
          androidVideoOutput: _embed,
        ),
        'mediacodec',
      );
      final direct = _properties(hardware, _embed);
      expect(direct['hwdec'], 'mediacodec');
      for (final key in [
        'scale',
        'dscale',
        'cscale',
        'dither-depth',
        'gpu-dumb-mode',
      ]) {
        expect(direct, isNot(contains(key)));
      }
    });

    test(
      'non-Android ignores Android VO and preserves property order (hardware=$hardware)',
      () {
        final original = _properties(hardware, 'gpu', android: false);
        final other = _properties(hardware, _embed, android: false);
        expect(
          MpvNativeConfig.preferredVo(
            isAndroid: false,
            androidVideoOutput: _embed,
          ),
          isNull,
        );
        expect(other['hwdec'], hardware ? 'auto-safe' : 'no');
        expect(other, original);
        expect(other.keys, orderedEquals(original.keys));
      },
    );
  }

  test('render diagnostics require a render segment and warning or higher', () {
    const record = MpvRenderDiagnostics.shouldRecordDiagnosticLog;
    for (final prefix in [
      'vo',
      'vo/gpu',
      ' EGL ',
      'vd:mediacodec',
      'mediacodec_embed',
      'vd-lavc',
      'gl gpu',
    ]) {
      for (final level in ['warn', ' WARNING ', 'error', 'fatal']) {
        expect(record(prefix: prefix, level: level), isTrue);
      }
    }
    for (final prefix in ['volume', 'dvd', 'stream', 'gpu2', 'lavc']) {
      expect(record(prefix: prefix, level: 'fatal'), isFalse);
    }
    for (final level in ['info', 'debug', 'trace']) {
      expect(record(prefix: 'vo/gpu', level: level), isFalse);
    }
  });

  test(
    'diagnostics remove paths, URLs, addresses and credentials before clipping',
    () {
      String log(String text) => MpvRenderDiagnostics.formatDiagnosticLog(
        prefix: 'vo/gpu',
        level: 'warn',
        text: text,
      );
      for (final input in [
        '/private/media folder/hidden.mkv',
        r'C:\hidden folder\video.mp4',
        'https://hidden.invalid/video',
        '192.0.2.10',
        'token=hidden',
        'Authorization: Bearer hidden',
      ]) {
        final line = log('EGL   failed\n$input');
        expect(line, startsWith('vo/gpu warn EGL failed '));
        expect(
          line,
          isNot(contains(RegExp(r'hidden|private|video|192\.0\.2|\n'))),
        );
      }
      expect(log('x' * 500).length, lessThanOrEqualTo(120));
    },
  );

  test(
    'first video parameters produce a short snapshot with only safe fields',
    () {
      expect(
        MpvRenderDiagnostics.formatRenderSnapshot(
          configuredVo: 'gpu',
          currentVo: 'gpu',
          configuredHwdec: 'mediacodec,mediacodec-copy',
          currentHwdec: 'mediacodec',
          width: 1920,
          height: 1080,
          pixelFormat: 'nv12',
          hwPixelFormat: 'mediacodec',
        ),
        'vo=gpu(cur=gpu) hwdec=mediacodec,mediacodec-copy(cur=mediacodec) 1920x1080 pix=nv12/mediacodec',
      );
      expect(
        MpvRenderDiagnostics.formatRenderSnapshot(
          configuredVo: _embed,
          configuredHwdec: 'mediacodec',
          currentVo: '/private/file',
          pixelFormat: 'token=hidden',
        ),
        'vo=mediacodec_embed(cur=?) hwdec=mediacodec(cur=?) ?x? pix=?/?',
      );
    },
  );
}
