import 'dart:convert';
import 'dart:math';

import 'package:cookie_jar/cookie_jar.dart';
import 'package:http/http.dart' as http;

import 'qr_login.dart';

/// Performs the provider's user-confirmed QR sign-in with first-party hosts.
class CozyQuarkLogin {
  CozyQuarkLogin(this._client);

  final http.Client _client;
  final _challengeCookies = CookieJar();

  // Match the QR flow used by the current Quark web client. A desktop
  // challenge with different parameters can be issued but rejected on scan.
  static const _clientId = '532';
  static const webUserAgent =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
      'AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
  static const _providerHeaders = {
    'Accept': 'application/json, text/plain, */*',
    'Origin': 'https://pan.quark.cn',
    'Referer': 'https://pan.quark.cn/',
    'Cache-Control': 'no-store',
    'User-Agent': webUserAgent,
  };

  Future<({String token, Uri url})> start() async {
    final result = await _cas('getTokenForQrcodeLogin');
    final token = _member(result, 'token');
    if (result['status'] != 2000000 || token == null) {
      throw StateError('夸克暂时无法生成登录二维码');
    }
    final scanQuery =
        {
              'token': token,
              'client_id': _clientId,
              'ssb': 'weblogin',
              'uc_param_str': '',
              'uc_biz_str':
                  'S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0',
            }.entries
            .map((entry) => '${entry.key}=${Uri.encodeComponent(entry.value)}')
            .join('&');
    return (
      token: token,
      // Keep the explicit empty value present in the provider's QR payload.
      url: Uri.parse('https://su.quark.cn/4_eMHBJ?$scanQuery'),
    );
  }

  Future<String?> poll(String token) async {
    final result = await _cas('getServiceTicketByQrcodeToken', token: token);
    if (result['status'] == 50004001) return null;
    if (result['status'] == 50004002) throw const LoginQrExpired();
    final ticket = _member(result, 'service_ticket');
    if (result['status'] != 2000000 || ticket == null) {
      throw StateError('夸克登录失败或已取消');
    }
    final response = await _get(
      Uri.https('pan.quark.cn', '/account/info', {'st': ticket, 'lw': 'scan'}),
    );
    final cookies = <String, String>{};
    for (final value in response.headersSplitValues['set-cookie'] ?? []) {
      try {
        final cookie = Cookie.fromSetCookieValue(value);
        if (cookie.value.isNotEmpty && cookie.maxAge != 0) {
          cookies[cookie.name] = cookie.value;
        }
      } on FormatException {
        continue;
      }
    }
    final session = cookies.entries
        .map((entry) => '${entry.key}=${entry.value}')
        .join('; ');
    if (session.isEmpty || !await isValid(session)) {
      throw StateError('夸克未返回有效登录态');
    }
    return session;
  }

  Future<bool> isValid(String session) async => await account(session) != null;

  /// A successful profile may omit the UID. Never key local state by the
  /// display name. Callers can scope a verified session without an account ID.
  Future<({String? uid})?> account(String session) async {
    if (session.trim().isEmpty) return null;
    final response = await _get(
      Uri.https('pan.quark.cn', '/account/info', {
        'fr': 'pc',
        'platform': 'pc',
      }),
      headers: {'Cookie': session},
      allowUnauthorized: true,
    );
    if (response.statusCode == 401 || response.statusCode == 403) return null;
    final result = jsonDecode(utf8.decode(response.bodyBytes));
    if (result is! Map) throw const FormatException('夸克账号响应无效');
    final code = result['code']?.toString();
    if (code == '401' || code == '403') return null;
    if ((code != null && !const {'OK', '0', '200'}.contains(code)) ||
        result['success'] == false) {
      throw const FormatException('夸克账号校验请求未成功');
    }
    final profile = result['data'];
    if (profile is! Map) throw const FormatException('夸克账号响应缺少资料');
    if (profile.isEmpty || profile['is_login'] == false) return null;
    for (final field in ['uid', 'user_id', 'userId']) {
      final value = profile[field];
      if (value == null || value == '') continue;
      if (value is! String && value is! int) {
        throw const FormatException('夸克账号标识格式异常');
      }
      final id = value.toString().trim();
      if (id.isEmpty || const {'0', '-1', 'null', 'undefined'}.contains(id)) {
        return null;
      }
      return (uid: id);
    }
    final name = profile['nickname'];
    if (code != null && name is String && name.trim().isNotEmpty) {
      return (uid: null);
    }
    throw const FormatException('夸克未返回可验证的账号资料');
  }

  Future<Map> _cas(String action, {String? token}) async {
    final random = Random.secure();
    final hex = List.generate(
      32,
      (_) => random.nextInt(16).toRadixString(16),
    ).join();
    final requestId =
        '${hex.substring(0, 8)}-${hex.substring(8, 12)}-'
        '4${hex.substring(13, 16)}-8${hex.substring(17, 20)}-${hex.substring(20)}';
    final response = await _get(
      Uri.https('uop.quark.cn', '/cas/ajax/$action', {
        'client_id': _clientId,
        'v': '1.2',
        'request_id': requestId,
        if (token != null) 'token': token,
      }),
      headers: const {
        'Sec-Fetch-Site': 'same-site',
        'Sec-Fetch-Mode': 'cors',
        'Sec-Fetch-Dest': 'empty',
      },
    );
    final decoded = jsonDecode(utf8.decode(response.bodyBytes));
    if (decoded is! Map) throw const FormatException('夸克授权响应无效');
    return decoded;
  }

  String? _member(Map result, String field) {
    final data = result['data'];
    final members = data is Map ? data['members'] : null;
    final value = members is Map ? members[field] : null;
    return value is String && value.isNotEmpty ? value : null;
  }

  Future<http.Response> _get(
    Uri uri, {
    Map<String, String> headers = const {},
    bool allowUnauthorized = false,
  }) async {
    final request = http.Request('GET', uri)..followRedirects = false;
    final cookies = await _challengeCookies.loadForRequest(uri);
    request.headers.addAll({
      ..._providerHeaders,
      if (cookies.isNotEmpty)
        'Cookie': cookies
            .map((item) => '${item.name}=${item.value}')
            .join('; '),
      ...headers,
    });
    final incoming = await _client
        .send(request)
        .timeout(const Duration(seconds: 8));
    final ok =
        incoming.statusCode == 200 ||
        (allowUnauthorized &&
            (incoming.statusCode == 401 || incoming.statusCode == 403));
    if (!ok) {
      await incoming.stream.listen((_) {}).cancel();
      throw StateError('请求夸克账号失败');
    }
    final bytes = <int>[];
    await for (final chunk in incoming.stream.timeout(
      const Duration(seconds: 8),
    )) {
      if (bytes.length + chunk.length > 256 * 1024) {
        throw const FormatException('夸克账号响应超过大小上限');
      }
      bytes.addAll(chunk);
    }
    final response = http.Response.bytes(
      bytes,
      incoming.statusCode,
      headers: incoming.headers,
    );
    final received = <Cookie>[];
    for (final value in response.headersSplitValues['set-cookie'] ?? []) {
      try {
        received.add(Cookie.fromSetCookieValue(value));
      } on FormatException {
        continue;
      }
    }
    await _challengeCookies.saveFromResponse(uri, received);
    return response;
  }

  void close() => _client.close();
}
