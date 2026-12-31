import 'package:material_ui/material_ui.dart';

import '../../../core/cast/dlna_cast_service.dart';
import '../dlna_cast_widgets.dart';
import '../../theme/cupo_theme.dart';
import '../tv_focusable.dart';

class PlayerErrorOverlay extends StatelessWidget {
  const PlayerErrorOverlay({
    super.key,
    required this.isLiveMode,
    required this.errorMessage,
    required this.needsCloudAuth,
    required this.hasBackupLiveLines,
    required this.hasLiveDrawer,
    required this.showCloudBind,
    required this.hasVodSwitchRoute,
    required this.hasVodEpisodes,
    required this.errorScopeNode,
    required this.errorPrimaryFocusNode,
    required this.onNextLine,
    required this.onLiveDrawer,
    required this.onRetry,
    required this.onNextChannel,
    required this.onBack,
    required this.onCloudBind,
    required this.onSwitchRoute,
    required this.onEpisodes,
  });

  final bool isLiveMode;
  final String errorMessage;
  final bool needsCloudAuth;
  final bool hasBackupLiveLines;
  final bool hasLiveDrawer;
  final bool showCloudBind;
  final bool hasVodSwitchRoute;
  final bool hasVodEpisodes;
  final FocusScopeNode errorScopeNode;
  final FocusNode errorPrimaryFocusNode;
  final VoidCallback onNextLine;
  final VoidCallback onLiveDrawer;
  final VoidCallback onRetry;
  final VoidCallback onNextChannel;
  final VoidCallback onBack;
  final VoidCallback onCloudBind;
  final VoidCallback onSwitchRoute;
  final VoidCallback onEpisodes;

  @override
  Widget build(BuildContext ctx) {
    final hasMenuDrawer = isLiveMode
        ? hasLiveDrawer
        : (hasVodSwitchRoute || hasVodEpisodes);

    final buttons = <Widget>[];
    var assignedPrimary = false;
    FocusNode? takePrimaryFocusNode() {
      if (assignedPrimary) return null;
      assignedPrimary = true;
      return errorPrimaryFocusNode;
    }

    if (isLiveMode) {
      if (hasBackupLiveLines) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('live_error_next_line_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: CupoTvActionButtonVariant.primary,
            icon: Icons.alt_route_rounded,
            label: '切换下一线路',
            onPressed: onNextLine,
          ),
        );
      }
      if (hasLiveDrawer) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('live_error_drawer_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: fn != null
                ? CupoTvActionButtonVariant.primary
                : CupoTvActionButtonVariant.secondary,
            icon: Icons.live_tv_rounded,
            label: '切换线路/选台',
            onPressed: onLiveDrawer,
          ),
        );
      }
      final retryFn = takePrimaryFocusNode();
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('live_error_retry_btn'),
          focusNode: retryFn,
          autofocus: retryFn != null,
          variant: retryFn != null
              ? CupoTvActionButtonVariant.primary
              : CupoTvActionButtonVariant.secondary,
          icon: Icons.refresh_rounded,
          label: '重试',
          onPressed: onRetry,
        ),
      );
      if (hasLiveDrawer) {
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('live_error_next_channel_btn'),
            variant: CupoTvActionButtonVariant.secondary,
            icon: Icons.skip_next_rounded,
            label: '切下一频道',
            onPressed: onNextChannel,
          ),
        );
      }
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('live_error_back_btn'),
          variant: CupoTvActionButtonVariant.ghost,
          icon: Icons.arrow_back_rounded,
          label: '返回',
          onPressed: onBack,
        ),
      );
    } else {
      if (showCloudBind) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_cloud_bind_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: CupoTvActionButtonVariant.primary,
            icon: Icons.qr_code_scanner_rounded,
            label: '前往设置扫码绑定',
            onPressed: onCloudBind,
          ),
        );
      }
      if (hasVodSwitchRoute) {
        final fn = takePrimaryFocusNode();
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_switch_route_btn'),
            focusNode: fn,
            autofocus: fn != null,
            variant: fn != null
                ? CupoTvActionButtonVariant.primary
                : CupoTvActionButtonVariant.secondary,
            icon: Icons.alt_route_rounded,
            label: '切换线路',
            onPressed: onSwitchRoute,
          ),
        );
      }
      final retryFn = takePrimaryFocusNode();
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('vod_error_retry_btn'),
          focusNode: retryFn,
          autofocus: retryFn != null,
          variant: retryFn != null
              ? CupoTvActionButtonVariant.primary
              : CupoTvActionButtonVariant.secondary,
          icon: Icons.refresh_rounded,
          label: '重试',
          onPressed: onRetry,
        ),
      );
      if (hasVodEpisodes) {
        buttons.add(
          CupoTvActionButton(
            key: const ValueKey('vod_error_episodes_btn'),
            variant: CupoTvActionButtonVariant.secondary,
            icon: Icons.video_library_rounded,
            label: '选集',
            onPressed: onEpisodes,
          ),
        );
      }
      buttons.add(
        CupoTvActionButton(
          key: const ValueKey('vod_error_back_btn'),
          variant: CupoTvActionButtonVariant.ghost,
          icon: Icons.arrow_back_rounded,
          label: '返回',
          onPressed: onBack,
        ),
      );
    }

    return Positioned.fill(
      child: ColoredBox(
        color: Colors.black.withValues(alpha: 0.56),
        child: FocusScope(
          node: errorScopeNode,
          autofocus: true,
          child: Center(
            child: SingleChildScrollView(
              padding: const EdgeInsets.all(20),
              child: Container(
                key: const ValueKey('player_error_card'),
                constraints: const BoxConstraints(maxWidth: 520),
                padding: const EdgeInsets.symmetric(
                  horizontal: 24,
                  vertical: 22,
                ),
                decoration: BoxDecoration(
                  color: CupoColors.surface.withValues(alpha: 0.97),
                  borderRadius: BorderRadius.circular(18),
                  border: Border.all(color: CupoColors.hairlineStrong),
                  boxShadow: [
                    BoxShadow(
                      color: Colors.black.withValues(alpha: 0.65),
                      blurRadius: 28,
                      offset: const Offset(0, 12),
                    ),
                  ],
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Icon(
                      needsCloudAuth
                          ? Icons.cloud_off_rounded
                          : Icons.error_outline_rounded,
                      color: needsCloudAuth ? CupoColors.gold : CupoColors.red,
                      size: 38,
                    ),
                    const SizedBox(height: 12),
                    Text(
                      errorMessage,
                      textAlign: TextAlign.center,
                      style: const TextStyle(
                        color: CupoColors.textPrimary,
                        fontSize: 14,
                        height: 1.5,
                      ),
                    ),
                    const SizedBox(height: 18),
                    FocusTraversalGroup(
                      policy: OrderedTraversalPolicy(),
                      child: Wrap(
                        spacing: 12,
                        runSpacing: 10,
                        alignment: WrapAlignment.center,
                        children: [
                          for (var i = 0; i < buttons.length; i++)
                            FocusTraversalOrder(
                              order: NumericFocusOrder(i.toDouble()),
                              child: buttons[i],
                            ),
                        ],
                      ),
                    ),
                    if (hasMenuDrawer) ...[
                      const SizedBox(height: 14),
                      Text(
                        isLiveMode
                            ? '遥控器方向键切换操作 · 菜单键快速打开切台/换线列表'
                            : '遥控器方向键切换操作 · 菜单键快速打开换源/选集',
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: CupoColors.textMuted,
                          fontSize: 11.5,
                        ),
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),
        ),
      ),
    );
  }
}

class PlayerScreenLockButton extends StatelessWidget {
  const PlayerScreenLockButton({
    super.key,
    required this.locked,
    required this.visible,
    required this.onToggle,
  });

  final bool locked;
  final bool visible;
  final VoidCallback onToggle;

  @override
  Widget build(BuildContext ctx) {
    return Align(
      alignment: Alignment.centerLeft,
      child: SafeArea(
        minimum: const EdgeInsets.only(left: 12),
        child: IgnorePointer(
          ignoring: !visible,
          child: AnimatedOpacity(
            opacity: visible ? 1 : 0,
            duration: const Duration(milliseconds: 180),
            child: IconButton(
              key: Key(locked ? 'player_unlock_btn' : 'player_lock_btn'),
              tooltip: locked ? '解锁' : '锁屏',
              style: IconButton.styleFrom(backgroundColor: Colors.black54),
              icon: Icon(
                locked ? Icons.lock_rounded : Icons.lock_open_rounded,
                color: Colors.white,
                size: 20,
              ),
              onPressed: onToggle,
            ),
          ),
        ),
      ),
    );
  }
}

class PlayerNextEpisodeCountdown extends StatelessWidget {
  const PlayerNextEpisodeCountdown({
    super.key,
    required this.seconds,
    required this.episodeName,
    required this.showOsd,
    required this.onPlay,
    required this.onCancel,
  });

  final int seconds;
  final String episodeName;
  final bool showOsd;
  final VoidCallback onPlay;
  final VoidCallback onCancel;

  @override
  Widget build(BuildContext ctx) {
    return SafeArea(
      minimum: EdgeInsets.fromLTRB(12, 8, 16, showOsd ? 132 : 16),
      child: Align(
        alignment: Alignment.bottomRight,
        child: Material(
          color: const Color(0xDC161923),
          borderRadius: BorderRadius.circular(12),
          child: Padding(
            padding: const EdgeInsets.only(left: 12, right: 4),
            child: Row(
              mainAxisSize: MainAxisSize.min,
              children: [
                Flexible(
                  child: Text(
                    '${seconds}s 后播放下一集：$episodeName',
                    maxLines: 1,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(fontSize: 13, color: Colors.white),
                  ),
                ),
                TextButton(
                  onPressed: onPlay,
                  child: const Text(
                    '立即播放',
                    style: TextStyle(color: CupoColors.gold),
                  ),
                ),
                TextButton(
                  onPressed: onCancel,
                  child: const Text(
                    '取消',
                    style: TextStyle(color: Colors.white),
                  ),
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}

class PlayerCastRemoteOverlay extends StatelessWidget {
  const PlayerCastRemoteOverlay({
    super.key,
    required this.topBar,
    required this.busy,
    required this.device,
    required this.mode,
    required this.isAirPlay,
    required this.onSwitchAirPlayRoute,
    required this.title,
    required this.quality,
    required this.isLive,
    required this.playing,
    required this.position,
    required this.duration,
    required this.message,
    required this.onSeek,
    required this.onToggle,
    required this.onVolume,
    required this.onEpisodes,
    required this.onQuality,
    required this.onResumeLocal,
    required this.onStop,
  });

  final Widget topBar;
  final bool busy;
  final DlnaDevice device;
  final CastDeliveryMode mode;
  final bool isAirPlay;
  final VoidCallback onSwitchAirPlayRoute;
  final String title;
  final String quality;
  final bool isLive;
  final bool playing;
  final Duration position;
  final Duration duration;
  final String message;
  final ValueChanged<Duration> onSeek;
  final VoidCallback onToggle;
  final ValueChanged<int> onVolume;
  final VoidCallback onEpisodes;
  final VoidCallback? onQuality;
  final VoidCallback onResumeLocal;
  final VoidCallback onStop;

  @override
  Widget build(BuildContext ctx) {
    return ColoredBox(
      color: CupoColors.canvas,
      child: Column(
        children: [
          topBar,
          if (busy) const LinearProgressIndicator(),
          Expanded(
            child: AbsorbPointer(
              absorbing: busy,
              child: DlnaCastRemoteView(
                device: device,
                mode: mode,
                isAirPlay: isAirPlay,
                onSwitchAirPlayRoute: onSwitchAirPlayRoute,
                title: title,
                quality: quality,
                isLive: isLive,
                playing: playing,
                position: position,
                duration: duration,
                message: message,
                onSeek: onSeek,
                onToggle: onToggle,
                onVolume: onVolume,
                onEpisodes: onEpisodes,
                onQuality: onQuality,
                onResumeLocal: onResumeLocal,
                onStop: onStop,
              ),
            ),
          ),
        ],
      ),
    );
  }
}
