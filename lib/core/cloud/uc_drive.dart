import '../models/playback_models.dart';
import 'ali_cloud_drive_base.dart';

class UcDriveException implements Exception {
  const UcDriveException(this.message);
  final String message;

  @override
  String toString() => 'UcDriveException: $message';
}

/// UC Cloud Drive (`drive.uc.cn` / `pc-api.uc.cn`) Cookie verification,
/// recursive share video enumeration, `/CupO-X_Temp` auto-cleanup & save,
/// and 4K lossless direct stream engine.
class UcDriveEngine extends AliCloudDriveBase {
  UcDriveEngine({super.httpClient, super.transcodeRetryDelay}) : super(_profile);
  static const tempFolderName = AliCloudDriveBase.tempFolderName;
  static const _profile = AliCloudDriveProfile(
    apiBaseHost: 'pc-api.uc.cn',
    prParam: 'UCBrowser',
    referer: 'https://drive.uc.cn/',
    pcUserAgent:
        'Mozilla/5.0 (Windows NT 10.0; Win64; x64) AppleWebKit/537.36 '
        '(KHTML, like Gecko) uc-cloud-drive/2.5.20 Chrome/100.0.4896.160 '
        'Electron/18.3.5.4-b478491100 Safari/537.36 Channel/pckk_other_ch',
    shareUrlRegex: r'https?://drive\.uc\.cn/s/([A-Za-z0-9]+)',
    logTag: 'UcDrive',
    buildException: UcDriveException.new,
    downloadEndpoints: [
      'https://pc-api.uc.cn/1/clouddrive/file/download?pr=UCBrowser&fr=pc&uc_param_str=&entry=ft',
      'https://pc-api.uc.cn/1/clouddrive/file/download?pr=UCBrowser&fr=pc&uc_param_str=',
      'https://pc-api.uc.cn/1/clouddrive/file/v2/download?pr=UCBrowser&fr=pc&uc_param_str=',
    ],
    badTokenResponse: '获取 UC 分享 stoken 响应格式异常',
    invalidShare: 'UC 分享链接已失效或提取码错误',
    notBound: '未绑定 UC 网盘 Cookie',
    noStream: 'UC 网盘未能获取有效直链，请检查 Cookie 是否过期',
    createFailed: '创建 UC 临时转存目录 /CupO-X_Temp 失败',
    badSaveResponse: 'UC 网盘转存响应格式异常',
    saveFailed: 'UC 网盘转存失败，请检查容量或重新绑定',
    taskFailed: 'UC 网盘转存任务失败',
    taskTimeout: '等待 UC 网盘转存任务超时',
  );

  static final _shareUrlRegex = RegExp(_profile.shareUrlRegex, caseSensitive: false);
  static ({String pwdId, String passcode})? parseShareUrl(String url) =>
      AliCloudDriveBase.parseShareUrlWithRegex(url, _shareUrlRegex);

  static Map<String, String> playbackHeadersFor(String cookie) =>
      _profile.playbackHeadersFor(cookie);

  /// Pure parser for UC member / account JSON responses so 401/expired
  /// payloads never produce a false-positive account info.
  static CloudAccountInfo? parseVerifyResponse({
    Map<dynamic, dynamic>? infoJson,
    Map<dynamic, dynamic>? memberJson,
  }) {
    var realNick = '';
    if (infoJson != null && (infoJson['success'] == true || AliCloudDriveBase.isApiOk(infoJson))) {
      realNick = AliCloudDriveBase.readNestedString(infoJson, ['data', 'nickname']);
    }

    if (memberJson == null ||
        !AliCloudDriveBase.isApiOk(memberJson) ||
        memberJson['data'] is! Map) {
      return realNick.isNotEmpty ? CloudAccountInfo(nickname: realNick) : null;
    }

    final data = memberJson['data'] as Map;
    final totalBytes = AliCloudDriveBase.toInt(data['total_capacity']);
    final usedBytes = AliCloudDriveBase.toInt(data['use_capacity']);
    final resolvedVip = AliCloudDriveBase.resolveVipMemberStatus(data);
    if (realNick.isEmpty) {
      realNick = (data['nickname'] ?? '').toString().trim();
    }

    if (totalBytes <= 0 && realNick.isEmpty) return null;

    return CloudAccountInfo(
      nickname: realNick.isNotEmpty ? realNick : 'UC 网盘用户',
      totalBytes: totalBytes,
      usedBytes: usedBytes,
      isVip: resolvedVip ?? false,
      vipResolved: resolvedVip != null,
    );
  }

  @override
  Future<CloudAccountInfo?> verifyCookie(String cookie) async {
    final trimmed = cookie.trim();
    if (trimmed.isEmpty) return null;
    try {
      Map<dynamic, dynamic>? infoJson;
      try {
        final rawInfo = await http.getJson(
          'https://drive.uc.cn/account/info?fr=pc&platform=pc',
          headers: playbackHeadersFor(trimmed),
        );
        if (rawInfo is Map) infoJson = rawInfo;
      } catch (_) {
        // Fallback to member API below.
      }

      Map<dynamic, dynamic>? memberJson;
      try {
        final rawMember = await http.getJson(
          '${profile.api('member')}&fetch_subscribe=true&__ch=0&fetch_identity=true',
          headers: playbackHeadersFor(trimmed),
        );
        if (rawMember is Map) memberJson = rawMember;
      } catch (_) {
        // Handled by parseVerifyResponse.
      }

      final parsed = parseVerifyResponse(infoJson: infoJson, memberJson: memberJson);
      if (parsed != null && parsed.vipResolved) {
        cacheVipStatus(trimmed, parsed.isVip);
      }
      return parsed;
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
    List<CloudShareFile> siblingSubtitles = const [],
    Future<void> Function(String updatedCookie)? onCookieUpdated,
  }) => resolveDirectStreamCore(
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
