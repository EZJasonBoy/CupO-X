import 'dart:async';
import 'dart:collection';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../../core/models/playback_models.dart';
import '../../core/models/vod_item.dart';
import '../../core/sources/pinyin_suggest_service.dart';
import '../../core/sources/source_manager.dart';
import '../../core/utils/device_profile.dart';
import '../../core/utils/title_cleaner.dart';
import '../theme/cupo_theme.dart';
import '../widgets/lan_push_qr_dialog.dart';
import '../widgets/poster_card.dart';
import '../widgets/tv_focusable.dart';
import '../widgets/tv_search_keyboard.dart';

/// Single-shell multi-source live aggregate search page.
/// - On Android TV (`CupoDeviceProfile.isTvMode`): renders a Netflix-style
///   two-pane layout with a built-in D-Pad virtual keyboard (A–Z, 0–9,
///   backspace, clear, search) on the left and live Pinyin suggestions +
///   poster results wall on the right, with ~350ms debounced real-time auto
///   search that never pops up the system IME or steals keyboard focus.
/// - On mobile & macOS/Windows desktop: keeps the native `CustomScrollView`
///   with system keyboard input and pinned 44px site-filter strip untouched.
class SearchPage extends StatefulWidget {
  const SearchPage({
    super.key,
    required this.sourceManager,
    required this.onOpenDetail,
    this.onGoSettings,
    this.externalQuery,
    this.externalQueryNonce = 0,
    this.scrollController,
    this.forceTvMode,
  });

  final SourceManager sourceManager;
  final ValueChanged<VodItem> onOpenDetail;
  final VoidCallback? onGoSettings;
  final String? externalQuery;
  final int externalQueryNonce;
  final ScrollController? scrollController;
  final bool? forceTvMode;

  @override
  State<SearchPage> createState() => SearchPageState();
}

class SearchPageState extends State<SearchPage> {
  static const int _maxDoubanBackfillsPerSearch = 8;
  static const int _maxDoubanBackfillConcurrency = 2;
  static const Duration _tvAutoSearchDebounceDuration =
      Duration(milliseconds: 350);
  static final RegExp _cjkPattern = RegExp(r'[\u4e00-\u9fff]');

  late final ScrollController _scrollController;
  late final bool _ownsScrollController;
  final TextEditingController _controller = TextEditingController();
  final GlobalKey<TvSearchKeyboardState> _tvKeyboardKey =
      GlobalKey<TvSearchKeyboardState>();
  final FocusNode _firstResultFocusNode =
      FocusNode(debugLabel: 'SearchFirstResult');
  final FocusNode _firstSuggestionFocusNode =
      FocusNode(debugLabel: 'SearchFirstSuggestion');
  final FocusNode _firstHistoryFocusNode =
      FocusNode(debugLabel: 'SearchFirstHistory');
  final FocusNode _firstSiteFilterFocusNode =
      FocusNode(debugLabel: 'SearchFirstSiteFilter');
  final FocusNode _emptyQrFocusNode =
      FocusNode(debugLabel: 'SearchEmptyQrBtn');

  StreamSubscription<SearchChunk>? _searchSub;
  Timer? _suggestDebounce;
  Timer? _tvAutoSearchDebounce;
  SearchPosterIndex _posters = SearchPosterIndex();
  final _bySite = <String, SearchChunk>{};
  final _groups = List.generate(3, (_) => <SearchChunk>[]);
  final _cards = List.generate(3, (_) => <(SearchChunk, int)>[]);
  bool _frameQueued = false;
  final Set<String> _doubanAttemptedKeys = {};
  final Queue<({String key, String title, String year})> _doubanQueue =
      Queue<({String key, String title, String year})>();
  int _doubanInFlight = 0;
  int _searchSeq = 0;
  late int _catalogRevision;
  List<String> _suggestions = const [];
  bool _isSearching = false;
  bool _isSuggesting = false;
  bool _pendingFocusFirstResult = false;
  bool _useSystemKeyboardInTv = false;
  int _suggestSeq = 0;
  String _lastSuggestQuery = '';
  String _activeKeyword = '';
  String _selectedSiteFilter = ''; // '' = all sites

  bool _isTvMode(BuildContext context) =>
      widget.forceTvMode ?? CupoDeviceProfile.isTvMode(context);

  /// Called by `CupoShell._focusContentFirst` when entering Search tab on TV
  /// so focus lands straight on letter `A` (or on the QR onboarding button
  /// when 0 sites are configured).
  bool focusInitialTvTarget() {
    if (!mounted || !_isTvMode(context)) {
      return false;
    }
    if (widget.sourceManager.sites.isEmpty) {
      if (_emptyQrFocusNode.canRequestFocus && _emptyQrFocusNode.context != null) {
        _emptyQrFocusNode.requestFocus();
        return true;
      }
      return false;
    }
    if (_useSystemKeyboardInTv) {
      return false;
    }
    final kbState = _tvKeyboardKey.currentState;
    if (kbState == null) return false;
    kbState.focusPrimaryKey();
    return true;
  }

  /// Called by `CupoShell._handleBackAction`: if the TV user toggled into the
  /// optional system keyboard mode, Back returns cleanly to the built-in remote
  /// keyboard instead of leaving SearchPage.
  bool handleBackPressed() {
    if (!mounted || !_isTvMode(context) || !_useSystemKeyboardInTv) {
      return false;
    }
    setState(() => _useSystemKeyboardInTv = false);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _tvKeyboardKey.currentState?.focusPrimaryKey();
    });
    return true;
  }

  @override
  void initState() {
    super.initState();
    _ownsScrollController = widget.scrollController == null;
    _scrollController = widget.scrollController ?? ScrollController();
    _catalogRevision = widget.sourceManager.catalogRevision;
    widget.sourceManager.addListener(_onManagerChanged);
    if (widget.externalQuery != null &&
        widget.externalQuery!.trim().isNotEmpty) {
      _controller.text = widget.externalQuery!.trim();
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _startSearch(_controller.text);
      });
    }
  }

  void _onManagerChanged() {
    if (!mounted) return;
    if (_catalogRevision != widget.sourceManager.catalogRevision) {
      _catalogRevision = widget.sourceManager.catalogRevision;
      _resetResults();
    } else {
      setState(() {});
    }
  }

  @override
  void didUpdateWidget(covariant SearchPage oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.externalQueryNonce != oldWidget.externalQueryNonce &&
        widget.externalQuery != null &&
        widget.externalQuery!.trim().isNotEmpty) {
      final q = widget.externalQuery!.trim();
      _controller.text = q;
      _startSearch(q);
    }
  }

  @override
  void dispose() {
    widget.sourceManager.removeListener(_onManagerChanged);
    _suggestDebounce?.cancel();
    _tvAutoSearchDebounce?.cancel();
    _searchSub?.cancel();
    _firstResultFocusNode.dispose();
    _firstSuggestionFocusNode.dispose();
    _firstHistoryFocusNode.dispose();
    _firstSiteFilterFocusNode.dispose();
    _emptyQrFocusNode.dispose();
    _controller.dispose();
    if (_ownsScrollController) {
      _scrollController.dispose();
    }
    super.dispose();
  }

  void _onTvCharTap(String ch) {
    final next = '${_controller.text}$ch';
    _controller.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    _scheduleTvDebouncedSearch(next);
  }

  void _onTvBackspace() {
    final cur = _controller.text;
    if (cur.isEmpty) return;
    final runes = cur.runes.toList();
    final next = String.fromCharCodes(runes.take(runes.length - 1));
    _controller.value = TextEditingValue(
      text: next,
      selection: TextSelection.collapsed(offset: next.length),
    );
    _scheduleTvDebouncedSearch(next);
  }

  void _clearSearch() {
    _controller.clear();
    _resetResults();
  }

  void _resetResults() {
    _tvAutoSearchDebounce?.cancel();
    _suggestDebounce?.cancel();
    _searchSub?.cancel();
    _searchSeq++;
    _suggestSeq++;
    setState(() {
      _activeKeyword = '';
      _isSearching = false;
      _isSuggesting = false;
      _suggestions = const [];
      _lastSuggestQuery = '';
      _selectedSiteFilter = '';
      _clearChunks();
      _pendingFocusFirstResult = false;
    });
  }

  void _onTvSearchPressed() {
    _tvAutoSearchDebounce?.cancel();
    _suggestDebounce?.cancel();
    final kw = _controller.text.trim();
    if (kw.isEmpty) return;
    _startSearch(
      kw,
      focusFirstResultOnArrive: false,
      recordHistory: true,
    );
  }

  void _scheduleTvDebouncedSearch(String raw) {
    _tvAutoSearchDebounce?.cancel();
    _suggestDebounce?.cancel();
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        _activeKeyword.isNotEmpty && trimmed != _activeKeyword) {
      _resetResults();
      if (trimmed.isEmpty) return;
    }

    final isInitials = PinyinSuggestService.isPinyinInitialQuery(trimmed);
    if (!isInitials) {
      _suggestSeq++;
      setState(() {
        _suggestions = const [];
        _isSuggesting = false;
        _lastSuggestQuery = '';
      });
    } else {
      setState(() {});
    }

    _tvAutoSearchDebounce = Timer(_tvAutoSearchDebounceDuration, () {
      if (!mounted) return;
      final latest = _controller.text.trim();
      if (latest != trimmed || latest.isEmpty) return;
      if (PinyinSuggestService.isPinyinInitialQuery(latest)) {
        _fetchSuggestions(latest);
      }
      if (latest.length >= 2 || _cjkPattern.hasMatch(latest)) {
        _startSearch(
          latest,
          focusFirstResultOnArrive: false,
          recordHistory: false,
        );
      }
    });
  }

  void _focusTvKeyboard() {
    CupoFocusNavigationTracker.markDirectionalNavigation();
    _tvKeyboardKey.currentState?.focusPrimaryKey();
  }

  bool _focusRightPanelFromKeyboard() {
    CupoFocusNavigationTracker.markDirectionalNavigation();
    for (final node in [
      _firstSuggestionFocusNode,
      _firstHistoryFocusNode,
      _firstSiteFilterFocusNode,
      _firstResultFocusNode,
    ]) {
      if (node.canRequestFocus && node.context != null) {
        node.requestFocus();
        return true;
      }
    }
    return false;
  }

  void _onSearchTextChanged(String raw) {
    _suggestDebounce?.cancel();
    final trimmed = raw.trim();
    if (trimmed.isEmpty ||
        _activeKeyword.isNotEmpty && trimmed != _activeKeyword) {
      _resetResults();
      if (trimmed.isEmpty) return;
    }
    if (!PinyinSuggestService.isPinyinInitialQuery(trimmed)) {
      _suggestSeq++;
      setState(() {
        _suggestions = const [];
        _isSuggesting = false;
        _lastSuggestQuery = '';
      });
      return;
    }

    setState(() {});
    _suggestDebounce = Timer(const Duration(milliseconds: 200), () {
      if (!mounted) return;
      _fetchSuggestions(trimmed);
    });
  }

  Future<void> _fetchSuggestions(String query) async {
    final trimmed = query.trim();
    if (!PinyinSuggestService.isPinyinInitialQuery(trimmed)) return;

    final seq = ++_suggestSeq;
    final lower = trimmed.toLowerCase();
    setState(() {
      _isSuggesting = true;
      _lastSuggestQuery = lower;
    });

    final results = await widget.sourceManager.suggestTitles(trimmed, limit: 8);
    if (!mounted || seq != _suggestSeq) return;

    final currentInput = _controller.text.trim().toLowerCase();
    final currentActive = _activeKeyword.trim().toLowerCase();
    if (currentInput != lower && currentActive != lower) {
      return;
    }

    setState(() {
      _suggestions = results;
      _isSuggesting = false;
    });
  }

  void _selectSuggestion(String title) {
    final clean = title.trim();
    if (clean.isEmpty) return;
    _suggestDebounce?.cancel();
    _tvAutoSearchDebounce?.cancel();
    _suggestSeq++;
    _controller.value = TextEditingValue(
      text: clean,
      selection: TextSelection.collapsed(offset: clean.length),
    );
    setState(() {
      _suggestions = const [];
      _isSuggesting = false;
      _lastSuggestQuery = '';
    });
    _startSearch(clean, focusFirstResultOnArrive: true, recordHistory: true);
  }

  void _startSearch(
    String rawKeyword, {
    bool focusFirstResultOnArrive = false,
    bool recordHistory = true,
  }) {
    final kw = rawKeyword.trim();
    if (kw.isEmpty) return;

    _tvAutoSearchDebounce?.cancel();
    _searchSub?.cancel();
    _searchSeq++;
    if (recordHistory) {
      widget.sourceManager.storage.addSearchHistory(kw);
    }

    final isInitials = PinyinSuggestService.isPinyinInitialQuery(kw);
    setState(() {
      _activeKeyword = kw;
      _isSearching = true;
      _selectedSiteFilter = '';
      _clearChunks();
      _pendingFocusFirstResult = focusFirstResultOnArrive;
      if (!isInitials) {
        _suggestions = const [];
        _isSuggesting = false;
        _lastSuggestQuery = '';
      }
    });

    if (isInitials && _lastSuggestQuery != kw.toLowerCase()) {
      _fetchSuggestions(kw);
    }

    final currentSearchSeq = _searchSeq;
    void finish() {
      if (!mounted || currentSearchSeq != _searchSeq || !_isSearching) return;
      _isSearching = false;
      _publish();
    }

    _searchSub = _posters.search(widget.sourceManager, kw).listen(
      (chunk) {
        if (!mounted || currentSearchSeq != _searchSeq) return;
        if (chunk.completed) return finish();
        if (chunk.items.isEmpty) return;
        final first = _bySite.isEmpty;
        final wogg = SourceManager.isWoggPrioritySite(
          siteName: chunk.siteName,
          siteKey: chunk.siteKey,
        );
        final group = wogg
            ? 0
            : chunk.isPanSite
                ? 1
                : 2;
        _groups[group].add(chunk);
        _bySite[chunk.siteKey] = chunk;
        for (var i = 0; i < chunk.items.length; i++) {
          _cards[group].add((chunk, i));
        }
        _publish(immediate: first);
        _scheduleDoubanPosterBackfills(currentSearchSeq);
        if (_pendingFocusFirstResult) {
          _pendingFocusFirstResult = false;
          WidgetsBinding.instance.addPostFrameCallback((_) {
            if (!mounted || currentSearchSeq != _searchSeq) return;
            if (_firstResultFocusNode.canRequestFocus &&
                _firstResultFocusNode.context != null) {
              _firstResultFocusNode.requestFocus();
            }
          });
        }
      },
      onDone: finish,
      onError: (_) => finish(),
    );
  }

  void _clearChunks() {
    _frameQueued = false;
    _posters = SearchPosterIndex();
    _bySite.clear();
    for (final group in _groups) {
      group.clear();
    }
    for (final cards in _cards) {
      cards.clear();
    }
    _doubanAttemptedKeys.clear();
    _doubanQueue.clear();
    _doubanInFlight = 0;
  }

  void _publish({bool immediate = false}) {
    if (immediate) {
      setState(() {});
      return;
    }
    if (_frameQueued) return;
    _frameQueued = true;
    final seq = _searchSeq;
    WidgetsBinding.instance.scheduleFrameCallback((_) {
      if (!mounted || seq != _searchSeq) return;
      _frameQueued = false;
      setState(() {});
    });
  }

  void _handlePosterInvalid(String badUrl) {
    if (!mounted || !_posters.reject(badUrl.trim())) return;
    _publish();
    _scheduleDoubanPosterBackfills(_searchSeq);
  }

  void _scheduleDoubanPosterBackfills(int seq) {
    if (!mounted || seq != _searchSeq) return;
    if (!widget.sourceManager.storage.isInitialized ||
        !widget.sourceManager.storage.doubanScrapeEnabled) {
      return;
    }

    for (final entry in _posters.missing) {
      if (_doubanAttemptedKeys.length >= _maxDoubanBackfillsPerSearch) break;
      if (!_doubanAttemptedKeys.add(entry.key)) continue;
      final item = entry.value;
      final title = TitleCleaner.cleanTitle(item.title);
      if (title.isEmpty) continue;
      _doubanQueue.add((key: entry.key, title: title, year: item.year));
    }

    _drainDoubanPosterQueue(seq);
  }

  void _drainDoubanPosterQueue(int seq) {
    while (_doubanInFlight < _maxDoubanBackfillConcurrency &&
        _doubanQueue.isNotEmpty) {
      final job = _doubanQueue.removeFirst();
      if (!_posters.needsPoster(job.key)) continue;
      _doubanInFlight++;
      unawaited(
        widget.sourceManager.mediaMetaService
            .fetchMeta(job.title, rawYear: job.year)
            .then((meta) {
          if (!mounted || seq != _searchSeq) return;
          final rawPoster = meta?.posterUrl.trim() ?? '';
          if (_posters.supply(job.key, rawPoster)) _publish();
        }).catchError((_) {
          // Silent best-effort fallback; keep placeholder intact.
        }).whenComplete(() {
          if (!mounted || seq != _searchSeq) return;
          _doubanInFlight--;
          _drainDoubanPosterQueue(seq);
        }),
      );
    }
  }

  List<int> get _order => widget.sourceManager.hasCloudDriveBound
      ? const [0, 1, 2]
      : const [0, 2, 1];

  List<SearchChunk> get _chunks => [
        for (final group in _order) ..._groups[group],
      ];

  int get _totalResultCount =>
      _cards[0].length + _cards[1].length + _cards[2].length;

  (SearchChunk, VodItem) _resultAt(int index) {
    final selected = _bySite[_selectedSiteFilter];
    if (selected != null) return (selected, selected.items[index]);
    for (final group in _order) {
      final cards = _cards[group];
      if (index < cards.length) {
        final (chunk, offset) = cards[index];
        return (chunk, chunk.items[offset]);
      }
      index -= cards.length;
    }
    throw RangeError.index(index, _cards);
  }

  Future<void> _showLanPushDialog() async {
    await showLanPushQrDialog(
      context,
      sourceManager: widget.sourceManager,
      title: '手机扫码 10 秒导源',
      readyHint: '手机连同一 Wi-Fi 扫码，即可一键推送 TVBox 订阅、网盘目录站或 CMS 站源',
      onPushApplied: (_, result) {
        if (!mounted || !result.ok) return;
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('扫码导源成功：${result.message}')),
        );
      },
    );
  }

  Widget _buildNoSitesOnboarding(BuildContext context) {
    final isWide = CupoBreakpoints.isWide(context);
    final viewPadding = MediaQuery.paddingOf(context);
    return Center(
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          isWide ? 36 : 20,
          24 + viewPadding.top,
          (isWide ? 36 : 20) + viewPadding.right,
          24 + viewPadding.bottom,
        ),
        child: Container(
          key: const ValueKey('search_empty_no_sites_card'),
          constraints: const BoxConstraints(maxWidth: 560),
          padding: EdgeInsets.all(isWide ? 32 : 22),
          decoration: BoxDecoration(
            color: CupoColors.surface,
            borderRadius: BorderRadius.circular(20),
            border: Border.all(color: CupoColors.hairline),
          ),
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(
                Icons.manage_search_rounded,
                size: 46,
                color: CupoColors.red,
              ),
              const SizedBox(height: 12),
              const Text(
                '尚未导入影视站源',
                style: TextStyle(
                  color: CupoColors.textPrimary,
                  fontSize: 19,
                  fontWeight: FontWeight.w800,
                ),
              ),
              const SizedBox(height: 8),
              const Text(
                'CupO-X 公开版为纯本地空壳播放器，不内置任何影视源。手机连同一 Wi-Fi 扫码 10 秒即可导入 TVBox 订阅、网盘站或苹果 CMS 接口，导入后即可全站聚合搜片。',
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: CupoColors.textSecondary,
                  fontSize: 13.5,
                  height: 1.55,
                ),
              ),
              const SizedBox(height: 20),
              Wrap(
                spacing: 12,
                runSpacing: 10,
                alignment: WrapAlignment.center,
                children: [
                  FilledButton.icon(
                    key: const ValueKey('search_empty_qr_btn'),
                    focusNode: _emptyQrFocusNode,
                    onPressed: _showLanPushDialog,
                    icon: const Icon(Icons.qr_code_2_rounded, size: 19),
                    label: const Text('手机扫码导源'),
                  ),
                  if (widget.onGoSettings != null)
                    OutlinedButton.icon(
                      key: const ValueKey('search_empty_settings_btn'),
                      onPressed: widget.onGoSettings,
                      icon: const Icon(Icons.settings_rounded, size: 18),
                      label: const Text('前往设置导入'),
                    ),
                ],
              ),
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    if (widget.sourceManager.sites.isEmpty) {
      return _buildNoSitesOnboarding(context);
    }
    if (_isTvMode(context)) {
      return _buildTvSearchLayout(context);
    }
    return _buildStandardSearchLayout(context);
  }

  Widget _buildTvSearchLayout(BuildContext context) {
    final mediaSize = MediaQuery.sizeOf(context);
    final viewPadding = MediaQuery.paddingOf(context);
    final compactTv = mediaSize.height < 640 || mediaSize.width < 1060;
    final leftPanelWidth = compactTv ? 306.0 : 340.0;
    final rightWidth =
        (mediaSize.width - leftPanelWidth - 96).clamp(360.0, 1400.0);
    final columns = rightWidth >= 780 ? 4 : 3;

    final history = widget.sourceManager.storage.isInitialized
        ? widget.sourceManager.storage.getSearchHistory()
        : const <String>[];
    final resultCount =
        _bySite[_selectedSiteFilter]?.items.length ?? _totalResultCount;
    final showSuggestions = _isSuggesting || _suggestions.isNotEmpty;
    final showHistory = history.isNotEmpty &&
        _controller.text.trim().isEmpty &&
        _bySite.isEmpty &&
        !_isSearching;

    return Padding(
      padding: EdgeInsets.fromLTRB(
        compactTv ? 18 : 24,
        viewPadding.top + (compactTv ? 12 : 18),
        (compactTv ? 18 : 24) + viewPadding.right,
        viewPadding.bottom,
      ),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          // Left pane: Read-only obsidian query box + Netflix-style built-in remote keyboard
          SizedBox(
            width: leftPanelWidth,
            child: SingleChildScrollView(
              physics: const ClampingScrollPhysics(),
              child: Container(
                padding: EdgeInsets.all(compactTv ? 12 : 14),
                decoration: BoxDecoration(
                  color: const Color(0xE611141C),
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: CupoColors.hairline, width: 1.0),
                ),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    if (!_useSystemKeyboardInTv) ...[
                      // Non-focusable read-only input display — prevents Android TV IME pop-up.
                      ExcludeFocus(
                        child: Container(
                          key: const ValueKey('tv_search_display'),
                          height: compactTv ? 42 : 46,
                          padding: const EdgeInsets.symmetric(horizontal: 12),
                          decoration: BoxDecoration(
                            color: const Color(0xFF0A0C12),
                            borderRadius: BorderRadius.circular(11),
                            border: Border.all(
                              color: _controller.text.isNotEmpty
                                  ? CupoColors.red.withValues(alpha: 0.72)
                                  : CupoColors.hairlineStrong,
                              width: 1.2,
                            ),
                          ),
                          child: Row(
                            children: [
                              const Icon(
                                Icons.search_rounded,
                                size: 18,
                                color: CupoColors.textSecondary,
                              ),
                              const SizedBox(width: 8),
                              Expanded(
                                child: Text(
                                  _controller.text.isEmpty
                                      ? '遥控器输入首字母（如 XCLF）'
                                      : _controller.text,
                                  maxLines: 1,
                                  overflow: TextOverflow.ellipsis,
                                  style: TextStyle(
                                    color: _controller.text.isEmpty
                                        ? CupoColors.textMuted
                                        : CupoColors.textPrimary,
                                    fontSize: _controller.text.isEmpty
                                        ? (compactTv ? 12.0 : 13.0)
                                        : (compactTv ? 15.5 : 17.0),
                                    fontWeight: _controller.text.isEmpty
                                        ? FontWeight.w500
                                        : FontWeight.w700,
                                    letterSpacing:
                                        _controller.text.isEmpty ? 0 : 1.0,
                                  ),
                                ),
                              ),
                              Container(
                                width: 2,
                                height: 18,
                                decoration: BoxDecoration(
                                  color: CupoColors.red,
                                  borderRadius: BorderRadius.circular(1),
                                ),
                              ),
                            ],
                          ),
                        ),
                      ),
                      SizedBox(height: compactTv ? 10 : 12),
                      TvSearchKeyboard(
                        key: _tvKeyboardKey,
                        compact: compactTv,
                        onCharTap: _onTvCharTap,
                        onBackspace: _onTvBackspace,
                        onClear: _clearSearch,
                        onSearch: _onTvSearchPressed,
                        onMoveRight: _focusRightPanelFromKeyboard,
                        onSwitchSystemKeyboard: () {
                          setState(() => _useSystemKeyboardInTv = true);
                        },
                      ),
                    ] else ...[
                      // Optional fallback for occasional manual Chinese IME input
                      Row(
                        children: [
                          const Icon(
                            Icons.keyboard_alt_outlined,
                            size: 15,
                            color: CupoColors.gold,
                          ),
                          const SizedBox(width: 6),
                          const Expanded(
                            child: Text(
                              '系统键盘输入模式',
                              style: TextStyle(
                                color: CupoColors.textSecondary,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 10),
                      CupoTvTextField(
                        controller: _controller,
                        textInputAction: TextInputAction.search,
                        onSubmitted: (v) => _startSearch(
                          v,
                          focusFirstResultOnArrive: false,
                          recordHistory: true,
                        ),
                        onChanged: _onSearchTextChanged,
                        style: const TextStyle(color: CupoColors.textPrimary),
                        decoration: const InputDecoration(
                          hintText: '按确认键唤起系统键盘输入中文',
                          prefixIcon: Icon(
                            Icons.search_rounded,
                            color: CupoColors.textSecondary,
                          ),
                        ),
                      ),
                      const SizedBox(height: 10),
                      Row(
                        children: [
                          Expanded(
                            child: CupoFocusPill(
                              key: const ValueKey('tv_sys_kb_search'),
                              label: '搜索',
                              selected: true,
                              onSelect: _onTvSearchPressed,
                              onKeyEvent: (_, e) {
                                if (e is KeyDownEvent &&
                                    e.logicalKey ==
                                        LogicalKeyboardKey.arrowRight) {
                                  _focusRightPanelFromKeyboard();
                                  return KeyEventResult.handled;
                                }
                                return KeyEventResult.ignored;
                              },
                            ),
                          ),
                          const SizedBox(width: 8),
                          Expanded(
                            child: CupoFocusPill(
                              key: const ValueKey('tv_kb_back_builtin'),
                              label: '返回内置键盘',
                              selected: false,
                              onSelect: () {
                                setState(() => _useSystemKeyboardInTv = false);
                                WidgetsBinding.instance.addPostFrameCallback(
                                  (_) {
                                    if (mounted) {
                                      _tvKeyboardKey.currentState
                                          ?.focusPrimaryKey();
                                    }
                                  },
                                );
                              },
                            ),
                          ),
                        ],
                      ),
                    ],
                  ],
                ),
              ),
            ),
          ),

          SizedBox(width: compactTv ? 16 : 22),

          // Right pane: Live Pinyin suggestions + site filter + cinema poster wall
          Expanded(
            child: CustomScrollView(
              scrollCacheExtent: const ScrollCacheExtent.pixels(480),
              key: const PageStorageKey('cupo_tv_search_results_scroll'),
              controller: _scrollController,
              physics: const AlwaysScrollableScrollPhysics(),
              slivers: [
                SliverToBoxAdapter(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      if (showSuggestions) ...[
                        Row(
                          children: [
                            const Icon(
                              Icons.auto_awesome_rounded,
                              size: 14,
                              color: CupoColors.gold,
                            ),
                            const SizedBox(width: 6),
                            const Text(
                              '猜你想搜 · 遥控器点选中文片名直搜',
                              style: TextStyle(
                                color: CupoColors.textSecondary,
                                fontSize: 12.5,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                            if (_isSuggesting) ...[
                              const SizedBox(width: 8),
                              const SizedBox(
                                width: 11,
                                height: 11,
                                child: CircularProgressIndicator(
                                  strokeWidth: 1.6,
                                  color: CupoColors.gold,
                                ),
                              ),
                            ],
                          ],
                        ),
                        if (_suggestions.isNotEmpty) ...[
                          const SizedBox(height: 8),
                          Wrap(
                            spacing: 8,
                            runSpacing: 8,
                            children: [
                              for (var i = 0; i < _suggestions.length; i++)
                                CupoFocusPill(
                                  key: ValueKey(
                                    'search_suggest_${_suggestions[i]}',
                                  ),
                                  focusNode: i == 0
                                      ? _firstSuggestionFocusNode
                                      : null,
                                  label: _suggestions[i],
                                  selected: false,
                                  autoSelectOnFocus: false,
                                  fontSize: 13,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 13,
                                    vertical: 7,
                                  ),
                                  borderRadius: 10,
                                  backgroundColor: CupoColors.surfaceElevated,
                                  leading: const Icon(
                                    Icons.movie_filter_rounded,
                                    size: 13,
                                    color: CupoColors.gold,
                                  ),
                                  onKeyEvent: (_, event) {
                                    if (event is! KeyDownEvent) {
                                      return KeyEventResult.ignored;
                                    }
                                    if (event.logicalKey ==
                                        LogicalKeyboardKey.arrowUp) {
                                      return KeyEventResult.handled;
                                    }
                                    if (i == 0 &&
                                        event.logicalKey ==
                                            LogicalKeyboardKey.arrowLeft) {
                                      _focusTvKeyboard();
                                      return KeyEventResult.handled;
                                    }
                                    return KeyEventResult.ignored;
                                  },
                                  onSelect: () =>
                                      _selectSuggestion(_suggestions[i]),
                                ),
                            ],
                          ),
                        ],
                        const SizedBox(height: 12),
                      ],

                      if (showHistory) ...[
                        const Text(
                          '历史搜索',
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
                            for (var i = 0;
                                i < history.take(12).length;
                                i++) ...[
                              () {
                                final kw = history[i];
                                return CupoFocusPill(
                                  key: ValueKey('search_hist_$kw'),
                                  focusNode:
                                      i == 0 ? _firstHistoryFocusNode : null,
                                  label: kw,
                                  selected: false,
                                  autoSelectOnFocus: false,
                                  fontSize: 12.5,
                                  padding: const EdgeInsets.symmetric(
                                    horizontal: 12,
                                    vertical: 7,
                                  ),
                                  borderRadius: 10,
                                  onKeyEvent: (_, event) {
                                    if (event is! KeyDownEvent) {
                                      return KeyEventResult.ignored;
                                    }
                                    if (!showSuggestions &&
                                        event.logicalKey ==
                                            LogicalKeyboardKey.arrowUp) {
                                      return KeyEventResult.handled;
                                    }
                                    if (i == 0 &&
                                        event.logicalKey ==
                                            LogicalKeyboardKey.arrowLeft) {
                                      _focusTvKeyboard();
                                      return KeyEventResult.handled;
                                    }
                                    return KeyEventResult.ignored;
                                  },
                                  onSelect: () {
                                    _controller.text = kw;
                                    _startSearch(
                                      kw,
                                      focusFirstResultOnArrive: true,
                                      recordHistory: true,
                                    );
                                  },
                                );
                              }(),
                            ],
                          ],
                        ),
                        const SizedBox(height: 12),
                      ],

                      if (_activeKeyword.isNotEmpty) ...[
                        Row(
                          children: [
                            if (_isSearching) ...[
                              const SizedBox(
                                width: 14,
                                height: 14,
                                child: CircularProgressIndicator(
                                  strokeWidth: 2,
                                  color: CupoColors.red,
                                ),
                              ),
                              const SizedBox(width: 8),
                            ],
                            Text(
                              '「$_activeKeyword」· 已聚合 $_totalResultCount 条 · ${_bySite.length} 站',
                              style: const TextStyle(
                                color: CupoColors.textSecondary,
                                fontSize: 13,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ],
                        ),
                        const SizedBox(height: 8),
                      ],
                    ],
                  ),
                ),

                if (_activeKeyword.isNotEmpty && _bySite.isNotEmpty)
                  SliverPersistentHeader(
                    pinned: true,
                    delegate: _SiteFilterHeaderDelegate(
                      chunks: _chunks,
                      selectedSiteFilter: _selectedSiteFilter,
                      totalResultCount: _totalResultCount,
                      horizontalPadding: 0,
                      rightInset: 0,
                      firstPillFocusNode: _firstSiteFilterFocusNode,
                      onLeftEdge: _focusTvKeyboard,
                      clampTopEdge: !showSuggestions && !showHistory,
                      onSelectFilter: (siteKey) =>
                          setState(() => _selectedSiteFilter = siteKey),
                    ),
                  ),

                if (_activeKeyword.isEmpty && !showSuggestions)
                  const SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          Icon(
                            Icons.tv_rounded,
                            size: 46,
                            color: CupoColors.textMuted,
                          ),
                          SizedBox(height: 12),
                          Text(
                            '左侧遥控器点按片名首字母，自动联想并实时搜片',
                            style: TextStyle(
                              color: CupoColors.textSecondary,
                              fontSize: 14,
                            ),
                          ),
                          SizedBox(height: 6),
                          Text(
                            '例：XCLF → 小城良方 · QYN → 庆余年',
                            style: TextStyle(
                              color: CupoColors.textMuted,
                              fontSize: 12.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                else if (resultCount == 0 && !_isSearching)
                  SliverFillRemaining(
                    hasScrollBody: false,
                    child: Center(
                      child: Column(
                        mainAxisSize: MainAxisSize.min,
                        children: [
                          const Text(
                            '暂无直出片源，可按右键点选上方中文联想片名精准搜索',
                            style: TextStyle(color: CupoColors.textSecondary),
                          ),
                          const SizedBox(height: 14),
                          CupoTvActionButton(
                            key: const ValueKey('search_tv_retry_btn'),
                            variant: CupoTvActionButtonVariant.secondary,
                            icon: Icons.refresh_rounded,
                            label: '重新搜索',
                            onPressed: () => _startSearch(
                              _activeKeyword,
                              focusFirstResultOnArrive: true,
                            ),
                          ),
                        ],
                      ),
                    ),
                  )
                else
                  SliverPadding(
                    padding: const EdgeInsets.only(top: 12, bottom: 28),
                    sliver: SliverGrid(
                      gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                        crossAxisCount: columns,
                        mainAxisSpacing: 16,
                        crossAxisSpacing: 14,
                        childAspectRatio: 0.56,
                      ),
                      delegate: SliverChildBuilderDelegate(
                        (_, idx) {
                          final (chunk, item) = _resultAt(idx);
                          final isLeftCol = idx % columns == 0;
                          final isTopRowWithoutHeader = idx < columns &&
                              !showSuggestions &&
                              !showHistory &&
                              _bySite.isEmpty;
                          return PosterCard(
                            focusNode: idx == 0 ? _firstResultFocusNode : null,
                            title: item.title,
                            posterUrl: item.posterUrl,
                            remarks: item.remarks,
                            score: item.score,
                            siteBadge: item.siteName,
                            playSources: item.playSources,
                            isPanSource: chunk.isPanSite,
                            onPosterInvalid: _handlePosterInvalid,
                            onKeyEvent: (_, event) {
                              if (event is! KeyDownEvent) {
                                return KeyEventResult.ignored;
                              }
                              if (isLeftCol &&
                                  event.logicalKey ==
                                      LogicalKeyboardKey.arrowLeft) {
                                _focusTvKeyboard();
                                return KeyEventResult.handled;
                              }
                              if (isTopRowWithoutHeader &&
                                  event.logicalKey ==
                                      LogicalKeyboardKey.arrowUp) {
                                return KeyEventResult.handled;
                              }
                              return KeyEventResult.ignored;
                            },
                            onTap: () => widget.onOpenDetail(item),
                          );
                        },
                        childCount: resultCount,
                      ),
                    ),
                  ),
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildStandardSearchLayout(BuildContext context) {
    final isWide = CupoBreakpoints.isWide(context);
    final history = widget.sourceManager.storage.isInitialized
        ? widget.sourceManager.storage.getSearchHistory()
        : const <String>[];
    final resultCount =
        _bySite[_selectedSiteFilter]?.items.length ?? _totalResultCount;
    final columns =
        isWide ? (MediaQuery.sizeOf(context).width >= 1240 ? 6 : 5) : 3;

    final viewPadding = MediaQuery.paddingOf(context);
    final hPad = isWide ? 32.0 : 16.0;
    final showHistory = history.isNotEmpty &&
        (_controller.text.trim().isEmpty ||
            !(_activeKeyword.isNotEmpty &&
                (_bySite.isNotEmpty || _isSearching)));

    return Padding(
      padding: EdgeInsets.only(top: viewPadding.top),
      child: CustomScrollView(
        scrollCacheExtent: const ScrollCacheExtent.pixels(480),
        key: const PageStorageKey('cupo_search_scroll'),
        controller: _scrollController,
        physics: const AlwaysScrollableScrollPhysics(),
        slivers: [
          // Collapsible header: Search bar + Pinyin suggestions + History + Status
          SliverPadding(
            padding: EdgeInsets.fromLTRB(
              hPad,
              isWide ? 18 : 10,
              hPad + viewPadding.right,
              0,
            ),
            sliver: SliverToBoxAdapter(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Expanded(
                        child: CupoTvTextField(
                          controller: _controller,
                          textInputAction: TextInputAction.search,
                          onSubmitted: _startSearch,
                          style: const TextStyle(color: CupoColors.textPrimary),
                          decoration: InputDecoration(
                            hintText: widget.sourceManager.hasCloudDriveBound
                                ? '搜索片名、剧集、演员（已绑网盘，4K 源优先置顶）'
                                : '搜索片名、剧集、演员（支持拼音首字母如 QYN）',
                            prefixIcon: const Icon(
                              Icons.search_rounded,
                              color: CupoColors.textSecondary,
                            ),
                            suffixIcon: _controller.text.isNotEmpty
                                ? IconButton(
                                    onPressed: _clearSearch,
                                    icon: const Icon(
                                      Icons.close_rounded,
                                      size: 18,
                                      color: CupoColors.textSecondary,
                                    ),
                                  )
                                : null,
                          ),
                          onChanged: _onSearchTextChanged,
                        ),
                      ),
                      const SizedBox(width: 10),
                      FilledButton(
                        onPressed: () => _startSearch(_controller.text),
                        child: const Text('搜索'),
                      ),
                    ],
                  ),

                  // Pinyin-initial live suggestions
                  if (_isSuggesting || _suggestions.isNotEmpty) ...[
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        const Icon(
                          Icons.auto_awesome_rounded,
                          size: 14,
                          color: CupoColors.gold,
                        ),
                        const SizedBox(width: 6),
                        Text(
                          _activeKeyword.isNotEmpty &&
                                  PinyinSuggestService.isPinyinInitialQuery(
                                    _activeKeyword,
                                  )
                              ? '猜你想搜（点选中文片名直搜）'
                              : '拼音首字母联想',
                          style: const TextStyle(
                            color: CupoColors.textSecondary,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        if (_isSuggesting) ...[
                          const SizedBox(width: 8),
                          const SizedBox(
                            width: 11,
                            height: 11,
                            child: CircularProgressIndicator(
                              strokeWidth: 1.6,
                              color: CupoColors.gold,
                            ),
                          ),
                        ],
                      ],
                    ),
                    if (_suggestions.isNotEmpty) ...[
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 8,
                        runSpacing: 8,
                        children: [
                          for (final title in _suggestions)
                            CupoFocusPill(
                              key: ValueKey('search_suggest_$title'),
                              label: title,
                              selected: false,
                              autoSelectOnFocus: false,
                              fontSize: 12.5,
                              padding: const EdgeInsets.symmetric(
                                horizontal: 12,
                                vertical: 7,
                              ),
                              borderRadius: 10,
                              backgroundColor: CupoColors.surfaceElevated,
                              leading: const Icon(
                                Icons.movie_filter_rounded,
                                size: 13,
                                color: CupoColors.gold,
                              ),
                              onSelect: () => _selectSuggestion(title),
                            ),
                        ],
                      ),
                    ],
                  ],

                  // Search history pills (auto-hidden when searching or showing results)
                  if (showHistory) ...[
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        const Text(
                          '历史搜索',
                          style: TextStyle(
                            color: CupoColors.textSecondary,
                            fontSize: 12,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const Spacer(),
                        TextButton(
                          onPressed: () async {
                            await widget.sourceManager.storage
                                .clearSearchHistory();
                            if (mounted) setState(() {});
                          },
                          child: const Text(
                            '清空',
                            style: TextStyle(
                              color: CupoColors.textMuted,
                              fontSize: 12,
                            ),
                          ),
                        ),
                      ],
                    ),
                    Wrap(
                      spacing: 8,
                      runSpacing: 8,
                      children: [
                        for (final kw in history.take(16))
                          CupoFocusPill(
                            key: ValueKey('search_hist_$kw'),
                            label: kw,
                            selected: false,
                            autoSelectOnFocus: false,
                            fontSize: 12.5,
                            padding: const EdgeInsets.symmetric(
                              horizontal: 12,
                              vertical: 7,
                            ),
                            borderRadius: 10,
                            trailing: GestureDetector(
                              behavior: HitTestBehavior.opaque,
                              onTap: () async {
                                await widget.sourceManager.storage
                                    .removeSearchHistory(kw);
                                if (mounted) setState(() {});
                              },
                              child: const Padding(
                                padding: EdgeInsets.all(2),
                                child: Icon(
                                  Icons.close_rounded,
                                  size: 14,
                                  color: CupoColors.textMuted,
                                ),
                              ),
                            ),
                            onSelect: () {
                              _controller.text = kw;
                              _startSearch(kw);
                            },
                          ),
                      ],
                    ),
                  ],

                  // Search aggregation status line
                  if (_activeKeyword.isNotEmpty) ...[
                    const SizedBox(height: 12),
                    Row(
                      children: [
                        if (_isSearching) ...[
                          const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: CupoColors.red,
                            ),
                          ),
                          const SizedBox(width: 8),
                        ],
                        Text(
                          '已聚合 $_totalResultCount 条 · ${_bySite.length} 站',
                          style: const TextStyle(
                            color: CupoColors.textSecondary,
                            fontSize: 13,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                      ],
                    ),
                  ],
                  SizedBox(height: _bySite.isNotEmpty ? 6 : 12),
                ],
              ),
            ),
          ),

          // Pinned compact 44px site-filter bar (pan/wogg sites pinned right after 全部)
          if (_activeKeyword.isNotEmpty && _bySite.isNotEmpty)
            SliverPersistentHeader(
              pinned: true,
              delegate: _SiteFilterHeaderDelegate(
                chunks: _chunks,
                selectedSiteFilter: _selectedSiteFilter,
                totalResultCount: _totalResultCount,
                horizontalPadding: hPad,
                rightInset: viewPadding.right,
                onSelectFilter: (siteKey) =>
                    setState(() => _selectedSiteFilter = siteKey),
              ),
            ),

          // Results grid or empty state
          if (_activeKeyword.isEmpty)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  hPad,
                  0,
                  hPad + viewPadding.right,
                  viewPadding.bottom,
                ),
                child: const Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      Icon(
                        Icons.manage_search_rounded,
                        size: 46,
                        color: CupoColors.textMuted,
                      ),
                      SizedBox(height: 10),
                      Text(
                        '输入关键词，全站实时并发搜索 4K 影片',
                        style: TextStyle(color: CupoColors.textSecondary),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else if (resultCount == 0 && !_isSearching)
            SliverFillRemaining(
              hasScrollBody: false,
              child: Padding(
                padding: EdgeInsets.fromLTRB(
                  hPad,
                  0,
                  hPad + viewPadding.right,
                  viewPadding.bottom,
                ),
                child: Center(
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      const Text(
                        '未找到匹配影片，请尝试更简短的关键词或检查已启用的站源',
                        textAlign: TextAlign.center,
                        style: TextStyle(color: CupoColors.textSecondary),
                      ),
                      const SizedBox(height: 14),
                      CupoTvActionButton(
                        key: const ValueKey('search_empty_retry_btn'),
                        variant: CupoTvActionButtonVariant.secondary,
                        icon: Icons.refresh_rounded,
                        label: '重新搜索',
                        onPressed: () => _startSearch(_activeKeyword),
                      ),
                    ],
                  ),
                ),
              ),
            )
          else
            SliverPadding(
              padding: EdgeInsets.fromLTRB(
                hPad,
                12,
                hPad + viewPadding.right,
                32 + viewPadding.bottom,
              ),
              sliver: SliverGrid(
                gridDelegate: SliverGridDelegateWithFixedCrossAxisCount(
                  crossAxisCount: columns,
                  mainAxisSpacing: 18,
                  crossAxisSpacing: isWide ? 16 : 12,
                  childAspectRatio: 0.56,
                ),
                delegate: SliverChildBuilderDelegate(
                  (_, idx) {
                    final (chunk, item) = _resultAt(idx);
                    return PosterCard(
                      focusNode: idx == 0 ? _firstResultFocusNode : null,
                      title: item.title,
                      posterUrl: item.posterUrl,
                      remarks: item.remarks,
                      score: item.score,
                      siteBadge: item.siteName,
                      playSources: item.playSources,
                      isPanSource: chunk.isPanSite,
                      onPosterInvalid: _handlePosterInvalid,
                      onTap: () => widget.onOpenDetail(item),
                    );
                  },
                  childCount: resultCount,
                ),
              ),
            ),
        ],
      ),
    );
  }
}

class _SiteFilterHeaderDelegate extends SliverPersistentHeaderDelegate {
  _SiteFilterHeaderDelegate({
    required this.chunks,
    required this.selectedSiteFilter,
    required this.totalResultCount,
    required this.horizontalPadding,
    required this.rightInset,
    required this.onSelectFilter,
    this.firstPillFocusNode,
    this.onLeftEdge,
    this.clampTopEdge = false,
  }) : _signature = chunks
            .map((c) => '${c.siteKey}:${c.items.length}:${c.isPanSite}')
            .join('|');

  final List<SearchChunk> chunks;
  final String selectedSiteFilter;
  final int totalResultCount;
  final double horizontalPadding;
  final double rightInset;
  final ValueChanged<String> onSelectFilter;
  final FocusNode? firstPillFocusNode;
  final VoidCallback? onLeftEdge;
  final bool clampTopEdge;
  final String _signature;

  static const double _barHeight = 44.0;

  @override
  double get minExtent => _barHeight;

  @override
  double get maxExtent => _barHeight;

  @override
  Widget build(
    BuildContext context,
    double shrinkOffset,
    bool overlapsContent,
  ) {
    return Container(
      height: _barHeight,
      decoration: const BoxDecoration(
        color: Color(0xF20A0B0E),
        border: Border(
          bottom: BorderSide(color: CupoColors.hairline, width: 0.6),
        ),
      ),
      child: ListView(
        scrollDirection: Axis.horizontal,
        padding: EdgeInsets.fromLTRB(
          horizontalPadding,
          4,
          horizontalPadding + rightInset,
          4,
        ),
        children: [
          CupoFocusPill(
            key: const ValueKey('search_site_all'),
            focusNode: firstPillFocusNode,
            label: '全部 ($totalResultCount)',
            selected: selectedSiteFilter.isEmpty,
            autoSelectOnFocus: true,
            fontSize: 12.5,
            padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
            onKeyEvent: (_, event) {
              if (event is! KeyDownEvent) return KeyEventResult.ignored;
              if (clampTopEdge &&
                  event.logicalKey == LogicalKeyboardKey.arrowUp) {
                return KeyEventResult.handled;
              }
              if (onLeftEdge != null &&
                  event.logicalKey == LogicalKeyboardKey.arrowLeft) {
                onLeftEdge!();
                return KeyEventResult.handled;
              }
              return KeyEventResult.ignored;
            },
            onSelect: () => onSelectFilter(''),
          ),
          for (final chunk in chunks) ...[
            const SizedBox(width: 8),
            CupoFocusPill(
              key: ValueKey('search_site_${chunk.siteKey}'),
              leading: chunk.isPanSite
                  ? const Icon(
                      Icons.cloud_done_rounded,
                      size: 14,
                      color: CupoColors.gold,
                    )
                  : null,
              label: '${chunk.siteName} (${chunk.items.length})',
              selected: selectedSiteFilter == chunk.siteKey,
              autoSelectOnFocus: true,
              fontSize: 12.5,
              padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 5),
              onKeyEvent: (_, event) {
                if (clampTopEdge &&
                    event is KeyDownEvent &&
                    event.logicalKey == LogicalKeyboardKey.arrowUp) {
                  return KeyEventResult.handled;
                }
                return KeyEventResult.ignored;
              },
              onSelect: () => onSelectFilter(chunk.siteKey),
            ),
          ],
        ],
      ),
    );
  }

  @override
  bool shouldRebuild(covariant _SiteFilterHeaderDelegate oldDelegate) {
    return oldDelegate.selectedSiteFilter != selectedSiteFilter ||
        oldDelegate.totalResultCount != totalResultCount ||
        oldDelegate.horizontalPadding != horizontalPadding ||
        oldDelegate.rightInset != rightInset ||
        oldDelegate.clampTopEdge != clampTopEdge ||
        oldDelegate._signature != _signature;
  }
}
