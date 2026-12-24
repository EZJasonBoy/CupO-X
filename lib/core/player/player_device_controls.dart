import 'package:flutter/services.dart';

/// Zero-dependency native bridge for mobile player brightness and system media
/// volume adjustments (`com.cupo.x/player_controls`).
///
/// All calls fail silently on unsupported platforms (desktop/web), simulators,
/// or headless test environments so playback never throws uncaught exceptions.
class PlayerDeviceControls {
  const PlayerDeviceControls({
    MethodChannel? channel,
  }) : _channel = channel ?? defaultChannel;

  static const String channelName = 'com.cupo.x/player_controls';
  static const MethodChannel defaultChannel = MethodChannel(channelName);

  final MethodChannel _channel;

  Future<void> setKeepScreenOn(bool enabled) async {
    try {
      await _channel.invokeMethod<void>('setKeepScreenOn', {'enabled': enabled});
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  Future<bool> requestAudioFocus() async {
    try {
      return await _channel.invokeMethod<bool>('requestAudioFocus') ?? false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  Future<void> abandonAudioFocus() async {
    try {
      await _channel.invokeMethod<void>('abandonAudioFocus');
    } on MissingPluginException {
      return;
    } on PlatformException {
      return;
    }
  }

  void setAudioFocusLostHandler(void Function({required bool isTransient})? handler) {
    _channel.setMethodCallHandler(
      handler == null
          ? null
          : (call) async {
              if (call.method == 'onAudioFocusLost') {
                final args = call.arguments;
                handler(isTransient: args is Map && args['transient'] == true);
              }
            },
    );
  }

  /// Prepares the native side for an active playback session (e.g. attaching
  /// a hidden `MPVolumeView` on iOS to suppress the system volume HUD).
  Future<void> beginSession() async {
    try {
      await _channel.invokeMethod<void>('beginSession');
    } catch (_) {
      // Graceful silent fallback when channel is unavailable.
    }
  }

  /// Releases session-scoped native resources (e.g. detaching iOS hidden
  /// `MPVolumeView`) without throwing.
  Future<void> endSession() async {
    try {
      await _channel.invokeMethod<void>('endSession');
    } catch (_) {
      // Graceful silent fallback when channel is unavailable.
    }
  }

  /// Returns current screen brightness in `[0.0, 1.0]`, or `null` when
  /// unavailable.
  Future<double?> getBrightness() async {
    try {
      final raw = await _channel.invokeMethod<num>('getBrightness');
      if (raw == null || !raw.isFinite) return null;
      return raw.toDouble().clamp(0.0, 1.0);
    } catch (_) {
      return null;
    }
  }

  /// Sets screen brightness in `[0.0, 1.0]`.
  Future<void> setBrightness(double brightness) async {
    final clamped = brightness.isFinite ? brightness.clamp(0.0, 1.0) : 0.5;
    try {
      await _channel.invokeMethod<void>('setBrightness', {
        'brightness': clamped,
      });
    } catch (_) {
      // Graceful silent fallback when channel is unavailable.
    }
  }

  /// Restores screen brightness on exiting the player:
  /// - Android resets window `screenBrightness` to `BRIGHTNESS_OVERRIDE_NONE` (`-1f`).
  /// - iOS restores [restoreBrightness] (captured before entering the player).
  Future<void> resetBrightness({double? restoreBrightness}) async {
    try {
      final args = <String, Object?>{};
      if (restoreBrightness != null && restoreBrightness.isFinite) {
        args['brightness'] = restoreBrightness.clamp(0.0, 1.0);
      }
      await _channel.invokeMethod<void>(
        'resetBrightness',
        args.isEmpty ? null : args,
      );
    } catch (_) {
      // Graceful silent fallback when channel is unavailable.
    }
  }

  /// Returns current system media output volume in `[0.0, 1.0]`, or `null`
  /// when unavailable.
  Future<double?> getVolume() async {
    try {
      final raw = await _channel.invokeMethod<num>('getVolume');
      if (raw == null || !raw.isFinite) return null;
      return raw.toDouble().clamp(0.0, 1.0);
    } catch (_) {
      return null;
    }
  }

  /// Sets system media output volume in `[0.0, 1.0]` without popping the OS
  /// volume HUD.
  Future<void> setVolume(double volume) async {
    final clamped = volume.isFinite ? volume.clamp(0.0, 1.0) : 0.5;
    try {
      await _channel.invokeMethod<void>('setVolume', {
        'volume': clamped,
      });
    } catch (_) {
      // Graceful silent fallback when channel is unavailable.
    }
  }
}
