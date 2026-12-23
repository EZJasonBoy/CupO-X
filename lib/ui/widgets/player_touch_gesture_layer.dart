import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/gestures.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/player/player_device_controls.dart';
import '../../core/utils/device_profile.dart';
import '../theme/cupo_theme.dart';

/// Active indicator shown in the centered Netflix-style mobile gesture HUD.
enum PlayerGestureHudType {
  brightness,
  volume,
  seek,
}

enum _TouchDragAxis {
  none,
  undecided,
  ignored,
  brightness,
  volume,
  horizontal,
}

/// Mobile / tablet touch gesture overlay for [PlayerPage] (both VOD and Live):
/// - Left-half vertical swipe adjusts screen brightness (~60% height = 0%→100%).
/// - Right-half vertical swipe adjusts system volume (~60% height = 0%→100%).
/// - Ignores touches starting in top (`>=44pt`) or bottom (`>=36pt`) system
///   edge exclusion zones to prevent conflicts with Control Center / Home bar.
/// - Enforces strict direction lock so horizontal swipes never trigger
///   brightness/volume (and optionally scrubs VOD progress cleanly).
/// - Completely inactive on desktop (macOS/Windows/Linux) and Android TV so
///   mouse & D-Pad experiences remain untouched.
class PlayerTouchGestureLayer extends StatefulWidget {
  const PlayerTouchGestureLayer({
    super.key,
    required this.onTap,
    required this.onDoubleTapDown,
    this.locked = false,
    this.allowLongPressSpeed = false,
    this.onLongPressSpeedStart,
    this.onLongPressSpeedEnd,
    this.onHorizontalSeekStart,
    this.deviceControls = const PlayerDeviceControls(),
    this.allowHorizontalSeek = false,
    this.currentPosition = Duration.zero,
    this.totalDuration = Duration.zero,
    this.onHorizontalSeekCommit,
  }) : readProgress = null;

  const PlayerTouchGestureLayer.realtime({
    super.key,
    required this.onTap,
    required this.onDoubleTapDown,
    this.locked = false,
    this.allowLongPressSpeed = false,
    this.onLongPressSpeedStart,
    this.onLongPressSpeedEnd,
    this.onHorizontalSeekStart,
    required this.allowHorizontalSeek,
    required this.onHorizontalSeekCommit,
    required this.readProgress,
  })  : deviceControls = const PlayerDeviceControls(),
        currentPosition = Duration.zero,
        totalDuration = Duration.zero;

  final (Duration, Duration) Function()? readProgress;

  /// Minimum top edge exclusion height (logical px) for Control Center / status bar.
  static const double minTopSafeMargin = 44.0;

  /// Minimum bottom edge exclusion height (logical px) for Home indicator / gesture nav.
  static const double minBottomSafeMargin = 36.0;

  /// Fraction of player height covering a full `0% -> 100%` adjustment.
  static const double fullRangeHeightFactor = 0.60;

  /// Hold duration before fading the centered HUD capsule after release.
  static const Duration hudFadeDelay = Duration(milliseconds: 700);

  static const double _directionLockSlop = 8.0;
  static const double _verticalDominanceRatio = 1.15;

  final bool locked;
  final bool allowLongPressSpeed;
  final VoidCallback? onLongPressSpeedStart;
  final VoidCallback? onLongPressSpeedEnd;
  final VoidCallback? onHorizontalSeekStart;
  final VoidCallback onTap;
  final GestureTapDownCallback onDoubleTapDown;
  final PlayerDeviceControls deviceControls;
  final bool allowHorizontalSeek;
  final Duration currentPosition;
  final Duration totalDuration;
  final ValueChanged<Duration>? onHorizontalSeekCommit;

  @override
  State<PlayerTouchGestureLayer> createState() =>
      _PlayerTouchGestureLayerState();
}

class _PlayerTouchGestureLayerState extends State<PlayerTouchGestureLayer>
    with WidgetsBindingObserver {
  bool _isLongPressSpeedActive = false;
  bool _sessionStarted = false;
  double? _initialBrightness;
  bool _didModifyBrightness = false;
  bool _brightnessSuspendedForBackground = false;

  double _currentBrightness = 0.5;
  double _currentVolume = 0.5;

  Size _viewportSize = Size.zero;
  _TouchDragAxis _activeAxis = _TouchDragAxis.none;
  Offset? _dragStartPos;
  double _accumDx = 0;
  double _accumDy = 0;

  // Horizontal VOD seek preview state
  bool _isHorizontalSeeking = false;
  int _seekDurationMs = 0;
  int _seekBaseMs = 0;
  int _seekTargetMs = 0;

  // Centered Netflix-style HUD state
  PlayerGestureHudType _hudType = PlayerGestureHudType.brightness;
  double _hudValue = 0.5;
  bool _hudVisible = false;
  Timer? _hudFadeTimer;

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    if (!_sessionStarted && CupoDeviceProfile.isMobileTouch(context)) {
      _sessionStarted = true;
      unawaited(_initMobileSession());
    }
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_sessionStarted) return;
    switch (state) {
      case AppLifecycleState.inactive:
      case AppLifecycleState.paused:
      case AppLifecycleState.hidden:
      case AppLifecycleState.detached:
        if (_didModifyBrightness && !_brightnessSuspendedForBackground) {
          _brightnessSuspendedForBackground = true;
          unawaited(
            widget.deviceControls.resetBrightness(
              restoreBrightness: _initialBrightness,
            ),
          );
        }
      case AppLifecycleState.resumed:
        unawaited(_handleAppResumed());
    }
  }

  Future<void> _handleAppResumed() async {
    final wasSuspended = _brightnessSuspendedForBackground;
    _brightnessSuspendedForBackground = false;

    final sampled = await widget.deviceControls.getBrightness();
    if (!mounted || _brightnessSuspendedForBackground) return;
    if (sampled != null) {
      // Refresh baseline to respect any brightness changes made outside the
      // app (e.g. Control Center / Quick Settings) while backgrounded.
      _initialBrightness = sampled;
      if (!_didModifyBrightness && _activeAxis != _TouchDragAxis.brightness) {
        _currentBrightness = sampled;
      }
    }

    if (wasSuspended && _didModifyBrightness) {
      await widget.deviceControls.setBrightness(_currentBrightness);
    }
  }

  Future<void> _initMobileSession() async {
    await widget.deviceControls.beginSession();
    final results = await Future.wait<double?>([
      widget.deviceControls.getBrightness(),
      widget.deviceControls.getVolume(),
    ]);
    if (!mounted) return;
    final brightness = results[0];
    final volume = results[1];
    if (brightness != null) {
      _initialBrightness ??= brightness;
      if (_activeAxis != _TouchDragAxis.brightness) {
        _currentBrightness = brightness;
      }
    }
    if (volume != null && _activeAxis != _TouchDragAxis.volume) {
      _currentVolume = volume;
    }
  }

  Future<void> _refreshBaselinesBeforeLock() async {
    final results = await Future.wait<double?>([
      widget.deviceControls.getBrightness(),
      widget.deviceControls.getVolume(),
    ]);
    if (!mounted) return;
    // Never overwrite values once the user has already locked into a drag.
    if (_activeAxis != _TouchDragAxis.undecided &&
        _activeAxis != _TouchDragAxis.none) {
      return;
    }
    final brightness = results[0];
    final volume = results[1];
    if (brightness != null) {
      _initialBrightness ??= brightness;
      _currentBrightness = brightness;
    }
    if (volume != null) {
      _currentVolume = volume;
    }
  }

  @override
  void dispose() {
    if (_isLongPressSpeedActive) widget.onLongPressSpeedEnd?.call();
    WidgetsBinding.instance.removeObserver(this);
    _hudFadeTimer?.cancel();
    if (_sessionStarted) {
      if (_didModifyBrightness && !_brightnessSuspendedForBackground) {
        unawaited(
          widget.deviceControls.resetBrightness(
            restoreBrightness: _initialBrightness,
          ),
        );
      }
      unawaited(widget.deviceControls.endSession());
    }
    super.dispose();
  }

  bool _insideGestureArea(Offset pos) {
    final height = _viewportSize.height;
    final mediaPadding = MediaQuery.paddingOf(context);
    final topSafe = math.max(
      PlayerTouchGestureLayer.minTopSafeMargin,
      mediaPadding.top,
    );
    final bottomSafe = math.max(
      PlayerTouchGestureLayer.minBottomSafeMargin,
      mediaPadding.bottom,
    );
    return pos.dy >= topSafe && pos.dy <= height - bottomSafe;
  }

  void _startSpeed(LongPressStartDetails details) {
    if (!_insideGestureArea(details.localPosition)) return;
    setState(() => _isLongPressSpeedActive = true);
    widget.onLongPressSpeedStart?.call();
  }

  void _endSpeed() {
    if (!_isLongPressSpeedActive) return;
    setState(() => _isLongPressSpeedActive = false);
    widget.onLongPressSpeedEnd?.call();
  }

  @override
  void didUpdateWidget(PlayerTouchGestureLayer oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.locked || !widget.allowLongPressSpeed) _endSpeed();
  }

  void _handlePanDown(DragDownDetails details) {
    final pos = details.localPosition;
    _dragStartPos = pos;
    _accumDx = 0;
    _accumDy = 0;
    _isHorizontalSeeking = false;

    if (!_insideGestureArea(pos)) {
      _activeAxis = _TouchDragAxis.ignored;
      return;
    }

    _activeAxis = _TouchDragAxis.undecided;
    unawaited(_refreshBaselinesBeforeLock());
  }

  void _handlePanUpdate(DragUpdateDetails details) {
    if (_activeAxis == _TouchDragAxis.ignored ||
        _activeAxis == _TouchDragAxis.none) {
      return;
    }

    _accumDx += details.delta.dx;
    _accumDy += details.delta.dy;

    if (_activeAxis == _TouchDragAxis.undecided) {
      final absDx = _accumDx.abs();
      final absDy = _accumDy.abs();
      if (absDx < PlayerTouchGestureLayer._directionLockSlop &&
          absDy < PlayerTouchGestureLayer._directionLockSlop) {
        return;
      }

      if (absDy > absDx * PlayerTouchGestureLayer._verticalDominanceRatio) {
        final startX = _dragStartPos?.dx ?? details.localPosition.dx;
        final isLeftHalf = startX < (_viewportSize.width * 0.5);
        _activeAxis =
            isLeftHalf ? _TouchDragAxis.brightness : _TouchDragAxis.volume;
        _applyVerticalDelta(_accumDy);
      } else {
        _activeAxis = _TouchDragAxis.horizontal;
        final (position, duration) = widget.readProgress?.call() ??
            (widget.currentPosition, widget.totalDuration);
        if (widget.allowHorizontalSeek &&
            duration.inMilliseconds > 0 &&
            widget.onHorizontalSeekCommit != null) {
          _isHorizontalSeeking = true;
          widget.onHorizontalSeekStart?.call();
          _seekBaseMs = position.inMilliseconds;
          _seekDurationMs = duration.inMilliseconds;
          _seekTargetMs = _seekBaseMs;
          _applyHorizontalDelta(_accumDx);
        }
      }
      return;
    }

    if (_activeAxis == _TouchDragAxis.brightness ||
        _activeAxis == _TouchDragAxis.volume) {
      _applyVerticalDelta(details.delta.dy);
    } else if (_activeAxis == _TouchDragAxis.horizontal &&
        _isHorizontalSeeking) {
      _applyHorizontalDelta(details.delta.dx);
    }
  }

  void _applyVerticalDelta(double dy) {
    final travel = math.max(
      120.0,
      _viewportSize.height * PlayerTouchGestureLayer.fullRangeHeightFactor,
    );
    final deltaFraction = -dy / travel;

    _hudFadeTimer?.cancel();
    if (_activeAxis == _TouchDragAxis.brightness) {
      final next = (_currentBrightness + deltaFraction).clamp(0.0, 1.0);
      _currentBrightness = next;
      _didModifyBrightness = true;
      _brightnessSuspendedForBackground = false;
      unawaited(widget.deviceControls.setBrightness(next));
      setState(() {
        _hudType = PlayerGestureHudType.brightness;
        _hudValue = next;
        _hudVisible = true;
      });
    } else if (_activeAxis == _TouchDragAxis.volume) {
      final next = (_currentVolume + deltaFraction).clamp(0.0, 1.0);
      _currentVolume = next;
      unawaited(widget.deviceControls.setVolume(next));
      setState(() {
        _hudType = PlayerGestureHudType.volume;
        _hudValue = next;
        _hudVisible = true;
      });
    }
  }

  void _applyHorizontalDelta(double dx) {
    final totalMs = _seekDurationMs;
    if (totalMs <= 0) return;
    final width = math.max(240.0, _viewportSize.width);
    // Full screen width scrubs up to 180s (or full duration if shorter).
    final spanMs = math.min(totalMs, 180000);
    final deltaMs = (dx / width * spanMs).round();
    final nextMs = (_seekTargetMs + deltaMs).clamp(0, totalMs);
    _seekTargetMs = nextMs;
    _hudFadeTimer?.cancel();
    setState(() {
      _hudType = PlayerGestureHudType.seek;
      _hudValue = nextMs / totalMs;
      _hudVisible = true;
    });
  }

  void _finishPan({required bool commitSeek}) {
    final wasSeeking =
        _activeAxis == _TouchDragAxis.horizontal && _isHorizontalSeeking;
    final targetMs = _seekTargetMs;

    _activeAxis = _TouchDragAxis.none;
    _isHorizontalSeeking = false;
    _dragStartPos = null;
    _accumDx = 0;
    _accumDy = 0;

    if (wasSeeking && commitSeek) {
      widget.onHorizontalSeekCommit?.call(Duration(milliseconds: targetMs));
    }

    if (_hudVisible) {
      _hudFadeTimer?.cancel();
      _hudFadeTimer = Timer(PlayerTouchGestureLayer.hudFadeDelay, () {
        if (mounted) {
          setState(() => _hudVisible = false);
        }
      });
    }
  }

  IconData _hudIcon() {
    switch (_hudType) {
      case PlayerGestureHudType.brightness:
        if (_hudValue < 0.34) return Icons.brightness_low_rounded;
        if (_hudValue < 0.67) return Icons.brightness_medium_rounded;
        return Icons.brightness_high_rounded;
      case PlayerGestureHudType.volume:
        if (_hudValue <= 0.005) return Icons.volume_off_rounded;
        if (_hudValue < 0.5) return Icons.volume_down_rounded;
        return Icons.volume_up_rounded;
      case PlayerGestureHudType.seek:
        return _seekTargetMs >= _seekBaseMs
            ? Icons.fast_forward_rounded
            : Icons.fast_rewind_rounded;
    }
  }

  @override
  Widget build(BuildContext context) {
    final enableMobileTouch = !widget.locked && CupoDeviceProfile.isMobileTouch(context);
    final allowSpeed = enableMobileTouch && widget.allowLongPressSpeed;

    return LayoutBuilder(
      builder: (_, constraints) {
        _viewportSize = constraints.biggest;
        return Stack(
          fit: StackFit.expand,
          children: [
            GestureDetector(
              key: const ValueKey('player_touch_gesture_detector'),
              behavior: HitTestBehavior.translucent,
              dragStartBehavior: DragStartBehavior.down,
              onTap: widget.onTap,
              onDoubleTapDown: widget.locked ? null : widget.onDoubleTapDown,
              onLongPressStart: allowSpeed ? _startSpeed : null,
              onLongPressEnd: allowSpeed ? (_) => _endSpeed() : null,
              onLongPressCancel: allowSpeed ? _endSpeed : null,
              onPanDown: enableMobileTouch ? _handlePanDown : null,
              onPanUpdate: enableMobileTouch ? _handlePanUpdate : null,
              onPanEnd: enableMobileTouch
                  ? (_) => _finishPan(commitSeek: true)
                  : null,
              onPanCancel: enableMobileTouch
                  ? () => _finishPan(commitSeek: false)
                  : null,
            ),
            if (_isLongPressSpeedActive)
              IgnorePointer(
                child: SafeArea(
                  child: Align(
                    alignment: Alignment.topCenter,
                    child: Container(
                      key: const Key('player_long_press_speed_capsule'),
                      margin: const EdgeInsets.only(top: 14),
                      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
                      decoration: BoxDecoration(
                        color: const Color(0xCC0A0B0E),
                        borderRadius: BorderRadius.circular(24),
                      ),
                      child: const Text(
                        '2.0x 倍速播放中',
                        style: TextStyle(color: Colors.white, fontSize: 13),
                      ),
                    ),
                  ),
                ),
              ),
            if (enableMobileTouch)
              IgnorePointer(
                child: Center(
                  child: AnimatedOpacity(
                    key: const ValueKey('player_gesture_hud_opacity'),
                    opacity: _hudVisible ? 1.0 : 0.0,
                    duration: const Duration(milliseconds: 220),
                    curve: Curves.easeOutCubic,
                    child: _buildHudCapsule(),
                  ),
                ),
              ),
          ],
        );
      },
    );
  }

  Widget _buildHudCapsule() {
    if (_hudType == PlayerGestureHudType.seek) {
      final deltaSec = ((_seekTargetMs - _seekBaseMs) / 1000).round();
      final deltaText = deltaSec >= 0 ? '+${deltaSec}s' : '${deltaSec}s';
      return Container(
        key: const ValueKey('player_gesture_hud_seek'),
        padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 11),
        decoration: BoxDecoration(
          color: const Color(0xDD0A0B0E),
          borderRadius: BorderRadius.circular(999),
          border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
          boxShadow: const [
            BoxShadow(
              color: Color(0x66000000),
              blurRadius: 20,
              offset: Offset(0, 6),
            ),
          ],
        ),
        child: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(_hudIcon(), color: Colors.white, size: 20),
            const SizedBox(width: 10),
            Text(
              '${formatPlaybackTime(_seekTargetMs)} / ${formatPlaybackTime(_seekDurationMs)}',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13.5,
                fontWeight: FontWeight.w700,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
            const SizedBox(width: 8),
            Text(
              deltaText,
              style: const TextStyle(
                color: CupoColors.red,
                fontSize: 12.5,
                fontWeight: FontWeight.w700,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      );
    }

    final pct = (_hudValue.clamp(0.0, 1.0) * 100).round();
    final hudKey = _hudType == PlayerGestureHudType.brightness
        ? const ValueKey('player_gesture_hud_brightness')
        : const ValueKey('player_gesture_hud_volume');

    return Container(
      key: hudKey,
      padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xDD0A0B0E),
        borderRadius: BorderRadius.circular(999),
        border: Border.all(color: Colors.white.withValues(alpha: 0.14)),
        boxShadow: const [
          BoxShadow(
            color: Color(0x66000000),
            blurRadius: 20,
            offset: Offset(0, 6),
          ),
        ],
      ),
      child: Row(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(
            _hudIcon(),
            color: _hudType == PlayerGestureHudType.brightness
                ? const Color(0xFFF5C451)
                : Colors.white,
            size: 20,
          ),
          const SizedBox(width: 12),
          SizedBox(
            width: 116,
            height: 4,
            child: ClipRRect(
              borderRadius: BorderRadius.circular(999),
              child: Stack(
                fit: StackFit.expand,
                children: [
                  Container(color: Colors.white.withValues(alpha: 0.22)),
                  FractionallySizedBox(
                    alignment: Alignment.centerLeft,
                    widthFactor: _hudValue.clamp(0.0, 1.0),
                    child: Container(
                      decoration: BoxDecoration(
                        color: CupoColors.red,
                        borderRadius: BorderRadius.circular(999),
                      ),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(width: 12),
          SizedBox(
            width: 38,
            child: Text(
              '$pct%',
              textAlign: TextAlign.right,
              style: const TextStyle(
                color: Colors.white,
                fontSize: 13,
                fontWeight: FontWeight.w700,
                fontFeatures: [FontFeature.tabularFigures()],
              ),
            ),
          ),
        ],
      ),
    );
  }
}
