import 'dart:async';
import 'dart:io' show Platform;

import 'package:flutter/foundation.dart' show kIsWeb;

import 'package:material_ui/material_ui.dart';

import '../../core/cast/dlna_cast_service.dart';
import '../../core/cast/ios_native_cast_bridge.dart';
import '../theme/cupo_theme.dart';

class DlnaDevicePickerSheet extends StatefulWidget {
  const DlnaDevicePickerSheet({
    super.key,
    this.service,
    this.onAirPlayTap,
    this.showAirPlayOption,
    this.iosCastBridge,
  });

  final VoidCallback? onAirPlayTap;
  final bool? showAirPlayOption;
  final IosNativeCastBridge? iosCastBridge;

  final DlnaCastService? service;

  @override
  State<DlnaDevicePickerSheet> createState() => _DlnaDevicePickerSheetState();
}

class _DlnaDevicePickerSheetState extends State<DlnaDevicePickerSheet> {
  late final _service = widget.service ?? DlnaCastService();
  late final _bridge = widget.iosCastBridge ?? IosNativeCastBridge.instance;
  final _address = TextEditingController();
  final _devices = <DlnaDevice>[];
  String _hint = '';
  bool _connecting = false;
  bool _hintIsError = false;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  void _scan() {
    setState(() {
      _hintIsError = false;
      _hint = '正在搜索同一局域网内的电视/投影…';
      _devices.clear();
    });
    unawaited(
      _service.discover(
        knownHosts: _bridge.available
            ? _bridge.bonjourHosts.map((item) => item.host)
            : null,
        onDevice: (device) {
          if (!mounted) return;
          setState(() => _devices.add(device));
        },
        onHint: (message) {
          if (!mounted || _hintIsError || _connecting) return;
          setState(() => _hint = message);
        },
      ),
    );
    if (_bridge.available) unawaited(_bridge.startBonjourDiscovery());
  }

  Future<void> _connect() async {
    if (_connecting) return;
    final target = _address.text.trim();
    setState(() {
      _connecting = target.isNotEmpty;
      _hintIsError = target.isEmpty;
      _hint = _connecting ? '正在连接 $target…' : '请输入电视/投影的局域网 IP 或描述地址';
    });
    if (target.isEmpty) return;
    final device = await _service.probeManualTarget(target);
    if (!mounted) return;
    if (device != null) {
      Navigator.of(context).pop(device);
    } else {
      setState(() {
        _connecting = false;
        _hintIsError = true;
        _hint = '未发现该 IP 的 DLNA 投屏服务，请确认电视/投影已开启自带投屏（无需安装 CupO-X）且与手机在同一 Wi-Fi';
      });
    }
  }

  @override
  void dispose() {
    if (_bridge.available) unawaited(_bridge.stopBonjourDiscovery());
    if (widget.service == null) {
      _service.dispose();
    } else {
      _service.stopDiscovery();
    }
    _address.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return SafeArea(
      child: Padding(
        padding: EdgeInsets.only(
          bottom: MediaQuery.viewInsetsOf(context).bottom,
        ),
        child: ListView(
          shrinkWrap: true,
          padding: const EdgeInsets.fromLTRB(22, 12, 22, 22),
          children: [
            Row(
              children: [
                const Icon(Icons.cast_rounded),
                const SizedBox(width: 12),
                const Expanded(
                  child: Text(
                    '投屏到电视 / 投影',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold),
                  ),
                ),
                IconButton(
                  tooltip: '刷新',
                  onPressed: _connecting ? null : _scan,
                  icon: const Icon(Icons.refresh_rounded),
                ),
              ],
            ),
            if (widget.showAirPlayOption ??
                (!kIsWeb && Platform.isIOS && widget.onAirPlayTap != null))
              Card(
                margin: const EdgeInsets.symmetric(vertical: 12),
                color: CupoColors.surfaceElevated,
                clipBehavior: Clip.antiAlias,
                child: ListTile(
                  leading: const Icon(
                    Icons.airplay_rounded,
                    color: CupoColors.gold,
                  ),
                  title: const Text(
                    'Apple AirPlay 投屏（推荐 · 酒店/投影直连）',
                    style: TextStyle(fontWeight: FontWeight.bold),
                  ),
                  subtitle: const Text(
                    '系统原生发现，免组播权限，适配绝大多数酒店电视与投影',
                    style: TextStyle(
                      fontSize: 12,
                      color: CupoColors.textSecondary,
                    ),
                  ),
                  trailing: const Icon(Icons.chevron_right_rounded),
                  onTap: _connecting ? null : widget.onAirPlayTap,
                ),
              ),
            Row(
              children: [
                if (_connecting) ...[
                  const SizedBox.square(
                    dimension: 16,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  ),
                  const SizedBox(width: 8),
                ],
                Expanded(
                  child: Text(
                    _hint,
                    style: TextStyle(
                      color: _hintIsError
                          ? CupoColors.gold
                          : CupoColors.textSecondary,
                      fontSize: 13,
                    ),
                  ),
                ),
              ],
            ),
            for (final device in _devices)
              ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.tv_rounded),
                title: Text(device.friendlyName),
                subtitle: Text(
                  [
                    device.modelName,
                    device.host,
                  ].where((s) => s.isNotEmpty).join(' · '),
                ),
                onTap: _connecting
                    ? null
                    : () => Navigator.of(context).pop(device),
              ),
            const SizedBox(height: 18),
            Row(
              children: [
                Expanded(
                  child: TextField(
                    controller: _address,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    onSubmitted: (_) => _connect(),
                    decoration: const InputDecoration(
                      hintText: '手动输入电视/投影 IP 或描述地址',
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed: _connecting ? null : _connect,
                  child: Text(_connecting ? '连接中…' : '连接'),
                ),
              ],
            ),
            const SizedBox(height: 16),
            const Text(
              '电视/投影无需安装 CupO-X，开启自带 DLNA/无线投屏并与手机连同一 Wi-Fi 即可；酒店 Wi-Fi 若开启 AP 隔离，可开手机热点连接',
              style: TextStyle(color: CupoColors.textSecondary, fontSize: 12),
            ),
          ],
        ),
      ),
    );
  }
}

class DlnaCastRemoteView extends StatefulWidget {
  const DlnaCastRemoteView({
    super.key,
    required this.device,
    required this.mode,
    required this.title,
    required this.quality,
    required this.isLive,
    required this.playing,
    required this.position,
    required this.duration,
    required this.onSeek,
    required this.onToggle,
    required this.onVolume,
    required this.onEpisodes,
    required this.onQuality,
    required this.onResumeLocal,
    required this.onStop,
    this.message = '',
    this.isAirPlay = false,
    this.onSwitchAirPlayRoute,
  });

  final DlnaDevice device;
  final CastDeliveryMode mode;
  final String title, quality, message;
  final bool isLive, playing, isAirPlay;
  final VoidCallback? onSwitchAirPlayRoute;
  final Duration position, duration;
  final ValueChanged<Duration> onSeek;
  final ValueChanged<int> onVolume;
  final VoidCallback onToggle, onEpisodes, onResumeLocal, onStop;
  final VoidCallback? onQuality;

  @override
  State<DlnaCastRemoteView> createState() => _DlnaCastRemoteViewState();
}

class _DlnaCastRemoteViewState extends State<DlnaCastRemoteView> {
  double? _dragMs;

  void _jump(int seconds) {
    final target = widget.position + Duration(seconds: seconds);
    widget.onSeek(
      target.isNegative
          ? Duration.zero
          : widget.duration > Duration.zero && target > widget.duration
          ? widget.duration
          : target,
    );
  }

  Widget _banner() {
    final mode = widget.mode;
    final relay = mode.requiresForeground;
    final color = relay ? const Color(0xffffbe55) : const Color(0xff52dfad);
    return Container(
      key: Key(
        relay ? 'dlna_mode_banner_lan_relay' : 'dlna_mode_banner_direct',
      ),
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: color.withValues(alpha: 0.08),
        border: Border.all(color: color.withValues(alpha: 0.44)),
        borderRadius: BorderRadius.circular(18),
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Icon(
            relay
                ? Icons.screen_lock_portrait_rounded
                : Icons.check_circle_outline_rounded,
            color: color,
          ),
          const SizedBox(width: 12),
          Expanded(
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Text(
                  widget.isAirPlay
                      ? 'AirPlay ${mode.bannerTitle}'
                      : mode.bannerTitle,
                  style: TextStyle(color: color, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                Text(
                  widget.isAirPlay && !relay
                      ? '视频由系统播放器直连播放，退出播放页会结束本次 AirPlay。'
                      : mode.bannerSubtitle,
                  style: const TextStyle(
                    fontSize: 12,
                    height: 1.5,
                    color: Colors.white70,
                  ),
                ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final total = widget.duration.inMilliseconds.toDouble();
    final current = _dragMs ?? widget.position.inMilliseconds.toDouble();
    return SafeArea(
      top: false,
      child: Center(
        child: SingleChildScrollView(
          padding: const EdgeInsets.fromLTRB(18, 4, 18, 20),
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 640),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              children: [
                _banner(),
                const SizedBox(height: 16),
                Container(
                  padding: const EdgeInsets.all(16),
                  decoration: BoxDecoration(
                    gradient: const LinearGradient(
                      begin: Alignment.topLeft,
                      end: Alignment.bottomRight,
                      colors: [CupoColors.surfaceElevated, CupoColors.surface],
                    ),
                    borderRadius: BorderRadius.circular(24),
                    border: Border.all(color: CupoColors.hairline),
                  ),
                  child: Column(
                    children: [
                      Text(
                        widget.device.friendlyName,
                        style: const TextStyle(color: CupoColors.textSecondary),
                      ),
                      const SizedBox(height: 6),
                      Text(
                        widget.title,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          fontSize: 19,
                          color: Colors.white,
                          fontWeight: FontWeight.bold,
                        ),
                      ),
                      Text(
                        widget.quality,
                        style: const TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 13,
                        ),
                      ),
                      if (widget.message.isNotEmpty)
                        Text(
                          widget.message,
                          style: const TextStyle(color: CupoColors.gold),
                        ),
                      if (!widget.isLive)
                        Row(
                          children: [
                            Text(formatPlaybackTime(current.round())),
                            Expanded(
                              child: Slider(
                                value: current.clamp(0.0, total),
                                max: total > 0 ? total : 1,
                                onChanged: total <= 0
                                    ? null
                                    : (v) => setState(() => _dragMs = v),
                                onChangeEnd: (v) {
                                  setState(() => _dragMs = null);
                                  widget.onSeek(
                                    Duration(milliseconds: v.round()),
                                  );
                                },
                              ),
                            ),
                            Text(formatPlaybackTime(total.round())),
                          ],
                        ),
                      Wrap(
                        alignment: WrapAlignment.center,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        spacing: 12,
                        children: [
                          if (!widget.isLive)
                            TextButton(
                              onPressed: () => _jump(-15),
                              child: const Text('−15s'),
                            ),
                          IconButton.filled(
                            iconSize: 34,
                            tooltip: widget.playing ? '暂停' : '播放',
                            onPressed: widget.onToggle,
                            icon: Icon(
                              widget.playing
                                  ? Icons.pause_rounded
                                  : Icons.play_arrow_rounded,
                            ),
                          ),
                          if (!widget.isLive)
                            TextButton(
                              onPressed: () => _jump(15),
                              child: const Text('+15s'),
                            ),
                        ],
                      ),
                      if (!widget.isAirPlay && widget.device.supportsVolume)
                        Row(
                          mainAxisAlignment: MainAxisAlignment.center,
                          children: [
                            IconButton(
                              tooltip: '降低音量',
                              onPressed: () => widget.onVolume(-5),
                              icon: const Icon(Icons.remove),
                            ),
                            const Text('电视音量'),
                            IconButton(
                              tooltip: '提高音量',
                              onPressed: () => widget.onVolume(5),
                              icon: const Icon(Icons.add),
                            ),
                          ],
                        ),
                      const Divider(),
                      Wrap(
                        alignment: WrapAlignment.center,
                        spacing: 8,
                        children: [
                          if (widget.isAirPlay &&
                              widget.onSwitchAirPlayRoute != null)
                            TextButton(
                              onPressed: widget.onSwitchAirPlayRoute,
                              child: const Text('切换设备'),
                            ),
                          TextButton(
                            onPressed: widget.onEpisodes,
                            child: Text(widget.isLive ? '切台/换线' : '选集'),
                          ),
                          TextButton(
                            onPressed: widget.onQuality,
                            child: const Text('清晰度/线路'),
                          ),
                        ],
                      ),
                    ],
                  ),
                ),
                const SizedBox(height: 16),
                Wrap(
                  alignment: WrapAlignment.center,
                  spacing: 12,
                  runSpacing: 8,
                  children: [
                    OutlinedButton(
                      onPressed: widget.onResumeLocal,
                      child: const Text('切回本机播放'),
                    ),
                    FilledButton(
                      onPressed: widget.onStop,
                      child: const Text('结束投屏'),
                    ),
                  ],
                ),
              ],
            ),
          ),
        ),
      ),
    );
  }
}
