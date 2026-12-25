import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'cloud_index.dart';
import 'cloud_transfer.dart';
import 'quark_drive.dart';
import 'cloud_web_media.dart';
import 'media_probe.dart';
import 'models.dart';
import 'quark_login.dart';

typedef QuarkShareFile = ({String id, String token, String name, bool folder});
typedef QuarkSharePage = ({List<QuarkShareFile> files, bool hasMore});

class QuarkLoginRequired implements Exception {
  const QuarkLoginRequired();

  @override
  String toString() => '夸克登录已失效，请重新扫码';
}

class QuarkShareUnavailable implements Exception {
  const QuarkShareUnavailable();

  @override
  String toString() => '夸克分享已失效、取消或过期，请换一条线路';
}

class QuarkShareError implements Exception {
  const QuarkShareError(this.message, {this.canSave = false});
  final bool canSave;
  final String message;

  @override
  String toString() => message;
}

/// Share access stays read-only unless an approved transfer session is supplied.
class CozyQuarkShare {
  CozyQuarkShare(this.share, {http.Client? client, this.session})
    : _client = client ?? http.Client(),
      _id = share.url.pathSegments.last;
  final CozyCloudShare share;
  final String? Function()? session;
  final http.Client _client;
  final String _id;
  String? _token;
  final _sizes = <String, int>{};
  final _durations = <String, Duration>{};
  final _parents = <String, String>{};

  static Duration? _duration(Map row) {
    for (final data in [
      row,
      row['video_info'],
      row['video_metadata'],
    ].whereType<Map>()) {
      final ms =
          double.tryParse('${data['duration_ms']}') ??
          (double.tryParse('${data['duration']}') ?? 0) * 1000;
      if (ms > 0 && ms <= const Duration(days: 1).inMilliseconds) {
        return Duration(milliseconds: ms.round());
      }
    }
    return null;
  }

  static const _webHeaders = {
    'User-Agent': CozyQuarkLogin.webUserAgent,
    'Referer': 'https://pan.quark.cn/',
  };

  static Uri _endpoint(String host, String name, Map<String, String> query) =>
      Uri.https(host, '/1/clouddrive/share/sharepage/$name', {
        'pr': 'ucpro',
        'fr': 'pc',
        'uc_param_str': '',
        ...query,
      });

  Future<Map<String, dynamic>> _request(
    String endpoint, {
    Map<String, String> query = const {},
    Map<String, Object>? body,
    String host = 'drive-pc.quark.cn',
  }) async {
    final url = _endpoint(host, endpoint, query);
    final cookie = session?.call();
    final response = await readCloudResponse(
      _client,
      body == null ? 'GET' : 'POST',
      url,
      body: body == null ? null : jsonEncode(body),
      headers: {
        ..._webHeaders,
        if (cookie != null && cookie.isNotEmpty) 'Cookie': cookie,
        if (body != null) 'Content-Type': 'application/json',
      },
      timeout: const Duration(seconds: 8),
    );
    if (response.$1 == 401) throw const QuarkLoginRequired();
    final data = jsonDecode(utf8.decode(response.$2));
    final code = data is Map ? data['code'] : null;
    if ({41006, 41009, 41011, 41012, 41019}.contains(code)) {
      throw const QuarkShareUnavailable();
    }
    if (code == 41008) {
      throw const QuarkShareError('此夸克分享需要提取码，请换一条带提取码的线路');
    }
    if (response.$1 != 200 || data is! Map<String, dynamic> || code != 0) {
      final action = switch (endpoint) {
        'token' => '获取分享授权',
        'detail' => '读取分享目录',
        _ => '获取视频预览',
      };
      final status = code is int ? '，接口代码 $code' : '';
      throw QuarkShareError('夸克无法$action（HTTP ${response.$1}$status）');
    }
    return data;
  }

  Future<String> _shareToken() async {
    if (_token != null) return _token!;
    final response = await _request(
      'token',
      body: {
        'pwd_id': _id,
        'passcode': share.code,
        'support_visit_limit_private_share': true,
      },
    );
    final data = response['data'];
    final token = data is Map ? data['stoken'] : null;
    if (token is! String || token.isEmpty) throw StateError('夸克没有返回分享访问授权');
    return _token = token;
  }

  Future<QuarkSharePage> list({String folder = '0', int page = 1}) async {
    const size = 50;
    final response = await _request(
      'detail',
      query: {
        'pwd_id': _id,
        'stoken': await _shareToken(),
        'pdir_fid': folder,
        '_page': '$page',
        '_size': '$size',
        '_fetch_total': '1',
        'ver': '2',
        'force': '0',
      },
    );
    final data = response['data'];
    final rows = data is Map ? data['list'] : null;
    if (rows is! List) throw const FormatException('夸克没有返回分享目录');
    final files = <QuarkShareFile>[];
    for (final row in rows.whereType<Map>()) {
      final id = row['fid'];
      final name = row['file_name'];
      final token = row['share_fid_token'];
      final isFolder = row['dir'] == true;
      if (id is! String ||
          id.isEmpty ||
          name is! String ||
          name.isEmpty ||
          (!isFolder && (token is! String || token.isEmpty))) {
        continue;
      }
      if (isFolder ||
          row['obj_category'] == 'video' ||
          RegExp(
            r'\.(mp4|mkv|mov|avi|m4v|webm|ts)$',
            caseSensitive: false,
          ).hasMatch(name)) {
        final size = int.tryParse('${row['size']}');
        if (!isFolder) _parents[id] = folder;
        if (_duration(row) case final duration?) _durations[id] = duration;
        if (size != null && size > 0) _sizes[id] = size;
        files.add((
          id: id,
          name: name,
          token: token is String ? token : '',
          folder: isFolder,
        ));
      }
    }
    final meta = response['metadata'];
    final total = meta is Map ? meta['_total'] : null;
    return (
      files: files,
      hasMore: total is int ? page * size < total : rows.length == size,
    );
  }

  static Future<QuarkDrive> accountDrive(http.Client client, String cookie) =>
      QuarkDrive.open(client, {..._webHeaders, 'Cookie': cookie});

  Future<CozyPlayback> playback(
    QuarkShareFile video, {
    CloudTransfers? transfers,
  }) async {
    final cookie = session?.call();
    if (cookie == null || cookie.isEmpty || video.folder) {
      return preview(video, reason: '未登录，无法请求原文件');
    }
    final token = await _shareToken();
    String reason;
    var canSave = true;
    try {
      final original = await _original(video, token, cookie);
      if (original != null) {
        await transfers?.release();
        return original;
      }
      reason = '夸克未返回匹配的原文件地址';
    } on QuarkLoginRequired {
      _token = null;
      rethrow;
    } on QuarkShareUnavailable {
      rethrow;
    } on QuarkShareError catch (e) {
      canSave = e.canSave;
      reason = e.message;
    } on TimeoutException {
      canSave = false;
      reason = '请求原文件超时，可稍后重试';
    } on FormatException {
      canSave = false;
      reason = '原文件接口响应格式异常';
    } on StateError {
      reason = '原文件暂时不可用';
    } on Exception {
      canSave = false;
      reason = '原文件连接失败，请检查网络';
    }
    if (transfers != null && canSave) {
      var stage = '核对夸克账号';
      try {
        final drive = await accountDrive(_client, cookie);
        stage = '准备临时转存';
        final saved = await transfers.resolve(
          drive: drive,
          share: _id,
          file: video.id,
          name: video.name,
          size: _sizes[video.id],
          verifyCopy: true,
          onFallback: (message) => reason = message,
          save: (folder) {
            stage = '转存当前文件';
            return drive.save(
              folder,
              _id,
              token,
              video.id,
              video.token,
              parent: _parents[video.id] ?? '0',
            );
          },
          play: (id) {
            stage = '获取副本播放地址';
            final copy = (id: id, token: '', folder: false, name: video.name);
            return _savedPlayback(drive, copy, video.id, cookie);
          },
        );
        if (saved != null) return saved;
      } on QuarkLoginRequired {
        _token = null;
        rethrow;
      } on QuarkDriveFailure catch (e) {
        if (e.status == 401) throw const QuarkLoginRequired();
        reason = e.toString();
      } on QuarkShareError catch (e) {
        reason = e.message;
      } on TimeoutException {
        reason = '$stage超时，请稍后重试';
      } catch (_) {
        reason = '$stage失败';
      }
    }
    await transfers?.release();
    // Reuse valid authorization for the preview, refresh it on the next retry.
    try {
      return await preview(video, reason: reason);
    } finally {
      if (_token == token) _token = null;
    }
  }

  Future<CozyPlayback?> _savedPlayback(
    QuarkDrive drive,
    QuarkShareFile copy,
    String sourceId,
    String cookie,
  ) async {
    var missing = false;
    var playAttempts = 0;
    void checkSession() {
      if (session?.call() != cookie) throw const QuarkLoginRequired();
    }

    // An indexed copy can lag the directory entry. Empty reads use the
    // existing bounded backoff; a denied request is never replayed.
    final result = await readDriveMedia(
      sourceDuration: _durations[sourceId],
      original: () async {
        checkSession();
        try {
          return (await _original(
            copy,
            null,
            cookie,
            expectedSize: _sizes[sourceId],
          ))?.url;
        } on QuarkDriveFailure catch (e) {
          if (e.status != 404 || e.code != 21001) rethrow;
          missing = true;
          return null;
        }
      },
      streams: () async {
        checkSession();
        try {
          return await _driveStreams(
            drive,
            copy.id,
            _durations[sourceId],
            lastAttempt: ++playAttempts == 3,
          );
        } on QuarkDriveFailure catch (e) {
          if (e.status != 404 || e.code != 21001) rethrow;
          missing = true;
          return {};
        }
      },
      headers: _webHeaders,
    );
    checkSession();
    if (result == null && missing) {
      throw const QuarkShareError('已核对转存文件，夸克视频服务尚未找到该副本（21001），请稍后重试或换线');
    }
    return result;
  }

  Future<Map<String, Uri>> _driveStreams(
    QuarkDrive drive,
    String id,
    Duration? expected, {
    required bool lastAttempt,
  }) async {
    Map<String, Uri> parse(Map data) {
      if (data['accessable'] == false ||
          data['accessible'] == false ||
          (data['fid'] != null && data['fid'] != id)) {
        throw const QuarkShareError('夸克未授权当前文件的转码');
      }
      return _streams(data, id, expected: expected);
    }

    try {
      final choices = parse(await drive.streams(id));
      if (choices.isNotEmpty) return choices;
    } on QuarkDriveFailure catch (error) {
      if (error.status != 404 && error.status != 405) rethrow;
      if (error.code == 21001 && !lastAttempt) rethrow;
    }
    return parse(await drive.streams(id, project: true));
  }

  Future<CozyPlayback?> _original(
    QuarkShareFile video,
    String? shareToken,
    String cookie, {
    int? expectedSize,
  }) async {
    // Only retry empty successful responses or temporary upstream failures.
    // A refusal, expired login or rate limit is final for this request.
    for (final alternate in [false, true]) {
      final files = await _downloadLinks(video, shareToken, cookie, alternate);
      if (files.isEmpty && !alternate) continue;
      final urls = <Uri>{};
      final watch = Stopwatch()..start();
      String? reason;
      var canSave = false;
      for (final item in files) {
        if (item['fid'] != video.id) continue;
        final url = Uri.tryParse(item['download_url'] as String);
        if (url == null || !_isFileHost(url)) {
          reason ??= '原文件地址未通过安全检查';
          continue;
        }
        if (!urls.add(url)) continue;
        final remaining = const Duration(seconds: 12) - watch.elapsed;
        if (remaining <= Duration.zero || urls.length > 3) break;
        final original = CozyPlayback(
          url,
          headers: _webHeaders,
          kind: CozyPlaybackKind.originalFile,
        );
        // Account cookies remain on the API host, never on media requests.
        final probe = CozyMediaProbe(client: _client);
        try {
          await probe.check(
            original,
            timeout: remaining > const Duration(seconds: 9)
                ? const Duration(seconds: 9)
                : remaining,
            allowsAddress: _isFileHost,
            requireFileRange: true,
            expectedSize:
                expectedSize ??
                _sizes[video.id] ??
                int.tryParse('${item['size']}'),
          );
          return original;
        } on TimeoutException {
          reason = '检测原文件超时，可稍后重试';
        } on FormatException {
          canSave = true;
          reason = '原文件未通过分段或视频格式检查';
        } on CozyMediaConnectionFailure {
          reason = '原文件连接失败，可稍后重试';
        } on StateError {
          canSave = true;
          reason = '原文件链接已失效或暂不可用';
        } finally {
          probe.close();
        }
      }
      if (reason != null) throw QuarkShareError(reason, canSave: canSave);
      if (files.isNotEmpty) break;
    }
    return null;
  }

  Future<List<Map>> _downloadLinks(
    QuarkShareFile video,
    String? shareToken,
    String cookie,
    bool alternate,
  ) async {
    final (status, bytes) = await readCloudResponse(
      _client,
      'POST',
      Uri.https('drive-pc.quark.cn', '/1/clouddrive/file/download', {
        'pr': 'ucpro',
        'fr': 'pc',
        if (alternate) 'uc_param_str': '' else 'entry': 'ft',
      }),
      headers: {
        ..._webHeaders,
        'Origin': 'https://pan.quark.cn',
        'Cookie': cookie,
        'Content-Type': 'application/json',
      },
      body: jsonEncode({
        'fids': [video.id],
        if (shareToken != null) ...{
          'pwd_id': _id,
          'stoken': shareToken,
          'fids_token': [video.token],
        },
      }),
      timeout: const Duration(seconds: 5),
    );
    if (status == 401) throw const QuarkLoginRequired();
    if (status >= 500 && !alternate) return const [];
    if (status == 403) throw const QuarkShareError('夸克未授权获取原文件', canSave: true);
    if (status == 429) throw const QuarkShareError('原文件请求过于频繁，请稍后重试');
    final dynamic result;
    try {
      result = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      if (status == 200) rethrow;
      throw QuarkShareError('原文件接口异常（HTTP $status）');
    }
    if (result is! Map) throw const FormatException();
    final code = int.tryParse('${result['code']}');
    if (code == 23018) {
      throw const QuarkShareError('夸克限制当前会话获取此大小的原文件', canSave: true);
    }
    if (status == 404 && code == 21001) {
      if (shareToken == null) {
        throw QuarkDriveFailure('file/download', status, code);
      }
      throw const QuarkShareError('分享原文件暂不可用（21001）', canSave: true);
    }
    if (status != 200) throw QuarkShareError('原文件接口异常（HTTP $status）');
    if (code != 0) {
      throw QuarkShareError(
        code == null ? '夸克未提供原文件' : '夸克未提供原文件（代码 $code）',
        canSave: code != null && code != 429,
      );
    }
    final data = result['data'];
    final files = switch (data) {
      List items => items,
      {'list': final List items} => items,
      {'files': final List items} => items,
      Map item => [item],
      _ => const [],
    };
    return files
        .whereType<Map>()
        .where(
          (item) =>
              item['download_url'] is String &&
              (item['download_url'] as String).isNotEmpty,
        )
        .toList();
  }

  static bool _isFileHost(Uri uri) =>
      uri.scheme == 'https' &&
      uri.userInfo.isEmpty &&
      !uri.hasPort &&
      !uri.hasFragment &&
      (RegExp(r'^dl-[a-z0-9-]+\.drive\.quark\.cn$').hasMatch(uri.host) ||
          uri.host.endsWith('.pds.quark.cn'));

  Future<CozyPlayback> preview(
    QuarkShareFile video, {
    Future<Uri?> Function(Uri)? authorizedPreview,
    String? reason,
  }) async {
    const host = 'drive-h.quark.cn';
    const name = 'video_preview';
    final query = {
      'pwd_id': _id,
      'stoken': await _shareToken(),
      'fid': video.id,
      'fid_token': video.token,
      'format': 'png',
    };
    if (authorizedPreview != null) {
      final uri = await authorizedPreview(_endpoint(host, name, query))
          .onError((Object _, StackTrace _) => null);
      if (uri != null && allowsCloudMedia(CozyCloudProvider.quark, uri)) {
        final playback = CozyPlayback(
          uri,
          headers: _webHeaders,
          kind: CozyPlaybackKind.sharePreview,
          sourceDuration: _durations[video.id],
          previewReason: reason,
        );
        final probe = CozyMediaProbe(client: _client);
        try {
          await probe.check(
            playback,
            timeout: const Duration(seconds: 9),
            allowsAddress: (url) =>
                allowsCloudMedia(CozyCloudProvider.quark, url),
          );
          return playback;
        } catch (_) {
          // Browser-only streams fall back to the published share preview.
        } finally {
          probe.close();
        }
      }
    }
    final response = await _request(name, host: host, query: query);
    final data = response['data'];
    if (data is Map &&
        data['accessable'] != false &&
        data['accessible'] != false) {
      final choices = _streams(data, video.id);
      if (choices.isNotEmpty) {
        return CozyPlayback(
          choices.values.first,
          headers: _webHeaders,
          kind: CozyPlaybackKind.sharePreview,
          sourceDuration: _durations[video.id],
          previewReason: reason,
          renditions: choices,
        );
      }
    }
    if (data case {'preview_url': final String address}
        when data['accessable'] != false && data['accessible'] != false) {
      final candidate = Uri.tryParse(address);
      if (candidate != null && _allowsPreviewFallback(candidate)) {
        final playback = CozyPlayback(
          candidate,
          headers: _webHeaders,
          kind: CozyPlaybackKind.sharePreview,
          sourceDuration: _durations[video.id],
          previewReason: reason,
        );
        final probe = CozyMediaProbe(client: _client);
        try {
          await probe.check(
            playback,
            timeout: const Duration(seconds: 9),
            allowsAddress: _allowsPreviewFallback,
          );
          return playback;
        } catch (_) {
          // The fallback can be an image, a restricted URL or pending media.
        } finally {
          probe.close();
        }
      }
    }
    _token = null;
    if (data is Map &&
        (data['accessable'] == false || data['accessible'] == false)) {
      throw const QuarkShareError('夸克未授权此文件的分享预览，请切换线路');
    }
    throw QuarkShareError(
      reason == null ? '夸克未返回可用的视频流，重试将刷新分享授权，也可切换线路' : '$reason，夸克也未提供可用的分享预览',
    );
  }

  Map<String, Uri> _streams(Map data, String id, {Duration? expected}) {
    if (data['accessable'] == false ||
        data['accessible'] == false ||
        (data['fid'] != null && data['fid'] != id)) {
      return {};
    }
    final streams = <({String label, int height, Uri url})>[];
    final seen = <Uri>{};
    final info = data['play_info'];
    final items = [
      if (info is Map) info,
      if (info is List) ...info,
      for (final key in ['video_list', 'play_list', 'play_info_list'])
        if (data[key] is List) ...data[key] as List,
    ];
    for (final item in items.whereType<Map>()) {
      final entry = item['video_info'] is Map
          ? item['video_info'] as Map
          : item;
      final duration = _duration(entry) ?? _duration(item) ?? _duration(data);
      if (CozyPlayback.isExcerpt(duration, expected)) {
        continue;
      }
      if (item['accessable'] == false ||
          item['accessible'] == false ||
          entry['accessable'] == false ||
          entry['accessible'] == false ||
          (item['fid'] != null && item['fid'] != id) ||
          (entry['fid'] != null && entry['fid'] != id)) {
        continue;
      }
      final url = Uri.tryParse('${entry['url'] ?? entry['play_url'] ?? ''}');
      if (url == null ||
          !allowsCloudMedia(CozyCloudProvider.quark, url) ||
          !seen.add(url)) {
        continue;
      }
      final resolution = '${item['resolution'] ?? entry['resolution'] ?? ''}'
          .trim();
      final h =
          int.tryParse('${entry['height'] ?? item['height']}') ??
          int.tryParse(
            RegExp(r'^(?:[0-9]+[xX])?([0-9]{3,4})[pP]?$')
                    .firstMatch(resolution)
                    ?.group(1) ??
                '',
          ) ??
          0;
      final label = h > 0
          ? '${h}p'
          : resolution.isEmpty
          ? '画质 ${streams.length + 1}'
          : resolution == "原画"
          ? "转码"
          : resolution;
      streams.add((label: label, height: h, url: url));
    }
    // Keep provider order for equal or unspecified heights.
    final ordered = streams.indexed.toList()
      ..sort((a, b) {
        final byHeight = b.$2.height.compareTo(a.$2.height);
        return byHeight == 0 ? a.$1.compareTo(b.$1) : byHeight;
      });
    final choices = <String, Uri>{};
    for (final (_, stream) in ordered) {
      choices.putIfAbsent(stream.label, () => stream.url);
    }
    return choices;
  }

  bool _allowsPreviewFallback(Uri uri) =>
      allowsCloudMedia(CozyCloudProvider.quark, uri) ||
      (uri.scheme == 'https' &&
          !uri.hasPort &&
          uri.userInfo.isEmpty &&
          uri.host == 'dl-c-zb-u.drive.quark.cn');

  void close() => _client.close();
}
