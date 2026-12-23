import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

import 'cloud_episodes.dart';
import 'cloud_index.dart';
import 'cloud_media.dart';
import 'models.dart';
import 'media_probe.dart';

typedef _File = ({
  String id,
  String token,
  Uri? direct,
  String folder,
  int page,
  int size,
});
typedef DriveSelection = ({
  CozyCloudShare share,
  String id,
  String name,
  int size,
  String folder,
  int page,
  String? owner,
  String? shareId,
});

/// Read-only share session. Extraction grants are never part of an episode,
/// a playback header, a saved setting, or an error message.
class CozyPublicShare {
  CozyPublicShare(this.share, {http.Client? client})
    : _client = client ?? http.Client() {
    if ((!_uc && share.provider != CozyCloudProvider.baidu) ||
        parseCozyCloudShare(share.url.toString(), code: share.code) != share) {
      throw ArgumentError('无效的网盘分享');
    }
  }

  final CozyCloudShare share;
  final http.Client _client;
  bool get _uc => share.provider == CozyCloudProvider.uc;
  String get _id => share.url.pathSegments.last;
  Uri get _origin => Uri.https(share.provider.host, '/');
  Uri get _referer => _uc ? _origin : Uri.https('pan.baidu.com', '/s/$_id');
  bool _closed = false;
  String _grant = '';
  Map<String, String> _ids = {};
  List _root = const [];
  late final _episodes = CozyCloudEpisodes<_File>(
    label: share.provider.label,
    root: _uc ? '0' : '/',
    read: _folder,
  );

  Future<CozyVideo> detail(CozyVideo video) async {
    _grant = '';
    _root = const [];
    _ids = {};
    if (_uc) {
      final t = await _request(
        _api('token'),
        body: jsonEncode({'pwd_id': _id, 'passcode': share.code}),
      );
      final token = t['stoken'];
      if (token is! String || token.isEmpty) {
        throw const FormatException('UC 未授予分享访问权限');
      }
      _grant = token;
    } else {
      await _openBaidu();
    }
    final result = await _episodes.detail(video, active: () => !_closed);
    _root = const [];
    if (result.lines.isEmpty) throw const FormatException('分享中没有可识别的视频，请换线');
    return result;
  }

  Uri _api(String op, [Map<String, String> query = const {}]) => Uri.https(
    'pc-api.uc.cn',
    '/1/clouddrive/share/sharepage/$op',
    {'pr': 'UCBrowser', 'fr': 'pc', ...query},
  );

  Future<Map> _request(Uri uri, {String? body, bool metadata = false}) async {
    if (_closed) throw StateError('分享已关闭');
    final String text;
    try {
      final (status, bytes) = await readCloudResponse(
        _client,
        body == null ? 'GET' : 'POST',
        uri,
        body: body,
        headers: {
          'Origin': _origin.origin,
          'Referer': _referer.toString(),
          'User-Agent': 'Mozilla/5.0',
          if (body != null)
            'Content-Type': _uc
                ? 'application/json'
                : 'application/x-www-form-urlencoded',
          if (!_uc && _grant.isNotEmpty && uri.origin == _origin.origin)
            'Cookie': 'BDCLND=$_grant',
        },
        limit: metadata ? 2 * 1024 * 1024 : 512 * 1024,
      );
      if (status != 200) {
        throw FormatException(
          '${share.provider.label}暂无法读取此分享（HTTP $status），请换线',
        );
      }
      text = utf8.decode(bytes, allowMalformed: true);
    } on TimeoutException {
      throw TimeoutException('网盘读取超时');
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('网盘连接中断，请重试');
    }
    if (_closed) throw StateError('分享已关闭');
    // Read only the initial directory JSON. Never load a WebView, evaluate
    // JavaScript or follow a login redirect.
    final Map payload;
    try {
      var json = text;
      if (metadata && !text.trimLeft().startsWith('{')) {
        final start = RegExp(r'locals\.mset\(\s*(?=\{)').firstMatch(text);
        if (start == null) throw const FormatException();
        final end = RegExp(r'\}\s*\)\s*;').matchAsPrefix;
        // A string value can itself contain "});".
        var quoted = false;
        var last = -1;
        for (var i = start.end; i < text.length; i++) {
          if (quoted && text[i] == r'\') {
            i++;
            continue;
          }
          if (text[i] == '"') quoted = !quoted;
          if (!quoted && text[i] == '}' && end(text, i) != null) {
            last = i;
            break;
          }
        }
        if (last < 0) throw const FormatException();
        json = text.substring(start.end, last + 1);
      }
      final result = jsonDecode(json);
      if (result is! Map) throw const FormatException();
      payload = result;
    } on FormatException {
      throw FormatException('${share.provider.label}未返回分享数据，可能需要登录或验证，请换线');
    }
    final code = int.tryParse('${payload[_uc ? "code" : "errno"]}');
    if (code != 0 && !(metadata && !payload.containsKey('errno'))) {
      throw FormatException(
        '${share.provider.label}未开放此分享或需要验证${code == null ? "" : "（$code）"}，请换线',
      );
    }
    if (!_uc) return payload;
    final data = payload['data'];
    if (data is! Map) throw const FormatException('UC 分享响应缺少数据');
    return data;
  }

  Future<void> _openBaidu() async {
    if (!_id.startsWith('1') || _id.length < 2) {
      throw const FormatException('百度分享地址无效');
    }
    if (share.code.isNotEmpty) {
      final t = await _request(
        Uri.https('pan.baidu.com', '/share/verify', {
          'surl': _id.substring(1),
          'web': '1',
        }),
        body: Uri(queryParameters: {'pwd': share.code}).query,
      );
      final key = t['randsk'];
      if (key is! String ||
          !RegExp(r'^[a-zA-Z0-9_+%/=.-]{1,2048}$').hasMatch(key)) {
        throw const FormatException('百度未返回有效的提取授权');
      }
      _grant = key;
    }
    final data = await _request(_referer, metadata: true);
    final files = data['file_list'];
    final id = '${data["shareid"]}';
    final uk = '${data["share_uk"]}';
    if (files is! List ||
        int.tryParse(id) == null ||
        int.tryParse(uk) == null) {
      throw const FormatException('百度未提供分享目录，请换线');
    }
    _ids = {'shareid': id, 'uk': uk};
    _root = files;
  }

  static final _ext = RegExp(
    r'\.(mp4|mkv|mov|avi|m4v|webm|ts|flv|m2ts|wmv|mpg|rmvb)$',
    caseSensitive: false,
  );

  Future<CloudFolderPage<_File>> _folder(String folder, String cursor) async {
    final page = int.tryParse(cursor) ?? 1;
    const size = 50;
    final initial = !_uc && folder == '/' && cursor.isEmpty;
    final data = initial
        ? {'list': _root}
        : await _request(
            _uc
                ? _api('detail', {
                    'pwd_id': _id,
                    'stoken': _grant,
                    'pdir_fid': folder,
                    '_page': '$page',
                    '_size': '$size',
                  })
                : Uri.https('pan.baidu.com', '/share/list', {
                    ..._ids,
                    'web': '1',
                    'channel': 'chunlei',
                    'clienttype': '0',
                    if (folder == '/') 'root': '1' else 'dir': folder,
                    'page': '$page',
                    'num': '$size',
                  }),
          );
    final rows = data['list'];
    if (rows is! List) throw const FormatException('分享未返回文件列表');
    final entries = <CloudFolderEntry<_File>>[];
    for (final row in rows.whereType<Map>()) {
      final dir = _uc ? row['dir'] == true : row['isdir'] == 1;
      final name = row[_uc ? 'file_name' : 'server_filename'];
      if (name is! String || name.isEmpty) continue;
      final raw = _uc
          ? row['fid']
          : dir
          ? row['path']
          : row['fs_id'];
      if (raw is! String && raw is! int) continue;
      final id = '$raw';
      if (id.isEmpty || !_allowed(row)) continue;
      if (!dir &&
          row['obj_category'] != 'video' &&
          (_uc || row['category'] != 1) &&
          !_ext.hasMatch(name)) {
        continue;
      }
      final token = row['share_fid_token'];
      entries.add((
        id: id,
        name: name,
        folder: dir,
        file: (
          id: id,
          folder: folder,
          page: page,
          size: int.tryParse('${row["size"]}') ?? 0,
          token: token is String ? token : '',
          direct: _media(row['dlink'] ?? row['download_url']),
        ),
      ));
    }
    return (entries: entries, next: rows.length >= size ? '${page + 1}' : '');
  }

  static bool _allowed(Map data) =>
      ![
        'accessable',
        'accessible',
        'success',
        'finish',
      ].any((key) => data[key] == false || data[key] == 0) &&
      data['encrypted'] != true &&
      data['isdelete'] != 1;

  Uri? _media(Object? raw) {
    if (raw is! String) return null;
    final uri = Uri.tryParse(raw);
    if (uri == null ||
        uri.hasFragment ||
        !allowsCloudMedia(share.provider, uri)) {
      return null;
    }
    return uri;
  }

  DriveSelection selected(CozyEpisode episode) {
    final file = _episodes.fileFor(episode);
    return (
      share: share,
      id: file.id,
      name: episode.name,
      size: file.size,
      folder: file.folder,
      page: file.page,
      owner: _ids['uk'],
      shareId: _ids['shareid'],
    );
  }

  bool playable(CozyEpisode e) => _uc || _episodes.fileFor(e).direct != null;

  Future<CozyPlayback?> checkedOriginal(CozyEpisode episode) async {
    final file = _episodes.fileFor(episode);
    if (_closed || file.direct == null || file.size <= 0) return null;
    final probe = CozyMediaProbe(client: _client);
    try {
      final original = await playback(episode);
      await probe.check(
        original,
        timeout: const Duration(seconds: 5),
        requireFileRange: true,
        expectedSize: file.size,
        allowsAddress: (url) => allowsCloudMedia(share.provider, url),
      );
      return original;
    } catch (_) {
      return null;
    } finally {
      probe.close();
    }
  }

  Future<CozyPlayback> playback(CozyEpisode episode) async {
    if (_closed) throw StateError('分享已关闭');
    final file = _episodes.fileFor(episode);
    final headers = {
      'Referer': _origin.toString(),
      'User-Agent': 'Mozilla/5.0',
    };
    if (file.direct case final url?) {
      return CozyPlayback(
        url,
        headers: headers,
        kind: CozyPlaybackKind.originalFile,
      );
    }
    if (!_uc) throw const FormatException('百度仅返回目录，未提供可播放地址，请换线');
    final data = await _request(
      _api('video_preview', {
        'pwd_id': _id,
        'stoken': _grant,
        'fid': file.id,
        'fid_token': file.token,
      }),
    );
    final info = data['play_info'];
    if (!_allowed(data) ||
        info is! Map ||
        !_allowed(info) ||
        [
          data['fid'],
          info['fid'],
        ].any((id) => id != null && '$id' != file.id)) {
      throw const FormatException('UC 未开放此视频的分享预览，请换线');
    }
    final url = _media(info['url']);
    if (url == null) throw const FormatException('UC 未提供可播放的预览地址，请换线');
    Duration? duration(Object? raw) {
      final n = double.tryParse('$raw');
      if (n == null || !n.isFinite || n <= 0 || n > 604800) return null;
      return Duration(milliseconds: (n * 1000).round());
    }

    return CozyPlayback(
      url,
      headers: headers,
      kind: CozyPlaybackKind.sharePreview,
      sourceDuration: duration(data['duration']),
      previewDuration: duration(info['duration']),
    );
  }

  void close() {
    _closed = true;
    _grant = '';
    _root = const [];
    _client.close();
  }
}
