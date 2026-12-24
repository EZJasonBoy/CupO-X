import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/cast/dlna_cast_service.dart';
import '../theme/cupo_theme.dart';

class DlnaDevicePickerSheet extends StatefulWidget {
  const DlnaDevicePickerSheet({super.key});

  @override
  State<DlnaDevicePickerSheet> createState() => _DlnaDevicePickerSheetState();
}

class _DlnaDevicePickerSheetState extends State<DlnaDevicePickerSheet> {
  final _service = DlnaCastService();
  final _address = TextEditingController();
  final _devices = <DlnaDevice>[];
  String _hint = '';
  bool _connecting = false;

  @override
  void initState() {
    super.initState();
    _scan();
  }

  void _scan() {
    setState(() {
      _hint = '正在搜索同一局域网内的电视…';
      _devices.clear();
    });
    unawaited(
      _service.discover(
        onDevice: (device) => setState(() => _devices.add(device)),
        onHint: (message) => setState(() => _hint = message),
      ),
    );
  }

  Future<void> _connect() async {
    if (_connecting || _address.text.trim().isEmpty) return;
    setState(() {
      _connecting = true;
      _hint = '正在连接电视…';
    });
    final device = await _service.probeManualTarget(_address.text);
    if (!mounted) return;
    if (device != null) {
      Navigator.of(context).pop(device);
    } else {
      setState(() {
        _connecting = false;
        _hint = '未找到可投屏的设备，请检查地址并开启电视 DLNA';
      });
    }
  }

  @override
  void dispose() {
    _service.dispose();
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
                    '投屏到电视',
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
            Text(
              _hint,
              style: const TextStyle(
                color: CupoColors.textSecondary,
                fontSize: 13,
              ),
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
                      hintText: '手动输入电视 IP / 描述地址',
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                FilledButton(
                  onPressed: _connecting ? null : _connect,
                  child: const Text('连接'),
                ),
              ],
            ),
            const SizedBox(height: 16),
            const Text(
              '酒店 Wi-Fi 若开启 AP 隔离，可开手机热点给电视连接',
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
  });

  final DlnaDevice device;
  final CastDeliveryMode mode;
  final String title, quality, message;
  final bool isLive, playing;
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
                  mode.bannerTitle,
                  style: TextStyle(color: color, fontWeight: FontWeight.bold),
                ),
                const SizedBox(height: 4),
                Text(
                  mode.bannerSubtitle,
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
                      if (widget.device.supportsVolume)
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
