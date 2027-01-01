import 'dart:async';
import 'dart:io' show IOException, Platform;

import 'package:flutter/foundation.dart' show kIsWeb, visibleForTesting;
import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';
import 'package:qr_flutter/qr_flutter.dart';

import '../../core/cloud/baidu_drive.dart';
import '../../core/cloud/cloud115_drive.dart';
import '../../core/cloud/pan_provider.dart';
import '../../core/cloud/quark_drive.dart';
import '../../core/models/site_config.dart';
import '../../core/player/mpv_error_classifier.dart';
import '../../core/player/player_aspect_mode.dart';
import '../../core/sources/catpaw_bundle_host.dart';
import '../../core/sources/lan_push_server.dart';
import '../../core/sources/source_manager.dart';
import '../../core/sources/subscription_loader.dart';
import '../../core/storage/storage_service.dart';
import '../../core/update/update_service.dart';
import '../../core/utils/crash_blackbox.dart';
import '../../core/utils/http_client.dart';
import '../theme/cupo_theme.dart';
import '../widgets/lan_push_qr_dialog.dart';
import '../widgets/multi_repo_switcher_dialog.dart';
import '../widgets/tv_focusable.dart';

/// Complete Cinema Settings Page:
/// 1. Subscription import, custom site creation (`panHtml`/`cmsJson`/`cmsXml`),
///    site & live source management.
/// 2. Quark Drive official QR login (`qr_flutter` + 2s auto-polling), manual
///    Cookie binding, UC Drive Cookie binding, and `/CupO-X_Temp` cleanup.
/// 3. Keyless Douban & optional TMDB metadata scraper settings & cache stats.
/// 4. Native `libmpv` playback preferences & CupO-X v1.0.0 about card.
class SettingsPage extends StatefulWidget {
  const SettingsPage({
    super.key,
    required this.sourceManager,
  });

  final SourceManager sourceManager;

  /// Resolves the subscription URL to submit from the settings text field:
  /// when the user leaves the masked echo (`https://user:***@host/...`)
  /// untouched, preserves [persistedRealUrl] so embedded credentials are not
  /// lost and plaintext passwords are never displayed on screen.
  @visibleForTesting
  static String resolveSubmittedSubscriptionUrl({
    required String inputText,
    required String persistedRealUrl,
  }) {
    final trimmedInput = inputText.trim();
    final trimmedPersisted = persistedRealUrl.trim();
    if (trimmedInput.isEmpty) return '';
    if (trimmedPersisted.isNotEmpty &&
        (trimmedInput == HttpClient.maskUserInfoForDisplay(trimmedPersisted) ||
            trimmedInput == HttpClient.formatUrlForDisplay(trimmedPersisted))) {
      return trimmedPersisted;
    }
    return trimmedInput;
  }

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  final TextEditingController _subUrlController = TextEditingController();
  final TextEditingController _tmdbController = TextEditingController();

  String _persistedSubscriptionUrl = '';
  bool _isImporting = false;
  bool _isRefreshingRepo = false;
  final _accounts = <PanProvider, CloudAccountInfo?>{};
  final _checking = <PanProvider>{};
  int _metaCacheCount = 0;

  void _syncSubscriptionUrlField(String realUrl) {
    final trimmed = realUrl.trim();
    _persistedSubscriptionUrl = trimmed;
    _subUrlController.text = HttpClient.formatUrlForDisplay(trimmed);
  }

  @override
  void initState() {
    super.initState();
    final storage = widget.sourceManager.storage;
    if (storage.isInitialized) {
      _syncSubscriptionUrlField(storage.subscriptionUrl);
      _tmdbController.text = storage.tmdbToken;
      _loadAsyncStatuses();
    }
    widget.sourceManager.addListener(_onManagerChanged);
    widget.sourceManager.updateService.addListener(_onManagerChanged);
  }

  @override
  void dispose() {
    widget.sourceManager.updateService.removeListener(_onManagerChanged);
    widget.sourceManager.removeListener(_onManagerChanged);
    _subUrlController.dispose();
    _tmdbController.dispose();
    super.dispose();
  }

  void _onManagerChanged() {
    if (mounted) setState(() {});
  }

  Future<void> _loadAsyncStatuses() async {
    await Future.wait([
      _loadMetaCacheCount(),
      for (final provider in PanProvider.values) _checkPanAccount(provider),
    ]);
  }

  Future<void> _loadMetaCacheCount() async {
    final count = await widget.sourceManager.mediaMetaService.getDiskCacheCount();
    if (mounted) setState(() => _metaCacheCount = count);
  }

  Future<void> _checkPanAccount(PanProvider provider) async {
    final storage = widget.sourceManager.storage;
    final cookie = storage.panCookie(provider);
    if (cookie.trim().isEmpty) return;
    setState(() {
      _checking.add(provider);
      if (provider == PanProvider.cloud115) _accounts.remove(provider);
    });
    try {
      final info = await widget.sourceManager.panResolver.verifyAccount(provider, cookie);
      if (mounted && storage.panCookie(provider) == cookie) {
        _accounts[provider] = info;
      }
    } finally {
      if (mounted) setState(() => _checking.remove(provider));
    }
  }

  // ---------------------------------------------------------------------------
  // Subscription & Site Management Actions
  // ---------------------------------------------------------------------------

  Future<void> _importSubscription() async {
    final persisted = _persistedSubscriptionUrl.isNotEmpty
        ? _persistedSubscriptionUrl
        : (widget.sourceManager.storage.isInitialized
            ? widget.sourceManager.storage.subscriptionUrl
            : '');
    final url = SettingsPage.resolveSubmittedSubscriptionUrl(
      inputText: _subUrlController.text,
      persistedRealUrl: persisted,
    );
    if (url.isEmpty) {
      _toast('请先输入订阅或站源 URL');
      return;
    }
    setState(() => _isImporting = true);
    try {
      final res = await widget.sourceManager.importSubscription(url);
      if (!mounted) return;
      _syncSubscriptionUrlField(
        widget.sourceManager.storage.isInitialized
            ? widget.sourceManager.storage.subscriptionUrl
            : url,
      );
      if (res.hasJarCompatibilityApplied) {
        _toast(SubscriptionLoader.kJarCompatAppliedMessage);
        return;
      }
      final multi = res.multiRepo;
      if (multi != null && multi.isMultiRepo) {
        if (res.sites.isEmpty && res.lives.isEmpty) {
          final hint = res.isAndroidJarOnly
              ? SubscriptionLoader.kAndroidJarOnlyMessage
              : '默认线路暂不可用，请点击「切换线路 / 仓库」选择其他线路';
          _toast('已保存多仓列表，未启用新站（共 ${multi.totalOptionCount} 条线路），$hint');
        } else {
          _toast(
            '已加载多仓「${multi.displayLabel}」（共 ${multi.totalOptionCount} 条线路），${res.loadSummary}',
          );
        }
      } else if (res.isAndroidJarOnly) {
        _toast(SubscriptionLoader.kAndroidJarOnlyMessage);
      } else {
        final msg = res.usable ? res.loadSummary : (res.warnings.firstOrNull ?? '未发现可用站源');
        _toast(msg);
      }
    } catch (e) {
      if (mounted) _toast('导入失败：${HttpClient.redactCredentialsInText('$e')}');
    } finally {
      if (mounted) setState(() => _isImporting = false);
    }
  }

  Future<void> _showAddSiteDialog() async {
    final result = await showDialog<({String name, String url, SiteType type})>(
      context: context,
      builder: (_) => const _AddSiteDialog(),
    );
    if (!mounted || result == null) return;

    final rawUrl = result.url.trim();
    final isBundleCandidate = CatPawBundleHost.isJsMd5Url(rawUrl) ||
        ((result.type == SiteType.catvodJs ||
                SubscriptionLoader.isJsPath(rawUrl)) &&
            CatPawBundleHost.isLikelyBundleEntryFilename(rawUrl));

    if (isBundleCandidate) {
      setState(() => _isImporting = true);
      try {
        final imported = await widget.sourceManager.importSubscription(rawUrl);
        if (!mounted) return;
        _syncSubscriptionUrlField(widget.sourceManager.storage.subscriptionUrl);
        _toast(imported.hasJarCompatibilityApplied
            ? SubscriptionLoader.kJarCompatAppliedMessage
            : imported.isAndroidJarOnly
                ? SubscriptionLoader.kAndroidJarOnlyMessage
                : '已自动解析聚合猫源，导入 ${imported.sites.length} 个站源');
      } catch (e) {
        if (mounted) {
          _toast('添加猫源失败：${HttpClient.redactCredentialsInText('$e')}');
        }
      } finally {
        if (mounted) setState(() => _isImporting = false);
      }
      return;
    }

    final effectiveType = SubscriptionLoader.isJsPath(rawUrl)
        ? SiteType.catvodJs
        : result.type;
    final site = widget.sourceManager.subscriptionLoader.buildCustomSite(
      name: result.name.isNotEmpty
          ? result.name
          : HttpClient.stripUserInfoForDisplay(rawUrl),
      apiUrl: rawUrl,
      type: effectiveType,
    );
    await widget.sourceManager.addCustomSite(site);
    await widget.sourceManager.setActiveSite(site.key);
    if (mounted) {
      _toast('已添加站源「${site.name}」');
    }
  }

  Future<void> _showAddLiveDialog() async {
    final result = await showDialog<({String name, String url})>(
      context: context,
      builder: (_) => const _AddLiveDialog(),
    );
    if (!mounted || result == null) return;

    await widget.sourceManager.addCustomLiveSource(
      LiveSourceConfig(
        name: result.name.isNotEmpty ? result.name : '自定义直播源',
        url: result.url,
      ),
    );
    _toast('已添加直播源');
  }

  Future<void> _showLanPushQrDialog() async {
    await showLanPushQrDialog(
      context,
      sourceManager: widget.sourceManager,
      onPushApplied: (payload, result) {
        if (!mounted || !result.ok) return;
        final storage = widget.sourceManager.storage;
        if (payload.type == LanPushType.subscriptionUrl) {
          _syncSubscriptionUrlField(storage.subscriptionUrl);
        } else if (payload.type == LanPushType.tmdbToken) {
          _tmdbController.text = storage.tmdbToken;
        } else if (payload.type == LanPushType.cloud115Cookie) {
          unawaited(_checkPanAccount(PanProvider.cloud115));
        } else if (payload.type == LanPushType.quarkCookie) {
          unawaited(_checkPanAccount(PanProvider.quark));
        } else if (payload.type == LanPushType.ucCookie) {
          unawaited(_checkPanAccount(PanProvider.uc));
        } else if (payload.type == LanPushType.baiduCookie) {
          unawaited(_checkPanAccount(PanProvider.baidu));
        }
        setState(() {});
        _toast(result.jarCompatApplied
            ? SubscriptionLoader.kJarCompatAppliedMessage
            : '扫码推送成功：${HttpClient.redactCredentialsInText(result.message)}');
      },
    );
  }

  Future<void> _openMultiRepoSwitcher() async {
    final msg = await showMultiRepoSwitcherDialog(
      context,
      sourceManager: widget.sourceManager,
    );
    if (!mounted) return;
    if (msg != null && msg.isNotEmpty) {
      _toast(msg);
    }
  }

  Future<void> _refreshMultiRepoSubscription() async {
    if (_isRefreshingRepo || _isImporting) return;
    setState(() => _isRefreshingRepo = true);
    try {
      final res = await widget.sourceManager.refreshSubscription();
      if (!mounted) return;
      if (res == null) {
        _toast('当前未保存外层多仓地址，无法远程刷新');
      } else if (res.hasJarCompatibilityApplied) {
        _toast(SubscriptionLoader.kJarCompatAppliedMessage);
      } else if (res.isAndroidJarOnly) {
        _toast(SubscriptionLoader.kAndroidJarOnlyMessage);
      } else if (!res.usable) {
        _toast('刷新失败，保留原站源。${res.warnings.firstOrNull ?? ''}');
      } else {
        final label = res.multiRepo?.displayLabel ?? '';
        final prefix = label.isNotEmpty ? '多仓「$label」已刷新，' : '订阅已刷新，';
        _toast('$prefix${res.loadSummary}');
      }
    } catch (e) {
      if (mounted) {
        _toast('刷新多仓失败：${HttpClient.redactCredentialsInText('$e')}');
      }
    } finally {
      if (mounted) setState(() => _isRefreshingRepo = false);
    }
  }

  Future<void> _showPasteJsonImportDialog() async {
    final rawJson = await showDialog<String>(
      context: context,
      builder: (_) => const _PasteJsonImportDialog(),
    );
    if (!mounted || rawJson == null || rawJson.trim().isEmpty) return;

    setState(() => _isImporting = true);
    try {
      final res =
          await widget.sourceManager.importSubscriptionText(rawJson.trim());
      if (!mounted) return;
      _syncSubscriptionUrlField(widget.sourceManager.storage.subscriptionUrl);
      if (res.hasJarCompatibilityApplied) {
        _toast(SubscriptionLoader.kJarCompatAppliedMessage);
        return;
      }
      final multi = res.multiRepo;
      if (res.sites.isEmpty && res.lives.isEmpty) {
        if (multi != null && multi.isMultiRepo) {
          final hint = res.isAndroidJarOnly
              ? SubscriptionLoader.kAndroidJarOnlyMessage
              : '默认线路暂不可用，请点击「切换线路 / 仓库」选择其他线路';
          _toast('已保存多仓列表，未启用新站（共 ${multi.totalOptionCount} 条线路），$hint');
        } else if (res.isAndroidJarOnly) {
          _toast(SubscriptionLoader.kAndroidJarOnlyMessage);
        } else {
          _toast('导入失败：JSON 中未识别到有效站源或直播源');
        }
        return;
      }
      if (multi != null && multi.isMultiRepo) {
        _toast(
          '已导入多仓「${multi.displayLabel}」（共 ${multi.totalOptionCount} 条线路），${res.loadSummary}',
        );
      } else {
        _toast(res.loadSummary);
      }
    } catch (e) {
      if (mounted) _toast('JSON 导入失败：${HttpClient.redactCredentialsInText('$e')}');
    } finally {
      if (mounted) setState(() => _isImporting = false);
    }
  }

  Future<void> _showQuarkQrLoginDialog() {
    final engine = widget.sourceManager.panResolver.quark;
    return _showQrLogin(
      PanProvider.quark,
      _CloudQrLoginDialog<QuarkQrSession>(
        title: '夸克网盘官方扫码登录',
        loading: '正在生成夸克官方登录二维码...',
        pending: '请使用手机夸克 App 扫描下方二维码',
        scanned: '已扫码，请在手机上点击「确认登录」',
        createSession: engine.createQrLoginSession,
        poll: (session) async {
          final res = await engine.pollQrLogin(session.token);
          return _qrOutcome(res.status, res.cookie, res.message);
        },
        qrBuilder: (session) => _qrImage(session.qrUrl),
      ),
    );
  }

  Future<void> _showBaiduQrLoginDialog() {
    final engine = widget.sourceManager.panResolver.baidu;
    return _showQrLogin(
      PanProvider.baidu,
      _CloudQrLoginDialog<BaiduQrSession>(
        title: '百度网盘官方扫码登录（零 AppKey）',
        loading: '正在生成百度网盘官方登录二维码...',
        pending: '请使用手机百度 / 百度网盘 App 扫描下方二维码',
        scanned: '已扫码，请在手机端点击「确认登录」',
        createSession: engine.createQrLoginSession,
        poll: (session) async {
          final res = await engine.pollQrLogin(session);
          return _qrOutcome(res.status, res.cookie, res.message);
        },
        qrBuilder: (session) => Image.network(
          session.qrImageUrl,
          width: 200,
          height: 200,
          fit: BoxFit.contain,
          errorBuilder: (_, _, _) =>
              const Icon(Icons.qr_code_2_rounded, color: CupoColors.red, size: 64),
        ),
      ),
    );
  }

  Future<void> _showQrLogin(PanProvider provider, Widget dialog) async {
    final cookie = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (_) => dialog,
    );
    if (cookie == null || cookie.isEmpty) return;
    await _savePanCookie(provider, cookie, scan: true);
  }

  Future<void> _showPasteCookieDialog(PanProvider provider) async {
    final raw = await showDialog<String>(
      context: context,
      builder: (_) => _PasteCookieDialog(
        title: switch (provider) {
          PanProvider.quark => '手动绑定夸克 Cookie',
          PanProvider.uc => '手动绑定 UC 网盘 Cookie',
          _ => '手动绑定${provider.displayName} Cookie',
        },
        initialCookie: widget.sourceManager.storage.panCookie(provider),
      ),
    );
    if (!mounted || raw == null) return;
    await _savePanCookie(
      provider,
      provider == PanProvider.baidu ? BaiduDriveEngine.normalizeCookieInput(raw) : raw.trim(),
    );
  }

  Future<void> _savePanCookie(PanProvider provider, String cookie, {bool scan = false}) async {
    final manager = widget.sourceManager;
    await manager.storage.setPanCookie(provider, cookie);
    final info = cookie.isEmpty ? null : await manager.panResolver.verifyAccount(provider, cookie);
    if (!mounted || manager.storage.panCookie(provider) != cookie) return;
    setState(() => _accounts[provider] = info);
    final badge = provider.shortBadge;
    if (scan) {
      _toast(info != null ? '${provider.displayName}绑定成功：${info.nickname}' : '$badge Cookie 已保存');
    } else if (cookie.isEmpty) {
      _toast(provider == PanProvider.uc ? '已解绑 UC 网盘' : '已解绑${provider.displayName}');
    } else if (info != null) {
      _toast('$badge${provider == PanProvider.uc ? ' ' : ''}验证通过：${info.nickname}');
    } else {
      _toast(switch (provider) {
        PanProvider.quark => 'Cookie 已保存，但未能验证昵称，请确认是否完整有效',
        PanProvider.baidu => 'Cookie 已保存，但未能验证账号状态，请确认 BDUSS / STOKEN 完整',
        _ => 'Cookie 已保存，但未能验证账号状态，请确认是否完整有效',
      });
    }
  }

  Future<void> _clearPanTemp(PanProvider provider) async {
    final manager = widget.sourceManager;
    try {
      final count = await manager.panResolver.clearTempFolder(
        provider,
        manager.storage.panCookie(provider),
      );
      final baidu = provider == PanProvider.baidu;
      final path = baidu ? '/CupO_Temp' : '/CupO-X_Temp';
      if (provider == PanProvider.cloud115) {
        _toast('已清理 $path 内 $count 个文件');
      } else {
        _toast(count > 0 ? '已清理 $path 内 $count 个${baidu ? '临时目录' : '临时转存文件'}' : '$path 目录已为空');
      }
    } on Cloud115DriveException catch (e) {
      _toast(e.message);
    } catch (e) {
      if (provider == PanProvider.cloud115) rethrow;
      _toast('清理失败：$e');
    }
  }

  String _aliStatus(PanProvider provider, bool bound) {
    if (_checking.contains(provider)) return '正在校验账号状态...';
    final info = _accounts[provider];
    if (info != null) {
      final quota = info.totalBytes > 0
          ? ' · 已用 ${formatBytes(info.usedBytes)} / ${formatBytes(info.totalBytes)}'
          : '';
      return '已绑定：${info.nickname}$quota';
    }
    if (provider == PanProvider.quark) {
      return bound ? '已保存 Cookie（点击刷新或重新绑定）' : '未绑定 · 扫码即享 4K 原画秒播';
    }
    return bound ? '已保存 Cookie' : '未绑定 · 支持 UC 分享链接原画直链';
  }

  String _formatBaiduStatusText(bool initialized, String rawCookie) {
    if (_checking.contains(PanProvider.baidu)) return '正在校验账号与会员状态...';
    final acc = _accounts[PanProvider.baidu];
    if (acc != null) {
      final vipLabel = acc.vipType >= 2
          ? 'SVIP 超级会员 · 自动原画极速'
          : (acc.vipType == 1 ? 'VIP 会员 · 自动 1080P 免限速' : '普通免费用户 · 自动 1080P 免限速');
      final quota = acc.totalBytes > 0
          ? ' · 已用 ${formatBytes(acc.usedBytes)} / ${formatBytes(acc.totalBytes)}'
          : '';
      return '已绑定：${acc.nickname} · $vipLabel$quota';
    }
    if (initialized && rawCookie.trim().isNotEmpty) {
      return '已保存 Cookie（点击刷新或重新绑定）';
    }
    return '未绑定 · 零 AppKey 扫码 / 粘贴 Cookie（SVIP 原画 + 普通号免限速 1080P）';
  }

  Widget _cloud115QrDialog(Cloud115DriveEngine engine) {
    var channel = Cloud115QrApp.alipaymini;
    return _CloudQrLoginDialog<Cloud115QrSession>(
      title: '115 网盘官方扫码登录',
      loading: '正在生成二维码...',
      pending: '请用手机 115 App 扫码',
      scanned: '已扫码，请在手机上确认登录',
      stopOnError: true,
      createSession: () => engine.createQrLoginSession(app: channel),
      poll: (session) async {
        final res = await engine.pollQrLogin(session);
        return _qrOutcome(res.status, res.cookie, res.message);
      },
      qrBuilder: (session) => _qrImage(session.qrUrl),
      headerBuilder: (restart) => Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          DropdownButton<Cloud115QrApp>(
            value: channel,
            items: [
              for (final app in Cloud115QrApp.values)
                DropdownMenuItem(value: app, child: Text(app.label)),
            ],
            onChanged: (app) {
              if (app == null || app == channel) return;
              channel = app;
              restart();
            },
          ),
          Text(channel == Cloud115QrApp.alipaymini ? '默认通道不影响手机和网页端登录' : '同一通道已登录的设备可能会退出'),
          const SizedBox(height: 12),
        ],
      ),
    );
  }

  Future<void> _bindCloud115({required bool scan}) async {
    final manager = widget.sourceManager;
    final dialog = scan
        ? _cloud115QrDialog(manager.panResolver.cloud115)
        : const _PasteCookieDialog(title: '手动绑定 115 网盘 Cookie', initialCookie: '', obscure: true);
    final raw = await showDialog<String>(context: context, builder: (_) => dialog);
    if (!mounted || raw == null) return;
    final cookie = Cloud115DriveEngine.normalizeCookieInput(raw);
    if (!Cloud115DriveEngine.hasRequiredCookies(cookie)) {
      _toast('115 登录信息不完整，请重新粘贴');
      return;
    }
    await manager.storage.setCloud115Cookie(cookie);
    if (!mounted) return;
    await _checkPanAccount(PanProvider.cloud115);
    _toast(_accounts[PanProvider.cloud115] == null ? '已保存，暂未验证登录状态' : '115 网盘绑定成功');
  }

  String _cloud115Status(bool bound) {
    if (_checking.contains(PanProvider.cloud115)) return '正在校验 115 网盘账号...';
    if (!bound) return '未绑定 · 支持原画、云端转码和外挂字幕';
    final info = _accounts[PanProvider.cloud115];
    if (info == null) return '已保存登录信息，暂未验证账号状态';
    final tier = switch (info.vipType) {
      2 => '永久 VIP',
      1 => 'VIP 会员',
      _ => '普通用户',
    };
    final quota = info.totalBytes > 0
        ? ' · 已用 ${formatBytes(info.usedBytes)} / ${formatBytes(info.totalBytes)}'
        : '';
    return '已绑定 · $tier$quota';
  }

  void _toast(String text, {Duration? duration}) {
    if (!mounted) return;
    showCupoSnackBar(context, text, duration: duration);
  }

  // ---------------------------------------------------------------------------
  // Build
  // ---------------------------------------------------------------------------

  @override
  Widget build(BuildContext context) {
    final isWide = CupoBreakpoints.isWide(context);
    final storage = widget.sourceManager.storage;
    final initialized = storage.isInitialized;
    final isAndroid = !kIsWeb && Platform.isAndroid;
    final androidVo = isAndroid && initialized
        ? storage.androidVideoOutputMode
        : MpvNativeConfig.androidVoGpu;
    final sync = widget.sourceManager.lanHistorySync;
    final sites = widget.sourceManager.sites;
    final activeKey = widget.sourceManager.activeSite?.key ?? '';
    final lives = widget.sourceManager.liveSources;

    // Keep all four TV actions above the first site, even with wider fonts.
    final importActions = Wrap(
      spacing: 10,
      runSpacing: 8,
      children: [
        FilledButton.tonalIcon(
          onPressed: _showLanPushQrDialog,
          icon: const Icon(Icons.qr_code_2_rounded, size: 18),
          label: const Text('手机扫码推送（订阅 / 直播源）'),
        ),
        OutlinedButton.icon(
          onPressed: _showPasteJsonImportDialog,
          icon: const Icon(Icons.data_object_rounded, size: 18),
          label: const Text('粘贴 JSON 导入'),
        ),
        OutlinedButton.icon(
          onPressed: _showAddSiteDialog,
          icon: const Icon(Icons.add_rounded, size: 18),
          label: const Text('手动添加站源'),
        ),
        OutlinedButton.icon(
          onPressed: _showAddLiveDialog,
          icon: const Icon(Icons.live_tv_rounded, size: 18),
          label: const Text('添加直播 M3U / TXT'),
        ),
      ],
    );

    final quarkBound = initialized && storage.quarkCookie.trim().isNotEmpty;
    final viewPadding = MediaQuery.paddingOf(context);

    return FocusTraversalGroup(
      policy: CupoSmoothFocusTraversalPolicy(),
      child: SingleChildScrollView(
        padding: EdgeInsets.fromLTRB(
          isWide ? 36 : 16,
          22 + viewPadding.top,
          (isWide ? 36 : 16) + viewPadding.right,
          42 + viewPadding.bottom,
        ),
        child: Center(
          child: ConstrainedBox(
            constraints: const BoxConstraints(maxWidth: 920),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text(
                  '影院设置',
                  style: TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 24,
                    fontWeight: FontWeight.w800,
                  ),
                ),
                const SizedBox(height: 16),

                // Top update banner when a newer release is available so TV users
                // reach one-click update in 1 press instead of scrolling 25+ rows.
                if (widget.sourceManager.updateService.hasUpdate &&
                    widget.sourceManager.updateService.latestRelease != null) ...[
                  _buildTopUpdateBanner(),
                  const SizedBox(height: 16),
                ],

                // 0. Top TV / Quick Actions card (first D-Pad focus landing target!)
                _buildTvQuickActionsCard(
                  quarkBound: quarkBound,
                  quarkAccount: _accounts[PanProvider.quark],
                ),
                const SizedBox(height: 18),

                // 1. Subscription & Sites
                _SettingsSection(
                  title: '站源与订阅',
                  subtitle:
                      '支持 TVBox 单/多仓 JSON (urls / storeHouse)、CatVodOpen 猫源 (.js)、网盘目录站与苹果 CMS',
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          Expanded(
                            child: CupoTvTextField(
                              controller: _subUrlController,
                              decoration: const InputDecoration(
                                hintText: '输入订阅 URL（支持 index.js.md5 / .js / JSON / user:pass@）',
                                prefixIcon: Icon(
                                  Icons.link_rounded,
                                  color: CupoColors.textSecondary,
                                ),
                              ),
                              onSubmitted: (_) => _importSubscription(),
                            ),
                          ),
                        const SizedBox(width: 10),
                        FilledButton.icon(
                          onPressed: _isImporting ? null : _importSubscription,
                          icon: _isImporting
                              ? const SizedBox(
                                  width: 16,
                                  height: 16,
                                  child: CircularProgressIndicator(
                                    strokeWidth: 2,
                                    color: Colors.white,
                                  ),
                                )
                              : const Icon(Icons.download_rounded, size: 18),
                          label: const Text('一键导入'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    if (isWide && sites.isNotEmpty)
                      Padding(
                        // Keep Down clear of the delete column.
                        padding: const EdgeInsets.only(
                          right: _deleteSize + _deleteGap,
                        ),
                        child: FittedBox(
                          fit: BoxFit.scaleDown,
                          child: importActions,
                        ),
                      )
                    else
                      importActions,
                    if (widget.sourceManager.isMultiRepo &&
                        widget.sourceManager.multiRepoConfig != null) ...[
                      const SizedBox(height: 14),
                      _buildMultiRepoBanner(
                        widget.sourceManager.multiRepoConfig!,
                      ),
                    ],
                    if (sites.isNotEmpty) ...[
                      const SizedBox(height: 16),
                      Text(
                        '已导入站源 (${sites.length})',
                        style: const TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
                      for (final site in sites)
                        _ImportedSiteTile(
                          site: site,
                          isCurrent: site.key == activeKey,
                          onSelect: () {
                            if (site.key == activeKey) {
                              _toast('当前片源已是「${site.name}」');
                              return;
                            }
                            unawaited(widget.sourceManager.setActiveSite(site.key));
                            _toast('已切换当前片源：${site.name}');
                          },
                          onDelete: () {
                            unawaited(widget.sourceManager.removeSite(site.key));
                            _toast('已删除站源：${site.name}');
                          },
                        ),
                    ],
                    if (lives.isNotEmpty) ...[
                      const SizedBox(height: 12),
                      Text(
                        '直播订阅源 (${lives.length})',
                        style: const TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 12.5,
                          fontWeight: FontWeight.w600,
                        ),
                      ),
                      const SizedBox(height: 8),
                      for (final live in lives)
                        ListTile(
                          dense: true,
                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 12,
                          ),
                          shape: RoundedRectangleBorder(
                            borderRadius: BorderRadius.circular(10),
                          ),
                          tileColor: CupoColors.surfaceElevated,
                          title: Text(
                            live.name,
                            style: const TextStyle(
                              color: CupoColors.textPrimary,
                              fontSize: 13.5,
                            ),
                          ),
                          subtitle: Text(
                            StorageService.isLocalLiveSourceUrl(live.url)
                                ? '本地导入直播源 (M3U / TXT)'
                                : HttpClient.formatUrlForDisplay(live.url),
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: CupoColors.textMuted,
                              fontSize: 11.5,
                            ),
                          ),
                          trailing: _deleteSourceButton(
                            tooltip: '删除直播源',
                            onTap: () =>
                                widget.sourceManager.removeLiveSource(live.url),
                          ),
                        ),
                    ],
                  ],
                ),
              ),

              const SizedBox(height: 18),

              // 2. Quark, UC & Baidu Cloud Binding
              _SettingsSection(
                title: '网盘绑定 (夸克 / UC / 百度 / 115)',
                subtitle: '夸克、UC 和 115 使用 /CupO-X_Temp 自动转存。百度和 115 支持原画与云端转码。',
                child: Column(
                  children: [
                    _CloudBindCard(
                      title: '夸克网盘 (Quark)',
                      statusText: _aliStatus(PanProvider.quark, initialized && storage.quarkCookie.isNotEmpty),
                      bound: initialized && storage.quarkCookie.isNotEmpty,
                      actions: [
                        FilledButton.icon(
                          key: const ValueKey('settings_quark_qr_btn'),
                          onPressed: _showQuarkQrLoginDialog,
                          icon: const Icon(Icons.qr_code_rounded, size: 18),
                          label: const Text('扫码登录'),
                        ),
                        OutlinedButton(
                          onPressed: () =>
                              _showPasteCookieDialog(PanProvider.quark),
                          child: const Text('手动粘贴 Cookie'),
                        ),
                        if (initialized && storage.quarkCookie.isNotEmpty)
                          OutlinedButton(
                            onPressed: () => _clearPanTemp(PanProvider.quark),
                            child: const Text('清理 /CupO-X_Temp'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    _CloudBindCard(
                      title: 'UC 网盘 (drive.uc.cn)',
                      statusText: _aliStatus(PanProvider.uc, initialized && storage.ucCookie.isNotEmpty),
                      bound: initialized && storage.ucCookie.isNotEmpty,
                      actions: [
                        OutlinedButton.icon(
                          onPressed: () =>
                              _showPasteCookieDialog(PanProvider.uc),
                          icon: const Icon(Icons.key_rounded, size: 17),
                          label: const Text('手动粘贴 Cookie'),
                        ),
                        if (initialized && storage.ucCookie.isNotEmpty)
                          OutlinedButton(
                            onPressed: () => _clearPanTemp(PanProvider.uc),
                            child: const Text('清理 /CupO-X_Temp'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    _CloudBindCard(
                      key: const ValueKey('settings_baidu_card'),
                      title: '百度网盘 (pan.baidu.com)',
                      statusText: _formatBaiduStatusText(
                        initialized,
                        initialized ? storage.baiduCookie : '',
                      ),
                      bound:
                          initialized && storage.baiduCookie.trim().isNotEmpty,
                      actions: [
                        FilledButton.icon(
                          key: const ValueKey('settings_baidu_qr_btn'),
                          onPressed: _showBaiduQrLoginDialog,
                          icon: const Icon(Icons.qr_code_rounded, size: 18),
                          label: const Text('百度官方扫码'),
                        ),
                        OutlinedButton(
                          key: const ValueKey('settings_baidu_paste_btn'),
                          onPressed: () => _showPasteCookieDialog(PanProvider.baidu),
                          child: const Text('粘贴 Cookie'),
                        ),
                        if (initialized && storage.baiduCookie.trim().isNotEmpty)
                          OutlinedButton(
                            key: const ValueKey('settings_baidu_clear_temp_btn'),
                            onPressed: () => _clearPanTemp(PanProvider.baidu),
                            child: const Text('清理 /CupO_Temp'),
                          ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    _CloudBindCard(
                      key: const ValueKey('settings_cloud115_card'),
                      title: '115 网盘 (115.com)',
                      statusText: _cloud115Status(
                        initialized && storage.cloud115Cookie.isNotEmpty,
                      ),
                      bound:
                          initialized && storage.cloud115Cookie.trim().isNotEmpty,
                      actions: [
                        FilledButton.icon(
                          key: const ValueKey('settings_cloud115_qr_btn'),
                          onPressed: () => _bindCloud115(scan: true),
                          icon: const Icon(Icons.qr_code_rounded, size: 18),
                          label: const Text('115 官方扫码'),
                        ),
                        OutlinedButton(
                          key: const ValueKey('settings_cloud115_paste_btn'),
                          onPressed: () => _bindCloud115(scan: false),
                          child: const Text('粘贴 Cookie'),
                        ),
                        if (initialized && storage.cloud115Cookie.trim().isNotEmpty)
                          OutlinedButton(
                            key: const ValueKey('settings_cloud115_clear_temp_btn'),
                            onPressed: () => _clearPanTemp(PanProvider.cloud115),
                            child: const Text('清理 /CupO-X_Temp'),
                          ),
                        if (initialized && storage.cloud115Cookie.isNotEmpty)
                          TextButton(
                            onPressed: () async {
                              await storage.setCloud115Cookie('');
                              if (mounted) setState(() => _accounts[PanProvider.cloud115] = null);
                            },
                            child: const Text('解绑'),
                          ),
                      ],
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 18),

              // 3. Metadata Scraper
              _SettingsSection(
                title: '剧照刮削与缓存',
                subtitle: '免 Key 豆瓣高清 16:9 横版剧照 + 可选 TMDB ClearLogo 增强',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _TvSwitchTile(
                      title: '启用豆瓣免 Key 高清剧照刮削',
                      subtitle: '自动拉取 16:9 横版剧照、评分与简介，本地磁盘缓存 30 天',
                      value: initialized ? storage.doubanScrapeEnabled : true,
                      onChanged: (v) async {
                        await storage.setDoubanScrapeEnabled(v);
                        if (mounted) setState(() {});
                      },
                    ),
                    const SizedBox(height: 10),
                    Row(
                      children: [
                        Expanded(
                          child: CupoTvTextField(
                            controller: _tmdbController,
                            decoration: const InputDecoration(
                              labelText: '可选 TMDB API Key / Bearer Token',
                              hintText: '留空则纯免 Key 走豆瓣高清剧照（按确定编辑）',
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        OutlinedButton(
                          onPressed: () async {
                            await storage
                                .setTmdbToken(_tmdbController.text.trim());
                            _toast('TMDB 配置已保存');
                          },
                          child: const Text('保存'),
                        ),
                      ],
                    ),
                    const SizedBox(height: 14),
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            '本地剧照缓存：$_metaCacheCount 条',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: CupoColors.textSecondary,
                              fontSize: 13,
                            ),
                          ),
                        ),
                        const SizedBox(width: 10),
                        OutlinedButton.icon(
                          onPressed: () async {
                            await widget.sourceManager.mediaMetaService
                                .clearAllCache();
                            if (mounted) {
                              setState(() => _metaCacheCount = 0);
                              _toast('已清空全部本地剧照缓存');
                            }
                          },
                          icon: const Icon(
                            Icons.cleaning_services_outlined,
                            size: 16,
                          ),
                          label: const Text('一键清缓存'),
                        ),
                      ],
                    ),
                  ],
                ),
              ),

              const SizedBox(height: 18),

              // 4. Playback & About
              _SettingsSection(
                title: '播放器与关于',
                subtitle: '原生 libmpv 硬件解码引擎',
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    _TvSwitchTile(
                      title:
                          '启用 GPU 硬件解码 (VideoToolbox / D3D11 / MediaCodec)',
                      value: initialized ? storage.hardwareDecode : true,
                      onChanged: (v) async {
                        await storage.setHardwareDecode(v);
                        if (mounted) setState(() {});
                      },
                    ),
                    if (isAndroid) ...[
                      const SizedBox(height: 8),
                      Wrap(
                        spacing: 12,
                        runSpacing: 8,
                        crossAxisAlignment: WrapCrossAlignment.center,
                        children: [
                          const Column(
                            crossAxisAlignment: CrossAxisAlignment.start,
                            children: [
                              Text('Android 视频渲染模式',
                                  style: TextStyle(color: CupoColors.textPrimary, fontSize: 14)),
                              Text('投影/电视有声音但黑屏时切至硬件直出',
                                  style: TextStyle(color: CupoColors.textSecondary, fontSize: 12)),
                            ],
                          ),
                          for (final (mode, label) in const [
                            (MpvNativeConfig.androidVoGpu, 'GPU 渲染'),
                            (MpvNativeConfig.androidVoMediacodecEmbed, '硬件直出（黑屏兼容）'),
                          ])
                            CupoFocusPill(
                              label: label,
                              selected: androidVo == mode,
                              onSelect: () async {
                                await storage.setAndroidVideoOutputMode(mode);
                                if (mounted) setState(() {});
                              },
                            ),
                        ],
                      ),
                    ],
                    const SizedBox(height: 8),
                    _TvSwitchTile(
                      key: const ValueKey('settings_live_autoplay_switch'),
                      title: '进入直播页自动开播（续播上次频道，返回后留在列表）',
                      value: initialized ? storage.liveAutoPlayOnEnter : true,
                      onChanged: (v) async {
                        await storage.setLiveAutoPlayOnEnter(v);
                        if (mounted) setState(() {});
                      },
                    ),
                    const SizedBox(height: 8),
                    ListenableBuilder(
                      listenable: sync,
                      builder: (context, _) {
                        final enabled = initialized && storage.lanHistorySyncEnabled;
                        final count = sync.onlinePeerCount;
                        return Row(children: [
                          Expanded(
                            child: _TvSwitchTile(
                              title: '局域网自动同步观看进度',
                              subtitle: !enabled
                                  ? '同 Wi-Fi 下自动双向同步观影历史与续播进度'
                                  : count == 0
                                      ? '等待发现同 Wi-Fi 设备'
                                      : '已发现 $count 台局域网设备',
                              value: enabled,
                              onChanged: sync.setEnabled,
                            ),
                          ),
                          TextButton(
                            onPressed: !enabled || sync.isSyncing
                                ? null
                                : () async {
                                    await sync.start();
                                    final synced = await sync.syncNow();
                                    if (!mounted) return;
                                    _toast(synced > 0
                                        ? '已同步 $synced 台设备'
                                        : sync.onlinePeerCount == 0
                                            ? '等待发现同 Wi-Fi 设备'
                                            : '同步未成功，请检查网络');
                                  },
                            child: Text(sync.isSyncing ? '同步中' : '立即同步'),
                          ),
                        ]);
                      },
                    ),
                    const SizedBox(height: 10),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        const Text(
                          '默认倍速',
                          style: TextStyle(
                            color: CupoColors.textPrimary,
                            fontSize: 14,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              alignment: WrapAlignment.end,
                              children: [
                                for (final rate in const [1.0, 1.25, 1.5, 2.0])
                                  CupoFocusPill(
                                    label: '${rate}x',
                                    selected: initialized &&
                                        (storage.defaultSpeed - rate).abs() <
                                            0.01,
                                    fontSize: 12,
                                    borderRadius: 10,
                                    backgroundColor: CupoColors.surfaceElevated,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 6,
                                    ),
                                    onSelect: () async {
                                      await storage.setDefaultSpeed(rate);
                                      if (mounted) setState(() {});
                                    },
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 12),
                    Row(
                      crossAxisAlignment: CrossAxisAlignment.center,
                      children: [
                        const Text(
                          '默认画面比例',
                          style: TextStyle(
                            color: CupoColors.textPrimary,
                            fontSize: 14,
                          ),
                        ),
                        const SizedBox(width: 12),
                        Expanded(
                          child: Align(
                            alignment: Alignment.centerRight,
                            child: Wrap(
                              spacing: 8,
                              runSpacing: 8,
                              alignment: WrapAlignment.end,
                              children: [
                                for (final spec in PlayerAspectSpec.cycleOrder)
                                  CupoFocusPill(
                                    label: spec.shortLabel,
                                    selected: initialized &&
                                        storage.aspectRatioMode == spec.id,
                                    fontSize: 12,
                                    borderRadius: 10,
                                    backgroundColor: CupoColors.surfaceElevated,
                                    padding: const EdgeInsets.symmetric(
                                      horizontal: 12,
                                      vertical: 6,
                                    ),
                                    onSelect: () async {
                                      await storage.setAspectRatioMode(spec.id);
                                      if (mounted) setState(() {});
                                    },
                                  ),
                              ],
                            ),
                          ),
                        ),
                      ],
                    ),
                    const Divider(height: 28, color: CupoColors.hairline),
                    _buildAboutAndUpdateCard(),
                    const SizedBox(height: 14),
                    CupoFocusPill(label: '崩溃诊断日志', selected: false, onSelect: () async {
                      await showDialog<void>(context: context, builder: (_) => const _CrashDiagnosticsDialog());
                      if (mounted) setState(() {});
                    }),
                    if (CrashBlackBox.instance.hadAbnormalPreviousExit)
                      const Text('检测到上次异常退出，可查看或扫码导出',
                          style: TextStyle(fontSize: 13, color: CupoColors.textSecondary)),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
    ),
    );
  }

  Future<void> _handleCheckUpdate() async {
    final updateService = widget.sourceManager.updateService;
    if (updateService.isBusy) return;
    await updateService.checkForUpdate(silent: false);
    if (!mounted) return;
    if (updateService.statusMessage.isNotEmpty) {
      _toast(updateService.statusMessage);
    }
  }

  Future<void> _handleInstallOrOpenUpdate() async {
    final updateService = widget.sourceManager.updateService;
    if (updateService.isBusy) return;
    if (!kIsWeb && Platform.isAndroid) {
      final outcome = await updateService.downloadAndInstallAndroidUpdate();
      if (!mounted) return;
      _toast(outcome.message);
      return;
    }

    final url = updateService.latestRelease?.releaseUrl ??
        UpdateService.releasesPageUrl;
    final opened = await updateService.openReleasePage(url);
    if (!mounted) return;
    if (opened) {
      _toast('已在浏览器打开最新版下载页');
    } else {
      await Clipboard.setData(ClipboardData(text: url));
      _toast('已复制更新链接：$url');
    }
  }

  Widget _downloadLabel(UpdateService updater, bool isAndroid) =>
      ValueListenableBuilder<double>(
        valueListenable: updater.progress,
        builder: (_, _, _) =>
            Text(_installUpdateButtonLabel(updater, isAndroid)),
      );

  Widget _downloadStatus(UpdateService updater, {required bool banner}) =>
      ValueListenableBuilder<double>(
        valueListenable: updater.progress,
        builder: (_, progress, _) => Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            LinearProgressIndicator(
              value: updater.status == UpdateActionStatus.verifying
                  ? null
                  : progress.clamp(0.0, 1.0),
              color: CupoColors.red,
              backgroundColor:
                  Colors.white.withValues(alpha: banner ? 0.14 : 0.12),
            ),
            SizedBox(height: banner ? 5 : 6),
            Text(
              updater.status == UpdateActionStatus.verifying
                  ? '正在校验安装包 SHA-256 完整性...'
                  : '下载进度 ${(progress * 100).round()}%'
                      '${updater.totalBytes > 0 ? ' (${(updater.downloadedBytes / (1024 * 1024)).toStringAsFixed(1)} / ${(updater.totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB)' : ''}',
              style: TextStyle(
                color: banner ? CupoColors.textPrimary : CupoColors.textMuted,
                fontSize: 11.5,
                fontFeatures: const [FontFeature.tabularFigures()],
              ),
            ),
          ],
        ),
      );

  String _installUpdateButtonLabel(UpdateService updater, bool isAndroid) {
    if (updater.status == UpdateActionStatus.downloading) {
      return '下载中 ${(updater.downloadProgress * 100).round()}%';
    }
    if (updater.status == UpdateActionStatus.verifying) {
      return '正在校验...';
    }
    if (updater.status == UpdateActionStatus.permissionRequired) {
      return '已授权，立即安装';
    }
    return isAndroid ? '立即更新' : '前往下载新版';
  }

  Widget _buildMultiRepoBanner(MultiRepoConfig multiRepo) {
    final countSummary = multiRepo.hasStoreHouses
        ? (multiRepo.routes.isNotEmpty
            ? '${multiRepo.storeHouses.length} 个仓库 · ${multiRepo.routes.length} 条线路'
            : '共 ${multiRepo.storeHouses.length} 个仓库')
        : '共 ${multiRepo.routes.length} 条线路';
    final maskedRoot = multiRepo.rootUrl.trim().isNotEmpty
        ? HttpClient.maskUserInfoForDisplay(multiRepo.rootUrl)
        : '';

    return Container(
      key: const ValueKey('settings_multi_repo_card'),
      width: double.infinity,
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            CupoColors.gold.withValues(alpha: 0.14),
            CupoColors.surfaceElevated,
          ],
        ),
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: CupoColors.gold.withValues(alpha: 0.45),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.layers_rounded,
                size: 19,
                color: CupoColors.gold,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '当前多仓线路：${multiRepo.displayLabel}',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 14,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
              const SizedBox(width: 8),
              Container(
                padding: const EdgeInsets.symmetric(
                  horizontal: 8,
                  vertical: 2.5,
                ),
                decoration: BoxDecoration(
                  color: CupoColors.gold.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(7),
                ),
                child: Text(
                  countSummary,
                  style: const TextStyle(
                    color: CupoColors.gold,
                    fontSize: 11,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          if (maskedRoot.isNotEmpty) ...[
            const SizedBox(height: 5),
            Text(
              '多仓主地址：$maskedRoot',
              maxLines: 1,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: CupoColors.textMuted,
                fontSize: 11.5,
              ),
            ),
          ],
          const SizedBox(height: 11),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              CupoTvActionButton(
                key: const ValueKey('settings_switch_repo_btn'),
                variant: CupoTvActionButtonVariant.primary,
                icon: Icons.swap_horiz_rounded,
                label: '切换线路 / 仓库',
                ensureVisibleOnFocus: true,
                padding: const EdgeInsets.symmetric(
                  horizontal: 14,
                  vertical: 9,
                ),
                onPressed: _openMultiRepoSwitcher,
              ),
              if (multiRepo.rootUrl.trim().isNotEmpty)
                CupoTvActionButton(
                  key: const ValueKey('settings_refresh_repo_btn'),
                  variant: CupoTvActionButtonVariant.secondary,
                  icon: Icons.refresh_rounded,
                  label: _isRefreshingRepo ? '正在刷新...' : '刷新订阅',
                  ensureVisibleOnFocus: true,
                  padding: const EdgeInsets.symmetric(
                    horizontal: 14,
                    vertical: 9,
                  ),
                  onPressed:
                      _isRefreshingRepo ? null : _refreshMultiRepoSubscription,
                ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildTopUpdateBanner() {
    final updater = widget.sourceManager.updateService;
    final latest = updater.latestRelease!;
    final isAndroid = !kIsWeb && Platform.isAndroid;
    final showProgress = updater.status == UpdateActionStatus.downloading ||
        updater.status == UpdateActionStatus.verifying;

    return Container(
      key: const ValueKey('settings_top_update_banner'),
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        gradient: LinearGradient(
          begin: Alignment.topLeft,
          end: Alignment.bottomRight,
          colors: [
            CupoColors.red.withValues(alpha: 0.24),
            CupoColors.surface,
          ],
        ),
        borderRadius: BorderRadius.circular(16),
        border: Border.all(
          color: CupoColors.red.withValues(alpha: 0.65),
          width: 1.4,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              const Icon(
                Icons.system_update_rounded,
                color: CupoColors.red,
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  '发现新版本 v${latest.version}（当前 v${updater.currentVersion}）',
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: Colors.white,
                    fontSize: 15,
                    fontWeight: FontWeight.w800,
                  ),
                ),
              ),
              if (updater.activeChannelLabel.isNotEmpty) ...[
                const SizedBox(width: 8),
                Container(
                  padding: const EdgeInsets.symmetric(
                    horizontal: 8,
                    vertical: 2,
                  ),
                  decoration: BoxDecoration(
                    color: Colors.white.withValues(alpha: 0.1),
                    borderRadius: BorderRadius.circular(6),
                  ),
                  child: Text(
                    updater.activeChannelLabel,
                    style: const TextStyle(
                      color: CupoColors.textSecondary,
                      fontSize: 11,
                    ),
                  ),
                ),
              ],
            ],
          ),
          if (latest.notes.isNotEmpty) ...[
            const SizedBox(height: 6),
            Text(
              latest.notes,
              maxLines: 2,
              overflow: TextOverflow.ellipsis,
              style: const TextStyle(
                color: CupoColors.textSecondary,
                fontSize: 12.5,
                height: 1.4,
              ),
            ),
          ],
          if (showProgress) ...[
            const SizedBox(height: 10),
            _downloadStatus(updater, banner: true),
          ],
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              // Keep onPressed non-null while busy so TV D-Pad focus never
              // drops and jumps away from the download progress bar!
              FilledButton.icon(
                key: const ValueKey('settings_top_install_update_btn'),
                onPressed: _handleInstallOrOpenUpdate,
                icon: showProgress
                    ? const SizedBox(
                        width: 14,
                        height: 14,
                        child: CircularProgressIndicator(
                          strokeWidth: 2,
                          color: Colors.white,
                        ),
                      )
                    : Icon(
                        isAndroid
                            ? Icons.download_for_offline_rounded
                            : Icons.open_in_new_rounded,
                        size: 17,
                      ),
                label: _downloadLabel(updater, isAndroid),
              ),
            ],
          ),
        ],
      ),
    );
  }

  Widget _buildAboutAndUpdateCard() {
    final updater = widget.sourceManager.updateService;
    final latest = updater.latestRelease;
    final isAndroid = !kIsWeb && Platform.isAndroid;
    final showProgress = updater.status == UpdateActionStatus.downloading ||
        updater.status == UpdateActionStatus.verifying;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Row(
          children: [
            const CupoBrandMark(logoSize: 28, fontSize: 16),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                'CupO-X v${updater.currentVersion} · 跨平台原生 4K 影院',
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                textAlign: TextAlign.end,
                style: const TextStyle(
                  color: CupoColors.textSecondary,
                  fontSize: 12.5,
                ),
              ),
            ),
          ],
        ),
        const SizedBox(height: 14),
        Container(
          key: const ValueKey('settings_about_update_card'),
          width: double.infinity,
          padding: const EdgeInsets.all(14),
          decoration: BoxDecoration(
            color: CupoColors.surfaceElevated,
            borderRadius: BorderRadius.circular(12),
            border: Border.all(
              color: updater.hasUpdate
                  ? CupoColors.red.withValues(alpha: 0.55)
                  : CupoColors.hairline,
            ),
          ),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Row(
                children: [
                  Icon(
                    updater.hasUpdate
                        ? Icons.system_update_rounded
                        : Icons.verified_outlined,
                    size: 18,
                    color: updater.hasUpdate
                        ? CupoColors.red
                        : CupoColors.textSecondary,
                  ),
                  const SizedBox(width: 8),
                  const Text(
                    '关于与更新',
                    style: TextStyle(
                      color: CupoColors.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w700,
                    ),
                  ),
                  const SizedBox(width: 8),
                  if (updater.hasUpdate && latest != null)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 7,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: CupoColors.red,
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        '新版 v${latest.version}',
                        style: const TextStyle(
                          color: Colors.white,
                          fontSize: 11,
                          fontWeight: FontWeight.w700,
                        ),
                      ),
                    ),
                  const Spacer(),
                  if (updater.activeChannelLabel.isNotEmpty)
                    Container(
                      padding: const EdgeInsets.symmetric(
                        horizontal: 8,
                        vertical: 2,
                      ),
                      decoration: BoxDecoration(
                        color: Colors.white.withValues(alpha: 0.08),
                        borderRadius: BorderRadius.circular(6),
                      ),
                      child: Text(
                        updater.activeChannelLabel,
                        style: const TextStyle(
                          color: CupoColors.textSecondary,
                          fontSize: 11,
                        ),
                      ),
                    ),
                ],
              ),
              const SizedBox(height: 8),
              Text(
                updater.statusMessage.isNotEmpty
                    ? updater.statusMessage
                    : '当前版本 v${updater.currentVersion} · 支持国内多镜像加速检测与 SHA-256 校验更新',
                style: const TextStyle(
                  color: CupoColors.textSecondary,
                  fontSize: 12.5,
                  height: 1.45,
                ),
              ),
              if (updater.hasUpdate &&
                  latest != null &&
                  latest.notes.isNotEmpty) ...[
                const SizedBox(height: 8),
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(10),
                  decoration: BoxDecoration(
                    color: CupoColors.surface,
                    borderRadius: BorderRadius.circular(8),
                    border: Border.all(color: CupoColors.hairline),
                  ),
                  child: Text(
                    latest.notes,
                    maxLines: 5,
                    overflow: TextOverflow.ellipsis,
                    style: const TextStyle(
                      color: CupoColors.textMuted,
                      fontSize: 12,
                      height: 1.45,
                    ),
                  ),
                ),
              ],
              if (showProgress) ...[
                const SizedBox(height: 10),
                _downloadStatus(updater, banner: false),
              ],
              const SizedBox(height: 12),
              Wrap(
                spacing: 10,
                runSpacing: 8,
                children: [
                  // Keep onPressed non-null while busy (guarded inside handler)
                  // so TV D-Pad focus stays locked on the button and never jumps
                  // back to the top of SettingsPage while checking/downloading.
                  OutlinedButton.icon(
                    key: const ValueKey('settings_check_update_btn'),
                    onPressed: _handleCheckUpdate,
                    icon: updater.status == UpdateActionStatus.checking
                        ? const SizedBox(
                            width: 14,
                            height: 14,
                            child: CircularProgressIndicator(
                              strokeWidth: 2,
                              color: CupoColors.red,
                            ),
                          )
                        : const Icon(Icons.refresh_rounded, size: 17),
                    label: Text(
                      updater.status == UpdateActionStatus.checking
                          ? '正在检查...'
                          : '检查更新',
                    ),
                  ),
                  if (updater.hasUpdate)
                    FilledButton.icon(
                      key: const ValueKey('settings_install_update_btn'),
                      onPressed: _handleInstallOrOpenUpdate,
                      icon: showProgress
                          ? const SizedBox(
                              width: 14,
                              height: 14,
                              child: CircularProgressIndicator(
                                strokeWidth: 2,
                                color: Colors.white,
                              ),
                            )
                          : Icon(
                              isAndroid
                                  ? Icons.download_for_offline_rounded
                                  : Icons.open_in_new_rounded,
                              size: 17,
                            ),
                      label: _downloadLabel(updater, isAndroid),
                    ),
                ],
              ),
            ],
          ),
        ),
      ],
    );
  }

  Widget _buildTvQuickActionsCard({
    required bool quarkBound,
    required CloudAccountInfo? quarkAccount,
  }) {
    final quarkSubtitle = quarkBound
        ? (quarkAccount != null
            ? '已绑定：${quarkAccount.nickname} · 按确定重新扫码'
            : '已绑定夸克网盘 · 按确定刷新或重新扫码')
        : '手机夸克扫码 · 免填 Cookie 秒开 4K 无损原画';

    return _SettingsSection(
      title: 'TV / 快捷操作',
      subtitle: '遥控器进设置首屏直达，按确定即可呼出大屏二维码',
      child: LayoutBuilder(
        builder: (_, constraints) {
          final sideBySide = constraints.maxWidth >= 520;
          final leftCard = _TvQuickActionTile(
            key: const ValueKey('settings_quick_quark_qr'),
            icon: quarkBound
                ? Icons.verified_rounded
                : Icons.qr_code_scanner_rounded,
            accentColor: quarkBound ? CupoColors.success : CupoColors.red,
            badgeText: quarkBound ? '已绑定' : '4K 推荐',
            title: '夸克扫码登录（4K 原盘）',
            subtitle: quarkSubtitle,
            onTap: _showQuarkQrLoginDialog,
          );
          final rightCard = _TvQuickActionTile(
            key: const ValueKey('settings_quick_lan_push'),
            icon: Icons.qr_code_2_rounded,
            accentColor: CupoColors.gold,
            badgeText: 'TV 导源',
            title: '手机扫码推送（订阅 / 直播源）',
            subtitle: '手机浏览器扫码 · 推送订阅、直播源 (M3U/TXT)、Cookie 或 TMDB',
            onTap: _showLanPushQrDialog,
          );

          if (sideBySide) {
            return Row(
              children: [
                Expanded(child: leftCard),
                const SizedBox(width: 14),
                Expanded(child: rightCard),
              ],
            );
          }
          return Column(
            children: [
              leftCard,
              const SizedBox(height: 12),
              rightCard,
            ],
          );
        },
      ),
    );
  }
}

const _deleteSize = 40.0;
const _deleteGap = 8.0;

Widget _deleteSourceButton({
  Key? key,
  required String tooltip,
  required VoidCallback onTap,
}) {
  return CupoFocusableBox(
    key: key,
    onTap: onTap,
    ensureVisibleOnFocus: true,
    builder: (_, focused, hovered) => Tooltip(
      message: tooltip,
      child: Container(
        width: _deleteSize,
        height: _deleteSize,
        decoration: BoxDecoration(
          color: focused || hovered
              ? CupoColors.red.withValues(alpha: 0.24)
              : Colors.transparent,
          borderRadius: BorderRadius.circular(10),
          border: focused ? Border.all(color: Colors.white, width: 2.2) : null,
        ),
        child: Icon(
          Icons.delete_outline_rounded,
          size: 18,
          color: focused || hovered ? Colors.white : CupoColors.textMuted,
        ),
      ),
    ),
  );
}

class _ImportedSiteTile extends StatelessWidget {
  const _ImportedSiteTile({
    required this.site,
    required this.isCurrent,
    required this.onSelect,
    required this.onDelete,
  });

  final SiteConfig site;
  final bool isCurrent;
  final VoidCallback onSelect;
  final VoidCallback onDelete;

  @override
  Widget build(BuildContext context) {
    final accent = isCurrent ? CupoColors.red : CupoColors.hairline;
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          Expanded(
            child: CupoFocusableBox(
              key: ValueKey('settings_site_tile_${site.key}'),
              ensureVisibleOnFocus: true,
              onTap: onSelect,
              builder: (_, focused, hovered) => Container(
                padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 10),
                decoration: BoxDecoration(
                  color: focused || hovered
                      ? Colors.white.withValues(alpha: 0.16)
                      : isCurrent
                          ? CupoColors.red.withValues(alpha: 0.14)
                          : CupoColors.surfaceElevated,
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: focused ? Colors.white : accent,
                    width: focused ? 2.2 : 1.2,
                  ),
                  boxShadow: focused
                      ? const [BoxShadow(color: Colors.white24, blurRadius: 10)]
                      : null,
                ),
                child: Row(
                  children: [
                    Icon(
                      site.isPanSite
                          ? Icons.cloud_done_rounded
                          : (site.isCatvodJs
                              ? Icons.code_rounded
                              : site.isAppYsV2 || site.isXbpq
                                  ? Icons.auto_fix_high_rounded
                                  : Icons.dns_outlined),
                      size: 18,
                      color: site.isPanSite
                          ? CupoColors.gold
                          : (site.isCatvodJs
                              ? const Color(0xFF38BDF8)
                              : CupoColors.textSecondary),
                    ),
                    const SizedBox(width: 10),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          Text(
                            site.name,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: CupoColors.textPrimary,
                              fontSize: 13.5,
                              fontWeight: FontWeight.w600,
                            ),
                          ),
                          Text(
                            '${site.type.name} · ${HttpClient.formatUrlForDisplay(site.apiUrl)}',
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: CupoColors.textMuted,
                              fontSize: 11.5,
                            ),
                          ),
                        ],
                      ),
                    ),
                    const SizedBox(width: 8),
                    if (isCurrent)
                      Container(
                        padding: const EdgeInsets.symmetric(horizontal: 8, vertical: 3),
                        decoration: BoxDecoration(
                          color: CupoColors.red,
                          borderRadius: BorderRadius.circular(6),
                        ),
                        child: const Row(
                          children: [
                            Icon(Icons.check_rounded, size: 14, color: Colors.white),
                            SizedBox(width: 3),
                            Text(
                              '当前',
                              style: TextStyle(
                                color: Colors.white,
                                fontSize: 11,
                                fontWeight: FontWeight.w700,
                              ),
                            ),
                          ],
                        ),
                      )
                    else
                      const Text(
                        '设为当前',
                        style: TextStyle(color: CupoColors.textSecondary, fontSize: 12),
                      ),
                  ],
                ),
              ),
            ),
          ),
          const SizedBox(width: _deleteGap),
          _deleteSourceButton(
            key: ValueKey('settings_site_delete_${site.key}'),
            tooltip: '删除站源',
            onTap: onDelete,
          ),
        ],
      ),
    );
  }
}

class _TvQuickActionTile extends StatelessWidget {
  const _TvQuickActionTile({
    super.key,
    required this.icon,
    required this.accentColor,
    required this.badgeText,
    required this.title,
    required this.subtitle,
    required this.onTap,
  });

  final IconData icon;
  final Color accentColor;
  final String badgeText;
  final String title;
  final String subtitle;
  final VoidCallback onTap;

  @override
  Widget build(BuildContext context) {
    return CupoFocusableBox(
      onTap: onTap,
      builder: (_, focused, hovered) => AnimatedScale(
        scale: focused ? 1.02 : 1.0,
        duration: const Duration(milliseconds: 140),
        curve: Curves.easeOutCubic,
        child: AnimatedContainer(
          duration: const Duration(milliseconds: 150),
          padding: const EdgeInsets.all(16),
          decoration: BoxDecoration(
            gradient: LinearGradient(
              begin: Alignment.topLeft,
              end: Alignment.bottomRight,
              colors: [
                accentColor.withValues(alpha: focused ? 0.26 : 0.14),
                CupoColors.surfaceElevated,
              ],
            ),
            borderRadius: BorderRadius.circular(15),
            border: Border.all(
              color: focused
                  ? Colors.white
                  : accentColor.withValues(alpha: hovered ? 0.72 : 0.45),
              width: focused ? 2.2 : 1.2,
            ),
            boxShadow: focused
                ? [
                    BoxShadow(
                      color: Colors.white.withValues(alpha: 0.2),
                      blurRadius: 14,
                    ),
                  ]
                : const [],
          ),
          child: Row(
            children: [
              Container(
                width: 46,
                height: 46,
                decoration: BoxDecoration(
                  color: accentColor.withValues(alpha: 0.2),
                  borderRadius: BorderRadius.circular(12),
                  border: Border.all(
                    color: accentColor.withValues(alpha: 0.45),
                  ),
                ),
                child: Icon(icon, color: accentColor, size: 24),
              ),
              const SizedBox(width: 14),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    Row(
                      children: [
                        Expanded(
                          child: Text(
                            title,
                            maxLines: 1,
                            overflow: TextOverflow.ellipsis,
                            style: const TextStyle(
                              color: Colors.white,
                              fontSize: 14.5,
                              fontWeight: FontWeight.w800,
                            ),
                          ),
                        ),
                        const SizedBox(width: 6),
                        Container(
                          padding: const EdgeInsets.symmetric(
                            horizontal: 7,
                            vertical: 2,
                          ),
                          decoration: BoxDecoration(
                            color: accentColor.withValues(alpha: 0.22),
                            borderRadius: BorderRadius.circular(6),
                            border: Border.all(
                              color: accentColor.withValues(alpha: 0.55),
                            ),
                          ),
                          child: Text(
                            badgeText,
                            style: TextStyle(
                              color: accentColor,
                              fontSize: 10.5,
                              fontWeight: FontWeight.w700,
                            ),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 5),
                    Text(
                      subtitle,
                      maxLines: 2,
                      overflow: TextOverflow.ellipsis,
                      style: const TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 12,
                        height: 1.35,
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
  }
}

class _TvSwitchTile extends StatelessWidget {
  const _TvSwitchTile({
    super.key,
    required this.title,
    this.subtitle,
    required this.value,
    required this.onChanged,
  });

  final String title;
  final String? subtitle;
  final bool value;
  final ValueChanged<bool> onChanged;

  @override
  Widget build(BuildContext context) {
    return CupoFocusableBox(
      onTap: () => onChanged(!value),
      builder: (_, focused, hovered) => AnimatedContainer(
        duration: const Duration(milliseconds: 140),
        padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 10),
        decoration: BoxDecoration(
          color: focused || hovered
              ? CupoColors.surfaceElevated
              : Colors.transparent,
          borderRadius: BorderRadius.circular(12),
          border: Border.all(
            color: focused
                ? Colors.white
                : (hovered ? CupoColors.hairlineStrong : CupoColors.hairline),
            width: focused ? 2.0 : 1.0,
          ),
        ),
        child: Row(
          children: [
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                mainAxisSize: MainAxisSize.min,
                children: [
                  Text(
                    title,
                    style: TextStyle(
                      color: focused ? Colors.white : CupoColors.textPrimary,
                      fontSize: 14,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                  if (subtitle != null && subtitle!.isNotEmpty) ...[
                    const SizedBox(height: 3),
                    Text(
                      subtitle!,
                      style: const TextStyle(
                        color: CupoColors.textSecondary,
                        fontSize: 12,
                      ),
                    ),
                  ],
                ],
              ),
            ),
            const SizedBox(width: 12),
            ExcludeFocus(
              child: IgnorePointer(
                child: Switch(
                  value: value,
                  onChanged: (_) {},
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}

class _SettingsSection extends StatelessWidget {
  const _SettingsSection({
    required this.title,
    required this.subtitle,
    required this.child,
  });

  final String title;
  final String subtitle;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    return Material(
      color: CupoColors.surface,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(18),
        side: const BorderSide(color: CupoColors.hairline),
      ),
      clipBehavior: Clip.antiAlias,
      child: SizedBox(
        width: double.infinity,
        child: Padding(
          padding: const EdgeInsets.all(20),
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(
                title,
                style: const TextStyle(
                  color: CupoColors.textPrimary,
                  fontSize: 16.5,
                  fontWeight: FontWeight.w700,
                ),
              ),
              const SizedBox(height: 4),
              Text(
                subtitle,
                style: const TextStyle(
                  color: CupoColors.textSecondary,
                  fontSize: 12.5,
                ),
              ),
              const SizedBox(height: 16),
              child,
            ],
          ),
        ),
      ),
    );
  }
}

class _CloudBindCard extends StatelessWidget {
  const _CloudBindCard({
    super.key,
    required this.title,
    required this.statusText,
    required this.bound,
    required this.actions,
  });

  final String title;
  final String statusText;
  final bool bound;
  final List<Widget> actions;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.all(16),
      decoration: BoxDecoration(
        color: CupoColors.surfaceElevated,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(
          color: bound
              ? CupoColors.success.withValues(alpha: 0.4)
              : CupoColors.hairline,
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Icon(
                bound ? Icons.check_circle_rounded : Icons.cloud_outlined,
                color: bound ? CupoColors.success : CupoColors.textSecondary,
                size: 20,
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Text(
                  title,
                  maxLines: 1,
                  overflow: TextOverflow.ellipsis,
                  style: const TextStyle(
                    color: CupoColors.textPrimary,
                    fontSize: 14.5,
                    fontWeight: FontWeight.w700,
                  ),
                ),
              ),
            ],
          ),
          const SizedBox(height: 6),
          Text(
            statusText,
            style: const TextStyle(
              color: CupoColors.textSecondary,
              fontSize: 12.5,
            ),
          ),
          const SizedBox(height: 12),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: actions,
          ),
        ],
      ),
    );
  }
}

class _CrashDiagnosticsDialog extends StatefulWidget {
  const _CrashDiagnosticsDialog();

  @override
  State<_CrashDiagnosticsDialog> createState() => _CrashDiagnosticsDialogState();
}

class _CrashDiagnosticsDialogState extends State<_CrashDiagnosticsDialog> {
  final box = CrashBlackBox.instance;
  CrashDiagnosticsSnapshot? snapshot;
  String status = '正在读取本机日志…';
  late final server = LanPushServer(
    onPush: (_) async => const LanPushResult(ok: false, message: '只读'),
    crashReportProvider: () async => snapshot?.formatMarkdownReport() ?? '',
  );

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load({bool clear = false}) async {
    var message = clear ? '已清空应用日志，系统退出记录由 Android 管理' : '同一局域网扫码导出 · 关闭后链接失效';
    try {
      if (clear) {
        setState(() { snapshot = null; status = '正在清空…'; });
        await box.clearAllLogs();
      } else {
        final data = await box.collectDiagnostics();
        if (!mounted) return;
        setState(() { snapshot = data; status = '正在启动局域网导出…'; });
        await server.start();
        if (!mounted) { await server.stop(); return; }
      }
    } on IOException catch (e) {
      debugPrint('[Crash] diagnostics: ${e.runtimeType}');
      message = clear ? '部分日志未能清空' : '局域网不可用，可复制摘要';
    }
    final data = clear ? await box.collectDiagnostics() : snapshot;
    if (mounted) setState(() { snapshot = data; status = message; });
  }

  @override
  void dispose() {
    unawaited(server.stop());
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final url = server.crashUrl;
    final summary = snapshot?.summary;
    return AlertDialog(
      backgroundColor: CupoColors.canvas,
      title: const Text('崩溃诊断日志'),
      scrollable: true,
      content: SizedBox(width: 620, child: Wrap(spacing: 16, runSpacing: 10, children: [
        if (url != null) QrImageView(data: url, size: 174, backgroundColor: Colors.white),
        if (summary != null) SizedBox(width: 380, child: Text(summary, style: const TextStyle(fontSize: 13))),
        Text(status, style: const TextStyle(fontSize: 14)),
        if (url != null) Text(url, style: const TextStyle(fontSize: 12, color: CupoColors.textSecondary)),
      ])),
      actions: [
        if (summary != null) CupoFocusPill(label: '复制摘要', selected: false, onSelect: () async {
          await Clipboard.setData(ClipboardData(text: summary));
          if (mounted) setState(() => status = '摘要已复制');
        }),
        if (summary != null) CupoFocusPill(label: '清空日志', selected: false, onSelect: () => _load(clear: true)),
        CupoFocusPill(label: '关闭', selected: false, autofocus: true, onSelect: () => Navigator.pop(context)),
      ],
    );
  }
}

enum _CloudQrState { pending, scanned, confirmed, expired, error }

typedef _CloudQrPollOutcome = ({_CloudQrState state, String cookie, String message});

_CloudQrPollOutcome _qrOutcome(Enum status, String cookie, String message) =>
    (state: _CloudQrState.values.byName(status.name), cookie: cookie, message: message);

Widget _qrImage(String url) =>
    QrImageView(data: url, version: QrVersions.auto, size: 200, backgroundColor: Colors.white);

class _CloudQrLoginDialog<TSession extends Object> extends StatefulWidget {
  const _CloudQrLoginDialog({
    required this.title,
    required this.loading,
    required this.pending,
    required this.scanned,
    required this.createSession,
    required this.poll,
    required this.qrBuilder,
    this.headerBuilder,
    this.stopOnError = false,
  });

  final String title, loading, pending, scanned;
  final Future<TSession> Function() createSession;
  final Future<_CloudQrPollOutcome> Function(TSession session) poll;
  final Widget Function(TSession session) qrBuilder;
  final Widget Function(VoidCallback restart)? headerBuilder;
  final bool stopOnError;

  @override
  State<_CloudQrLoginDialog<TSession>> createState() => _CloudQrLoginDialogState<TSession>();
}

class _CloudQrLoginDialogState<TSession extends Object>
    extends State<_CloudQrLoginDialog<TSession>> {
  TSession? _session;
  Timer? _pollTimer;
  int _sessionSeq = 0;
  bool _completed = false;
  bool _retry = false;
  late String _status;

  @override
  void initState() {
    super.initState();
    _start();
  }

  @override
  void dispose() {
    _pollTimer?.cancel();
    super.dispose();
  }

  void _close([String? cookie]) {
    if (_completed) return;
    _completed = true;
    _pollTimer?.cancel();
    _sessionSeq++;
    Navigator.of(context).pop(cookie);
  }

  Future<void> _start() async {
    final seq = ++_sessionSeq;
    _pollTimer?.cancel();
    setState(() {
      _session = null;
      _retry = false;
      _status = widget.loading;
    });
    try {
      final session = await widget.createSession();
      if (!mounted || seq != _sessionSeq) return;
      setState(() {
        _session = session;
        _status = widget.pending;
      });
      _schedulePoll(session, seq);
    } on Exception catch (e) {
      if (!mounted || seq != _sessionSeq) return;
      setState(() {
        _retry = true;
        _status = e is Cloud115DriveException ? e.message : '生成二维码失败：$e';
      });
    }
  }

  void _schedulePoll(TSession session, int seq) {
    _pollTimer = Timer(const Duration(seconds: 2), () async {
      final res = await widget.poll(session);
      if (!mounted || seq != _sessionSeq) return;
      switch (res.state) {
        case _CloudQrState.confirmed:
          _close(res.cookie);
          return;
        case _CloudQrState.pending:
          _status = widget.pending;
        case _CloudQrState.scanned:
          _status = widget.scanned;
        case _CloudQrState.error when !widget.stopOnError:
          _status = res.message;
        case _CloudQrState.expired || _CloudQrState.error:
          _retry = true;
          if (widget.stopOnError) {
            _session = null;
            _status = res.message.isEmpty ? '二维码已过期或取消' : res.message;
          } else {
            _status = '二维码已过期，请点击刷新重新生成';
          }
      }
      setState(() {});
      if (!_retry) _schedulePoll(session, seq);
    });
  }

  @override
  Widget build(BuildContext context) {
    final session = _session;
    return CallbackShortcuts(
      bindings: {
        for (final key in [
          LogicalKeyboardKey.escape,
          LogicalKeyboardKey.browserBack,
          LogicalKeyboardKey.goBack,
        ])
          SingleActivator(key): () => _close(),
      },
      child: AlertDialog(
        scrollable: true,
        title: Text(widget.title),
        content: SizedBox(
          width: 300,
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (widget.headerBuilder != null) widget.headerBuilder!(_start),
              Container(
                width: 224,
                height: 224,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.white,
                  borderRadius: BorderRadius.circular(16),
                ),
                alignment: Alignment.center,
                child: session != null
                    ? widget.qrBuilder(session)
                    : _retry
                    ? const Icon(Icons.error_outline_rounded, color: CupoColors.red, size: 48)
                    : const CircularProgressIndicator(color: CupoColors.red),
              ),
              const SizedBox(height: 14),
              Text(
                _status,
                textAlign: TextAlign.center,
                style: const TextStyle(color: CupoColors.textPrimary, fontSize: 13.5),
              ),
              if (_retry) ...[
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  onPressed: _start,
                  icon: const Icon(Icons.refresh_rounded, size: 17),
                  label: const Text('刷新二维码'),
                ),
              ],
            ],
          ),
        ),
        actions: [TextButton(autofocus: true, onPressed: () => _close(), child: const Text('关闭'))],
      ),
    );
  }
}

bool _isValidHttpUrl(String raw) {
  final uri = Uri.tryParse(raw.trim());
  return uri != null &&
      (uri.scheme == 'http' || uri.scheme == 'https') &&
      uri.host.isNotEmpty;
}

class _AddSiteDialog extends StatefulWidget {
  const _AddSiteDialog();

  @override
  State<_AddSiteDialog> createState() => _AddSiteDialogState();
}

class _AddSiteDialogState extends State<_AddSiteDialog> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _urlCtrl = TextEditingController();
  SiteType _selectedType = SiteType.panHtml;
  String _errorText = '';

  @override
  void dispose() {
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final url = _urlCtrl.text.trim();
    if (!_isValidHttpUrl(url)) {
      setState(() => _errorText = '请输入有效的 http:// 或 https:// 地址');
      return;
    }
    Navigator.of(context).pop((
      name: _nameCtrl.text.trim(),
      url: url,
      type: _selectedType,
    ));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('手动添加站源'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(
                labelText: '站源名称',
                hintText: '例如：我的 4K 网盘站',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _urlCtrl,
              decoration: InputDecoration(
                labelText: '站源地址 / API URL',
                hintText: 'https://...（支持 .js / index.js.md5 / CMS / 网盘站）',
                errorText: _errorText.isNotEmpty ? _errorText : null,
              ),
              onChanged: (value) {
                final trimmed = value.trim();
                final looksJs = CatPawBundleHost.isJsMd5Url(trimmed) ||
                    SubscriptionLoader.isJsPath(trimmed);
                if (_errorText.isNotEmpty ||
                    (looksJs && _selectedType != SiteType.catvodJs)) {
                  setState(() {
                    _errorText = '';
                    if (looksJs) _selectedType = SiteType.catvodJs;
                  });
                }
              },
            ),
            const SizedBox(height: 14),
            const Text(
              '解析类型',
              style: TextStyle(
                color: CupoColors.textSecondary,
                fontSize: 12.5,
              ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 6,
              children: [
                for (final entry in const [
                  (SiteType.panHtml, '网盘目录站 (panHtml)'),
                  (SiteType.catvodJs, '猫源 JS (CatVodOpen)'),
                  (SiteType.cmsJson, '苹果 CMS JSON'),
                  (SiteType.cmsXml, '苹果 CMS XML'),
                ])
                  ChoiceChip(
                    label: Text(entry.$2),
                    selected: _selectedType == entry.$1,
                    selectedColor: CupoColors.red,
                    backgroundColor: CupoColors.surfaceElevated,
                    labelStyle: TextStyle(
                      color: _selectedType == entry.$1
                          ? Colors.white
                          : CupoColors.textPrimary,
                      fontSize: 12,
                    ),
                    onSelected: (_) => setState(() => _selectedType = entry.$1),
                  ),
              ],
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('添加'),
        ),
      ],
    );
  }
}

class _AddLiveDialog extends StatefulWidget {
  const _AddLiveDialog();

  @override
  State<_AddLiveDialog> createState() => _AddLiveDialogState();
}

class _AddLiveDialogState extends State<_AddLiveDialog> {
  final TextEditingController _nameCtrl = TextEditingController();
  final TextEditingController _urlCtrl = TextEditingController();
  String _errorText = '';

  @override
  void dispose() {
    _nameCtrl.dispose();
    _urlCtrl.dispose();
    super.dispose();
  }

  void _submit() {
    final url = _urlCtrl.text.trim();
    if (!_isValidHttpUrl(url)) {
      setState(() => _errorText = '请输入有效的 http:// 或 https:// 直播地址');
      return;
    }
    Navigator.of(context).pop((name: _nameCtrl.text.trim(), url: url));
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: const Text('添加直播源 (M3U / TXT)'),
      content: SizedBox(
        width: 420,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            TextField(
              controller: _nameCtrl,
              decoration: const InputDecoration(
                labelText: '名称',
                hintText: '例如：高清直播源',
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _urlCtrl,
              decoration: InputDecoration(
                labelText: 'M3U 或 #genre# TXT 地址',
                hintText: 'https://...',
                errorText: _errorText.isNotEmpty ? _errorText : null,
              ),
              onChanged: (_) {
                if (_errorText.isNotEmpty) setState(() => _errorText = '');
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: _submit,
          child: const Text('保存'),
        ),
      ],
    );
  }
}

class _PasteCookieDialog extends StatefulWidget {
  const _PasteCookieDialog({
    required this.title,
    required this.initialCookie,
    this.obscure = false,
  });

  final String title;
  final String initialCookie;
  final bool obscure;

  @override
  State<_PasteCookieDialog> createState() => _PasteCookieDialogState();
}

class _PasteCookieDialogState extends State<_PasteCookieDialog> {
  late final TextEditingController _ctrl;

  @override
  void initState() {
    super.initState();
    _ctrl = TextEditingController(text: widget.initialCookie);
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(widget.title),
      content: SizedBox(
        width: 460,
        child: TextField(
          controller: _ctrl,
          obscureText: widget.obscure,
          enableSuggestions: false,
          autocorrect: false,
          maxLines: widget.obscure ? 1 : 5,
          decoration: const InputDecoration(
            hintText: '粘贴完整的网页端 Cookie 字符串...',
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton(
          onPressed: () => Navigator.of(context).pop(_ctrl.text),
          child: const Text('校验并保存'),
        ),
      ],
    );
  }
}

/// Standalone StatefulWidget modal for pasting full subscription JSON text
/// (e.g. `cupo_x_sources.json` or Base64 TVBox config) with self-managed controller.
class _PasteJsonImportDialog extends StatefulWidget {
  const _PasteJsonImportDialog();

  @override
  State<_PasteJsonImportDialog> createState() => _PasteJsonImportDialogState();
}

class _PasteJsonImportDialogState extends State<_PasteJsonImportDialog> {
  final TextEditingController _ctrl = TextEditingController();
  String _errorText = '';

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  void _submit() {
    final text = _ctrl.text.trim();
    if (text.isEmpty) {
      setState(() => _errorText = '请先粘贴 JSON 配置内容');
      return;
    }
    Navigator.of(context).pop(text);
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      backgroundColor: CupoColors.surface,
      title: const Text('粘贴 JSON 导入配置'),
      content: SizedBox(
        width: 520,
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Text(
              '支持直接粘贴整份 cupo_x_sources.json、带注释的 TVBox JSON 或 Base64 文本。',
              style: TextStyle(
                color: CupoColors.textSecondary,
                fontSize: 12.5,
                height: 1.45,
              ),
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _ctrl,
              maxLines: 10,
              style: const TextStyle(fontSize: 12.5, height: 1.4),
              decoration: InputDecoration(
                hintText: '{\n  "sites": [ ... ],\n  "lives": [ ... ]\n}',
                errorText: _errorText.isNotEmpty ? _errorText : null,
              ),
              onChanged: (_) {
                if (_errorText.isNotEmpty) setState(() => _errorText = '');
              },
            ),
          ],
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('取消'),
        ),
        FilledButton.icon(
          onPressed: _submit,
          icon: const Icon(Icons.file_download_done_rounded, size: 18),
          label: const Text('一键解析导入'),
        ),
      ],
    );
  }
}
