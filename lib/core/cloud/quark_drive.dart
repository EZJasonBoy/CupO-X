import 'dart:math';

import '../models/playback_models.dart';
import '../utils/http_client.dart';
import 'ali_cloud_drive_base.dart';

export 'ali_cloud_drive_base.dart' show CloudShareFile, CloudAccountInfo;

class QuarkQrSession {
  const QuarkQrSession({required this.token, required this.qrUrl});

  final String token;
  final String qrUrl;
}

enum QuarkQrStatus { pending, scanned, confirmed, expired, error }

class QuarkQrPollResult {
  const QuarkQrPollResult({required this.status, this.cookie = '', this.message = ''});

  final QuarkQrStatus status;
  final String cookie;
  final String message;
}

class QuarkDriveException implements Exception {
  const QuarkDriveException(this.message);
  final String message;

  @override
  String toString() => 'QuarkDriveException: $message';
}

/// Official Quark Cloud Drive QR login, Cookie verification, recursive share
/// video enumeration, `/CupO-X_Temp` auto-managed save, and 4K lossless direct
/// stream engine.
class QuarkDriveEngine extends AliCloudDriveBase {
  QuarkDriveEngine({super.httpClient, super.transcodeRetryDelay}) : super(_profile);
  static const tempFolderName = AliCloudDriveBase.tempFolderName;
  static const _profile = AliCloudDriveProfile(
    apiBaseHost: 'drive-pc.quark.cn',
    prParam: 'ucpro',
    referer: 'https://pan.quark.cn/',
    pcUserAgent:
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) quark-cloud-drive/2.5.20 Chrome/100.0.4896.160 '
        'Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch',
    shareUrlRegex: r'https?://pan\.quark\.cn/s/([A-Za-z0-9]+)',
    logTag: 'QuarkDrive',
    buildException: QuarkDriveException.new,
    downloadEndpoints: [
      'https://drive-pc.quark.cn/1/clouddrive/file/download?pr=ucpro&fr=pc&uc_param_str=',
    ],
    badTokenResponse: '获取夸克分享 stoken 响应格式异常',
    invalidShare: '分享链接已失效或提取码错误',
    notBound: '未绑定夸克网盘 Cookie',
    noStream: '夸克网盘未能获取有效直链，请检查登录状态或文件权限',
    createFailed: '创建夸克临时转存目录 /CupO-X_Temp 失败',
    badSaveResponse: '夸克转存响应格式异常',
    saveFailed: '夸克转存失败，请检查网盘容量或重新登录',
    taskFailed: '夸克转存任务失败',
    taskTimeout: '等待夸克转存任务超时',
  );

  static final _shareUrlRegex = RegExp(_profile.shareUrlRegex, caseSensitive: false);
  static ({String pwdId, String passcode})? parseShareUrl(String url) =>
      AliCloudDriveBase.parseShareUrlWithRegex(url, _shareUrlRegex);

  static Map<String, String> playbackHeadersFor(String cookie) =>
      _profile.playbackHeadersFor(cookie);

  final Random _random = Random();

  static String vipCacheKeyFor(String cookie) => AliCloudDriveBase.vipCacheKeyFor(cookie);
  static bool? resolveVipMemberStatus(Map<dynamic, dynamic> data, {DateTime? now}) =>
      AliCloudDriveBase.resolveVipMemberStatus(data, now: now);
  static bool isVipMemberData(Map<dynamic, dynamic> data, {DateTime? now}) =>
      AliCloudDriveBase.isVipMemberData(data, now: now);
  static bool isVideoFileName(String fileName) => AliCloudDriveBase.isVideoFileName(fileName);
  static bool matchesFileName(String candidate, String target) =>
      AliCloudDriveBase.matchesFileName(candidate, target);

  static PlayableStream buildDualChannelStream({
    required String title,
    required bool? isVip,
    required PlayableStream? direct,
    required List<StreamVariant> transcodedVariants,
    required String emptyErrorMessage,
    List<SubtitleTrack> subtitles = const [],
  }) => AliCloudDriveBase.buildDualChannelStream(
    title: title,
    isVip: isVip,
    direct: direct,
    transcodedVariants: transcodedVariants,
    emptyErrorMessage: emptyErrorMessage,
    subtitles: subtitles,
    exceptionFactory: QuarkDriveException.new,
  );

  Future<QuarkQrSession> createQrLoginSession() async {
    final requestId = _genRequestId();
    final url =
        'https://uop.quark.cn/cas/ajax/getTokenForQrcodeLogin'
        '?client_id=532&v=1.2&request_id=$requestId';
    final json = await http.getJson(url, headers: const {'Referer': 'https://pan.quark.cn/'});
    if (json is! Map) {
      throw const QuarkDriveException('夸克登录二维码接口返回格式异常');
    }
    final status = AliCloudDriveBase.toInt(json['status']);
    final token = AliCloudDriveBase.readNestedString(json, ['data', 'members', 'token']);
    if (status != 2000000 || token.isEmpty) {
      final msg = (json['message'] ?? '获取夸克登录二维码失败').toString();
      throw QuarkDriveException(msg);
    }

    final qrUrl =
        'https://su.quark.cn/4_eMHBJ?token=${Uri.encodeQueryComponent(token)}'
        '&client_id=532&ssb=weblogin&uc_param_str='
        '&uc_biz_str=S%3Acustom%7COPT%3ASAREA%400%7COPT%3AIMMERSIVE%401'
        '%7COPT%3ABACK_BTN_STYLE%400';
    return QuarkQrSession(token: token, qrUrl: qrUrl);
  }

  Future<QuarkQrPollResult> pollQrLogin(String token) async {
    final requestId = _genRequestId();
    final url =
        'https://uop.quark.cn/cas/ajax/getServiceTicketByQrcodeToken'
        '?client_id=532&v=1.2&token=${Uri.encodeQueryComponent(token)}'
        '&request_id=$requestId';
    try {
      final json = await http.getJson(url, headers: const {'Referer': 'https://pan.quark.cn/'});
      if (json is! Map) {
        return const QuarkQrPollResult(status: QuarkQrStatus.error, message: '二维码状态响应格式异常');
      }

      final status = AliCloudDriveBase.toInt(json['status']);
      if (status == 50004001) {
        return const QuarkQrPollResult(status: QuarkQrStatus.pending, message: '请使用夸克 App 扫描二维码');
      }
      if (status == 50004003) {
        return const QuarkQrPollResult(status: QuarkQrStatus.scanned, message: '已扫码，请在手机端确认登录');
      }
      if (status == 50004002) {
        return const QuarkQrPollResult(status: QuarkQrStatus.expired, message: '二维码已过期，请刷新重试');
      }
      if (status == 2000000) {
        final st = AliCloudDriveBase.readNestedString(json, ['data', 'members', 'service_ticket']);
        if (st.isEmpty) {
          return const QuarkQrPollResult(
            status: QuarkQrStatus.error,
            message: '登录成功但未返回 service_ticket',
          );
        }
        final cookie = await _exchangeServiceTicketForCookie(st);
        if (cookie.isEmpty) {
          return const QuarkQrPollResult(status: QuarkQrStatus.error, message: '换取夸克登录 Cookie 失败');
        }
        return QuarkQrPollResult(
          status: QuarkQrStatus.confirmed,
          cookie: cookie,
          message: '夸克网盘扫码登录成功',
        );
      }

      return QuarkQrPollResult(
        status: QuarkQrStatus.error,
        message: (json['message'] ?? '扫码状态未知 ($status)').toString(),
      );
    } catch (e) {
      return QuarkQrPollResult(status: QuarkQrStatus.error, message: '轮询夸克登录状态失败: $e');
    }
  }

  Future<String> _exchangeServiceTicketForCookie(String serviceTicket) async {
    final accountRes = await http.getResponse(
      'https://pan.quark.cn/account/info'
      '?st=${Uri.encodeQueryComponent(serviceTicket)}&lw=scan',
      headers: {'Referer': profile.referer, 'User-Agent': profile.pcUserAgent},
    );
    var cookie = HttpClient.mergeSetCookieHeaders(accountRes.headers['set-cookie']);

    // Fetch drive-pc config once to capture `__puus` session cookie if issued.
    if (cookie.isNotEmpty) {
      try {
        final configRes = await http.getResponse(
          'https://drive-pc.quark.cn/1/clouddrive/config?pr=ucpro&fr=pc&uc_param_str=',
          headers: playbackHeadersFor(cookie),
        );
        cookie = HttpClient.mergeSetCookieHeaders(
          configRes.headers['set-cookie'],
          existingCookie: cookie,
        );
      } catch (_) {
        // Keep cookies gathered from pan.quark.cn/account/info.
      }
    }
    return cookie;
  }

  @override
  Future<CloudAccountInfo?> verifyCookie(String cookie) async {
    final trimmed = cookie.trim();
    if (trimmed.isEmpty) return null;
    try {
      final infoJson = await http.getJson(
        'https://pan.quark.cn/account/info?fr=pc&platform=pc',
        headers: playbackHeadersFor(trimmed),
      );
      if (infoJson is! Map) return null;
      final success =
          infoJson['success'] == true ||
          AliCloudDriveBase.toInt(infoJson['status']) == 200 ||
          infoJson['data'] is Map;
      if (!success) return null;
      final nickname = AliCloudDriveBase.readNestedString(infoJson, ['data', 'nickname']);
      if (nickname.isEmpty) return null;

      var totalBytes = 0;
      var usedBytes = 0;
      var isVip = false;
      var vipResolved = false;
      try {
        final memberJson = await http.getJson(
          '${profile.api('member')}&fetch_subscribe=true&__ch=0&fetch_identity=true',
          headers: playbackHeadersFor(trimmed),
        );
        if (memberJson is Map &&
            AliCloudDriveBase.isApiOk(memberJson) &&
            memberJson['data'] is Map) {
          final data = memberJson['data'] as Map;
          totalBytes = AliCloudDriveBase.toInt(data['total_capacity']);
          usedBytes = AliCloudDriveBase.toInt(data['use_capacity']);
          final resolvedVip = resolveVipMemberStatus(data);
          if (resolvedVip != null) {
            isVip = resolvedVip;
            vipResolved = true;
          }
        }
      } catch (_) {
        // Quota fetch is best-effort.
      }

      if (vipResolved) cacheVipStatus(trimmed, isVip);

      return CloudAccountInfo(
        nickname: nickname,
        totalBytes: totalBytes,
        usedBytes: usedBytes,
        isVip: isVip,
        vipResolved: vipResolved,
      );
    } catch (_) {
      return null;
    }
  }

  Future<PlayableStream> resolveDirectStream({
    required String pwdId,
    required String passcode,
    required String fid,
    required String shareFidToken,
    required String fileName,
    required String cookie,
    String stoken = '',
    Future<void> Function(String updatedCookie)? onCookieUpdated,
  }) => resolveDirectStreamCore(
    pwdId: pwdId,
    passcode: passcode,
    fid: fid,
    shareFidToken: shareFidToken,
    fileName: fileName,
    cookie: cookie,
    stoken: stoken,
    siblingSubtitles: const [],
    onCookieUpdated: onCookieUpdated,
  );

  Future<PlayableStream> resolveDirectStreamWithSubtitles({
    required String pwdId,
    required String passcode,
    required String fid,
    required String shareFidToken,
    required String fileName,
    required String cookie,
    String stoken = '',
    List<CloudShareFile> siblingSubtitles = const [],
    Future<void> Function(String updatedCookie)? onCookieUpdated,
  }) {
    if (siblingSubtitles.isEmpty) {
      return resolveDirectStream(
        pwdId: pwdId,
        passcode: passcode,
        fid: fid,
        shareFidToken: shareFidToken,
        fileName: fileName,
        cookie: cookie,
        stoken: stoken,
        onCookieUpdated: onCookieUpdated,
      );
    }
    return resolveDirectStreamCore(
      pwdId: pwdId,
      passcode: passcode,
      fid: fid,
      shareFidToken: shareFidToken,
      fileName: fileName,
      cookie: cookie,
      stoken: stoken,
      siblingSubtitles: siblingSubtitles,
      onCookieUpdated: onCookieUpdated,
    );
  }

  String _genRequestId() {
    String hex(int len) => List.generate(len, (_) => _random.nextInt(16).toRadixString(16)).join();
    return '${hex(8)}-${hex(4)}-${hex(4)}-${hex(4)}-${hex(12)}';
  }
}
