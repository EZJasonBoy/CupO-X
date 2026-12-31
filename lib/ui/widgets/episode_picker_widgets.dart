import 'package:flutter/rendering.dart' show RenderSliverMultiBoxAdaptor;
import 'package:material_ui/material_ui.dart';

import '../../core/models/vod_item.dart';
import '../../core/player/mpv_error_classifier.dart';
import '../theme/cupo_theme.dart';
import 'tv_focusable.dart';

/// Immutable layout decision computed from the active route's episode labels
/// and the available container width.
class EpisodeLayoutSpec {
  const EpisodeLayoutSpec({
    required this.isLongTitleMode,
    required this.columnCount,
    required this.maxLines,
  });

  final bool isLongTitleMode;
  final int columnCount;
  final int maxLines;

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is EpisodeLayoutSpec &&
          isLongTitleMode == other.isLongTitleMode &&
          columnCount == other.columnCount &&
          maxLines == other.maxLines;

  @override
  int get hashCode => Object.hash(isLongTitleMode, columnCount, maxLines);

  @override
  String toString() =>
      'EpisodeLayoutSpec(isLongTitleMode: $isLongTitleMode, columnCount: $columnCount, maxLines: $maxLines)';
}

/// Shared episode layout & title utilities for both [PlayerPage] episode sheet
/// and [DetailPage] episode selector across all 5 platforms
/// (macOS / Windows / iOS / Android Phone & Tablet / Android TV).
abstract final class EpisodePickerHelper {
  /// Available-width breakpoint (in logical pixels) separating 1-column portrait
  /// phone cards (`< 460dp`) from 2-column landscape/tablet/desktop/TV cards
  /// (`>= 460dp`) in long-title mode.
  static const double longTitleTwoColumnBreakpoint = 460.0;

  /// Visual width (in half-width units: ASCII=1, CJK/full-width=2) above which
  /// even a single episode switches the route into long-title full-display mode.
  static const int longTitleAnyVisualThreshold = 18;

  /// Visual width threshold at the 75th percentile (top 25% of episodes) to
  /// trigger long-title mode for moderately long variety/cloud labels such as
  /// `2026.10.29 正片` or `第3期（上）正片`.
  static const int longTitlePercentileVisualThreshold = 14;

  /// Maximum lines rendered inside a long-title card so ordinary 15–60 char
  /// variety/cloud names display 100% verbatim with zero ellipsis, while rare
  /// 100+ char torrent names safely clamp at line 4.
  static const int longTitleMaxLines = 4;

  /// Minimum interactive height (`>= 44dp`) for comfortable mobile touch targets
  /// and crisp TV D-Pad focus frames.
  static const double minTileHeight = 46.0;

  static final RegExp _genericPanNamePattern = RegExp(
    r'^(?:(?:夸克|UC|百度|115)\s*网盘|(?:(?:夸克|UC|百度|115)\s*)?(?:网盘)?\s*#?\d+)$',
    caseSensitive: false,
  );

  /// Returns the fullest human-readable episode title available.
  static String fullTitle(PlayEpisode ep) {
    final pan = ep.panFileName.trim();
    final name = ep.name.trim();
    if (pan.isNotEmpty) return pan;
    return name;
  }

  /// Returns the primary display label inside an episode tile when no custom
  /// purifier is applied. Falls back to [PlayEpisode.panFileName] when
  /// [PlayEpisode.name] is empty or a generic placeholder like `夸克网盘 #1`.
  static String tileLabel(PlayEpisode ep) {
    final name = ep.name.trim();
    final pan = ep.panFileName.trim();
    if ((name.isEmpty || _genericPanNamePattern.hasMatch(name)) &&
        pan.isNotEmpty) {
      return pan;
    }
    if (name.isNotEmpty) return name;
    return pan;
  }

  /// Estimates visual width in half-width units (ASCII/narrow = 1, CJK/wide = 2).
  static int visualLength(String text) {
    final trimmed = text.trim();
    if (trimmed.isEmpty) return 0;
    var units = 0;
    for (final rune in trimmed.runes) {
      units += _isWideRune(rune) ? 2 : 1;
    }
    return units;
  }

  static bool _isWideRune(int rune) {
    return (rune >= 0x1100 && rune <= 0x115F) ||
        (rune >= 0x2E80 && rune <= 0xA4CF) ||
        (rune >= 0xAC00 && rune <= 0xD7A3) ||
        (rune >= 0xF900 && rune <= 0xFAFF) ||
        (rune >= 0xFE10 && rune <= 0xFE6F) ||
        (rune >= 0xFF00 && rune <= 0xFF60) ||
        (rune >= 0xFFE0 && rune <= 0xFFE6) ||
        (rune >= 0x1F300 && rune <= 0x1FAFF) ||
        (rune >= 0x20000 && rune <= 0x2FFFD);
  }

  /// Returns `true` when the active route's episode labels should use the
  /// spacious 1–2 column full-title flexible-height layout instead of the
  /// compact multi-column grid.
  static bool hasLongTitles(Iterable<String> labels) {
    final lengths = <int>[];
    var maxLen = 0;
    for (final raw in labels) {
      final v = visualLength(raw);
      if (v <= 0) continue;
      lengths.add(v);
      if (v > maxLen) maxLen = v;
    }
    if (lengths.isEmpty) return false;
    if (maxLen >= longTitleAnyVisualThreshold) return true;
    lengths.sort();
    final p75Idx = ((lengths.length - 1) * 0.75).floor();
    return lengths[p75Idx] >= longTitlePercentileVisualThreshold;
  }

  /// Computes responsive column count for [availableWidth]:
  /// - Long-title mode:
  ///   * `< 460dp` (portrait phones): **1 column** (full-width card)
  ///   * `>= 460dp` (landscape phones, tablets, desktops, TVs): **2 columns**
  /// - Short-title mode (compact multi-column grid):
  ///   * `< 380dp`: **3 columns** (narrow portrait phones)
  ///   * `380..579dp`: **4 columns** (large phones / compact panels)
  ///   * `580..839dp`: **5 columns** (landscape phones / medium tablets)
  ///   * `>= 840dp`: **6 columns** (tablets / desktops / TVs)
  static int columnCountForWidth(
    double availableWidth, {
    required bool isLongTitleMode,
  }) {
    if (isLongTitleMode) {
      return availableWidth < longTitleTwoColumnBreakpoint ? 1 : 2;
    }
    if (availableWidth < 380) return 3;
    if (availableWidth < 580) return 4;
    if (availableWidth < 840) return 5;
    return 6;
  }

  /// Resolves the complete [EpisodeLayoutSpec] from the route's labels and
  /// available container width.
  static EpisodeLayoutSpec resolveLayout({
    required Iterable<String> labels,
    required double availableWidth,
  }) {
    final isLong = hasLongTitles(labels);
    return EpisodeLayoutSpec(
      isLongTitleMode: isLong,
      columnCount: columnCountForWidth(
        availableWidth,
        isLongTitleMode: isLong,
      ),
      maxLines: isLong ? longTitleMaxLines : 1,
    );
  }
}

/// Lightweight dark frosted-glass tooltip showing the complete episode title on
/// desktop mouse hover (`180ms`) or touch long-press (programmatically opened
/// without firing `onTap` episode switch) as a subtle fallback for extreme
/// 100+ character filenames.
class EpisodeFullTitleTooltip extends StatelessWidget {
  const EpisodeFullTitleTooltip({
    super.key,
    required this.message,
    required this.child,
    this.tooltipKey,
  });

  final String message;
  final Widget child;
  final GlobalKey<TooltipState>? tooltipKey;

  @override
  Widget build(BuildContext context) {
    final trimmed = message.trim();
    if (trimmed.isEmpty) return child;
    return Tooltip(
      key: tooltipKey,
      message: trimmed,
      triggerMode: TooltipTriggerMode.longPress,
      waitDuration: const Duration(milliseconds: 180),
      showDuration: const Duration(seconds: 4),
      preferBelow: false,
      verticalOffset: 14,
      padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 8),
      margin: const EdgeInsets.symmetric(horizontal: 20),
      decoration: BoxDecoration(
        color: const Color(0xEB141822),
        borderRadius: BorderRadius.circular(10),
        border: Border.all(
          color: Colors.white.withValues(alpha: 0.22),
          width: 1,
        ),
        boxShadow: [
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.48),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      textStyle: const TextStyle(
        color: Colors.white,
        fontSize: 12.5,
        height: 1.35,
        fontWeight: FontWeight.w500,
      ),
      child: child,
    );
  }
}

/// Interactive episode tile combining [EpisodeFullTitleTooltip] and
/// [CupoFocusableBox]:
/// - Desktop hover highlights the tile & opens the lightweight tooltip (`180ms`)
/// - TV D-Pad focus renders a high-contrast white focus rim & scrolls smoothly
/// - Touch long-press opens the tooltip WITHOUT triggering [onTap]
class EpisodeInteractiveTile extends StatefulWidget {
  const EpisodeInteractiveTile({
    super.key,
    required this.fullTitle,
    required this.onTap,
    required this.builder,
    this.onHoverChange,
    this.onFocusChange,
    this.focusNode,
    this.autofocus = false,
  });

  final String fullTitle;
  final VoidCallback onTap;
  final Widget Function(BuildContext context, bool focused, bool hovered)
      builder;
  final ValueChanged<bool>? onHoverChange;
  final ValueChanged<bool>? onFocusChange;
  final FocusNode? focusNode;
  final bool autofocus;

  @override
  State<EpisodeInteractiveTile> createState() => _EpisodeInteractiveTileState();
}

class _EpisodeInteractiveTileState extends State<EpisodeInteractiveTile> {
  final GlobalKey<TooltipState> _tooltipKey = GlobalKey<TooltipState>();

  void _handleLongPress() {
    _tooltipKey.currentState?.ensureTooltipVisible();
  }

  @override
  Widget build(BuildContext context) {
    return EpisodeFullTitleTooltip(
      tooltipKey: _tooltipKey,
      message: widget.fullTitle,
      child: CupoFocusableBox(
        focusNode: widget.focusNode,
        autofocus: widget.autofocus,
        onTap: widget.onTap,
        onLongPress: _handleLongPress,
        onHoverChange: widget.onHoverChange,
        onFocusChange: widget.onFocusChange,
        builder: widget.builder,
      ),
    );
  }
}

/// Dual-mode adaptive episode collection shared by [PlayerEpisodeSheet] and
/// [DetailPage]:
/// - **Short-title mode**: compact multi-column [GridView.builder] (3–6 cols,
///   fixed `46dp` tile height, single-line centered labels).
/// - **Long-title mode**: virtualized row-based [ListView.builder] (1 col on
///   `< 460dp` portrait phones; 2 equal-height stretched cols on `>= 460dp`
///   landscape phones, tablets, desktops, and TVs) with natural flexible height
///   and zero fixed aspect-ratio lock.
class EpisodeAdaptiveCollection extends StatelessWidget {
  const EpisodeAdaptiveCollection({
    super.key,
    required this.itemCount,
    required this.isLongTitleMode,
    required this.itemBuilder,
    this.controller,
    this.shrinkWrap = false,
    this.physics,
    this.padding = EdgeInsets.zero,
    this.mainAxisSpacing = 10,
    this.crossAxisSpacing = 10,
    this.shortTileHeight = EpisodePickerHelper.minTileHeight,
    this.cacheExtent = 360,
  });

  final int itemCount;
  final bool isLongTitleMode;
  final Widget Function(
    BuildContext context,
    int index,
    EpisodeLayoutSpec layout,
  ) itemBuilder;
  final ScrollController? controller;
  final bool shrinkWrap;
  final ScrollPhysics? physics;
  final EdgeInsetsGeometry padding;
  final double mainAxisSpacing;
  final double crossAxisSpacing;
  final double shortTileHeight;
  final double cacheExtent;

  bool get _isStaticEmbedded =>
      shrinkWrap && physics is NeverScrollableScrollPhysics;

  Widget _buildLongRow(
    BuildContext context,
    int rowIndex,
    int rowCount,
    int columnCount,
    EpisodeLayoutSpec layout,
  ) {
    final isLastRow = rowIndex == rowCount - 1;
    final bottomGap = isLastRow ? 0.0 : mainAxisSpacing;
    if (columnCount == 1) {
      return Padding(
        key: ValueKey('episode_long_row_$rowIndex'),
        padding: EdgeInsets.only(bottom: bottomGap),
        child: itemBuilder(context, rowIndex, layout),
      );
    }
    final firstIdx = rowIndex * columnCount;
    final secondIdx = firstIdx + 1;
    return Padding(
      key: ValueKey('episode_long_row_$rowIndex'),
      padding: EdgeInsets.only(bottom: bottomGap),
      child: IntrinsicHeight(
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: itemBuilder(context, firstIdx, layout)),
            SizedBox(width: crossAxisSpacing),
            Expanded(
              child: secondIdx < itemCount
                  ? itemBuilder(context, secondIdx, layout)
                  : const SizedBox.shrink(),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildShortStaticColumn(
    BuildContext context,
    int columnCount,
    EpisodeLayoutSpec layout,
  ) {
    final rowCount = (itemCount / columnCount).ceil();
    final content = Column(
      key: const ValueKey('episode_short_grid'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var rowIndex = 0; rowIndex < rowCount; rowIndex++)
          Padding(
            padding: EdgeInsets.only(
              bottom: rowIndex == rowCount - 1 ? 0.0 : mainAxisSpacing,
            ),
            child: SizedBox(
              height: shortTileHeight,
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  for (var col = 0; col < columnCount; col++) ...[
                    if (col > 0) SizedBox(width: crossAxisSpacing),
                    Expanded(
                      child: (rowIndex * columnCount + col) < itemCount
                          ? itemBuilder(
                              context,
                              rowIndex * columnCount + col,
                              layout,
                            )
                          : const SizedBox.shrink(),
                    ),
                  ],
                ],
              ),
            ),
          ),
      ],
    );
    if (padding == EdgeInsets.zero) return content;
    return Padding(padding: padding, child: content);
  }

  Widget _buildLongStaticColumn(
    BuildContext context,
    int columnCount,
    EpisodeLayoutSpec layout,
  ) {
    final rowCount = (itemCount / columnCount).ceil();
    final content = Column(
      key: const ValueKey('episode_long_list'),
      crossAxisAlignment: CrossAxisAlignment.stretch,
      mainAxisSize: MainAxisSize.min,
      children: [
        for (var rowIndex = 0; rowIndex < rowCount; rowIndex++)
          _buildLongRow(context, rowIndex, rowCount, columnCount, layout),
      ],
    );
    if (padding == EdgeInsets.zero) return content;
    return Padding(padding: padding, child: content);
  }

  @override
  Widget build(BuildContext context) {
    return LayoutBuilder(
      builder: (context, constraints) {
        final availableWidth = constraints.maxWidth.isFinite
            ? constraints.maxWidth
            : MediaQuery.sizeOf(context).width;
        final columnCount = EpisodePickerHelper.columnCountForWidth(
          availableWidth,
          isLongTitleMode: isLongTitleMode,
        );
        final layout = EpisodeLayoutSpec(
          isLongTitleMode: isLongTitleMode,
          columnCount: columnCount,
          maxLines:
              isLongTitleMode ? EpisodePickerHelper.longTitleMaxLines : 1,
        );

        // When embedded inside an outer ScrollView (e.g. DetailPage), avoid
        // registering a dead nested Scrollable (maxScrollExtent == 0) so TV
        // D-Pad focus traversal smoothly auto-scrolls the outer ScrollView.
        if (_isStaticEmbedded) {
          if (!isLongTitleMode) {
            return _buildShortStaticColumn(context, columnCount, layout);
          }
          return _buildLongStaticColumn(context, columnCount, layout);
        }

        if (!isLongTitleMode) {
          return GridView.builder(
            key: const ValueKey('episode_short_grid'),
            controller: controller,
            shrinkWrap: shrinkWrap,
            physics: physics,
            padding: padding,
            scrollCacheExtent: shrinkWrap ? null : ScrollCacheExtent.pixels(cacheExtent),
            gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
              crossAxisCount: columnCount,
              mainAxisSpacing: mainAxisSpacing,
              crossAxisSpacing: crossAxisSpacing,
              mainAxisExtent: shortTileHeight,
            ),
            itemCount: itemCount,
            itemBuilder: (ctx, idx) => itemBuilder(ctx, idx, layout),
          );
        }

        final rowCount = (itemCount / columnCount).ceil();
        return ListView.builder(
          key: const ValueKey('episode_long_list'),
          controller: controller,
          shrinkWrap: shrinkWrap,
          physics: physics,
          padding: padding,
          scrollCacheExtent: shrinkWrap ? null : ScrollCacheExtent.pixels(cacheExtent),
          itemCount: rowCount,
          itemBuilder: (ctx, rowIndex) =>
              _buildLongRow(ctx, rowIndex, rowCount, columnCount, layout),
        );
      },
    );
  }
}

/// Interactive episode picker sheet used inside [PlayerPage] across all 5
/// platforms:
/// - Short titles: compact 3–6 column grid (`maxLines: 1`)
/// - Long variety/cloud titles: virtualized 1-col (`< 460dp`) or 2-col
///   (`>= 460dp`) flexible-height cards (`softWrap: true`, `maxLines: 4`)
///   showing full titles directly with no redundant top preview bar
/// - Lightweight `180ms` hover / touch long-press [EpisodeFullTitleTooltip]
///   fallback + strict bottom [SafeArea] & crisp TV D-Pad focus rim
class PlayerEpisodeSheet extends StatefulWidget {
  const PlayerEpisodeSheet({
    super.key,
    required this.source,
    required this.currentEpisodeIndex,
    required this.onSelectEpisode,
    this.chapters = const [],
    this.onSelectChapter,
    this.scrollController,
  });

  final PlaySource source;
  final int currentEpisodeIndex;
  final ValueChanged<int> onSelectEpisode;
  final List<MediaChapter> chapters;
  final ValueChanged<MediaChapter>? onSelectChapter;
  final ScrollController? scrollController;

  @override
  State<PlayerEpisodeSheet> createState() => _PlayerEpisodeSheetState();
}

class _PlayerEpisodeSheetState extends State<PlayerEpisodeSheet> {
  final _currentEpisodeFocusNode = FocusNode(debugLabel: 'CurrentEpisode');
  final _currentEpisodeKey = GlobalKey();
  ScrollController? _ownedController;
  ScrollController get _controller =>
      widget.scrollController ?? (_ownedController ??= ScrollController());
  EpisodeLayoutSpec? _layout;
  RenderSliverMultiBoxAdaptor? _rows;
  static const _spacing = 10.0;
  static const _alignment = 0.35;

  int get _index => widget.source.episodes.isEmpty
      ? -1
      : widget.currentEpisodeIndex.clamp(0, widget.source.episodes.length - 1);

  @override
  void initState() {
    super.initState();
    _scrollAndFocusCurrentEpisode();
  }

  @override
  void didUpdateWidget(PlayerEpisodeSheet oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.source != oldWidget.source ||
        widget.currentEpisodeIndex != oldWidget.currentEpisodeIndex ||
        widget.scrollController != oldWidget.scrollController) {
      _scrollAndFocusCurrentEpisode();
    }
  }

  @override
  void dispose() {
    _currentEpisodeFocusNode.dispose();
    _ownedController?.dispose();
    super.dispose();
  }

  double? _measuredRowOffset(int row) {
    final rows = _rows;
    if (rows == null || !rows.attached) return null;
    final first = rows.firstChild;
    final last = rows.lastChild;
    if (first == null || last == null || !first.hasSize || !last.hasSize) {
      return null;
    }
    final start = rows.childScrollOffset(first);
    final lastOffset = rows.childScrollOffset(last);
    if (start == null || lastOffset == null) return null;

    // Anchor each estimate at the measured edge nearest the missing row.
    final end = lastOffset + last.size.height;
    final from = rows.indexOf(first);
    final to = rows.indexOf(last) + 1;
    final stride = (end - start) / (to - from);
    return row < from
        ? start - (from - row) * stride
        : end + (row - to) * stride;
  }

  void _scrollAndFocusCurrentEpisode() {
    final index = _index;
    if (index < 0) return;
    final source = widget.source;
    final initialFocus = FocusManager.instance.primaryFocus;
    var jumps = 0;
    void locate(Duration _) {
      if (!mounted || widget.source != source || _index != index ||
          !_controller.hasClients) {
        return;
      }
      final focus = FocusManager.instance.primaryFocus;
      if (jumps > 0 && focus != initialFocus && focus?.context
          ?.findAncestorWidgetOfExactType<PlayerEpisodeSheet>() == widget) {
        return;
      }
      final position = _controller.position;
      final layout = _layout;
      if (layout == null ||
          !position.hasViewportDimension ||
          !position.hasContentDimensions ||
          position.viewportDimension <= 0) {
        return;
      }
      final tile = _currentEpisodeKey.currentContext;
      if (tile != null) {
        Scrollable.ensureVisible(tile, alignment: _alignment);
        _currentEpisodeFocusNode.requestFocus();
        return;
      }

      final row = index ~/ layout.columnCount;
      final rowOffset = layout.isLongTitleMode
          ? _measuredRowOffset(row) ?? row * 74.0
          : row * (EpisodePickerHelper.minTileHeight + _spacing);
      final offset = (rowOffset - position.viewportDimension * _alignment)
          .clamp(0.0, position.maxScrollExtent);
      if (jumps == 3 || offset == position.pixels) return;
      jumps++;
      _controller.jumpTo(offset);
      WidgetsBinding.instance.addPostFrameCallback(locate);
    }

    WidgetsBinding.instance.addPostFrameCallback(locate);
  }

  @override
  Widget build(BuildContext context) {
    final source = widget.source;
    final chapters = widget.chapters;
    final onSelectChapter = widget.onSelectChapter;
    final episodes = source.episodes;
    final currentIndex = _index;
    final labels = [
      for (final ep in episodes) EpisodePickerHelper.tileLabel(ep),
    ];
    final isLongMode = EpisodePickerHelper.hasLongTitles(labels);
    final isCompactHeight = MediaQuery.sizeOf(context).height < 450;

    return SafeArea(
      top: false,
      child: Padding(
        padding: EdgeInsets.fromLTRB(
          16,
          isCompactHeight ? 10 : 14,
          16,
          isCompactHeight ? 10 : 16,
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            if (chapters.isNotEmpty && onSelectChapter != null)
              SizedBox(
                height: 48,
                child: Row(
                  children: [
                    Text(
                      '章节（${chapters.length}）',
                      style: const TextStyle(color: CupoColors.textSecondary),
                    ),
                    Expanded(
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        itemCount: chapters.length,
                        separatorBuilder: (_, _) => const SizedBox(width: 8),
                        itemBuilder: (_, i) => Center(
                          child: CupoFocusPill(
                            label:
                                '${formatPlaybackTime(chapters[i].startMs)} · ${chapters[i].title}',
                            selected: false,
                            backgroundColor: CupoColors.surfaceElevated,
                            onSelect: () => onSelectChapter(chapters[i]),
                          ),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
            Text(
              '选集 · ${source.name}（共 ${episodes.length} 集）',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: CupoColors.textPrimary,
                fontSize: 15.5,
                fontWeight: FontWeight.w700,
              ),
            ),
            SizedBox(height: isCompactHeight ? 8 : 12),
            Expanded(
              child: EpisodeAdaptiveCollection(
                controller: _controller,
                mainAxisSpacing: _spacing,
                itemCount: episodes.length,
                isLongTitleMode: isLongMode,
                itemBuilder: (context, idx, layout) {
                  _layout = layout;
                  final renderObject =
                      layout.isLongTitleMode ? context.findRenderObject() : null;
                  _rows = renderObject is RenderSliverMultiBoxAdaptor
                      ? renderObject
                      : null;
                  final ep = episodes[idx];
                  final selected = idx == currentIndex;
                  final fullTitle = EpisodePickerHelper.fullTitle(ep);
                  final displayLabel = labels[idx];

                  final tile = EpisodeInteractiveTile(
                    key: ValueKey('player_episode_tile_$idx'),
                    fullTitle: fullTitle,
                    focusNode: selected ? _currentEpisodeFocusNode : null,
                    onTap: () => widget.onSelectEpisode(idx),
                    builder: (_, focused, hovered) => AnimatedContainer(
                      duration: const Duration(milliseconds: 140),
                      constraints: const BoxConstraints(
                        minHeight: EpisodePickerHelper.minTileHeight,
                      ),
                      alignment: layout.isLongTitleMode
                          ? Alignment.centerLeft
                          : Alignment.center,
                      padding: EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: layout.isLongTitleMode ? 10 : 6,
                      ),
                      decoration: BoxDecoration(
                        color: selected
                            ? CupoColors.red
                            : (focused || hovered
                                ? CupoColors.surfaceElevated
                                : const Color(0xFF1A1E29)),
                        borderRadius: BorderRadius.circular(10),
                        border: Border.all(
                          color: focused
                              ? Colors.white
                              : (selected
                                  ? CupoColors.red
                                  : (hovered
                                      ? Colors.white.withValues(alpha: 0.35)
                                      : CupoColors.hairline)),
                          // Keep variable row heights stable while focus animates.
                          width: selected ? 2.4 : 2.0,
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
                      child: Align(
                        alignment: layout.isLongTitleMode
                            ? Alignment.centerLeft
                            : Alignment.center,
                        child: Text(
                          displayLabel,
                          softWrap: layout.isLongTitleMode,
                          maxLines: layout.maxLines,
                          overflow: TextOverflow.ellipsis,
                          textAlign: layout.isLongTitleMode
                              ? TextAlign.left
                              : TextAlign.center,
                          style: TextStyle(
                            color: selected || focused
                                ? Colors.white
                                : CupoColors.textPrimary,
                            fontSize: 12.5,
                            height: layout.isLongTitleMode ? 1.35 : 1.25,
                            fontWeight: selected || focused
                                ? FontWeight.w700
                                : FontWeight.w500,
                          ),
                        ),
                      ),
                    ),
                  );
                  return selected
                      ? KeyedSubtree(key: _currentEpisodeKey, child: tile)
                      : tile;
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
