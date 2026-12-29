import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:flutter/services.dart';

import '../models/playback_models.dart';

class BonjourDiscoveredHost {
  const BonjourDiscoveredHost(this.host, this.name, this.type);
  final String host, name, type;
}

class AirPlayState {
  const AirPlayState({
    this.active = false,
    this.playing = false,
    this.position = Duration.zero,
    this.duration = Duration.zero,
    this.routeName = 'AirPlay 电视',
    this.failed = false,
    this.error = '',
    this.cancelled = false,
  });

  final bool active, playing, failed, cancelled;
  final Duration position, duration;
  final String routeName, error;
}

class IosNativeCastBridge {
  static final instance = IosNativeCastBridge();

  IosNativeCastBridge({MethodChannel? channel})
    : _channel =
          channel ??
          (!kIsWeb && Platform.isIOS
              ? const MethodChannel('com.cupox.cast/ios_native')
              : null) {
    _channel?.setMethodCallHandler(_receive);
  }

  final MethodChannel? _channel;
  final _hosts = StreamController<BonjourDiscoveredHost>.broadcast();
  final _states = StreamController<AirPlayState>.broadcast();
  Stream<BonjourDiscoveredHost> get bonjourHosts => _hosts.stream;
  Stream<AirPlayState> get airPlayStates => _states.stream;
  bool get available => _channel != null;

  Future<void> _receive(MethodCall call) async {
    final data = call.arguments as Map?;
    switch (call.method) {
      case 'onBonjourHost':
        _hosts.add(
          BonjourDiscoveredHost(
            data!['host'] as String,
            data['name'] ?? '',
            data['type'] ?? '',
          ),
        );
      case 'onAirPlayCancelled':
        _states.add(const AirPlayState(cancelled: true));
      case 'onAirPlayState':
        _states.add(
          AirPlayState(
            active: data!['active'] == true,
            playing: data['playing'] == true,
            position: Duration(milliseconds: data['positionMs'] ?? 0),
            duration: Duration(milliseconds: data['durationMs'] ?? 0),
            routeName: data['routeName'] ?? 'AirPlay 电视',
            failed: data['failed'] == true,
            error: data['error'] ?? '',
          ),
        );
    }
  }

  Future<void> _invoke(String method, [Map<String, Object>? args]) async {
    await _channel?.invokeMethod<void>(method, args);
  }

  Future<void> startBonjourDiscovery() => _invoke('startBonjourDiscovery');
  Future<void> stopBonjourDiscovery() => _invoke('stopBonjourDiscovery');
  Future<void> startAirPlay({
    required String url,
    Map<String, String> headers = const {},
    Duration position = Duration.zero,
  }) => _invoke('startAirPlay', {
    'url': url,
    'headers': headers,
    'positionMs': position.inMilliseconds,
  });
  Future<void> airPlayShowPicker() => _invoke('airPlayShowPicker');
  Future<void> airPlayPlay() => _invoke('airPlayPlay');
  Future<void> airPlayPause() => _invoke('airPlayPause');
  Future<void> airPlaySeek(Duration position) =>
      _invoke('airPlaySeek', {'positionMs': position.inMilliseconds});
  Future<void> airPlayStop() => _invoke('airPlayStop');
}

abstract final class AirPlayVariantSelector {
  static String _path(String url) =>
      (Uri.tryParse(url)?.path ?? url.split('?').first).toLowerCase();

  static bool isMkvStream(String url, {String? fileName}) =>
      _path(url).endsWith('.mkv') ||
      (fileName != null && fileName.trim().toLowerCase().endsWith('.mkv'));

  static bool _preferred(StreamVariant variant) =>
      variant.isTranscoded ||
      const ['.mp4', '.m3u8', '.m4v', '.mov'].any(_path(variant.url).endsWith);

  static bool isAirPlayCompatible(StreamVariant variant, {String? fileName}) =>
      !isMkvStream(variant.url) &&
      (_preferred(variant) || !isMkvStream('', fileName: fileName));

  static ({
    StreamVariant? variant,
    int index,
    bool switched,
    bool unsupportedMkv,
    String? hint,
  })
  selectForAirPlay(
    List<StreamVariant> variants, {
    required int selectedIndex,
    String? fileName,
  }) {
    bool compatible(StreamVariant v) =>
        isAirPlayCompatible(v, fileName: fileName);
    var index = selectedIndex;
    if (index < 0 || index >= variants.length || !compatible(variants[index])) {
      index = variants.indexWhere((v) => compatible(v) && _preferred(v));
      if (index < 0) index = variants.indexWhere(compatible);
    }
    return (
      variant: index < 0 ? null : variants[index],
      index: index,
      switched: index >= 0 && index != selectedIndex,
      unsupportedMkv: index < 0,
      hint: index < 0
          ? '当前片源为 MKV 原画，AirPlay 原生不支持；请切换「超清/转码」清晰度或使用下方 DLNA 投屏'
          : null,
    );
  }
}
