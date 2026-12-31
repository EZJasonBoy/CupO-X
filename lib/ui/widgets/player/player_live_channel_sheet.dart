import 'package:material_ui/material_ui.dart';

import '../../../core/models/live_models.dart';
import '../../theme/cupo_theme.dart';
import '../tv_focusable.dart';

class PlayerLiveChannelSheet extends StatefulWidget {
  const PlayerLiveChannelSheet({
    super.key,
    required this.liveGroups,
    required this.groupIndex,
    required this.channelIndex,
    required this.lineIndex,
    required this.currentChannel,
    required this.onLine,
    required this.onChannel,
  });

  final List<LiveGroup> liveGroups;
  final int groupIndex;
  final int channelIndex;
  final int lineIndex;
  final LiveChannel? currentChannel;
  final ValueChanged<int> onLine;
  final void Function(int, int) onChannel;

  @override
  State<PlayerLiveChannelSheet> createState() => _PlayerLiveChannelSheetState();
}

class _PlayerLiveChannelSheetState extends State<PlayerLiveChannelSheet> {
  late int activeGroupIdx = widget.groupIndex.clamp(
    0,
    widget.liveGroups.length - 1,
  );

  @override
  Widget build(BuildContext ctx) {
    final currentChannel = widget.currentChannel;
    final group = widget.liveGroups[activeGroupIdx];
    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.65,
      maxChildSize: 0.85,
      builder: (_, scrollCtrl) => Padding(
        padding: const EdgeInsets.fromLTRB(20, 16, 20, 20),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text(
              '切台与换线 · ${group.name}',
              style: const TextStyle(
                color: CupoColors.textPrimary,
                fontSize: 16,
                fontWeight: FontWeight.w700,
              ),
            ),
            if (widget.liveGroups.length > 1) ...[
              const SizedBox(height: 10),
              SizedBox(
                height: 44,
                child: ListView.separated(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(vertical: 3),
                  itemCount: widget.liveGroups.length,
                  separatorBuilder: (_, _) => const SizedBox(width: 8),
                  itemBuilder: (_, gIdx) {
                    final g = widget.liveGroups[gIdx];
                    final selected = gIdx == activeGroupIdx;
                    return CupoFocusPill(
                      key: ValueKey('live_drawer_group_$gIdx'),
                      label: '${g.name} (${g.channels.length})',
                      selected: selected,
                      autoSelectOnFocus: false,
                      fontSize: 12.5,
                      borderRadius: 10,
                      backgroundColor: CupoColors.surfaceElevated,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 7,
                      ),
                      onSelect: () => setState(() => activeGroupIdx = gIdx),
                    );
                  },
                ),
              ),
            ],
            if (currentChannel != null && currentChannel.urls.length > 1) ...[
              const SizedBox(height: 12),
              Wrap(
                spacing: 8,
                runSpacing: 8,
                children: [
                  for (var i = 0; i < currentChannel.urls.length; i++)
                    CupoFocusPill(
                      key: ValueKey('live_drawer_line_$i'),
                      label: '线路 ${i + 1}',
                      selected: i == widget.lineIndex,
                      autoSelectOnFocus: false,
                      fontSize: 12.5,
                      borderRadius: 10,
                      backgroundColor: CupoColors.surfaceElevated,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 7,
                      ),
                      onSelect: () {
                        Navigator.of(ctx).pop();
                        widget.onLine(i);
                      },
                    ),
                ],
              ),
            ],
            const SizedBox(height: 14),
            Expanded(
              child: ListView.separated(
                controller: scrollCtrl,
                itemCount: group.channels.length,
                separatorBuilder: (_, _) => const SizedBox(height: 6),
                itemBuilder: (_, idx) {
                  final ch = group.channels[idx];
                  final selected =
                      activeGroupIdx == widget.groupIndex &&
                      idx == widget.channelIndex;
                  return CupoFocusableBox(
                    key: ValueKey('live_drawer_ch_${activeGroupIdx}_$idx'),
                    autofocus: selected,
                    onTap: () {
                      Navigator.of(ctx).pop();
                      widget.onChannel(activeGroupIdx, idx);
                    },
                    builder: (_, focused, hovered) => AnimatedContainer(
                      duration: const Duration(milliseconds: 140),
                      padding: const EdgeInsets.symmetric(
                        horizontal: 14,
                        vertical: 11,
                      ),
                      decoration: BoxDecoration(
                        color: selected
                            ? CupoColors.red.withValues(alpha: 0.24)
                            : (focused || hovered
                                  ? CupoColors.surfaceElevated
                                  : CupoColors.surfaceElevated.withValues(
                                      alpha: 0.65,
                                    )),
                        borderRadius: BorderRadius.circular(11),
                        border: Border.all(
                          color: focused
                              ? Colors.white
                              : (selected
                                    ? CupoColors.red
                                    : CupoColors.hairline),
                          width: focused ? 2.2 : 1.0,
                        ),
                        boxShadow: focused
                            ? [
                                BoxShadow(
                                  color: Colors.white.withValues(alpha: 0.22),
                                  blurRadius: 10,
                                ),
                              ]
                            : const [],
                      ),
                      child: Row(
                        children: [
                          Expanded(
                            child: Text(
                              ch.name,
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: TextStyle(
                                color: selected || focused
                                    ? Colors.white
                                    : CupoColors.textPrimary,
                                fontSize: 13.5,
                                fontWeight: selected || focused
                                    ? FontWeight.w700
                                    : FontWeight.w500,
                              ),
                            ),
                          ),
                          const SizedBox(width: 8),
                          Text(
                            '${ch.urls.length} 线',
                            style: TextStyle(
                              color: focused
                                  ? Colors.white
                                  : CupoColors.textSecondary,
                              fontSize: 12,
                            ),
                          ),
                        ],
                      ),
                    ),
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
