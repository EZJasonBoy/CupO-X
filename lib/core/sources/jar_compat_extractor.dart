import 'dart:async';
import 'dart:convert';
import 'dart:io' show IOException, InternetAddress;
import 'dart:math';

import 'package:dio/dio.dart';

import '../cloud/pan_provider.dart';
import '../models/site_config.dart';
import '../utils/gbk_decoder.dart';
import '../utils/http_client.dart';
import '../utils/json_comment_stripper.dart';
import '../utils/title_cleaner.dart';

typedef IndexedSite = ({int rawIndex, SiteConfig site});

class JarSiteInput {
  const JarSiteInput({
    required this.rawIndex,
    required this.rawKey,
    required this.cleanName,
    required this.api,
    required this.rawExt,
    required this.extString,
    required this.searchable,
    required this.quickSearch,
    required this.enabled,
  });

  final int rawIndex;
  final String rawKey, cleanName, api, extString;
  final Object? rawExt;
  final bool searchable, quickSearch, enabled;

  bool get isXbpq => api.toLowerCase().startsWith('csp_xbpq');
  int get priority {
    if (isXbpq) return 0;
    if (RegExp('网盘|云盘|pan|wogg|4k', caseSensitive: false).hasMatch('$api $cleanName')) {
      return 1;
    }
    return api.toLowerCase().startsWith('csp_appys') ? 2 : 3;
  }
}

class PendingRemoteExt {
  const PendingRemoteExt(this.input, this.configUrl);
  final JarSiteInput input;
  final Uri configUrl;
  int get priority => input.priority;
}

class JarSyncExtractResult {
  final sites = <IndexedSite>[];
  final pendingRemoteExts = <PendingRemoteExt>[];
  int adaptedEntryCount = 0;
  int skippedCount = 0;
}

/// Shared by the alternate routes of a single subscription load.
class JarExtBudget {
  final _timer = Stopwatch();
  int _available = 24;
}

/// One import owns the fingerprints, including those of all native sites.
class JarCompatExtractor {
  JarCompatExtractor({String? baseUrl, Iterable<SiteConfig> nativeSites = const []})
    : _base = baseUrl == null ? null : Uri.tryParse(baseUrl),
      _seen = nativeSites.map(dedupFingerprint).toSet();

  final Uri? _base;
  final Set<String> _seen;

  static bool isJarSite(Object? type, String spider, String jar) =>
      spider.startsWith('csp_') ||
      spider.endsWith('.jar') ||
      ((type == 3 || type == '3') &&
          (jar.isNotEmpty || !(spider.startsWith('http://') || spider.startsWith('https://'))));

  static const _tools = {
    'csp_localfile',
    'csp_push',
    'csp_pushagent',
    'csp_config',
    'csp_configcenter',
    'csp_baseset',
    'csp_market',
    'csp_webdav',
    'csp_alist',
    'csp_danmu',
    'csp_live',
    'csp_douban',
    'csp_homedouban',
  };
  static const _ignoredFiles = {
    'tok.txt',
    'token.txt',
    'cookie.txt',
    'ali.txt',
    'quark.txt',
    'uc.txt',
    'baidu.txt',
  };
  static const _assets = {
    'png',
    'jpg',
    'jpeg',
    'gif',
    'webp',
    'ico',
    'svg',
    'bmp',
    'avif',
    'jar',
    'py',
    'js',
    'mjs',
    'dex',
    'apk',
    'so',
    'zip',
    'rar',
    '7z',
    'tar',
    'gz',
    'css',
    'woff',
    'woff2',
    'ttf',
    'otf',
    'mp4',
    'mkv',
    'ts',
    'm3u',
    'm3u8',
    'mp3',
    'flac',
    'pdf',
    'md',
  };
  static const _codeHosts = {
    'github.com',
    'raw.githubusercontent.com',
    'gist.githubusercontent.com',
    'gitee.com',
    'gitlab.com',
    'pastebin.com',
  };
  static final _auth = RegExp(
    r'/(oauth|login|signin|auth|token|qrcode|qr|callback|passport|cookie|danmu|danmaku|barrage)',
  );
  static final _appPath = RegExp(r'/(api\.php/app|xgapp\.php/v[123]|v1\.vod)(/|$)');
  static final _trailingSlashes = RegExp(r'/+$');

  static String dedupFingerprint(SiteConfig site) {
    final uri = Uri.tryParse(site.apiUrl);
    if (uri == null || !const {'http', 'https'}.contains(uri.scheme) || uri.host.isEmpty) {
      return site.sourceId;
    }
    final key = '${site.type.name}|${uri.origin}';
    if (site.isPanSite) return key;
    if (site.isXbpq) return '$key|${site.name}';
    return '$key${uri.path.replaceFirst(_trailingSlashes, '')}';
  }

  static bool _privateHost(String host) {
    final address = InternetAddress.tryParse(host);
    if (address == null) {
      return !host.contains('.') ||
          const {'local', 'lan', 'internal', 'localhost'}.contains(host.split('.').last) ||
          RegExp(r'^(0x[\da-f]+|\d+)(\.(0x[\da-f]+|\d+))*$').hasMatch(host);
    }
    if (address.isLoopback || address.isLinkLocal || address.isMulticast) {
      return true;
    }
    final bytes = address.rawAddress;
    if (bytes.length == 16) {
      if (bytes.take(10).every((b) => b == 0) &&
          ((bytes[10] == 255 && bytes[11] == 255) || (bytes[10] == 0 && bytes[11] == 0))) {
        return true;
      }
      return (bytes[0] & 0xfe) == 0xfc;
    }
    final a = bytes[0], b = bytes[1];
    return a == 0 ||
        a == 127 ||
        a == 10 ||
        (a == 172 && b >= 16 && b <= 31) ||
        (a == 192 && b == 168) ||
        (a == 100 && b >= 64 && b <= 127);
  }

  // Page URLs and redirect hops need only the network boundary, not site discovery rules.
  static bool isSafeAuthority(Uri uri, Uri? base) {
    if (uri.host.isEmpty || uri.userInfo.isNotEmpty || uri.port <= 0 || uri.port > 65535) {
      return false;
    }
    final sameOrigin =
        uri.host == base?.host && uri.scheme == base?.scheme && uri.port == base?.port;
    return sameOrigin || !_privateHost(uri.host.replaceFirst(RegExp(r'\.$'), ''));
  }

  static bool _isSafeHttpUri(Uri uri, String path, Uri? base, {required bool allowCodeHosts}) {
    if (!const {'http', 'https'}.contains(uri.scheme) || !isSafeAuthority(uri, base)) return false;
    if (uri.port == 9978 && (path.startsWith('/file/') || path.startsWith('/proxy'))) {
      return false;
    }
    final host = uri.host.replaceFirst(RegExp(r'\.$'), '');
    final labels = host.split('.');
    if (PanProvider.isManagedOrExtraCloudHost(host, includeBroadDomesticSuffixes: true) ||
        labels.any(const {'123pan', '123684', '123865', 'pikpak', 'mypikpak'}.contains) ||
        (labels.length >= 3 &&
            const {
              'cloud.189',
              'caiyun.139',
              'cloud.139',
              'pan.xunlei',
            }.contains(labels.sublist(labels.length - 3, labels.length - 1).join('.')))) {
      return false;
    }
    if (!allowCodeHosts && _codeHosts.any((s) => PanProvider.matchesHostSuffix(host, s))) {
      return false;
    }
    final file = path.replaceFirst(_trailingSlashes, '').split('/').last;
    return !_auth.hasMatch(path) &&
        !_ignoredFiles.contains(file) &&
        !(file.contains('.') && _assets.contains(file.split('.').last));
  }

  static SiteType _classifyUrl(String api, Uri uri) {
    final path = uri.path.toLowerCase();
    if (path.contains('/provide/vod')) {
      return path.contains('/at/xml') ||
              path.endsWith('.xml') ||
              uri.query.toLowerCase().contains('at=xml')
          ? SiteType.cmsXml
          : SiteType.cmsJson;
    }
    if (const {'csp_appys', 'csp_appysv2'}.contains(api.toLowerCase()) || _appPath.hasMatch(path)) {
      return SiteType.appYsV2;
    }
    return SiteType.panHtml;
  }

  JarSyncExtractResult extractSync(Iterable<JarSiteInput> inputs) {
    final result = JarSyncExtractResult();
    for (final input in inputs) {
      if (_tools.contains(input.api.toLowerCase())) {
        result.skippedCount++;
        continue;
      }
      _extract(input, input.rawExt ?? input.extString, _base, result);
    }
    return result;
  }

  void _extract(
    JarSiteInput input,
    Object? ext,
    Uri? base,
    JarSyncExtractResult result, {
    bool remote = false,
  }) {
    Uri? pending;
    var added = 0;
    bool candidate(String raw, String name, {Map? rule, Map? headers}) {
      final value = raw.trim();
      if (value.isEmpty || value.contains(RegExp(r'\s'))) return false;
      final Uri uri;
      final String path;
      try {
        var url = value;
        if (url.startsWith('//')) {
          url = 'https:$url';
        } else if (base != null &&
            (url.startsWith('./') || url.startsWith('../') || url.startsWith('/'))) {
          url = base.resolve(url).toString();
        }
        uri = Uri.parse(HttpClient.normalizeUrl(url));
        path = Uri.decodeComponent(uri.path).toLowerCase();
      } on FormatException {
        return false;
      } on ArgumentError {
        return false;
      }
      final config =
          !path.contains('/provide/vod') &&
          (path.endsWith('.json') || path.endsWith('.txt') || (input.isXbpq && rule == null));
      if (!_isSafeHttpUri(uri, path, _base, allowCodeHosts: config && rule == null)) {
        return false;
      }
      if (config) {
        if (rule == null && !remote) pending ??= uri;
        return false;
      }
      final type = rule == null ? _classifyUrl(input.api, uri) : SiteType.xbpq;
      final key = added == 0 ? input.rawKey : '${input.rawKey}_$added';
      final site = SiteConfig(
        key: key,
        order: added,
        name: name.isEmpty ? key : name,
        type: type,
        apiUrl: type == SiteType.panHtml || type == SiteType.xbpq ? uri.origin : uri.toString(),
        ext: rule != null
            ? jsonEncode(rule)
            : type == SiteType.appYsV2 && headers != null
            ? jsonEncode({'headers': headers})
            : '',
        searchable: input.searchable,
        quickSearch: input.quickSearch,
        enabled: input.enabled,
      );
      if (!_seen.add(dedupFingerprint(site))) return false;
      result.sites.add((rawIndex: input.rawIndex, site: site));
      added++;
      return true;
    }

    bool visit(Object? node, String name, int depth, [Map? headers]) {
      if (depth > 3 || added >= 10) return false;
      if (node is List) {
        final before = added;
        for (final item in node) {
          if (added >= 10) break;
          visit(item, name, item is List ? depth + 1 : depth, headers);
        }
        return added > before;
      }
      if (node is Map) {
        final label = TitleCleaner.cleanSiteName(node['name']?.toString() ?? '');
        if (label.isNotEmpty) name = label;
        if (node['headers'] is Map) headers = node['headers'] as Map;
        if (node.containsKey('主页url') || node.containsKey('分类url')) {
          if (input.isXbpq ||
              const ['数组', '标题', '链接', '分类', '搜索url', '播放数组', '播放列表'].any(node.containsKey)) {
            final home = (node['主页url'] ?? '').toString().trim();
            final url = home.isNotEmpty
                ? home
                : (node['分类url'] ?? '').toString().split('[firstPage=').first.split(';;').first;
            return candidate(url.split('{').first, name, rule: node);
          }
        }
        if (node['sites'] is List && visit(node['sites'], name, depth + 1, headers)) {
          return true;
        }
        for (final key in const [
          'api',
          'apiUrl',
          'site',
          'siteUrl',
          'site_url',
          'url',
          'host',
          'baseUrl',
          'homeUrl',
          'urls',
          'config',
          'data',
        ]) {
          final field = node[key];
          if (field == null) continue;
          for (final item in field is List ? field : [field]) {
            if (visit(item, name, depth + 1, headers)) return true;
          }
        }
        return false;
      }
      if (node is! String) return false;
      final value = node.trim();
      if ((value.startsWith('{') && value.endsWith('}')) ||
          (value.startsWith('[') && value.endsWith(']'))) {
        try {
          return visit(
            HttpClient.decodeLenientJson(value, allowComments: true),
            name,
            depth,
            headers,
          );
        } on FormatException {
          return false;
        }
      }
      for (final part in value.split(value.contains(r'$$$') ? r'$$$' : '#')) {
        if (part.trimLeft().startsWith('{') || part.trimLeft().startsWith('[')) {
          if (part != value && visit(part, name, depth, headers)) return true;
        } else if (candidate(part, name, headers: headers)) {
          return true;
        }
      }
      return false;
    }

    if (visit(ext, input.cleanName, 0)) {
      result.adaptedEntryCount++;
    } else if (pending != null) {
      result.pendingRemoteExts.add(PendingRemoteExt(input, pending!));
    } else {
      result.skippedCount++;
    }
  }

  Future<void> resolveRemoteExts(
    JarSyncExtractResult result,
    HttpClient http,
    JarExtBudget budget,
  ) async {
    const totalBudget = Duration(seconds: 4);
    const maxConcurrency = 6;
    const perRequestTimeout = Duration(milliseconds: 1500);
    final timer = budget._timer..start();
    final queue = result.pendingRemoteExts
      ..sort((a, b) {
        final priority = a.priority.compareTo(b.priority);
        return priority != 0 ? priority : a.input.rawIndex.compareTo(b.input.rawIndex);
      });
    final jobs = queue.take(budget._available).toList();
    budget._available -= jobs.length;
    result.skippedCount += queue.length - jobs.length;
    queue.clear();
    final payloads = <PendingRemoteExt, ({Uri url, Object data})>{};
    var next = 0;
    Future<void> worker() async {
      while (next < jobs.length) {
        final remaining = totalBudget - timer.elapsed;
        if (remaining <= const Duration(milliseconds: 100)) return;
        final job = jobs[next++];
        final timeout = remaining < perRequestTimeout ? remaining : perRequestTimeout;
        final request = SearchRequest();
        try {
          final response = await request
              .run(
                () => http.getBytesResponse(
                  job.configUrl.toString(),
                  headers: const {'User-Agent': 'okhttp/3.15'},
                  receiveTimeout: timeout,
                  allowRedirect: (uri) => isSafeAuthority(uri, _base),
                ),
              )
              .timeout(timeout);
          final raw = CupoTextDecoder.decodeBytes(response.data ?? const []);
          final Object data;
          final text = JsonCommentStripper.decodeSubscriptionPayload(raw);
          if (text.startsWith('{') || text.startsWith('[')) {
            data = HttpClient.decodeLenientJson(text) ?? '';
          } else {
            // JSON comment stripping would consume the slashes of plain URLs.
            data = const LineSplitter()
                .convert(raw)
                .map((s) => s.trim())
                .where((s) => !s.startsWith('#') && !s.startsWith('//'))
                .join(r'$$$');
          }
          payloads[job] = (url: response.requestOptions.uri, data: data);
        } on TimeoutException {
          request.cancel();
        } on DioException {
          continue;
        } on IOException {
          continue;
        } on FormatException {
          continue;
        }
      }
    }

    await Future.wait(List.generate(min(maxConcurrency, jobs.length), (_) => worker()));
    // Count failures and unstarted jobs once, then deduplicate in source order.
    result.skippedCount += jobs.length - payloads.length;
    jobs.sort((a, b) => a.input.rawIndex.compareTo(b.input.rawIndex));
    for (final job in jobs) {
      final payload = payloads[job];
      if (payload != null) {
        _extract(job.input, payload.data, payload.url, result, remote: true);
      }
    }
  }
}
