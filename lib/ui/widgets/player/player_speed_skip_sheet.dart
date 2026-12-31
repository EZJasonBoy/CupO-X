import 'package:material_ui/material_ui.dart';

import '../../theme/cupo_theme.dart';
import '../tv_focusable.dart';

class PlayerSpeedSkipSheet extends StatelessWidget {
  const PlayerSpeedSkipSheet({
    super.key,
    required this.speed,
    required this.speedOptions,
    required this.showSkip,
    required this.introSkipSec,
    required this.outroSkipSec,
    required this.onRate,
    required this.onIntro,
    required this.onOutro,
    required this.onClear,
  });

  final double speed;
  final List<double> speedOptions;
  final bool showSkip;
  final int introSkipSec;
  final int outroSkipSec;
  final ValueChanged<double> onRate;
  final VoidCallback onIntro;
  final VoidCallback onOutro;
  final VoidCallback onClear;

  Widget _skipControls(BuildContext sheetContext) {
    Widget pill(String label, VoidCallback save) => CupoFocusPill(
      label: label,
      selected: false,
      backgroundColor: CupoColors.surfaceElevated,
      onSelect: () {
        save();
        Navigator.of(sheetContext).pop();
      },
    );
    return Wrap(
      crossAxisAlignment: WrapCrossAlignment.center,
      spacing: 8,
      runSpacing: 8,
      children: [
        const Text(
          '片头/片尾跳过',
          style: TextStyle(color: CupoColors.textSecondary),
        ),
        pill(
          introSkipSec == 0
              ? '设片头'
              : '片头 ${formatPlaybackTime(introSkipSec * 1000)}',
          onIntro,
        ),
        pill(
          outroSkipSec == 0
              ? '设片尾'
              : '片尾 ${formatPlaybackTime(outroSkipSec * 1000)}',
          onOutro,
        ),
        if (introSkipSec > 0 || outroSkipSec > 0) pill('清除', onClear),
      ],
    );
  }

  @override
  Widget build(BuildContext ctx) {
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '播放倍速',
              style: TextStyle(
                color: CupoColors.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            const SizedBox(height: 12),
            Wrap(
              spacing: 10,
              runSpacing: 10,
              children: [
                for (final rate in speedOptions)
                  CupoFocusPill(
                    label: '${rate}x',
                    selected: (speed - rate).abs() < 0.01,
                    autofocus: (speed - rate).abs() < 0.01,
                    fontSize: 13,
                    borderRadius: 10,
                    backgroundColor: CupoColors.surfaceElevated,
                    onSelect: () {
                      onRate(rate);
                      Navigator.of(ctx).pop();
                    },
                  ),
              ],
            ),
            if (showSkip) ...[const SizedBox(height: 12), _skipControls(ctx)],
          ],
        ),
      ),
    );
  }
}
