import 'package:cached_network_image/cached_network_image.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/media_meta.dart';
import '../../core/models/playback_models.dart';
import '../../core/models/vod_item.dart';
import '../../core/sources/source_manager.dart';
import '../../core/utils/title_cleaner.dart';
import '../theme/cupo_theme.dart';
import '../widgets/cinema_backdrop.dart';
import '../widgets/lan_push_qr_dialog.dart';
import '../widgets/multi_repo_switcher_dialog.dart';
import '../widgets/poster_card.dart';
import '../widgets/tv_focusable.dart';

/// Cinema Home Page: top `CinemaBackdrop` hero stage (live-updated on hover/focus),
/// "继续观看" horizontal history rail with red progress bars, "热门推荐" poster
/// wall, and a sleek first-run onboarding card when no sites are configured.
class HomePage extends StatefulWidget {
  const HomePage({
    super.key,
    required this.sourceManager,
    required this.onOpenDetail,
    required this.onPlayItem,
    required this.onResumeHistory,
    required this.onGoSettings,
    this.scrollController,
  });

  final SourceManager sourceManager;
  final ValueChanged<VodItem> onOpenDetail;
  final ValueChanged<VodItem> onPlayItem;
  final ValueChanged<WatchHistoryItem> onResumeHistory;
  final VoidCallback onGoSettings;
  final ScrollController? scrollController;

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  late final ScrollController _scrollController;
  late final bool _ownsScrollController;
  VodItem? _featuredItem;
  MediaMeta? _featuredMeta;
  String _lastMetaKey = '';

  @override
  void initState() {
    super.initState();
    _ownsScrollController = widget.scrollController == null;
    _scrollController = widget.scrollController ?? ScrollController();
    widget.sourceManager.addListener(_onManagerChanged);
    _syncDefaultFeatured();
  }

  @override
  void dispose() {
    widget.sourceManager.removeListener(_onManagerChanged);
    if (_ownsScrollController) {
      _scrollController.dispose();
    }
    super.dispose();
  }

  void _onManagerChanged() {
    if (!mounted) return;
    _syncDefaultFeatured();
    setState(() {});
  }

  void _syncDefaultFeatured() {
    final items = widget.sourceManager.homeData.items;
    if (items.isEmpty) {
      _featuredItem = null;
      _featuredMeta = null;
      _lastMetaKey = '';
      return;
    }
    final next =
        items.where((e) => e.vodKey == _featuredItem?.vodKey).firstOrNull ??
            items.first;
    if (!identical(next, _featuredItem)) _selectFeatured(next, notify: false);
  }

  void _selectFeatured(VodItem item, {bool notify = true}) {
    _featuredItem = item;
    final key = '${item.title}|${item.year}';
    if (key != _lastMetaKey) {
      _lastMetaKey = key;
      _featuredMeta = null;
      widget.sourceManager.mediaMetaService
          .fetchMeta(item.title, rawYear: item.year)
          .then((meta) {
        if (!mounted || _lastMetaKey != key) return;
        setState(() => _featuredMeta = meta);
      }).catchError((_) {});
    }
    if (notify && mounted) setState(() {});
  }

  Future<void> _showMultiRepoSwitcher() async {
    final msg = await showMultiRepoSwitcherDialog(
      context,
      sourceManager: widget.sourceManager,
    );
    if (!mounted || msg == null || msg.isEmpty) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(msg)));
  }

  Future<void> _showLanPushQrDialog() async {
    await showLanPushQrDialog(
      context,
      sourceManager: widget.sourceManager,
      title: '手机扫码 10 秒导源',
      readyHint: '手机连同一 Wi-Fi 扫码，即可一键推送 TVBox 订阅、网盘站、直播源或网盘 Cookie',
      onPushApplied: (_, result) {
        if (!mounted || !result.ok) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('扫码导源成功：${result.message}')),
        );
      },
    );
  }

  @override
  Widget build(BuildContext context) {
    final manager = widget.sourceManager;
    final sites = manager.sites;
    final items = manager.homeData.items;
    final isWide = CupoBreakpoints.isWide(context);
    final viewPadding = MediaQuery.paddingOf(context);
    final rightInset = viewPadding.right;
    final topInset = viewPadding.top;
    final bottomInset = viewPadding.bottom;
    final leftPad = isWide ? 32.0 : 16.0;
    final rightPad = (isWide ? 32.0 : 16.0) + rightInset;

    if (sites.isEmpty && items.isEmpty && !manager.isLoadingHome) {
      return _buildOnboarding(isWide, viewPadding);
    }

    final heroItem = _featuredItem ?? (items.isNotEmpty ? items.first : null);

    return RefreshIndicator(
      color: CupoColors.red,
      backgroundColor: CupoColors.surface,
      onRefresh: () => manager.loadHome(forceRefresh: true),
      child: CustomScrollView(
        scrollCacheExtent: const ScrollCacheExtent.pixels(480),
        key: const PageStorageKey('cupo_home_scroll'),
        controller: _scrollController,
        slivers: [
          if (heroItem != null)
            SliverToBoxAdapter(
              child: _buildHeroStage(heroItem, isWide, topInset, rightInset),
            )
          else if (manager.isLoadingHome)
            const SliverToBoxAdapter(
              child: SizedBox(
                height: 300,
                child: Center(
                  child: CircularProgressIndicator(color: CupoColors.red),
                ),
              ),
            ),

          if (sites.isEmpty && items.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  leftPad,
                  10,
                  rightPad,
                  4,
                ),
                child: Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 16,
                    vertical: 12,
                  ),
                  decoration: BoxDecoration(
                    color: CupoColors.surface,
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: CupoColors.hairline),
                  ),
                  child: Wrap(
                    spacing: 12,
                    runSpacing: 8,
                    crossAxisAlignment: WrapCrossAlignment.center,
                    children: [
                      const Text(
                        '欢迎来到 CupO-X 私人影院 · 公开版零内置源，手机扫码 10 秒导源后点片即搜即播',
                        style: TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 13,
                        ),
                      ),
                      FilledButton.icon(
                        key: const ValueKey('home_lan_push_btn'),
                        onPressed: _showLanPushQrDialog,
                        icon: const Icon(Icons.qr_code_2_rounded, size: 16),
                        label: const Text('手机扫码导源'),
                      ),
                      OutlinedButton.icon(
                        onPressed: widget.onGoSettings,
                        icon: const Icon(Icons.link_rounded, size: 16),
                        label: const Text('导入订阅'),
                      ),
                      OutlinedButton.icon(
                        onPressed: widget.onGoSettings,
                        icon: const Icon(
                          Icons.qr_code_scanner_rounded,
                          size: 16,
                        ),
                        label: const Text('绑定夸克 4K'),
                      ),
                    ],
                  ),
                ),
              ),
            ),

          if (manager.homeError.isNotEmpty)
            SliverToBoxAdapter(
              child: Padding(
                padding: EdgeInsets.fromLTRB(leftPad, 8, rightPad, 4),
                child: Container(
                  padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                  decoration: BoxDecoration(
                    color: CupoColors.red.withValues(alpha: 0.14),
                    borderRadius: BorderRadius.circular(10),
                    border: Border.all(
                      color: CupoColors.red.withValues(alpha: 0.4),
                    ),
                  ),
                  child: Row(
                    children: [
                      const Icon(
                        Icons.warning_amber_rounded,
                        color: CupoColors.red,
                        size: 18,
                      ),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          manager.homeError,
                          style: const TextStyle(
                            color: CupoColors.textPrimary,
                            fontSize: 12.5,
                          ),
                        ),
                      ),
                      CupoTvActionButton(
                        key: const ValueKey('home_error_retry_btn'),
                        variant: CupoTvActionButtonVariant.primary,
                        icon: Icons.refresh_rounded,
                        label: '重试',
                        ensureVisibleOnFocus: true,
                        padding: const EdgeInsets.symmetric(
                          horizontal: 14,
                          vertical: 8,
                        ),
                        onPressed: () => manager.loadHome(forceRefresh: true),
                      ),
                    ],
                  ),
                ),
              ),
            ),

          // Continue Watching rail
          SliverToBoxAdapter(
            child: ValueListenableBuilder(
              valueListenable: manager.storage.watchHistoryRevision,
              builder: (_, _, _) {
                final history = manager.storage.isInitialized
                    ? manager.storage.getWatchHistory()
                    : const <WatchHistoryItem>[];
                if (history.isEmpty) return const SizedBox.shrink();
                return Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Padding(
                      padding: EdgeInsets.fromLTRB(
                        leftPad,
                        18,
                        rightPad,
                        12,
                      ),
                      child: const Text(
                        '继续观看',
                        style: TextStyle(
                          color: CupoColors.textPrimary,
                          fontSize: 18,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                    SizedBox(
                      height: 256,
                      child: ListView.separated(
                        scrollDirection: Axis.horizontal,
                        padding: EdgeInsets.fromLTRB(leftPad, 6, rightPad, 6),
                        itemCount: history.length.clamp(0, 16),
                        separatorBuilder: (_, _) => const SizedBox(width: 14),
                        itemBuilder: (_, idx) {
                          final h = history[idx];
                          return PosterCard(
                            width: 122,
                            title: h.title,
                            posterUrl: h.posterUrl,
                            remarks: h.episodeName,
                            subtitle: h.positionMs > 0
                                ? '已看 ${formatPlaybackTime(h.positionMs)}'
                                : h.siteName,
                            progress: h.progress > 0 ? h.progress : 0.05,
                            isPanSource: widget.sourceManager.isPanSiteKey(h.siteKey),
                            onTap: () => widget.onResumeHistory(h),
                          );
                        },
                      ),
                    ),
                  ],
                );
              },
            ),
          ),

          // Trending / Recommended wall
          SliverToBoxAdapter(
            child: Padding(
              padding: EdgeInsets.fromLTRB(
                leftPad,
                16,
                rightPad,
                12,
              ),
              child: Row(
                children: [
                  const Text(
                    '热门推荐',
                    style: TextStyle(
                      color: CupoColors.textPrimary,
                      fontSize: 18,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 10),
                  if (manager.activeSite != null)
                    Flexible(
                      child: Text(
                        manager.activeSite!.name,
                        maxLines: 1,
                        overflow: TextOverflow.ellipsis,
                        style: const TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 13,
                        ),
                      ),
                    ),
                  if (manager.isMultiRepo) ...[
                    const SizedBox(width: 10),
                    CupoFocusPill(
                      key: const ValueKey('home_quick_switch_repo_btn'),
                      label: '换仓',
                      selected: false,
                      fontSize: 12,
                      padding: const EdgeInsets.symmetric(
                        horizontal: 10,
                        vertical: 5,
                      ),
                      leading: const Icon(
                        Icons.layers_rounded,
                        size: 14,
                        color: CupoColors.gold,
                      ),
                      onSelect: _showMultiRepoSwitcher,
                    ),
                  ],
                  const Spacer(),
                  if (manager.isLoadingHome)
                    const SizedBox(
                      width: 15,
                      height: 15,
                      child: CircularProgressIndicator(
                        strokeWidth: 2,
                        color: CupoColors.red,
                      ),
                    ),
                ],
              ),
            ),
          ),

          if (items.isEmpty && !manager.isLoadingHome)
            SliverToBoxAdapter(
              child: Padding(
                padding: const EdgeInsets.all(36),
                child: Center(
                  child: Column(
                    children: [
                      const Icon(
                        Icons.movie_filter_outlined,
                        color: CupoColors.textMuted,
                        size: 40,
                      ),
                      const SizedBox(height: 10),
                      const Text(
                        '当前站源暂无推荐片单，可下拉刷新或切换其他站源',
                        style: TextStyle(color: CupoColors.textSecondary),
                      ),
                      const SizedBox(height: 12),
                      CupoTvActionButton(
                        key: const ValueKey('home_empty_refresh_btn'),
                        variant: CupoTvActionButtonVariant.secondary,
                        icon: Icons.refresh_rounded,
                        label: '刷新片单',
                        ensureVisibleOnFocus: true,
                        onPressed: () => manager.loadHome(forceRefresh: true),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                leftPad,
                4,
                rightPad,
                36 + bottomInset,
              ),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithMaxCrossAxisExtent(
                  maxCrossAxisExtent: isWide ? 185 : 135,
                  mainAxisSpacing: 18,
                  crossAxisSpacing: isWide ? 16 : 12,
                  childAspectRatio: 0.56,
                ),
                delegate: SliverChildBuilderDelegate(
                  (_, idx) {
                    final item = items[idx];
                    return PosterCard(
                      title: item.title,
                      posterUrl: item.posterUrl,
                      remarks: item.remarks,
                      score: item.score,
                      playSources: item.playSources,
                      isPanSource:
                          widget.sourceManager.isPanSiteKey(item.siteKey),
                      onHighlight: () => _selectFeatured(item),
                      onTap: () => widget.onOpenDetail(item),
                    );
                  },
                  childCount: items.length,
                ),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildHeroStage(
    VodItem item,
    bool isWide,
    double topInset,
    double rightInset,
  ) {
    final cleanTitle = TitleCleaner.cleanTitle(item.title);
    final score = TitleCleaner.extractScore(item.score) ??
        ((_featuredMeta != null && _featuredMeta!.hasValidRating)
            ? _featuredMeta!.rating
            : null);
    final year = item.year.isNotEmpty ? item.year : (_featuredMeta?.year ?? '');
    final genres = _featuredMeta?.genres ?? const <String>[];
    final overview = _featuredMeta?.overview.isNotEmpty == true
        ? _featuredMeta!.overview
        : item.content;
    final logoUrl = _featuredMeta?.clearLogoUrl ?? '';
    final cleanRemark = TitleCleaner.cleanRemarks(item.remarks);
    final showRemarkTag = cleanRemark.isNotEmpty &&
        !TitleCleaner.isDuplicateRemarks(cleanRemark, genres);

    return CinemaBackdrop(
      title: cleanTitle,
      posterUrl: item.posterUrl,
      meta: _featuredMeta,
      height: (isWide ? 380 : 320) + topInset,
      overlay: Padding(
        padding: EdgeInsets.fromLTRB(
          isWide ? 32 : 18,
          (isWide ? 28 : 20) + topInset,
          (isWide ? 32 : 18) + rightInset,
          20,
        ),
        child: Align(
          alignment: Alignment.bottomLeft,
          child: ConstrainedBox(
            constraints: BoxConstraints(maxWidth: isWide ? 520 : double.infinity),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                if (logoUrl.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(bottom: 10),
                    child: CachedNetworkImage(
                      imageUrl: logoUrl,
                      height: isWide ? 56 : 42,
                      fit: BoxFit.contain,
                      alignment: Alignment.centerLeft,
                      errorWidget: (_, _, _) => Text(
                        cleanTitle,
                        maxLines: 2,
                        overflow: TextOverflow.ellipsis,
                        style: TextStyle(
                          color: CupoColors.textPrimary,
                          fontSize: isWide ? 32 : 24,
                          fontWeight: FontWeight.w800,
                        ),
                      ),
                    ),
                  )
                else
                  Text(
                    cleanTitle,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: TextStyle(
                      color: CupoColors.textPrimary,
                      fontSize: isWide ? 32 : 24,
                      fontWeight: FontWeight.w800,
                      height: 1.15,
                    ),
                  ),
                const SizedBox(height: 10),
                Wrap(
                  spacing: 8,
                  runSpacing: 6,
                  children: [
                    if (score != null)
                      _HeroTag(
                        label: '★ ${score.toStringAsFixed(1)}',
                        color: CupoColors.gold,
                        bg: CupoColors.gold.withValues(alpha: 0.16),
                      ),
                    if (year.isNotEmpty) _HeroTag(label: year),
                    for (final g in genres.take(3)) _HeroTag(label: g),
                    if (showRemarkTag) _HeroTag(label: cleanRemark),
                  ],
                ),
                if (overview.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Text(
                    overview,
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: CupoColors.textSecondary,
                      fontSize: 13.5,
                      height: 1.5,
                    ),
                  ),
                ],
                const SizedBox(height: 16),
                Row(
                  children: [
                    FilledButton.icon(
                      onPressed: () => widget.onPlayItem(item),
                      icon: const Icon(Icons.play_arrow_rounded, size: 20),
                      label: const Text('立即播放'),
                    ),
                    const SizedBox(width: 12),
                    OutlinedButton.icon(
                      onPressed: () => widget.onOpenDetail(item),
                      style: OutlinedButton.styleFrom(
                        backgroundColor: const Color(0x8814171F),
                      ),
                      icon: const Icon(Icons.info_outline_rounded, size: 18),
                      label: const Text('更多详情'),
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

  Widget _buildOnboarding(bool isWide, EdgeInsets viewPadding) {
    return Center(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          isWide ? 40 : 20,
          (isWide ? 40 : 20) + viewPadding.top,
          (isWide ? 40 : 20) + viewPadding.right,
          (isWide ? 40 : 20) + viewPadding.bottom,
        ),
        child: Container(
          constraints: const BoxConstraints(maxWidth: 640),
          padding: EdgeInsets.all(isWide ? 36 : 24),
          decoration: BoxDecoration(
            color: CupoColors.surface,
            borderRadius: BorderRadius.circular(22),
            border: Border.all(color: CupoColors.hairline),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.5),
                blurRadius: 36,
                offset: const Offset(0, 16),
              ),
            ],
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              const CupoBrandMark(logoSize: 42, fontSize: 24),
              const SizedBox(height: 18),
              const Text(
                '欢迎来到 CupO-X 私人影院',
                style: TextStyle(
                  color: CupoColors.textPrimary,
                  fontSize: 24,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 10),
              const Text(
                '当前尚未导入任何站源（公开版为纯本地空壳播放器）。点击下方「手机扫码导源」10 秒即可通过手机浏览器推送 TVBox JSON 订阅、网盘目录站或 M3U/TXT 直播源，也可扫码绑定夸克 / 百度 / UC 网盘畅享无损 4K 原画硬解播放。',
                style: TextStyle(
                  color: CupoColors.textSecondary,
                  fontSize: 14,
                  height: 1.65,
                ),
              ),
              const SizedBox(height: 24),
              Wrap(
                spacing: 12,
                runSpacing: 12,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('home_onboarding_lan_push_btn'),
                    onPressed: _showLanPushQrDialog,
                    icon: const Icon(Icons.qr_code_2_rounded, size: 19),
                    label: const Text('手机扫码导源'),
                  ),
                  OutlinedButton.icon(
                    onPressed: widget.onGoSettings,
                    icon: const Icon(Icons.link_rounded, size: 19),
                    label: const Text('导入订阅'),
                  ),
                  OutlinedButton.icon(
                    onPressed: widget.onGoSettings,
                    icon: const Icon(Icons.qr_code_scanner_rounded, size: 19),
                    label: const Text('绑定夸克 4K'),
                  ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }
}

class _HeroTag extends StatelessWidget {
  const _HeroTag({
    required this.label,
    this.color = CupoColors.textPrimary,
    this.bg = const Color(0x991C202B),
  });

  final String label;
  final Color color;
  final Color bg;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 3.5),
      decoration: BoxDecoration(
        color: bg,
        borderRadius: BorderRadius.circular(7),
        border: Border.all(color: CupoColors.hairline),
      ),
      child: Text(
        label,
        style: TextStyle(
          color: color,
          fontSize: 11.5,
          fontWeight: FontWeight.w600,
        ),
      ),
    );
  }
}
