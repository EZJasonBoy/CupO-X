import 'dart:async';
import 'dart:convert';
import 'dart:io' as io;
import 'dart:typed_data';

import 'package:dio/dio.dart';
import 'package:dio/io.dart';

import 'doh_resolver.dart';
import 'gbk_decoder.dart';
import 'json_comment_stripper.dart';

/// Scope one site's async calls without changing engine signatures or
/// cancelling other consumers of the same HTTP client.
class SearchRequest {
  final _token = CancelToken();
  static SearchRequest? get current =>
      Zone.current[SearchRequest] as SearchRequest?;

  void cancel() => _token.cancel();

  void check() {
    final error = _token.cancelError;
    if (error != null) throw error;
  }

  Future<T> run<T>(Future<T> Function() load, {bool shared = false}) {
    // JS module initialization may serve unrelated callers. Cancel just
    // this consumer's wait, without binding its token to shared work.
    final result =
        shared ? load() : runZoned(load, zoneValues: {SearchRequest: this});
    return Future.any([
      result,
      _token.whenCancel.then<T>((error) => throw error),
    ]).timeout(const Duration(seconds: 10), onTimeout: () {
      cancel();
      throw TimeoutException('搜索超时');
    });
  }
}

/// Unified cross-platform HTTP client built on [Dio] with generous timeouts,
/// redirect support, standard mobile/desktop User-Agents, lenient JSON
/// decoding, and automatic direct-bypass routing (`findProxy = DIRECT` + DoH
/// domestic IP + physical NIC `sourceAddress`) for domestic cloud-drive APIs.
class HttpClient {
  HttpClient({Dio? dio, DohResolver? dohResolver})
      : dohResolver = dohResolver ?? DohResolver(),
        _dio = dio ?? _buildDefaultDio(dohResolver) {
    if (dio == null) {
      _dio.httpClientAdapter = IOHttpClientAdapter(
        createHttpClient: () {
          final client = io.HttpClient();
          this.dohResolver.configureDirectHttpClient(client);
          return client;
        },
      );
    }
  }

  static Dio _buildDefaultDio(DohResolver? _) => Dio(
        BaseOptions(
          connectTimeout: const Duration(seconds: 12),
          receiveTimeout: const Duration(seconds: 18),
          sendTimeout: const Duration(seconds: 12),
          followRedirects: true,
          maxRedirects: 6,
          responseType: ResponseType.plain,
          headers: const {
            'User-Agent': desktopUserAgent,
            'Accept': 'application/json, text/plain, text/html, */*',
            'Accept-Language': 'zh-CN,zh;q=0.9,en;q=0.8',
          },
          validateStatus: (status) =>
              status != null && status >= 200 && status < 400,
        ),
      );

  static const String desktopUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 '
      '(KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

  static const String mobileUserAgent =
      'Mozilla/5.0 (iPhone; CPU iPhone OS 17_5 like Mac OS X) '
      'AppleWebKit/605.1.15 (KHTML, like Gecko) Version/17.5 '
      'Mobile/15E148 Safari/604.1';

  final Dio _dio;
  final DohResolver dohResolver;

  Dio get dio => _dio;

  /// Uri percent-escapes international hostnames. Only decode the host,
  /// leaving encoded path separators, query parameters and IPv6 zones alone.
  static String normalizeUrl(String url) {
    final raw = url.trim();
    final uri = Uri.tryParse(raw);
    if (uri == null || !uri.hasAuthority || uri.host.contains(':')) return raw;
    if (!uri.host.contains('%')) return uri.toString();
    final host = Uri.decodeComponent(uri.host).toLowerCase();
    final labels = host.split(RegExp('[.。．｡]'));
    return uri.replace(host: labels.map(_punycode).join('.')).toString();
  }

  // RFC 3492 §6.3, bootstring parameters for DNS labels.
  static String _punycode(String label) {
    final points = label.runes.toList();
    final basic = points.where((c) => c < 128).toList();
    if (basic.length == points.length) return label;
    final out = StringBuffer('xn--')..write(String.fromCharCodes(basic));
    if (basic.isNotEmpty) out.write('-');
    void digit(int d) => out.writeCharCode(d < 26 ? 97 + d : 22 + d);
    var handled = basic.length, n = 128, delta = 0, bias = 72;
    while (handled < points.length) {
      final next = points.where((c) => c >= n).reduce((a, b) => a < b ? a : b);
      delta += (next - n) * (handled + 1);
      n = next;
      for (final c in points) {
        if (c < n) delta++;
        if (c != n) continue;
        var q = delta;
        for (var k = 36;; k += 36) {
          final t = (k - bias).clamp(1, 26);
          if (q < t) break;
          digit(t + (q - t) % (36 - t));
          q = (q - t) ~/ (36 - t);
        }
        digit(q);
        bias = _adaptBias(delta, handled + 1, handled == basic.length);
        delta = 0;
        handled++;
      }
      delta++;
      n++;
    }
    return out.toString();
  }

  // RFC 3492 §6.1, shared by the encoder and decoder.
  static int _adaptBias(int delta, int count, bool first) {
    var d = delta ~/ (first ? 700 : 2);
    d += d ~/ count;
    var bias = 0;
    while (d > 455) {
      d ~/= 35;
      bias += 36;
    }
    return bias + 36 * d ~/ (d + 38);
  }

  // RFC 3492 §6.2. Keep malformed DNS labels verbatim.
  static String _decodePunycodeLabel(String label) {
    if (label.length > 63 || !label.toLowerCase().startsWith('xn--')) {
      return label;
    }
    final input = label.substring(4);
    final delimiter = input.lastIndexOf('-');
    if (delimiter == 0 ||
        delimiter == input.length - 1 ||
        input.contains(RegExp('[^a-zA-Z0-9-]'))) {
      return label;
    }
    final points = <int>[
      if (delimiter > 0) ...input.substring(0, delimiter).codeUnits,
    ];
    var pos = delimiter + 1, n = 128, i = 0, bias = 72;
    while (pos < input.length) {
      final oldI = i;
      final count = points.length + 1;
      // Bound the variable-length integer before multiplication or addition.
      final limit = (0x110000 - n) * count - 1;
      var weight = 1;
      for (var k = 36;; k += 36) {
        if (pos == input.length) return label;
        final c = input.codeUnitAt(pos++);
        final digit = c <= 57 ? c - 22 : (c | 32) - 97;
        if (digit > (limit - i) ~/ weight) return label;
        i += digit * weight;
        final t = (k - bias).clamp(1, 26);
        if (digit < t) break;
        weight *= 36 - t;
      }
      bias = _adaptBias(i - oldI, count, oldI == 0);
      n += i ~/ count;
      if (n < 0xa0 || (n >= 0xd800 && n <= 0xdfff)) return label;
      i %= count;
      points.insert(i, n);
      i++;
    }
    return String.fromCharCodes(points);
  }

  static final _displayHost = RegExp(
    r'^(?:[a-zA-Z][a-zA-Z0-9+.-]*:)?//(?:[^/?#@]*@)?([^:/?#@\[\]]+)',
  );

  /// Display only. Preserve everything outside the masked URL's host.
  static String formatUrlForDisplay(String rawUrl) {
    final masked = maskUserInfoForDisplay(rawUrl);
    final match = _displayHost.firstMatch(masked);
    if (match == null) return masked;
    final host = match[1]!;
    if (!host.toLowerCase().contains('xn--')) return masked;
    final display = host.split('.').map(_decodePunycodeLabel).join('.');
    return masked.replaceRange(match.end - host.length, match.end, display);
  }

  /// Strips embedded `user:pass@` from [rawUrl] so Dart `Dio`/`HttpClient`/DoH
  /// sockets never drop credentials on first request, and returns the
  /// corresponding `Authorization: Basic <base64>` header when absent.
  static ({String cleanUrl, Map<String, String> authHeaders}) extractBasicAuth(
    String rawUrl, {
    Map<String, String>? existingHeaders,
  }) {
    final trimmed = normalizeUrl(rawUrl);
    final uri = Uri.tryParse(trimmed);
    if (uri == null || uri.userInfo.isEmpty) {
      return (cleanUrl: trimmed, authHeaders: const {});
    }
    final cleanUri = uri.replace(userInfo: '');
    final hasAuth = existingHeaders?.keys.any(
          (k) => k.toLowerCase() == 'authorization',
        ) ??
        false;
    if (hasAuth) {
      return (cleanUrl: cleanUri.toString(), authHeaders: const {});
    }
    String decodedInfo;
    try {
      decodedInfo = Uri.decodeComponent(uri.userInfo);
    } catch (_) {
      decodedInfo = uri.userInfo;
    }
    final token = base64Encode(utf8.encode(decodedInfo));
    return (
      cleanUrl: cleanUri.toString(),
      authHeaders: {'Authorization': 'Basic $token'},
    );
  }

  static final RegExp _urlCredentialsPattern = RegExp(
    r'([a-zA-Z][a-zA-Z0-9+.-]*://)([^/\s@?#]+)@',
  );
  static final RegExp _basicAuthHeaderPattern = RegExp(
    r'(authorization\s*[:=]\s*basic\s+)[A-Za-z0-9+/=]+',
    caseSensitive: false,
  );

  /// Removes `user:pass@` from [rawUrl] for safe logging / cache keying.
  static String stripUserInfoForDisplay(String rawUrl) {
    final uri = Uri.tryParse(rawUrl.trim());
    if (uri == null || uri.userInfo.isEmpty) return rawUrl.trim();
    return uri.replace(userInfo: '').toString();
  }

  /// Masks embedded credentials in [rawUrl] for UI display & logs
  /// (e.g. `https://user:pass@host/path` -> `https://user:***@host/path`),
  /// preserving username hint while never exposing plaintext passwords.
  static String maskUserInfoForDisplay(String rawUrl) {
    final trimmed = rawUrl.trim();
    if (trimmed.isEmpty) return '';
    final uri = Uri.tryParse(trimmed);
    if (uri != null && uri.userInfo.isNotEmpty) {
      final info = uri.userInfo;
      final colon = info.indexOf(':');
      final maskedInfo = colon >= 0 ? '${info.substring(0, colon)}:***' : '***';
      return uri.replace(userInfo: maskedInfo).toString();
    }
    return redactCredentialsInText(trimmed);
  }

  static final _cookieHeader = RegExp(
    r'''(set-cookie|cookie|cloud115[_-]?cookie)["']?\s*[:=][^\r\n]*''',
    caseSensitive: false,
  );
  static final _cookiePair = RegExp(
    r'''\b(uid|cid|seid|kid|bduss|stoken|__pus|__puus)["']?\s*(?:[:=]|%3d)\s*(?:"[^"]*"|'[^']*'|[^;\s&,}]+)''',
    caseSensitive: false,
  );

  /// Redacts all embedded `scheme://user:pass@` credentials and
  /// `Authorization: Basic ...` tokens inside arbitrary error messages or logs.
  static String redactCredentialsInText(String text) {
    if (text.isEmpty) return text;
    var out = text
        .replaceAllMapped(_cookieHeader, (m) => '${m[1]}=<redacted>')
        .replaceAllMapped(_cookiePair, (m) => '${m[1]}=<redacted>');
    if (out.contains('@')) {
      out = out.replaceAllMapped(_urlCredentialsPattern, (m) {
        final schemePrefix = m.group(1)!;
        final userInfo = m.group(2)!;
        final colon = userInfo.indexOf(':');
        final masked =
            colon >= 0 ? '${userInfo.substring(0, colon)}:***' : '***';
        return '$schemePrefix$masked@';
      });
    }
    if (out.toLowerCase().contains('basic ')) {
      out = out.replaceAllMapped(
        _basicAuthHeaderPattern,
        (m) => '${m.group(1)}***',
      );
    }
    return out;
  }

  // Follow redirects here, before dart:io opens a socket to the next host.
  Future<Response<T>> _request<T>(
    String url, {
    required Options options,
    SearchRequest? directSearch,
    bool Function(Uri)? allowRedirect,
    String method = 'GET',
    Map<String, dynamic>? queryParameters,
    Object? data,
  }) async {
    final request = SearchRequest.current;
    final follow = options.followRedirects ?? _dio.options.followRedirects;
    final validate = options.validateStatus ?? _dio.options.validateStatus;
    final headers = options.headers!;
    for (var hops = 0;; hops++) {
      bool redirect(int? code) =>
          follow &&
          (method != 'POST' || code == 303) &&
          const {301, 302, 303, 307, 308}.contains(code);
      request?.check();
      final hop = options.copyWith(
        method: method,
        connectTimeout: request != null && directSearch == null
            ? options.receiveTimeout
            : null,
        followRedirects: false,
        validateStatus: (code) => redirect(code) || validate(code),
      );
      final response = directSearch == null
          ? await _dio.request<T>(
              url,
              cancelToken: request?._token,
              data: data,
              queryParameters: queryParameters,
              options: hop,
            )
          : await _searchDirectHop<T>(directSearch, url, hop);
      request?.check();
      final location = response.headers.value('location');
      if (!redirect(response.statusCode)) return response;
      if (location == null || location.trim().isEmpty) {
        if (allowRedirect == null) return response;
        throw const FormatException('重定向缺少目标地址');
      }
      if (hops >= _dio.options.maxRedirects) {
        throw DioException(
            requestOptions: response.requestOptions, message: '重定向次数过多');
      }
      final from = response.requestOptions.uri;
      url = normalizeUrl(from.resolve(location).toString());
      final to = Uri.parse(url);
      if (to.scheme != 'http' && to.scheme != 'https') {
        throw const FormatException('不支持的重定向协议');
      }
      if (allowRedirect != null && !allowRedirect(to)) {
        throw const FormatException('不允许的重定向地址');
      }
      if (from.origin != to.origin) {
        headers.removeWhere((k, _) => const {
              'authorization',
              'proxy-authorization',
              'cookie',
              'host'
            }.contains(k.toLowerCase()));
      }
      queryParameters = null;
      if (method == 'POST') {
        method = 'GET';
        data = null;
      }
    }
  }

  /// Sends a lightweight `HEAD` request (with embedded Basic Auth extraction)
  /// to inspect status code & `Content-Length` without downloading large bodies.
  Future<Response<dynamic>> headResponse(
    String url, {
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration? receiveTimeout,
    bool followRedirects = true,
    bool Function(int?)? validateStatus,
  }) async {
    final auth = extractBasicAuth(url, existingHeaders: headers);
    final mergedHeaders = <String, dynamic>{
      'User-Agent': mobileUa ? mobileUserAgent : desktopUserAgent,
      ...auth.authHeaders,
      ...?headers,
    };
    return _request<dynamic>(
      auth.cleanUrl,
      method: 'HEAD',
      options: Options(
        headers: mergedHeaders,
        receiveTimeout: receiveTimeout,
        followRedirects: followRedirects,
        validateStatus: validateStatus,
      ),
    );
  }

  Future<Response<String>> getResponse(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration? receiveTimeout,
    bool followRedirects = true,
    bool Function(int?)? validateStatus,
  }) async {
    final auth = extractBasicAuth(url, existingHeaders: headers);
    final mergedHeaders = <String, dynamic>{
      'User-Agent': mobileUa ? mobileUserAgent : desktopUserAgent,
      ...auth.authHeaders,
      ...?headers,
    };
    return _request<String>(
      auth.cleanUrl,
      queryParameters: queryParameters,
      options: Options(
        headers: mergedHeaders,
        responseType: ResponseType.plain,
        receiveTimeout: receiveTimeout,
        followRedirects: followRedirects,
        validateStatus: validateStatus,
      ),
    );
  }

  Future<String> getText(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration? receiveTimeout,
  }) async {
    final response = await getResponse(
      url,
      queryParameters: queryParameters,
      headers: headers,
      mobileUa: mobileUa,
      receiveTimeout: receiveTimeout,
    );
    return response.data ?? '';
  }

  /// Fetches raw response bytes without forcing UTF-8 decoding (used for
  /// GBK / GB2312 / UTF-8 auto-detection on domestic M3U / TXT playlists).
  Future<Uint8List> getBytes(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration? receiveTimeout,
    bool followRedirects = true,
  }) async {
    final response = await getBytesResponse(url,
        queryParameters: queryParameters,
        headers: headers,
        mobileUa: mobileUa,
        receiveTimeout: receiveTimeout,
        followRedirects: followRedirects);
    final data = response.data;
    if (data == null || data.isEmpty) return Uint8List(0);
    return data is Uint8List ? data : Uint8List.fromList(data);
  }

  Future<Response<List<int>>> getBytesResponse(
    String url, {
    bool Function(Uri)? allowRedirect,
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration? receiveTimeout,
    bool followRedirects = true,
  }) async {
    final auth = extractBasicAuth(url, existingHeaders: headers);
    final mergedHeaders = <String, dynamic>{
      'User-Agent': mobileUa ? mobileUserAgent : desktopUserAgent,
      ...auth.authHeaders,
      ...?headers,
    };
    return _request<List<int>>(
      auth.cleanUrl,
      allowRedirect: allowRedirect,
      queryParameters: queryParameters,
      options: Options(
        headers: mergedHeaders,
        responseType: ResponseType.bytes,
        receiveTimeout: receiveTimeout,
        followRedirects: followRedirects,
      ),
    );
  }

  /// Fetches raw bytes and decodes via UTF-8 (with BOM strip) first, seamlessly
  /// falling back to GBK / GB2312 / GB18030 for legacy Chinese text files.
  Future<String> getTextSmartEncoding(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration? receiveTimeout,
  }) async {
    final bytes = await getBytes(
      url,
      queryParameters: queryParameters,
      headers: headers,
      mobileUa: mobileUa,
      receiveTimeout: receiveTimeout,
    );
    return CupoTextDecoder.decodeBytes(bytes);
  }

  /// Fetches text via the normal system/VPN path first (fast timeout), then
  /// automatically fails over to [dohResolver] (DoH IP + physical `pdp_ip0`/`en0`
  /// TLS SNI + Darwin `IP_BOUND_IF = 25`) when the VPN/system path is blocked,
  /// geo-restricted, or times out.
  Future<String> getTextWithVpnOrDirectFallback(
    String url, {
    Map<String, String>? headers,
    bool mobileUa = false,
    Duration primaryTimeout = const Duration(milliseconds: 4500),
    Duration fallbackTimeout = const Duration(seconds: 5),
  }) async {
    try {
      final primary = getText(
        url,
        headers: headers,
        mobileUa: mobileUa,
        receiveTimeout: primaryTimeout,
      );
      // Dio owns the search timeout. A detached Future.timeout would leave
      // the primary transfer running concurrently with its fallback.
      final text = SearchRequest.current == null
          ? await primary.timeout(primaryTimeout)
          : await primary;
      SearchRequest.current?.check();
      if (text.trim().isNotEmpty &&
          !DohResolver.isBlockedResponse(statusCode: 200, body: text)) {
        return text;
      }
    } catch (_) {
      SearchRequest.current?.check();
    }
    return getTextWithDohBypass(
      url,
      headers: headers,
      receiveTimeout: fallbackTimeout,
      forceBypass: true,
    );
  }

  /// Resilient JSON fetch that tries the system/VPN path first (for GFW-blocked
  /// APIs) and fails over cleanly to DoH + physical NIC TLS SNI direct bypass
  /// (for domestic-only or VPN-throttled APIs).
  Future<dynamic> getJsonWithVpnOrDirectFallback(
    String url, {
    Map<String, String>? headers,
    bool mobileUa = false,
    bool allowComments = false,
    Duration primaryTimeout = const Duration(milliseconds: 4500),
    Duration fallbackTimeout = const Duration(seconds: 5),
  }) async {
    final text = await getTextWithVpnOrDirectFallback(
      url,
      headers: headers,
      mobileUa: mobileUa,
      primaryTimeout: primaryTimeout,
      fallbackTimeout: fallbackTimeout,
    );
    SearchRequest.current?.check();
    return decodeLenientJson(text, allowComments: allowComments);
  }

  /// Fetches text via [dohResolver], automatically bypassing Clash Fake-IP
  /// (`198.18.0.0/15`), EdgeOne `567`, `404 MCP_VCLOUD_LIVE`, or timeouts.
  /// Any cross-origin / scheme-downgrade redirects inside [dohResolver] strip
  /// `Authorization`, `Proxy-Authorization`, and `Cookie` automatically.
  Future<String> getTextWithDohBypass(
    String url, {
    Map<String, String>? headers,
    Duration? receiveTimeout,
    bool forceBypass = false,
  }) {
    final auth = extractBasicAuth(url, existingHeaders: headers);
    final mergedHeaders = <String, String>{
      ...auth.authHeaders,
      ...?headers,
    };
    final request = SearchRequest.current;
    if (request != null) {
      return _searchText(
          request, auth.cleanUrl, mergedHeaders, receiveTimeout, forceBypass);
    }
    return dohResolver.getTextWithBypass(
      auth.cleanUrl,
      headers: mergedHeaders.isEmpty ? null : mergedHeaders,
      receiveTimeout: receiveTimeout,
      forceBypass: forceBypass,
    );
  }

  // The shared resolver has no per-consumer cancellation API. Keep DNS
  // shared, and bind each actual transfer (including redirects) to the site.
  Future<String> _searchText(SearchRequest request, String url,
      Map<String, String> headers, Duration? timeout, bool forceBypass) async {
    request.check();
    if (!headers.keys.any((key) => key.toLowerCase() == 'user-agent')) {
      headers['User-Agent'] = DohResolver.compatUserAgent;
    }
    if (!forceBypass) {
      try {
        final text =
            await getText(url, headers: headers, receiveTimeout: timeout);
        request.check();
        if (!DohResolver.isBlockedResponse(statusCode: 200, body: text)) {
          return text;
        }
      } on DioException catch (e) {
        request.check();
        final code = e.response?.statusCode;
        if (code == 404 ||
            code == 410 ||
            io.InternetAddress.tryParse(Uri.parse(url).host) != null) {
          rethrow;
        }
      }
    }
    final response = await _request<String>(
      url,
      directSearch: request,
      options: Options(
        headers: headers,
        responseType: ResponseType.plain,
        receiveTimeout: timeout,
        followRedirects: true,
      ),
    );
    return response.data ?? '';
  }

  // Pin one hop only. _request handles the redirect limit and removes
  // sensitive headers before resolving the next origin.
  Future<Response<T>> _searchDirectHop<T>(
      SearchRequest request, String url, Options hop) async {
    final host = Uri.parse(url).host;
    final useDns =
        host != 'localhost' && io.InternetAddress.tryParse(host) == null;
    final ips = useDns ? await dohResolver.resolveA(host) : [host];
    request.check();
    late final physical = dohResolver.pickPreferredPhysicalIpv4();
    DioException? lastError;
    for (final ip in ips) {
      final canBind =
          useDns && io.InternetAddress.tryParse(ip)?.isLoopback != true;
      final source = canBind ? await physical : null;
      for (final address in [?source, null]) {
        request.check();
        final direct = DohResolver.createSniIpDio(
            host: host, ip: ip, sourceAddress: address);
        try {
          final response = await direct.request<T>(
            url,
            cancelToken: request._token,
            options: hop,
          );
          request.check();
          final body = response.data;
          if (body is String &&
              DohResolver.isBlockedResponse(
                  statusCode: response.statusCode, body: body)) {
            throw DioException(
                requestOptions: response.requestOptions,
                response: response,
                message: '站点拒绝访问');
          }
          return response;
        } on DioException catch (e) {
          request.check();
          final code = e.response?.statusCode;
          if (code == 404 || code == 410) rethrow;
          lastError = e;
        } finally {
          direct.close(force: true);
        }
      }
    }
    throw lastError ??
        DioException(
            requestOptions: RequestOptions(path: url), message: 'DNS 无结果');
  }

  Future<dynamic> getJson(
    String url, {
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    bool allowComments = false,
    Duration? receiveTimeout,
  }) async {
    final text = await getText(
      url,
      queryParameters: queryParameters,
      headers: headers,
      mobileUa: mobileUa,
      receiveTimeout: receiveTimeout,
    );
    return decodeLenientJson(text, allowComments: allowComments);
  }

  Future<Response<String>> postResponse(
    String url, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    String contentType = Headers.jsonContentType,
    bool mobileUa = false,
    Duration? receiveTimeout,
    bool Function(int?)? validateStatus,
  }) async {
    final auth = extractBasicAuth(url, existingHeaders: headers);
    final mergedHeaders = <String, dynamic>{
      'User-Agent': mobileUa ? mobileUserAgent : desktopUserAgent,
      ...auth.authHeaders,
      ...?headers,
    };
    final body = (contentType == Headers.jsonContentType &&
            data != null &&
            data is! String)
        ? jsonEncode(data)
        : data;
    return _request<String>(
      auth.cleanUrl,
      method: 'POST',
      data: body,
      queryParameters: queryParameters,
      options: Options(
        headers: mergedHeaders,
        contentType: contentType,
        responseType: ResponseType.plain,
        receiveTimeout: receiveTimeout,
        validateStatus: validateStatus,
      ),
    );
  }

  Future<dynamic> postJson(
    String url, {
    Object? data,
    Map<String, dynamic>? queryParameters,
    Map<String, String>? headers,
    bool mobileUa = false,
    bool allowComments = false,
    Duration? receiveTimeout,
  }) async {
    final response = await postResponse(
      url,
      data: data,
      queryParameters: queryParameters,
      headers: headers,
      mobileUa: mobileUa,
      receiveTimeout: receiveTimeout,
    );
    return decodeLenientJson(response.data ?? '', allowComments: allowComments);
  }

  /// Lenient JSON decoder handling UTF-8 BOM, `text/plain` bodies, optional
  /// comments, and leading/trailing garbage outside the outermost JSON braces.
  static dynamic decodeLenientJson(String raw, {bool allowComments = false}) {
    var text = raw;
    if (text.startsWith('\uFEFF')) {
      text = text.substring(1);
    }
    text = allowComments ? JsonCommentStripper.strip(text).trim() : text.trim();
    if (text.isEmpty) {
      throw const FormatException('Empty JSON response');
    }
    try {
      return jsonDecode(text);
    } on FormatException {
      // Some CMS endpoints prepend PHP warnings before the JSON object/array.
      final objStart = text.indexOf('{');
      final arrStart = text.indexOf('[');
      int start = -1;
      String closeChar = '}';
      if (objStart >= 0 && (arrStart < 0 || objStart < arrStart)) {
        start = objStart;
        closeChar = '}';
      } else if (arrStart >= 0) {
        start = arrStart;
        closeChar = ']';
      }
      if (start >= 0) {
        final end = text.lastIndexOf(closeChar);
        if (end > start) {
          final slice = text.substring(start, end + 1);
          return jsonDecode(slice);
        }
      }
      rethrow;
    }
  }

  /// Extracts `name=value` cookie pairs from `Set-Cookie` response headers and
  /// merges them with an optional existing cookie string.
  static String mergeSetCookieHeaders(
    List<String>? setCookies, {
    String existingCookie = '',
  }) {
    final jar = <String, String>{};
    if (existingCookie.trim().isNotEmpty) {
      for (final part in existingCookie.split(';')) {
        final idx = part.indexOf('=');
        if (idx > 0) {
          final k = part.substring(0, idx).trim();
          final v = part.substring(idx + 1).trim();
          if (k.isNotEmpty) jar[k] = v;
        }
      }
    }
    if (setCookies != null) {
      for (final header in setCookies) {
        final firstSemi = header.indexOf(';');
        final pair =
            (firstSemi >= 0 ? header.substring(0, firstSemi) : header).trim();
        final idx = pair.indexOf('=');
        if (idx > 0) {
          final k = pair.substring(0, idx).trim();
          final v = pair.substring(idx + 1).trim();
          if (k.isNotEmpty) jar[k] = v;
        }
      }
    }
    return jar.entries.map((e) => '${e.key}=${e.value}').join('; ');
  }
}
