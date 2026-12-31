import 'dart:async';

import 'package:material_ui/material_ui.dart';

import '../../core/models/live_models.dart';
import '../../core/models/site_config.dart';
import '../../core/player/live_channel_navigator.dart';
import '../../core/sources/source_manager.dart';
import '../theme/cupo_theme.dart';
import '../widgets/lan_push_qr_dialog.dart';
import '../widgets/tv_focusable.dart';
import 'player_page.dart';

typedef LivePlayerLauncher = Future<void> Function(
  List<LiveGroup> groups,
  int groupIndex,
  int channelIndex,
  String sourceUrl,
);

/// Live TV Page: source selector, group bar, multi-line channel grid, and
/// direct entry into `PlayerPage.live` with automatic first-visit playback
/// (with anti-loop guard on back) and in-player remote channel/line switching.
class LivePage extends StatefulWidget {
  const LivePage({
    super.key,
    required this.sourceManager,
    required this.onGoSettings,
    this.isActiveTab = false,
    this.onOpenLivePlayer,
  });

  final SourceManager sourceManager;
  final VoidCallback onGoSettings;
  final bool isActiveTab;
  final LivePlayerLauncher? onOpenLivePlayer;

  @override
  State<LivePage> createState() => _LivePageState();
}

class _LivePageState extends State<LivePage> {
  int _selectedSourceIndex = 0;
  int _selectedGroupIndex = 0;
  int _requestSeq = 0;
  int _loadedRevision = -1;
  bool _isLoading = false;
  bool _autoPlayArmedForVisit = false;
  bool _isPlayerRouteOpen = false;
  bool _didRestoreInitialSource = false;
  String _error = '';
  List<LiveGroup> _groups = const [];
  String _loadedUrl = '';
  final FocusNode _errorRetryFocusNode = FocusNode(debugLabel: 'LiveErrorRetry');

  @override
  void initState() {
    super.initState();
    _autoPlayArmedForVisit = widget.isActiveTab;
  }

  bool _visible = false;

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final visible = TickerMode.valuesOf(context).enabled;
    if (_visible == visible) return;
    _visible = visible;
    if (visible) {
      widget.sourceManager.addListener(_syncAndLoad);
      _syncAndLoad();
      _maybeAutoPlayOnEnter();
    } else {
      widget.sourceManager.removeListener(_syncAndLoad);
    }
  }

  @override
  void didUpdateWidget(covariant LivePage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (!oldWidget.isActiveTab && widget.isActiveTab && !_isPlayerRouteOpen) {
      // User just navigated into the Live tab from another tab: arm one-shot
      // auto-play for this visit.
      _autoPlayArmedForVisit = true;
      if (_visible) _maybeAutoPlayOnEnter();
    } else if (oldWidget.isActiveTab && !widget.isActiveTab) {
      // Leaving Live tab disarms pending auto-play until next entry.
      _autoPlayArmedForVisit = false;
    }
  }

  @override
  void dispose() {
    _errorRetryFocusNode.dispose();
    if (_visible) widget.sourceManager.removeListener(_syncAndLoad);
    super.dispose();
  }

  void _syncAndLoad() {
    final sources = widget.sourceManager.liveSources;
    final rev = widget.sourceManager.liveSourcesRevision;
    if (sources.isEmpty) {
      _requestSeq++;
      setState(() {
        _isLoading = false;
        _groups = const [];
        _loadedUrl = '';
        _loadedRevision = rev;
        _selectedSourceIndex = 0;
        _selectedGroupIndex = 0;
        _error = '';
      });
      return;
    }

    var targetIdx = _selectedSourceIndex.clamp(0, sources.length - 1);
    if (!_didRestoreInitialSource && widget.sourceManager.storage.isInitialized) {
      _didRestoreInitialSource = true;
      final last = widget.sourceManager.storage.getLastLiveChannel();
      if (last != null && last.sourceUrl.isNotEmpty) {
        final savedIdx = sources.indexWhere((s) => s.url == last.sourceUrl);
        if (savedIdx >= 0) {
          targetIdx = savedIdx;
        }
      }
    }
    final revisionChanged = rev != _loadedRevision;
    if (revisionChanged) {
      final latestUrl = widget.sourceManager.lastImportedLiveUrl;
      if (latestUrl.isNotEmpty) {
        final importedIdx = sources.indexWhere((s) => s.url == latestUrl);
        if (importedIdx >= 0) {
          targetIdx = importedIdx;
        }
      }
    }

    final source = sources[targetIdx];
    if (revisionChanged || source.url != _loadedUrl) {
      _loadedRevision = rev;
      _loadSource(targetIdx, source);
    }
  }

  Future<void> _showLiveLanPushDialog() async {
    await showLanPushQrDialog(
      context,
      sourceManager: widget.sourceManager,
      title: '手机扫码推送直播源',
      readyHint: '手机连同一 Wi-Fi 扫码，切换到「导入直播源」即可推送 M3U / TXT 链接或文本',
      onPushApplied: (_, result) {
        if (!mounted || !result.ok) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('扫码推送成功：${result.message}')),
        );
      },
    );
  }

  Future<void> _loadSource(int index, LiveSourceConfig source) async {
    final seq = ++_requestSeq;
    setState(() {
      _selectedSourceIndex = index;
      _selectedGroupIndex = 0;
      _loadedUrl = source.url;
      _isLoading = true;
      _error = '';
    });

    try {
      final groups = await widget.sourceManager.loadLivePlaylist(source);
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _groups = groups;
        _isLoading = false;
      });
      _maybeAutoPlayOnEnter();
    } catch (e) {
      if (!mounted || seq != _requestSeq) return;
      setState(() {
        _groups = const [];
        _isLoading = false;
        _error = '加载直播源「${source.name}」失败：$e';
      });
      if (widget.isActiveTab) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (!mounted || _error.isEmpty) return;
          if (_errorRetryFocusNode.canRequestFocus) {
            _errorRetryFocusNode.requestFocus();
          }
        });
      }
    }
  }

  void _maybeAutoPlayOnEnter() {
    if (!mounted ||
        !widget.isActiveTab ||
        !_autoPlayArmedForVisit ||
        _isPlayerRouteOpen ||
        _isLoading ||
        _groups.isEmpty) {
      return;
    }
    final storage = widget.sourceManager.storage;
    if (!storage.isInitialized || !storage.liveAutoPlayOnEnter) {
      _autoPlayArmedForVisit = false;
      return;
    }

    final last = storage.getLastLiveChannel();
    final target = LiveChannelNavigator.resolveInitialChannel(
      _groups,
      preferredGroupName: last?.groupName ?? '',
      preferredChannelName: last?.channelName ?? '',
    );
    if (target == null) return;

    // Disarm immediately BEFORE pushing so pressing Back from PlayerPage
    // stays peacefully on the channel grid instead of re-entering in a loop.
    _autoPlayArmedForVisit = false;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted || !widget.isActiveTab || _isPlayerRouteOpen) return;
      unawaited(_openLivePlayer(target.groupIndex, target.channelIndex));
    });
  }

  Future<void> _openLivePlayer(int groupIndex, int channelIndex) async {
    if (_isPlayerRouteOpen || _groups.isEmpty) return;
    _isPlayerRouteOpen = true;
    _autoPlayArmedForVisit = false;

    final safeGroupIdx = groupIndex.clamp(0, _groups.length - 1);
    final group = _groups[safeGroupIdx];
    if (group.channels.isNotEmpty) {
      final safeChIdx = channelIndex.clamp(0, group.channels.length - 1);
      final ch = group.channels[safeChIdx];
      if (widget.sourceManager.storage.isInitialized) {
        unawaited(
          widget.sourceManager.storage.setLastLiveChannel(
            sourceUrl: _loadedUrl,
            groupName: group.name,
            channelName: ch.name,
          ),
        );
      }
      try {
        final launcher = widget.onOpenLivePlayer;
        if (launcher != null) {
          await launcher(_groups, safeGroupIdx, safeChIdx, _loadedUrl);
        } else if (mounted) {
          await Navigator.of(context).push(
            MaterialPageRoute<void>(
              builder: (_) => PlayerPage.live(
                sourceManager: widget.sourceManager,
                liveGroups: _groups,
                initialLiveGroupIndex: safeGroupIdx,
                initialLiveChannelIndex: safeChIdx,
                liveSourceUrl: _loadedUrl,
              ),
            ),
          );
        }
      } finally {
        _isPlayerRouteOpen = false;
        _autoPlayArmedForVisit = false;
      }
    } else {
      _isPlayerRouteOpen = false;
    }
  }

  @override
  Widget build(BuildContext context) {
    // A rail preview is inactive until the user enters this slot.
    if (_loadedRevision < 0) return const SizedBox.shrink();
    final isWide = CupoBreakpoints.isWide(context);
    final sources = widget.sourceManager.liveSources;

    if (sources.isEmpty) {
      return Center(
        child: Padding(
          padding: const EdgeInsets.all(28),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.live_tv_rounded,
                size: 48,
                color: CupoColors.textMuted,
              ),
              const SizedBox(height: 12),
              const Text(
                '暂未配置直播源',
                style: TextStyle(
                  color: CupoColors.textPrimary,
                  fontSize: 17,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 6),
              const Text(
                '支持导入 #EXTM3U 或 TVBox #genre# TXT 直播订阅，支持手机扫码一键推送直播源，自动聚合多备用线路。',
                textAlign: TextAlign.center,
                style: TextStyle(color: CupoColors.textSecondary, fontSize: 13.5),
              ),
              const SizedBox(height: 18),
              Wrap(
                spacing: 12,
                runSpacing: 10,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.icon(
                    onPressed: _showLiveLanPushDialog,
                    icon: const Icon(Icons.qr_code_2_rounded),
                    label: const Text('手机扫码推送直播源'),
                  ),
                  OutlinedButton.icon(
                    onPressed: widget.onGoSettings,
                    icon: const Icon(Icons.add_rounded),
                    label: const Text('前往设置添加直播源'),
                  ),
                ],
              ),
            ],
          ),
        ),
      );
    }

    final safeGroupIdx = _groups.isEmpty
        ? 0
        : _selectedGroupIndex.clamp(0, _groups.length - 1);
    final currentGroup = _groups.isNotEmpty ? _groups[safeGroupIdx] : null;

    final viewPadding = MediaQuery.paddingOf(context);
    return Padding(
      padding: EdgeInsets.fromLTRB(
        isWide ? 32 : 16,
        18 + viewPadding.top,
        (isWide ? 32 : 16) + viewPadding.right,
        viewPadding.bottom,
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // Live source selector
          Row(
            children: [
              const Text(
                '直播频道',
                style: TextStyle(
                  color: CupoColors.textPrimary,
                  fontSize: 20,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: SingleChildScrollView(
                  scrollDirection: Axis.horizontal,
                  padding: const EdgeInsets.symmetric(vertical: 4),
                  child: Row(
                    children: [
                      for (var i = 0; i < sources.length; i++) ...[
                        if (i > 0) const SizedBox(width: 8),
                        CupoFocusPill(
                          key: ValueKey('live_src_$i'),
                          label: sources[i].name,
                          selected: i == _selectedSourceIndex,
                          autoSelectOnFocus: false,
                          fontSize: 12.5,
                          padding: const EdgeInsets.symmetric(
                            horizontal: 14,
                            vertical: 7,
                          ),
                          onSelect: () => _loadSource(i, sources[i]),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
              IconButton(
                key: const ValueKey('live_lan_push_btn'),
                onPressed: _showLiveLanPushDialog,
                icon: const Icon(Icons.qr_code_2_rounded, size: 20),
                tooltip: '手机扫码推送直播源',
              ),
              IconButton(
                onPressed: () {
                  final safeIdx =
                      _selectedSourceIndex.clamp(0, sources.length - 1);
                  _loadSource(safeIdx, sources[safeIdx]);
                },
                icon: const Icon(Icons.refresh_rounded, size: 20),
                tooltip: '刷新直播列表',
              ),
            ],
          ),

          if (_groups.isNotEmpty) ...[
            const SizedBox(height: 12),
            SizedBox(
              height: 46,
              child: ListView.separated(
                scrollDirection: Axis.horizontal,
                padding: const EdgeInsets.symmetric(vertical: 4),
                itemCount: _groups.length,
                separatorBuilder: (_, _) => const SizedBox(width: 8),
                itemBuilder: (_, idx) {
                  final g = _groups[idx];
                  final selected = idx == safeGroupIdx;
                  return CupoFocusPill(
                    key: ValueKey('live_group_${g.name}_$idx'),
                    label: '${g.name} (${g.channels.length})',
                    selected: selected,
                    autoSelectOnFocus: true,
                    fontSize: 12.5,
                    borderRadius: 10,
                    selectedColor: CupoColors.surfaceElevated,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 14,
                      vertical: 8,
                    ),
                    onSelect: () => setState(() => _selectedGroupIndex = idx),
                  );
                },
              ),
            ),
          ],

          const SizedBox(height: 16),

          Expanded(
            child: _isLoading
                ? const Center(
                    child: CircularProgressIndicator(color: CupoColors.red),
                  )
                : _error.isNotEmpty
                    ? Center(
                        child: Padding(
                          padding: const EdgeInsets.all(24),
                          child: Column(
                            mainAxisSize: MainAxisSize.min,
                            children: [
                              const Icon(
                                Icons.wifi_off_rounded,
                                size: 42,
                                color: CupoColors.red,
                              ),
                              const SizedBox(height: 10),
                              Text(
                                _error,
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  color: CupoColors.textSecondary,
                                  fontSize: 13.5,
                                ),
                              ),
                              const SizedBox(height: 16),
                              Wrap(
                                spacing: 12,
                                runSpacing: 8,
                                alignment: WrapAlignment.center,
                                children: [
                                  CupoTvActionButton(
                                    key: const ValueKey(
                                      'live_error_retry_load_btn',
                                    ),
                                    focusNode: _errorRetryFocusNode,
                                    autofocus: true,
                                    variant: CupoTvActionButtonVariant.primary,
                                    icon: Icons.refresh_rounded,
                                    label: '重试加载',
                                    onPressed: () {
                                      final safeIdx = _selectedSourceIndex
                                          .clamp(0, sources.length - 1);
                                      _loadSource(safeIdx, sources[safeIdx]);
                                    },
                                  ),
                                  CupoTvActionButton(
                                    key: const ValueKey('live_error_scan_btn'),
                                    variant:
                                        CupoTvActionButtonVariant.secondary,
                                    icon: Icons.qr_code_2_rounded,
                                    label: '手机扫码换源',
                                    onPressed: _showLiveLanPushDialog,
                                  ),
                                ],
                              ),
                            ],
                          ),
                        ),
                      )
                    : currentGroup == null
                        ? const Center(
                            child: Text(
                              '当前直播源未解析到有效频道',
                              style: TextStyle(color: CupoColors.textSecondary),
                            ),
                          )
                        : GridView.builder(
                            scrollCacheExtent: const ScrollCacheExtent.pixels(480),
                            padding: const EdgeInsets.only(bottom: 32),
                            gridDelegate:
                                SliverGridDelegateWithMaxCrossAxisExtent(
                              maxCrossAxisExtent: isWide ? 240 : 185,
                              mainAxisSpacing: 12,
                              crossAxisSpacing: 12,
                              childAspectRatio: 2.35,
                            ),
                            itemCount: currentGroup.channels.length,
                            itemBuilder: (_, idx) {
                              final ch = currentGroup.channels[idx];
                              return CupoFocusableBox(
                                onTap: () => _openLivePlayer(safeGroupIdx, idx),
                                builder: (_, focused, hovered) => AnimatedScale(
                                  scale: focused ? 1.03 : 1.0,
                                  duration: const Duration(milliseconds: 140),
                                  child: AnimatedContainer(
                                    duration: const Duration(milliseconds: 150),
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 14,
                                      vertical: 12,
                                    ),
                                    decoration: BoxDecoration(
                                      color: focused || hovered
                                          ? CupoColors.surfaceElevated
                                          : CupoColors.surface,
                                      borderRadius: BorderRadius.circular(14),
                                      border: Border.all(
                                        color: focused
                                            ? Colors.white
                                            : (hovered
                                                ? CupoColors.hairlineStrong
                                                : CupoColors.hairline),
                                        width: focused ? 2.0 : 1.0,
                                      ),
                                      boxShadow: focused
                                          ? [
                                              BoxShadow(
                                                color: Colors.white
                                                    .withValues(alpha: 0.16),
                                                blurRadius: 12,
                                              ),
                                            ]
                                          : const [],
                                    ),
                                    child: Row(
                                      children: [
                                        Container(
                                          width: 36,
                                          height: 36,
                                          decoration: BoxDecoration(
                                            color: CupoColors.red
                                                .withValues(alpha: 0.16),
                                            borderRadius:
                                                BorderRadius.circular(10),
                                          ),
                                          child: const Icon(
                                            Icons.live_tv_rounded,
                                            color: CupoColors.red,
                                            size: 19,
                                          ),
                                        ),
                                        const SizedBox(width: 12),
                                        Expanded(
                                          child: Column(
                                            mainAxisAlignment:
                                                MainAxisAlignment.center,
                                            crossAxisAlignment:
                                                CrossAxisAlignment.start,
                                            children: [
                                              Text(
                                                ch.name,
                                                maxLines: 1,
                                                overflow: TextOverflow.ellipsis,
                                                style: TextStyle(
                                                  color: focused
                                                      ? Colors.white
                                                      : CupoColors.textPrimary,
                                                  fontSize: 13.5,
                                                  fontWeight: FontWeight.w700,
                                                ),
                                              ),
                                              const SizedBox(height: 3),
                                              Text(
                                                ch.urls.length > 1
                                                    ? '${ch.urls.length} 条备用线路'
                                                    : '高清直播流',
                                                style: const TextStyle(
                                                  color:
                                                      CupoColors.textSecondary,
                                                  fontSize: 11.5,
                                                ),
                                              ),
                                            ],
                                          ),
                                        ),
                                      ],
                                    ),
                                  ),
                                ),
                              );
                            },
                          ),
          ),
        ],
      ),
    );
  }
}
