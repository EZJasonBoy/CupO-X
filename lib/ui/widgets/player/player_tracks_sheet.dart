import 'package:material_ui/material_ui.dart';

import '../../theme/cupo_theme.dart';
import '../tv_focusable.dart';

typedef PlayerTrackSettings = ({
  String channel,
  double audioDelay,
  double volume,
  double subtitleDelay,
  double scale,
  double margin,
});

class PlayerTracksSheet extends StatelessWidget {
  const PlayerTracksSheet({
    super.key,
    required this.isAppleEdr,
    required this.audioTracks,
    required this.subTracks,
    required this.activeAudioId,
    required this.effectiveSubId,
    required this.subtitlesDisabled,
    required this.readSettings,
    required this.onSwitchToGpu,
    required this.onAudio,
    required this.onChannel,
    required this.onAudioDelay,
    required this.onAdjustVolume,
    required this.onDisableSubtitles,
    required this.onSubtitle,
    required this.onAttach,
    required this.onSubtitleDelay,
    required this.onScale,
    required this.onMargin,
  });

  final bool isAppleEdr;
  final List<({String id, String label})> audioTracks;
  final List<({String id, String label})> subTracks;
  final String? activeAudioId;
  final String? effectiveSubId;
  final bool subtitlesDisabled;
  final PlayerTrackSettings Function() readSettings;
  final VoidCallback onSwitchToGpu;
  final ValueChanged<int> onAudio;
  final ValueChanged<String> onChannel;
  final ValueChanged<double> onAudioDelay;
  final ValueChanged<double> onAdjustVolume;
  final VoidCallback onDisableSubtitles;
  final ValueChanged<int> onSubtitle;
  final Future<void> Function(String) onAttach;
  final ValueChanged<double> onSubtitleDelay;
  final ValueChanged<double> onScale;
  final ValueChanged<double> onMargin;

  @override
  Widget build(BuildContext context) => StatefulBuilder(
    builder: (ctx, setSheetState) {
      final settings = readSettings();
      final isSubOffSelected =
          effectiveSubId == null ||
          effectiveSubId == 'no' ||
          effectiveSubId == 'auto';
      Widget row(String label, List<Widget> controls) => Padding(
        padding: const EdgeInsets.only(top: 10),
        child: Wrap(
          spacing: 8,
          runSpacing: 6,
          crossAxisAlignment: WrapCrossAlignment.center,
          children: [
            Text(
              label,
              style: const TextStyle(color: CupoColors.textSecondary),
            ),
            ...controls,
          ],
        ),
      );

      Widget pill(String text, VoidCallback change, {bool selected = false}) =>
          CupoFocusPill(
            label: text,
            selected: selected,
            fontSize: 12.5,
            borderRadius: 10,
            backgroundColor: CupoColors.surfaceElevated,
            onSelect: () => setSheetState(change),
          );

      Widget delay(
        String label,
        double value,
        double step,
        ValueChanged<double> set,
      ) => row(label, [
        pill('-${step}s', () => set(value - step)),
        pill('${value.toStringAsFixed(1)}s · 归零', () => set(0)),
        pill('+${step}s', () => set(value + step)),
      ]);

      return SafeArea(
        child: Padding(
          padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
          child: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '音轨与字幕',
                  style: TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 17,
                    fontWeight: FontWeight.w700,
                  ),
                ),
                if (isAppleEdr) ...[
                  const SizedBox(height: 12),
                  Container(
                    width: double.infinity,
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: CupoColors.surfaceElevated,
                      borderRadius: BorderRadius.circular(12),
                      border: Border.all(
                        color: CupoColors.gold.withValues(alpha: 0.4),
                      ),
                    ),
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Text(
                          '当前为 Apple 原生 EDR 渲染模式，暂不支持内封与外挂字幕切换。',
                          style: TextStyle(
                            color: CupoColors.textPrimary,
                            fontSize: 12.5,
                          ),
                        ),
                        const SizedBox(height: 10),
                        CupoFocusPill(
                          label: '切至 GPU 校色并启用完整字幕',
                          selected: true,
                          autofocus: true,
                          fontSize: 12.5,
                          borderRadius: 10,
                          backgroundColor: CupoColors.surface,
                          onSelect: () {
                            Navigator.of(ctx).pop();
                            onSwitchToGpu();
                          },
                        ),
                      ],
                    ),
                  ),
                ],
                const SizedBox(height: 14),
                const Text(
                  '音轨',
                  style: TextStyle(
                    color: CupoColors.textSecondary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 8),
                if (audioTracks.isEmpty)
                  const Text(
                    '当前片源仅包含默认音轨',
                    style: TextStyle(color: CupoColors.textMuted, fontSize: 13),
                  )
                else
                  Wrap(
                    spacing: 8,
                    runSpacing: 8,
                    children: [
                      for (var i = 0; i < audioTracks.length; i++)
                        CupoFocusPill(
                          label: audioTracks[i].label,
                          selected: activeAudioId == audioTracks[i].id,
                          autofocus:
                              !isAppleEdr &&
                              (activeAudioId == audioTracks[i].id ||
                                  (i == 0 && activeAudioId == null)),
                          fontSize: 12.5,
                          borderRadius: 10,
                          backgroundColor: CupoColors.surfaceElevated,
                          onSelect: () {
                            onAudio(i);
                            Navigator.of(ctx).pop();
                          },
                        ),
                    ],
                  ),
                if (!isAppleEdr) ...[
                  row('声道', [
                    for (final (mode, label) in const [
                      ('auto-safe', '自动 (auto-safe)'),
                      ('stereo', '立体声 2.0'),
                    ])
                      pill(
                        label,
                        () => onChannel(mode),
                        selected: settings.channel == mode,
                      ),
                  ]),
                  delay('音画同步', settings.audioDelay, 0.1, onAudioDelay),
                ],
                row('音量增益', [
                  pill('-10%', () => onAdjustVolume(-10)),
                  Text(
                    '${settings.volume.round()}%',
                    style: TextStyle(
                      color: settings.volume > 100
                          ? CupoColors.gold
                          : CupoColors.textPrimary,
                    ),
                  ),
                  pill('+10%', () => onAdjustVolume(10)),
                ]),
                const SizedBox(height: 18),
                const Text(
                  '内封 / 外挂字幕',
                  style: TextStyle(
                    color: CupoColors.textSecondary,
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
                const SizedBox(height: 8),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    CupoFocusPill(
                      label: '关闭字幕',
                      selected: isSubOffSelected,
                      autofocus:
                          !isAppleEdr &&
                          audioTracks.isEmpty &&
                          isSubOffSelected,
                      fontSize: 12.5,
                      borderRadius: 10,
                      backgroundColor: CupoColors.surfaceElevated,
                      onSelect: () {
                        onDisableSubtitles();
                        Navigator.of(ctx).pop();
                      },
                    ),
                    for (final (i, track) in subTracks.indexed)
                      CupoFocusPill(
                        label: track.label,
                        selected:
                            !subtitlesDisabled && effectiveSubId == track.id,
                        autofocus:
                            !isAppleEdr &&
                            audioTracks.isEmpty &&
                            !subtitlesDisabled &&
                            effectiveSubId == track.id,
                        fontSize: 12.5,
                        borderRadius: 10,
                        backgroundColor: CupoColors.surfaceElevated,
                        onSelect: () {
                          onSubtitle(i);
                          Navigator.of(ctx).pop();
                        },
                      ),
                  ],
                ),
                if (!isAppleEdr) ...[
                  TextButton(
                    onPressed: () async {
                      var input = '';
                      final value = await showDialog<String>(
                        context: ctx,
                        builder: (dialogCtx) => AlertDialog(
                          title: const Text('添加外挂字幕'),
                          content: TextField(
                            autofocus: true,
                            onChanged: (value) => input = value,
                            decoration: const InputDecoration(
                              hintText: '字幕链接或本地绝对路径',
                            ),
                          ),
                          actions: [
                            TextButton(
                              onPressed: () => Navigator.pop(dialogCtx),
                              child: const Text('取消'),
                            ),
                            TextButton(
                              onPressed: () => Navigator.pop(dialogCtx, input),
                              child: const Text('挂载'),
                            ),
                          ],
                        ),
                      );
                      if (value == null || !ctx.mounted) return;
                      Navigator.pop(ctx);
                      await onAttach(value);
                    },
                    child: const Text('+ 添加外挂字幕'),
                  ),
                  delay('字幕偏移', settings.subtitleDelay, 0.5, onSubtitleDelay),
                  row('字幕字号', [
                    for (final scale in const [0.75, 1.0, 1.25, 1.5])
                      pill(
                        '${scale}x',
                        () => onScale(scale),
                        selected: settings.scale == scale,
                      ),
                  ]),
                  row('字幕底边', [
                    for (final (margin, label) in const [
                      (18.0, '低'),
                      (36.0, '标准'),
                      (64.0, '高'),
                      (96.0, '更高'),
                    ])
                      pill(
                        label,
                        () => onMargin(margin),
                        selected: settings.margin == margin,
                      ),
                  ]),
                ],
              ],
            ),
          ),
        ),
      );
    },
  );
}
