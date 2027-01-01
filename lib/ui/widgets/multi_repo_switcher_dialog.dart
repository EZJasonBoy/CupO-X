import 'dart:async';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/site_config.dart';
import '../../core/sources/source_manager.dart';
import '../../core/sources/subscription_loader.dart';
import '../../core/utils/http_client.dart';
import '../theme/cupo_theme.dart';
import 'tv_focusable.dart';

/// Opens the 5-platform TVBox multi-repo warehouse (`storeHouse`) & route (`urls`)
/// switcher modal. Returns a Chinese status message when a switch succeeded,
/// or `null` when closed without switching.
Future<String?> showMultiRepoSwitcherDialog(
  BuildContext context, {
  required SourceManager sourceManager,
}) {
  return showDialog<String?>(
    context: context,
    barrierDismissible: true,
    builder: (_) => MultiRepoSwitcherDialog(sourceManager: sourceManager),
  );
}

/// Five-platform TV-friendly multi-repo warehouse & route switcher dialog:
/// - Supports both 1-level `urls` and 2-level `storeHouse` -> `urls` manifests
/// - Live search filter (TV-safe `CupoTvTextField`) when 6+ routes are present
/// - Auto-focuses currently active route/warehouse on open
/// - Deterministic D-Pad up/down focus traversal with smooth scroll-into-view
/// - Zero overflow on compact 960×540 TV, 390×844 mobile, and desktop viewports.
class MultiRepoSwitcherDialog extends StatefulWidget {
  const MultiRepoSwitcherDialog({
    super.key,
    required this.sourceManager,
  });

  final SourceManager sourceManager;

  @override
  State<MultiRepoSwitcherDialog> createState() =>
      _MultiRepoSwitcherDialogState();
}

class _MultiRepoSwitcherDialogState extends State<MultiRepoSwitcherDialog> {
  final TextEditingController _searchController = TextEditingController();
  final ScrollController _listScrollController = ScrollController();
  final FocusNode _refreshBtnFocus = FocusNode(debugLabel: 'MultiRepoRefresh');
  final FocusNode _closeBtnFocus = FocusNode(debugLabel: 'MultiRepoClose');

  final _houseScroll = ScrollController();
  final _nodes = <(String, String), FocusNode>{};
  final _inspectedRoutesCache = <String, List<RepoRouteItem>>{};
  MultiRepoConfig? _seen;
  List<({int originalIndex, RepoRouteItem route, String maskedUrl})>
      _filteredEntries = const [];
  static const _rowExtent = 70.0;
  static const _houseExtent = 160.0;

  int _viewingStoreHouseIndex = -1;
  List<RepoRouteItem> _viewingRoutes = const [];
  String _searchQuery = '';
  bool _loadingStoreHouse = false;
  bool _refreshingManifest = false;
  String? _switchingRouteUrl;
  String? _statusMessage;
  bool _statusIsError = false;

  MultiRepoConfig? get _config => widget.sourceManager.multiRepoConfig;

  bool get _isBusy =>
      _loadingStoreHouse || _refreshingManifest || _switchingRouteUrl != null;

  @override
  void initState() {
    super.initState();
    _syncFromConfig();
    widget.sourceManager.addListener(_onCatalog);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted) return;
      _focusInitialTarget();
    });
  }

  @override
  void dispose() {
    _searchController.dispose();
    _listScrollController.dispose();
    _refreshBtnFocus.dispose();
    _closeBtnFocus.dispose();
    widget.sourceManager.removeListener(_onCatalog);
    _houseScroll.dispose();
    for (final node in _nodes.values) {
      node.dispose();
    }
    super.dispose();
  }

  void _onCatalog() {
    if (identical(_seen, _config)) return;
    setState(_syncFromConfig);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _focusInitialTarget();
    });
  }

  void _syncFromConfig() {
    final cfg = _config;
    _seen = cfg;
    _inspectedRoutesCache.clear();
    final index = cfg?.activeStoreHouseIndex ?? -1;
    _viewingStoreHouseIndex = index >= 0 && index < _houseCount ? index : -1;
    _viewingRoutes = cfg?.routes ?? const [];
    if (cfg != null &&
        cfg.hasStoreHouses &&
        _viewingStoreHouseIndex < 0 &&
        _viewingRoutes.isNotEmpty) {
      _viewingStoreHouseIndex = cfg.storeHouses
          .indexWhere((sh) => sh.name == _viewingRoutes.first.storeHouseName);
    }
    if (cfg != null &&
        _viewingStoreHouseIndex >= 0 &&
        _viewingRoutes.isNotEmpty) {
      _inspectedRoutesCache[cfg.storeHouses[_viewingStoreHouseIndex].url] =
          _viewingRoutes;
    }
    _filter(_searchQuery, resetHidden: true);
  }

  void _filter(String value, {bool resetHidden = false}) {
    final entries =
        <({int originalIndex, RepoRouteItem route, String maskedUrl})>[];
    final query = value.trim().toLowerCase();
    for (var i = 0; i < _viewingRoutes.length; i++) {
      final route = _viewingRoutes[i];
      final masked = HttpClient.maskUserInfoForDisplay(route.url);
      if (query.isEmpty ||
          route.name.toLowerCase().contains(query) ||
          masked.toLowerCase().contains(query)) {
        entries.add((originalIndex: i, route: route, maskedUrl: masked));
      }
    }
    if (resetHidden &&
        value.isNotEmpty &&
        (_viewingRoutes.length <= 6 || entries.isEmpty)) {
      _searchController.clear();
      _filter('');
      return;
    }
    _searchQuery = value;
    _filteredEntries = entries;
    if (_listScrollController.hasClients) _listScrollController.jumpTo(0);
  }

  int get _houseCount => _config?.storeHouses.length ?? 0;
  FocusNode _node(int index, {bool house = false}) {
    final warehouse = house ? index : _viewingStoreHouseIndex;
    final url = warehouse < 0 ? '' : _config!.storeHouses[warehouse].url;
    final key = (url, house ? '' : _filteredEntries[index].route.url);
    return _nodes.putIfAbsent(
        key,
        () => FocusNode(
            debugLabel:
                house ? 'MultiRepoSH_$index' : 'MultiRepoRoute_$index'));
  }

  void _focus(int index, {bool house = false}) {
    CupoFocusNavigationTracker.markDirectionalNavigation();
    final node = _node(index, house: house);
    void focusMounted() {
      final ctx = node.context;
      if (!mounted || ctx == null || !ctx.mounted) return;
      node.requestFocus();
      Scrollable.ensureVisible(ctx, alignment: 0.35);
    }

    final scroll = house ? _houseScroll : _listScrollController;
    if (node.context == null && scroll.hasClients) {
      final offset = index * (house ? _houseExtent : _rowExtent);
      scroll.jumpTo(offset.clamp(0.0, scroll.position.maxScrollExtent));
      WidgetsBinding.instance.addPostFrameCallback((_) => focusMounted());
    } else {
      focusMounted();
    }
  }

  bool _isRouteCurrentlyActive(RepoRouteItem route, int originalIdx) {
    final cfg = _config;
    if (cfg == null) return false;
    if (cfg.hasStoreHouses &&
        _viewingStoreHouseIndex != cfg.activeStoreHouseIndex) {
      return false;
    }
    if (cfg.activeRouteUrl.isNotEmpty) {
      return route.url == cfg.activeRouteUrl;
    }
    return cfg.activeRouteIndex == originalIdx && originalIdx >= 0;
  }

  void _focusInitialTarget() {
    final entries = _filteredEntries;
    if (entries.isNotEmpty) {
      if (_houseScroll.hasClients && _viewingStoreHouseIndex >= 0) {
        _houseScroll.jumpTo((_viewingStoreHouseIndex * _houseExtent)
            .clamp(0.0, _houseScroll.position.maxScrollExtent));
      }
      final index = entries
          .indexWhere((e) => _isRouteCurrentlyActive(e.route, e.originalIndex));
      _focus(index < 0 ? 0 : index);
    } else if (_houseCount > 0) {
      _focus(_viewingStoreHouseIndex.clamp(0, _houseCount - 1), house: true);
    } else {
      _closeBtnFocus.requestFocus();
    }
  }

  Future<void> _selectStoreHouse(int idx) async {
    final cfg = _config;
    if (cfg == null || _isBusy) return;
    if (idx < 0 || idx >= cfg.storeHouses.length) return;

    final sh = cfg.storeHouses[idx];
    if (cfg.activeStoreHouseUrl == sh.url &&
        cfg.routes.isEmpty &&
        (widget.sourceManager.sites.isNotEmpty ||
            widget.sourceManager.liveSources.isNotEmpty)) {
      Navigator.of(context).pop();
      return;
    }
    final cached = sh.url == cfg.activeStoreHouseUrl
        ? cfg.routes
        : _inspectedRoutesCache[sh.url];
    if (cached != null && cached.isNotEmpty) {
      setState(() {
        _viewingStoreHouseIndex = idx;
        _viewingRoutes = cached;
        _searchQuery = '';
        _searchController.clear();
        _statusMessage = null;
        _statusIsError = false;
        _filter('');
      });
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (mounted) _focusInitialTarget();
      });
      return;
    }

    setState(() {
      _loadingStoreHouse = true;
      _statusMessage = '正在展开仓库「${sh.name}」线路列表...';
      _statusIsError = false;
    });

    try {
      final pending = widget.sourceManager.openStoreHouse(idx);
      final revision = widget.sourceManager.selectionRevision;
      final inspected = await pending;
      if (!mounted) return;
      if (revision != widget.sourceManager.selectionRevision) {
        setState(() {
          _loadingStoreHouse = false;
          _statusMessage = null;
        });
        return;
      }

      if (inspected.hasRoutes) {
        if (!identical(cfg, _config)) {
          setState(() => _loadingStoreHouse = false);
          return;
        }
        _inspectedRoutesCache[sh.url] = inspected.routes;
        setState(() {
          _loadingStoreHouse = false;
          _viewingStoreHouseIndex = idx;
          _viewingRoutes = inspected.routes;
          _searchQuery = '';
          _searchController.clear();
          _statusMessage = '已展开「${sh.name}」（共 ${inspected.routes.length} 条线路），请选择线路';
          _statusIsError = false;
          _filter('');
        });
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted) _focusInitialTarget();
        });
        return;
      }

      final switched = inspected.directResult!;
      _loadingStoreHouse = false;
      if (switched.sites.isNotEmpty || switched.lives.isNotEmpty) {
        final msg = switched.hasJarCompatibilityApplied
            ? SubscriptionLoader.kJarCompatAppliedMessage
            : '已切换至「${switched.multiRepo?.displayLabel ?? sh.name}」，${switched.loadSummary}';
        Navigator.of(context).pop(msg);
        return;
      }

      final hint = switched.isAndroidJarOnly
          ? SubscriptionLoader.kAndroidJarOnlyMessage
          : (switched.warnings.isNotEmpty
              ? switched.warnings.first
              : '仓库「${sh.name}」未包含可用的跨平台站源');
      setState(() {
        _switchingRouteUrl = null;
        _statusMessage = hint;
        _statusIsError = true;
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _loadingStoreHouse = false;
        _switchingRouteUrl = null;
        _statusMessage =
            '展开仓库「${sh.name}」失败：${HttpClient.redactCredentialsInText('$e')}';
        _statusIsError = true;
      });
    }
  }

  Future<void> _selectRoute(
    RepoRouteItem route,
    int originalIndex,
    int visibleIndex,
  ) async {
    final cfg = _config;
    if (cfg == null || _isBusy) return;

    if (_isRouteCurrentlyActive(route, originalIndex) &&
        (widget.sourceManager.sites.isNotEmpty ||
            widget.sourceManager.liveSources.isNotEmpty)) {
      Navigator.of(context).pop();
      return;
    }
    setState(() {
      _switchingRouteUrl = route.url;
      _statusMessage = '正在切换至「${route.name}」并解析站源...';
      _statusIsError = false;
    });

    try {
      final viewingSh = (cfg.hasStoreHouses &&
              _viewingStoreHouseIndex >= 0 &&
              _viewingStoreHouseIndex < cfg.storeHouses.length)
          ? cfg.storeHouses[_viewingStoreHouseIndex]
          : null;
      final res = await widget.sourceManager.switchRepoRoute(
        route,
        routeIndex: originalIndex,
        storeHouse: viewingSh,
        storeHouseIndex: _viewingStoreHouseIndex,
        routesOverride: _viewingRoutes,
      );
      if (!mounted) return;

      if (res.sites.isNotEmpty || res.lives.isNotEmpty) {
        final label = res.multiRepo?.displayLabel ?? route.name;
        Navigator.of(context).pop(
          res.hasJarCompatibilityApplied
              ? SubscriptionLoader.kJarCompatAppliedMessage
              : '已切换至「$label」，${res.loadSummary}',
        );
        return;
      }

      final hint = res.isAndroidJarOnly
          ? SubscriptionLoader.kAndroidJarOnlyMessage
          : (res.warnings.isNotEmpty
              ? res.warnings.first
              : '线路「${route.name}」未包含可用的跨平台站源');
      setState(() {
        _switchingRouteUrl = null;
        _statusMessage = hint;
        _statusIsError = true;
      });
      if (visibleIndex >= 0 && visibleIndex < _filteredEntries.length) {
        _focus(visibleIndex);
      }
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _switchingRouteUrl = null;
        _statusMessage =
            '切换线路「${route.name}」失败：${HttpClient.redactCredentialsInText('$e')}';
        _statusIsError = true;
      });
      if (visibleIndex >= 0 && visibleIndex < _filteredEntries.length) {
        _focus(visibleIndex);
      }
    }
  }

  Future<void> _refreshMultiRepo() async {
    if (_isBusy) return;
    _inspectedRoutesCache.clear();
    setState(() {
      _refreshingManifest = true;
      _statusMessage = '正在刷新多仓订阅列表...';
      _statusIsError = false;
    });
    try {
      final res = await widget.sourceManager.refreshSubscription();
      if (!mounted) return;
      setState(() {
        _refreshingManifest = false;
        if (res == null) {
          _statusMessage = '当前未保存外层多仓地址，无法远程刷新';
          _statusIsError = true;
        } else if (res.isAndroidJarOnly) {
          _statusMessage = SubscriptionLoader.kAndroidJarOnlyMessage;
          _statusIsError = true;
        } else if (!res.usable) {
          _statusMessage = '刷新失败，保留原站源。${res.warnings.firstOrNull ?? ''}';
          _statusIsError = true;
        } else {
          _statusMessage = res.hasJarCompatibilityApplied
              ? SubscriptionLoader.kJarCompatAppliedMessage
              : '已刷新多仓列表，当前${res.loadSummary}';
          _statusIsError = false;
        }
      });
    } catch (e) {
      if (!mounted) return;
      setState(() {
        _refreshingManifest = false;
        _statusMessage =
            '刷新多仓失败：${HttpClient.redactCredentialsInText('$e')}';
        _statusIsError = true;
      });
    }
  }

  KeyEventResult _handleDialogKeyEvent(FocusNode node, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.escape ||
        key == LogicalKeyboardKey.browserBack ||
        key == LogicalKeyboardKey.goBack) {
      Navigator.of(context).pop();
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _handleRouteItemKeyEvent(int visibleIndex, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown) {
      if (visibleIndex + 1 < _filteredEntries.length) {
        CupoFocusNavigationTracker.markDirectionalNavigation();
        _focus(visibleIndex + 1);
        return KeyEventResult.handled;
      }
      return KeyEventResult.ignored;
    }
    if (key == LogicalKeyboardKey.arrowUp) {
      if (visibleIndex > 0) {
        CupoFocusNavigationTracker.markDirectionalNavigation();
        _focus(visibleIndex - 1);
        return KeyEventResult.handled;
      }
      if (_houseCount > 0) {
        final idx = _viewingStoreHouseIndex.clamp(0, _houseCount - 1);
        CupoFocusNavigationTracker.markDirectionalNavigation();
        _focus(idx, house: true);
        return KeyEventResult.handled;
      }
      if (_viewingRoutes.length <= 6) {
        CupoFocusNavigationTracker.markDirectionalNavigation();
        _closeBtnFocus.requestFocus();
        return KeyEventResult.handled;
      }
    }
    return KeyEventResult.ignored;
  }

  KeyEventResult _handleStoreHousePillKeyEvent(int shIdx, KeyEvent event) {
    if (event is! KeyDownEvent) return KeyEventResult.ignored;
    final key = event.logicalKey;
    if (key == LogicalKeyboardKey.arrowDown && _filteredEntries.isNotEmpty) {
      CupoFocusNavigationTracker.markDirectionalNavigation();
      _focus(0);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowRight && shIdx + 1 < _houseCount) {
      CupoFocusNavigationTracker.markDirectionalNavigation();
      _focus(shIdx + 1, house: true);
      return KeyEventResult.handled;
    }
    if (key == LogicalKeyboardKey.arrowLeft && shIdx > 0) {
      CupoFocusNavigationTracker.markDirectionalNavigation();
      _focus(shIdx - 1, house: true);
      return KeyEventResult.handled;
    }
    return KeyEventResult.ignored;
  }

  @override
  Widget build(BuildContext context) {
    final cfg = _config;
    final screenSize = MediaQuery.sizeOf(context);
    final maxWidth = (screenSize.width - 40).clamp(280.0, 580.0);
    final maxHeight = (screenSize.height - 36).clamp(260.0, 504.0);
    final entries = _filteredEntries;
    final showSearch = _viewingRoutes.length > 6;
    final canRefresh = cfg != null && cfg.rootUrl.trim().isNotEmpty;

    final subtitleParts = <String>[
      if (cfg != null && cfg.hasStoreHouses) '${cfg.storeHouses.length} 个仓库',
      if (_viewingRoutes.isNotEmpty) '${_viewingRoutes.length} 条线路',
      if (cfg != null && cfg.displayLabel.isNotEmpty) '当前：${cfg.displayLabel}',
    ];

    return Dialog(
      backgroundColor: CupoColors.surface,
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 18),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: const BorderSide(color: CupoColors.hairlineStrong),
      ),
      child: Focus(
        canRequestFocus: false,
        skipTraversal: true,
        onKeyEvent: _handleDialogKeyEvent,
        child: ConstrainedBox(
          key: const ValueKey('multi_repo_switcher_dialog'),
          constraints: BoxConstraints(
            maxWidth: maxWidth,
            maxHeight: maxHeight,
          ),
          child: Padding(
            padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // Header
                Row(
                  children: [
                    const Icon(
                      Icons.layers_rounded,
                      color: CupoColors.gold,
                      size: 20,
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            '切换多仓线路',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: TextStyle(
                              color: CupoColors.textPrimary,
                              fontSize: 16,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                          if (subtitleParts.isNotEmpty)
                            Text(
                              subtitleParts.join(' · '),
                              maxLines: 1,
                              overflow: TextOverflow.ellipsis,
                              style: const TextStyle(
                                color: CupoColors.textSecondary,
                                fontSize: 11.5,
                              ),
                            ),
                        ],
                      ),
                    ),
                    if (canRefresh) ...[
                      const SizedBox(width: 8),
                      CupoTvActionButton(
                        key: const ValueKey('multi_repo_refresh_btn'),
                        focusNode: _refreshBtnFocus,
                        variant: CupoTvActionButtonVariant.secondary,
                        icon: Icons.refresh_rounded,
                        label: _refreshingManifest ? '刷新中' : '刷新',
                        padding: const EdgeInsets.symmetric(
                          horizontal: 11,
                          vertical: 7,
                        ),
                        onPressed: _isBusy ? null : _refreshMultiRepo,
                      ),
                    ],
                    const SizedBox(width: 8),
                    CupoTvActionButton(
                      key: const ValueKey('multi_repo_close_btn'),
                      focusNode: _closeBtnFocus,
                      variant: CupoTvActionButtonVariant.ghost,
                      icon: Icons.close_rounded,
                      label: '关闭',
                      padding: const EdgeInsets.symmetric(
                        horizontal: 11,
                        vertical: 7,
                      ),
                      onPressed: () => Navigator.of(context).pop(),
                    ),
                  ],
                ),

                // 2-level storeHouse selector strip
                if (cfg != null && cfg.hasStoreHouses) ...[
                  const SizedBox(height: 10),
                  SizedBox(
                    height: 38,
                    child: ListView.builder(
                      controller: _houseScroll,
                      itemExtent: _houseExtent,
                      scrollDirection: Axis.horizontal,
                      itemCount: cfg.storeHouses.length,
                      itemBuilder: (_, idx) {
                        final sh = cfg.storeHouses[idx];
                        final isViewing = idx == _viewingStoreHouseIndex;
                        final isActiveSh = idx == cfg.activeStoreHouseIndex;
                        return Padding(
                          padding: const EdgeInsets.only(right: 8),
                          child: FittedBox(
                              fit: BoxFit.scaleDown,
                              child: CupoFocusPill(
                                key: ValueKey('multi_repo_storehouse_$idx'),
                                focusNode: _node(idx, house: true),
                                label: isActiveSh ? '${sh.name} · 当前' : sh.name,
                                selected: isViewing,
                                fontSize: 12.5,
                                padding: const EdgeInsets.symmetric(
                                  horizontal: 12,
                                  vertical: 6,
                                ),
                                onKeyEvent: (_, event) =>
                                    _handleStoreHousePillKeyEvent(idx, event),
                                onSelect: () => _selectStoreHouse(idx),
                              )),
                        );
                      },
                    ),
                  ),
                ],

                // Optional TV-safe search bar for long lists
                if (showSearch) ...[
                  const SizedBox(height: 10),
                  CupoTvTextField(
                    key: const ValueKey('multi_repo_search_field'),
                    controller: _searchController,
                    decoration: InputDecoration(
                      isDense: true,
                      contentPadding: const EdgeInsets.symmetric(
                        horizontal: 12,
                        vertical: 9,
                      ),
                      hintText: '搜索线路名或地址（TV 按确定键输入）',
                      prefixIcon: const Icon(
                        Icons.search_rounded,
                        size: 18,
                        color: CupoColors.textSecondary,
                      ),
                      suffixIcon: _searchQuery.isNotEmpty
                          ? IconButton(
                              visualDensity: VisualDensity.compact,
                              icon: const Icon(Icons.clear_rounded, size: 16),
                              onPressed: () {
                                _searchController.clear();
                                setState(() {
                                  _searchQuery = '';
                                  _filter('');
                                });
                              },
                            )
                          : null,
                    ),
                    onChanged: (v) {
                      setState(() {
                        _filter(v);
                      });
                    },
                  ),
                ],

                // Inline status / error banner
                if (_statusMessage != null && _statusMessage!.isNotEmpty) ...[
                  const SizedBox(height: 10),
                  Container(
                    key: const ValueKey('multi_repo_status_banner'),
                    width: double.infinity,
                    padding: const EdgeInsets.symmetric(
                      horizontal: 12,
                      vertical: 8,
                    ),
                    decoration: BoxDecoration(
                      color: _statusIsError
                          ? CupoColors.red.withValues(alpha: 0.14)
                          : CupoColors.surfaceElevated,
                      borderRadius: BorderRadius.circular(10),
                      border: Border.all(
                        color: _statusIsError
                            ? CupoColors.red.withValues(alpha: 0.5)
                            : CupoColors.hairline,
                      ),
                    ),
                    child: Row(
                      children: [
                        if (_isBusy)
                          const Padding(
                            padding: EdgeInsets.only(right: 8),
                            child: SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: CupoColors.red,
                              ),
                            ),
                          )
                        else
                          Padding(
                            padding: const EdgeInsets.only(right: 8),
                            child: Icon(
                              _statusIsError
                                  ? Icons.info_outline_rounded
                                  : Icons.check_circle_outline_rounded,
                              size: 16,
                              color: _statusIsError
                                  ? CupoColors.gold
                                  : CupoColors.success,
                            ),
                          ),
                        Expanded(
                          child: Text(
                            _statusMessage!,
                            maxLines: 3,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: CupoColors.textPrimary,
                              fontSize: 12,
                              height: 1.35,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],

                const SizedBox(height: 10),

                // Route list
                if (cfg == null)
                  const Padding(
                    padding: EdgeInsets.symmetric(vertical: 20),
                    child: Center(
                      child: Text(
                        '当前未导入多仓订阅',
                        style: TextStyle(color: CupoColors.textSecondary),
                      ),
                    ),
                  )
                else if (entries.isEmpty)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 18),
                    child: Center(
                      child: Text(
                        _loadingStoreHouse
                            ? '正在加载仓库线路...'
                            : (_searchQuery.trim().isNotEmpty
                                ? '没有匹配的线路，请调整搜索关键词'
                                : (cfg.hasStoreHouses
                                    ? '当前仓库为单线直连仓，可点击上方其他仓库标签展开切换'
                                    : '暂无可切换线路')),
                        textAlign: TextAlign.center,
                        style: const TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12.5,
                        ),
                      ),
                    ),
                  )
                else
                  Flexible(
                    child: ListView.builder(
                      itemExtent: _rowExtent,
                      controller: _listScrollController,
                      shrinkWrap: true,
                      itemCount: entries.length,
                      itemBuilder: (_, visibleIdx) {
                        final entry = entries[visibleIdx];
                        final route = entry.route;
                        final isCurrent =
                            _isRouteCurrentlyActive(route, entry.originalIndex);
                        final isSwitchingThis = _switchingRouteUrl == route.url;
                        final maskedUrl = entry.maskedUrl;

                        return CupoFocusableBox(
                          key: ValueKey('multi_repo_route_$visibleIdx'),
                          focusNode: _node(visibleIdx),
                          ensureVisibleOnFocus: true,
                          onKeyEvent: (_, event) =>
                              _handleRouteItemKeyEvent(visibleIdx, event),
                          onTap: _isBusy
                              ? null
                              : () => _selectRoute(
                                    route,
                                    entry.originalIndex,
                                    visibleIdx,
                                  ),
                          builder: (_, focused, hovered) => AnimatedContainer(
                            duration: const Duration(milliseconds: 130),
                            margin: const EdgeInsets.only(bottom: 6),
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 9,
                            ),
                            decoration: BoxDecoration(
                              color: isCurrent
                                  ? CupoColors.red.withValues(alpha: 0.16)
                                  : (focused || hovered
                                      ? CupoColors.surfaceElevated
                                      : const Color(0xFF13161E)),
                              borderRadius: BorderRadius.circular(11),
                              border: Border.all(
                                color: focused
                                    ? Colors.white
                                    : (isCurrent
                                        ? CupoColors.red
                                        : CupoColors.hairline),
                                width: focused ? 2.2 : 1.0,
                              ),
                              boxShadow: focused
                                  ? [
                                      BoxShadow(
                                        color: Colors.white
                                            .withValues(alpha: 0.24),
                                        blurRadius: 10,
                                      ),
                                    ]
                                  : const [],
                            ),
                            child: Row(
                              children: [
                                Icon(
                                  isCurrent
                                      ? Icons.check_circle_rounded
                                      : Icons.route_rounded,
                                  size: 18,
                                  color: isCurrent
                                      ? CupoColors.red
                                      : (focused
                                          ? Colors.white
                                          : CupoColors.gold),
                                ),
                                const SizedBox(width: 10),
                                Expanded(
                                  child: Column(
                                    crossAxisAlignment:
                                        CrossAxisAlignment.start,
                                    mainAxisSize: MainAxisSize.min,
                                    children: [
                                      Text(
                                        route.name,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: TextStyle(
                                          color: focused || isCurrent
                                              ? Colors.white
                                              : CupoColors.textPrimary,
                                          fontSize: 13.5,
                                          fontWeight: focused || isCurrent
                                              ? FontWeight.w700
                                              : FontWeight.w600,
                                        ),
                                      ),
                                      const SizedBox(height: 2),
                                      Text(
                                        maskedUrl,
                                        maxLines: 1,
                                        overflow: TextOverflow.ellipsis,
                                        style: const TextStyle(
                                          color: CupoColors.textMuted,
                                          fontSize: 11,
                                        ),
                                      ),
                                    ],
                                  ),
                                ),
                                const SizedBox(width: 8),
                                if (isSwitchingThis)
                                  const SizedBox(
                                    width: 16,
                                    height: 16,
                                    child: CircularProgressIndicator(
                                      strokeWidth: 2,
                                      color: CupoColors.red,
                                    ),
                                  )
                                else if (isCurrent)
                                  Container(
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 7,
                                      vertical: 2.5,
                                    ),
                                    decoration: BoxDecoration(
                                      color: CupoColors.red,
                                      borderRadius: BorderRadius.circular(6),
                                    ),
                                    child: const Text(
                                      '当前',
                                      style: TextStyle(
                                        color: Colors.white,
                                        fontSize: 10.5,
                                        fontWeight: FontWeight.w700,
                                      ),
                                    ),
                                  )
                                else
                                  Icon(
                                    Icons.chevron_right_rounded,
                                    size: 18,
                                    color: focused
                                        ? Colors.white
                                        : CupoColors.textMuted,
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
        ),
      ),
    );
  }
}
