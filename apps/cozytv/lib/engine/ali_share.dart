import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'models.dart';
import 'cloud_index.dart';
import 'qr_login.dart';
import 'media_probe.dart';
import 'cloud_transfer.dart';

part 'ali_drive.dart';

class AliShare {
  const AliShare(this.id, this.code);
  final String id;
  final String code;

  Uri get url =>
      Uri.https('www.alipan.com', '/s/$id', {if (code.isNotEmpty) 'pwd': code});

  static AliShare? parse(String text, {String code = ''}) {
    final uri = Uri.tryParse(text.trim());
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.userInfo.isNotEmpty ||
        uri.hasPort ||
        !{
          'alipan.com',
          'www.alipan.com',
          'aliyundrive.com',
          'www.aliyundrive.com',
        }.contains(uri.host)) {
      return null;
    }
    final parts = uri.pathSegments;
    if (parts.length < 2 ||
        parts.first != 's' ||
        !RegExp(r'^[A-Za-z0-9]+$').hasMatch(parts[1])) {
      return null;
    }
    return AliShare(
      parts[1],
      code.trim().isEmpty ? uri.queryParameters['pwd'] ?? '' : code.trim(),
    );
  }
}

typedef AliShareEntry = ({String title, AliShare share});
typedef AliShareFile = ({String id, String driveId, String name, bool folder});
typedef AliSharePage = ({List<AliShareFile> files, String next});
typedef AliQrCode = ({String imageData, String key, String timestamp});

abstract interface class AliSessionStore {
  Future<String?> read();
  Future<void> write(String? token);
}

class AliLoginRequired implements Exception {
  const AliLoginRequired();
  @override
  String toString() => '请扫码登录阿里云盘';
}

class AliShareUnavailable implements Exception {
  const AliShareUnavailable();
  @override
  String toString() => '阿里云盘分享已取消或过期';
}

class CozyAliShareClient {
  CozyAliShareClient({http.Client? client, this.sessionStore})
    : _client = client ?? http.Client();
  final http.Client _client;
  final AliSessionStore? sessionStore;
  Future<void> _sessionTail = Future.value();
  bool _restored = false;
  String? _refreshToken;
  String? _accessToken;
  String? _driveId;
  DateTime? _expires;
  bool get signedIn => _refreshToken != null;
  final _shareTokens = <String, String>{};

  static const _qrForm = {
    'appName': 'aliyun_drive',
    'fromSite': '52',
    'appEntrance': 'web',
    'isMobile': 'false',
    'lang': 'zh_CN',
    'returnUrl': '',
    'bizParams': '',
  };
  static const _browser = {
    'User-Agent': 'Mozilla/5.0',
    'Referer': 'https://passport.aliyundrive.com/',
  };

  Future<AliQrCode> startLogin() async {
    final data = _qrData(
      await _json(
        'GET',
        Uri.https('passport.aliyundrive.com', '/newlogin/qrcode/generate.do', {
          ..._qrForm,
          '_bx-v': '2.2.3',
        }),
        headers: _browser,
      ),
    );
    final image = data['codeContent'];
    final key = data['ck'];
    final time = data['t'];
    if (image is! String ||
        image.isEmpty ||
        key is! String ||
        key.isEmpty ||
        time == null) {
      throw const FormatException('阿里云盘没有返回登录二维码');
    }
    return (imageData: image, key: key, timestamp: '$time');
  }

  Map _qrData(Map result) {
    final content = result['content'];
    if (content is Map && content['data'] is Map) return content['data'] as Map;
    throw const FormatException('阿里云盘登录响应格式异常');
  }

  /// A confirmed QR gives a session on the provider. No account password or
  /// session is supplied to the GitHub index or to the media CDN by this client.
  Future<String?> pollLogin(AliQrCode code) async {
    final data = _qrData(
      await _json(
        'POST',
        Uri.https('passport.aliyundrive.com', '/newlogin/qrcode/query.do', {
          'appName': 'aliyun_drive',
          'fromSite': '52',
          '_bx-v': '2.2.3',
        }),
        headers: {
          ..._browser,
          'content-type': 'application/x-www-form-urlencoded',
        },
        body: Uri(
          queryParameters: {
            ..._qrForm,
            'ck': code.key,
            't': code.timestamp,
            'navlanguage': 'zh-CN',
            'navPlatform': 'MacIntel',
          },
        ).query,
      ),
    );
    switch (data['qrCodeStatus']) {
      case 'NEW' || 'SCANED':
        return null;
      case 'CONFIRMED':
        final blob = data['bizExt'];
        if (blob is! String) throw const FormatException('扫码确认后没有收到授权凭证');
        final String decoded;
        try {
          decoded = latin1.decode(base64Decode(base64.normalize(blob)));
        } on FormatException {
          throw const FormatException('扫码授权响应格式异常');
        }
        final token = RegExp(r'"refreshToken"\s*:\s*"([A-Za-z0-9._~-]+)"')
            .firstMatch(decoded)
            ?.group(1);
        if (token == null) throw const FormatException('扫码确认后没有收到授权凭证');
        return token;
      case 'EXPIRED':
        throw const LoginQrExpired();
      case 'CANCELED':
        throw StateError('已在手机上取消登录');
      default:
        throw StateError('暂时无法确认扫码状态，请重新生成');
    }
  }

  Future<T> _session<T>(Future<T> Function() action) {
    final next = _sessionTail.then((_) => action());
    _sessionTail = next.then<void>(
      (_) {},
      onError: (Object _, StackTrace _) {},
    );
    return next;
  }

  Future<void> _restore() async {
    if (_restored) return;
    _refreshToken = await sessionStore?.read();
    _restored = true;
  }

  Future<void> restoreSession() => _session(_restore);

  Future<void> _saveSession(String? token) async {
    await sessionStore?.write(token);
    _refreshToken = token;
    _restored = true;
    _accessToken = null;
    _driveId = null;
    _expires = null;
    _shareTokens.clear();
  }

  Future<void> signIn(String token) => _session(() => _saveSession(token));

  Future<void> signOut() => _session(() => _saveSession(null));

  Future<String> _access({String? rejected}) => _session(() async {
    await _restore();
    final refresh = _refreshToken;
    if (refresh == null || refresh.isEmpty) throw const AliLoginRequired();
    if (_accessToken != null &&
        _accessToken != rejected &&
        _expires!.isAfter(DateTime.now())) {
      return _accessToken!;
    }
    final Map<String, dynamic> data;
    try {
      data = await _post('auth.alipan.com', '/v2/account/token', {
        'refresh_token': refresh,
        'grant_type': 'refresh_token',
      });
    } on _AliApiFailure catch (failure) {
      if (!failure.isExpiredSession) rethrow;
      await _saveSession(null);
      throw const AliLoginRequired();
    }
    final token = data['access_token'];
    if (token is! String || token.isEmpty) {
      throw const FormatException('阿里云盘未返回播放授权');
    }
    final rotated = data['refresh_token'];
    if (rotated is String && rotated.isNotEmpty && rotated != refresh) {
      await sessionStore?.write(rotated);
      _refreshToken = rotated;
    }
    _accessToken = token;
    final resource = data['resource_drive_id'];
    final drive = resource is String && resource.isNotEmpty && resource != '0'
        ? resource
        : data['default_drive_id'];
    _driveId = drive?.toString();
    _expires = DateTime.now().add(
      Duration(seconds: ((data['expires_in'] as num?)?.toInt() ?? 1800) - 60),
    );
    return token;
  });

  Future<String> _shareToken(AliShare share) async {
    final key = '${share.id}:${share.code}';
    final cached = _shareTokens[key];
    if (cached != null) return cached;
    final data = await _post(
      'api.alipan.com',
      '/v2/share_link/get_share_token',
      {
        'share_id': share.id,
        if (share.code.isNotEmpty) 'share_pwd': share.code,
      },
    );
    final token = data['share_token'];
    if (token is! String || token.isEmpty) throw StateError('无法读取分享，请确认链接和提取码');
    return _shareTokens[key] = token;
  }

  Future<Map<String, dynamic>> _readShare(
    AliShare share,
    String path,
    Map<String, Object?> args, {
    String? authorization,
  }) async {
    for (var attempt = 0; ; attempt++) {
      final token = await _shareToken(share);
      try {
        return await _post(
          'api.alipan.com',
          path,
          {'share_id': share.id, ...args},
          headers: {
            'x-share-token': token,
            'x-canary': 'client=web,app=share,version=v2.3.1',
            if (authorization != null) 'authorization': 'Bearer $authorization',
          },
        );
      } on _AliApiFailure catch (failure) {
        if (attempt > 0 || failure.code != 'ShareLinkTokenInvalid') rethrow;
        _shareTokens.remove('${share.id}:${share.code}');
      }
    }
  }

  Future<AliSharePage> list(
    AliShare share, {
    String folder = 'root',
    String marker = '',
  }) async {
    final data = await _readShare(share, '/adrive/v3/file/list', {
      'parent_file_id': folder,
      'limit': 100,
      'marker': marker,
    });
    final rows = data['items'];
    if (rows is! List) throw const FormatException('分享未返回有效的文件列表');
    final files = <AliShareFile>[];
    for (final item in rows.whereType<Map>()) {
      final id = item['file_id'];
      final name = item['name'];
      if (id is! String || id.isEmpty || name is! String || name.isEmpty) {
        continue;
      }
      final folder = item['type'] == 'folder';
      if (folder ||
          item['category'] == 'video' ||
          RegExp(
            r'\.(mp4|mkv|mov|avi|webm|m4v|ts)$',
            caseSensitive: false,
          ).hasMatch(name)) {
        files.add((
          id: id,
          name: name,
          driveId: '${item['drive_id'] ?? ''}',
          folder: folder,
        ));
      }
    }
    return (files: files, next: data['next_marker'] as String? ?? '');
  }

  Future<TemporaryDrive> accountDrive() => _accountDrive();
  Future<_AliDrive> _accountDrive() async {
    final token = await _access();
    return _AliDrive(this, token, driveId(_driveId));
  }

  Future<void> _probeFile(Uri uri) async {
    final probe = CozyMediaProbe(client: _client);
    try {
      await probe.check(
        CozyPlayback(uri, headers: _aliHeaders),
        allowsAddress: (url) => _aliMedia(url.toString()) != null,
        requireFileRange: true,
      );
    } finally {
      probe.close();
    }
  }

  Future<CozyPlayback> playback(
    AliShare share,
    AliShareFile file, {
    CloudTransfers? transfers,
  }) async {
    if (file.folder) throw StateError('请选择视频文件');
    if (transfers == null) return _direct(share, file);
    var canSave = true;
    var reason = '分享未提供可分段读取的原文件';
    try {
      final media = await _direct(share, file);
      await _probeFile(media.url);
      await transfers.release();
      return media;
    } on AliLoginRequired {
      rethrow;
    } on AliShareUnavailable {
      rethrow;
    } on _AliApiFailure catch (e) {
      if (e.isExpiredSession) throw const AliLoginRequired();
      canSave = e.status < 500 && e.status != 429;
      reason = e.toString();
    } on TimeoutException {
      canSave = false;
      reason = '原文件请求超时，请稍后重试';
    } on CozyMediaConnectionFailure {
      canSave = false;
      reason = '原文件连接失败，请稍后重试';
    } on http.ClientException {
      canSave = false;
      reason = '网盘暂时无法连接，请稍后重试';
    } on StateError {
      // The share did not supply a usable original.
    } on FormatException {
      // The URL was not a seekable video.
    }
    if (canSave) {
      var stage = '核对阿里云盘账号';
      try {
        final drive = await _accountDrive();
        stage = '准备临时转存';
        final saved = await transfers.resolve(
          drive: drive,
          share: share.id,
          file: file.id,
          name: file.name,
          onFallback: (message) => reason = message,
          save: (folder) {
            stage = '转存当前文件';
            return drive.copy(folder, share, file);
          },
          play: (id) {
            stage = '获取副本播放地址';
            return drive.play(id);
          },
        );
        if (saved != null) return saved;
      } on AliLoginRequired {
        rethrow;
      } on _AliApiFailure catch (e) {
        if (e.isExpiredSession) throw const AliLoginRequired();
        reason = '$stage失败，$e';
      } on TimeoutException {
        reason = '$stage超时，请稍后重试';
      } catch (_) {
        reason = '$stage失败';
      }
    }
    await transfers.release();
    return preview(share, file, reason: reason);
  }

  Future<CozyPlayback> preview(
    AliShare share,
    AliShareFile file, {
    String? reason,
  }) async {
    final data = await _readShare(
      share,
      '/v2/file/get_share_link_video_preview_play_info',
      {
        'file_id': file.id,
        'category': 'live_transcoding',
        'get_preview_url': true,
        'template_id': '',
      },
      authorization: await _access(),
    );
    final choices = _aliStreams(data);
    if (choices.isEmpty) throw StateError('${reason ?? "原文件不可用"}，阿里云盘也未提供分享预览');
    return CozyPlayback(
      choices.values.first,
      headers: _aliHeaders,
      kind: CozyPlaybackKind.sharePreview,
      previewReason: reason,
      renditions: choices,
    );
  }

  Future<CozyPlayback> _direct(AliShare share, AliShareFile file) async {
    if (file.folder) throw StateError('请选择视频文件');
    final token = await _access();
    Map<String, dynamic> data;
    try {
      data = await _download(share, file, token);
    } on _AliApiFailure catch (failure) {
      if (failure.code != 'AccessTokenInvalid') rethrow;
      data = await _download(share, file, await _access(rejected: token));
    }
    final address = data['download_url'];
    final uri = address is String && address.isNotEmpty
        ? Uri.tryParse(address)
        : _aliMedia(data['url']);
    if (uri == null ||
        uri.scheme != 'https' ||
        uri.host.isEmpty ||
        uri.userInfo.isNotEmpty) {
      throw StateError('该分享没有返回原文件播放地址');
    }
    return CozyPlayback(
      uri,
      headers: const {'Referer': 'https://www.alipan.com/'},
      kind: CozyPlaybackKind.originalFile,
    );
  }

  Future<Map<String, dynamic>> _download(
    AliShare share,
    AliShareFile file,
    String token,
  ) => _readShare(share, '/v2/file/get_share_link_download_url', {
    'file_id': file.id,
    'drive_id': file.driveId,
    'expire_sec': 600,
  }, authorization: token);

  Future<Map<String, dynamic>> _post(
    String host,
    String path,
    Map<String, Object?> body, {
    Map<String, String> headers = const {},
  }) => _json(
    'POST',
    Uri.https(host, path),
    headers: {'content-type': 'application/json', ...headers},
    body: jsonEncode(body),
  );

  Future<Map<String, dynamic>> _json(
    String method,
    Uri uri, {
    Map<String, String> headers = const {},
    String? body,
  }) async {
    final response = await readCloudResponse(
      _client,
      method,
      uri,
      headers: headers,
      body: body,
    );
    final Object? result;
    try {
      result = jsonDecode(utf8.decode(response.$2));
    } on FormatException {
      throw const FormatException('网盘服务返回了无法识别的响应');
    }
    if (result is! Map<String, dynamic>) {
      throw const FormatException('服务响应格式异常');
    }
    if (response.$1 != 200 ||
        result['code'] is String && '${result['code']}'.isNotEmpty) {
      final code = '${result['code'] ?? ''}';
      if ({
        'ShareLinkNotFound',
        'NotFound.ShareLink',
        'ShareLink.Cancelled',
        'ShareLink.Expired',
      }.contains(code)) {
        throw const AliShareUnavailable();
      }
      throw _AliApiFailure(response.$1, code);
    }
    return result;
  }

  void close() {
    _client.close();
  }
}

class _AliApiFailure implements Exception {
  const _AliApiFailure(this.status, this.code);
  final int status;
  final String code;
  bool get isExpiredSession =>
      status == 401 ||
      {
        'invalid_grant',
        'RefreshTokenInvalid',
        'RefreshTokenExpired',
        'InvalidRefreshToken',
        'AccessTokenInvalid',
      }.contains(code);
  @override
  String toString() => switch (code) {
    'AccessTokenInvalid' => '登录已过期，请重新扫码',
    'ShareLinkTokenInvalid' => '分享授权已过期，请重新打开分享',
    'ShareLink.Forbidden' => '阿里云盘限制了这个分享，请试试其他链接',
    'ShareLinkPasswordInvalid' || 'ShareLinkPwdNotMatch' => '分享提取码不正确',
    _ =>
      status == 401 || status == 403
          ? '网盘拒绝访问，当前分享可能不允许直读'
          : '网盘请求失败（HTTP $status${RegExp(r'^[A-Za-z0-9._-]{1,80}$').hasMatch(code) ? '，$code' : ''}）',
  };
}
