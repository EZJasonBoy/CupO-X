import 'package:material_ui/material_ui.dart';

import '../../core/models/playback_models.dart';
import '../../core/models/vod_item.dart';
import '../../core/sources/source_manager.dart';
import '../theme/cupo_theme.dart';
import '../widgets/poster_card.dart';
import '../widgets/tv_focusable.dart';

/// Library Page: segmented switch between "观影历史" (with red progress bar,
/// episode timestamp, one-tap resume, per-item delete & clear all) and
/// "我的收藏" (favorites poster grid).
class LibraryPage extends StatefulWidget {
  const LibraryPage({
    super.key,
    required this.sourceManager,
    required this.onResumeHistory,
    required this.onOpenDetail,
  });

  final SourceManager sourceManager;
  final ValueChanged<WatchHistoryItem> onResumeHistory;
  final ValueChanged<VodItem> onOpenDetail;

  @override
  State<LibraryPage> createState() => _LibraryPageState();
}

class _LibraryPageState extends State<LibraryPage> {
  int _segment = 0; // 0 = history, 1 = favorites

  @override
  void initState() {
    super.initState();
    widget.sourceManager.addListener(_refresh);
    widget.sourceManager.storage.watchHistoryRevision.addListener(_refresh);
  }

  @override
  void dispose() {
    widget.sourceManager.removeListener(_refresh);
    widget.sourceManager.storage.watchHistoryRevision.removeListener(_refresh);
    super.dispose();
  }

  void _refresh() {
    if (mounted) setState(() {});
  }

  Future<void> _confirmClearHistory() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('清空观影历史'),
        content: const Text('确认清空全部观影记录与断点进度吗？此操作不可撤销。'),
        actions: [
          TextButton(
            autofocus: true,
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('确认清空'),
          ),
        ],
      ),
    );
    if (ok == true) {
      await widget.sourceManager.storage.clearWatchHistory();
    }
  }

  @override
  Widget build(BuildContext context) {
    final isWide = CupoBreakpoints.isWide(context);
    final storage = widget.sourceManager.storage;
    final history = storage.isInitialized
        ? storage.getWatchHistory()
        : const <WatchHistoryItem>[];
    final favorites = storage.isInitialized
        ? storage.getFavorites()
        : const <FavoriteItem>[];
    final columns = isWide
        ? (MediaQuery.sizeOf(context).width >= 1240 ? 6 : 5)
        : 3;

    final viewPadding = MediaQuery.paddingOf(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        isWide ? 32 : 16,
        20 + viewPadding.top,
        (isWide ? 32 : 16) + viewPadding.right,
        viewPadding.bottom,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      CupoFocusPill(
                        key: const ValueKey('library_seg_history'),
                        label: '观影历史 (${history.length})',
                        selected: _segment == 0,
                        autoSelectOnFocus: true,
                        fontSize: 13.5,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 9,
                        ),
                        onSelect: () => setState(() => _segment = 0),
                      ),
                      const SizedBox(width: 10),
                      CupoFocusPill(
                        key: const ValueKey('library_seg_favorites'),
                        label: '我的收藏 (${favorites.length})',
                        selected: _segment == 1,
                        autoSelectOnFocus: true,
                        fontSize: 13.5,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 16,
                          vertical: 9,
                        ),
                        onSelect: () => setState(() => _segment = 1),
                      ),
                    ],
                  ),
                ),
              ),
              if (_segment == 0 && history.isNotEmpty) ...[
                const SizedBox(width: 6),
                TextButton.icon(
                  onPressed: _confirmClearHistory,
                  style: TextButton.styleFrom(
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    minimumSize: const Size(0, 36),
                  ),
                  icon: const Icon(
                    Icons.delete_sweep_outlined,
                    size: 18,
                    color: CupoColors.textSecondary,
                  ),
                  label: Text(
                    isWide ? '清空历史' : '清空',
                    style: const TextStyle(color: CupoColors.textSecondary),
                  ),
                ),
              ],
            ],
          ),
          const SizedBox(height: 18),
          Expanded(
            child: _segment == 0
                ? _buildHistoryGrid(history, columns, isWide)
                : _buildFavoritesGrid(favorites, columns, isWide),
          ),
        ],
      ),
    );
  }

  Widget _buildHistoryGrid(
    List<WatchHistoryItem> history,
    int columns,
    bool isWide,
  ) {
    if (history.isEmpty) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.history_rounded,
              size: 46,
              color: CupoColors.textMuted,
            ),
            SizedBox(height: 10),
            Text(
              '还没有观影记录，开始看片后会自动记录精确断点',
              style: TextStyle(color: CupoColors.textSecondary),
            ),
          ],
        ),
      );
    }

    return GridView.builder(
      scrollCacheExtent: const ScrollCacheExtent.pixels(480),
      padding: const EdgeInsets.only(bottom: 32),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: columns,
        mainAxisSpacing: 18,
        crossAxisSpacing: isWide ? 16 : 12,
        childAspectRatio: isWide ? 0.54 : 0.48,
      ),
      itemCount: history.length,
      itemBuilder: (_, idx) {
        final item = history[idx];
        final timeStr = item.positionMs > 0
            ? '${formatPlaybackTime(item.positionMs)} / ${formatPlaybackTime(item.durationMs)}'
            : item.siteName;

        return Stack(
          children: [
            PosterCard(
              title: item.title,
              posterUrl: item.posterUrl,
              remarks: item.episodeName,
              subtitle: timeStr,
              progress: item.progress > 0 ? item.progress : 0.04,
              isPanSource: widget.sourceManager.isPanSiteKey(item.siteKey),
              onTap: () => widget.onResumeHistory(item),
            ),
            Positioned(
              top: 6,
              right: 6,
              child: CupoFocusableBox(
                onTap: () async {
                  await widget.sourceManager.storage
                      .removeWatchHistory(item.vodKey);
                },
                builder: (_, focused, hovered) => Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: focused
                        ? CupoColors.red
                        : const Color(0xCC0A0B0E),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: focused ? Colors.white : CupoColors.hairline,
                      width: focused ? 1.8 : 1.0,
                    ),
                  ),
                  child: const Icon(
                    Icons.close_rounded,
                    size: 14,
                    color: CupoColors.textPrimary,
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }

  Widget _buildFavoritesGrid(
    List<FavoriteItem> favorites,
    int columns,
    bool isWide,
  ) {
    if (favorites.isEmpty) {
      return const Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            Icon(
              Icons.bookmark_border_rounded,
              size: 46,
              color: CupoColors.textMuted,
            ),
            SizedBox(height: 10),
            Text(
              '我的片单为空，在影片详情页点击「收藏」即可加入',
              style: TextStyle(color: CupoColors.textSecondary),
            ),
          ],
        ),
      );
    }

    return GridView.builder(
      scrollCacheExtent: const ScrollCacheExtent.pixels(480),
      padding: const EdgeInsets.only(bottom: 32),
      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
        crossAxisCount: columns,
        mainAxisSpacing: 18,
        crossAxisSpacing: isWide ? 16 : 12,
        childAspectRatio: isWide ? 0.56 : 0.50,
      ),
      itemCount: favorites.length,
      itemBuilder: (_, idx) {
        final fav = favorites[idx];
        return Stack(
          children: [
            PosterCard(
              title: fav.title,
              posterUrl: fav.posterUrl,
              remarks: fav.remarks,
              subtitle: fav.siteName,
              isPanSource: widget.sourceManager.isPanSiteKey(fav.siteKey),
              onTap: () => widget.onOpenDetail(
                VodItem(
                  id: fav.vodId,
                  siteKey: fav.siteKey,
                  siteName: fav.siteName,
                  title: fav.title,
                  posterUrl: fav.posterUrl,
                  remarks: fav.remarks,
                  year: fav.year,
                ),
              ),
            ),
            Positioned(
              top: 6,
              right: 6,
              child: CupoFocusableBox(
                onTap: () async {
                  await widget.sourceManager.storage
                      .removeFavorite(fav.siteKey, fav.vodId);
                  if (mounted) setState(() {});
                },
                builder: (_, focused, hovered) => Container(
                  padding: const EdgeInsets.all(4),
                  decoration: BoxDecoration(
                    color: focused
                        ? CupoColors.red
                        : const Color(0xCC0A0B0E),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(
                      color: focused ? Colors.white : CupoColors.hairline,
                      width: focused ? 1.8 : 1.0,
                    ),
                  ),
                  child: const Icon(
                    Icons.close_rounded,
                    size: 14,
                    color: CupoColors.textPrimary,
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}
