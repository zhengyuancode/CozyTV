part of 'ali_share.dart';

class _AliDrive implements TemporaryDrive {
  _AliDrive(this._api, this._token, this.account);
  final CozyAliShareClient _api;
  final String _token;
  @override
  final String account;
  @override
  CozyCloudProvider get provider => CozyCloudProvider.alipan;
  @override
  String get root => 'root';

  Future<Map<String, dynamic>> _request(
    String path,
    Map<String, Object?> body, {
    String? shareToken,
  }) => _api._post(
    'api.alipan.com',
    path,
    body,
    headers: {
      'authorization': 'Bearer $_token',
      'Referer': 'https://www.alipan.com/',
      if (shareToken != null) 'x-share-token': shareToken,
    },
  );

  @override
  Future<List<DriveEntry>> list(String parent) async {
    final entries = <DriveEntry>[];
    var marker = '';
    for (var page = 0; page < 10; page++) {
      final result = await _request('/adrive/v3/file/list', {
        'drive_id': account,
        'parent_file_id': parent,
        'marker': marker,
        'limit': 100,
      });
      for (final item in result['items'] as List) {
        if (!{'file', 'folder'}.contains(item['type'])) {
          throw const FormatException();
        }
        entries.add((
          id: driveId(item['file_id']),
          name: item['name'] as String,
          folder: item['type'] == 'folder',
        ));
      }
      marker = result['next_marker'] as String? ?? '';
      if (marker.isEmpty) return entries;
    }
    throw StateError('无法核对完整临时目录');
  }

  @override
  Future<String> mkdir(String parent, String name) async {
    final result = await _request('/adrive/v2/file/createWithFolders', {
      'drive_id': account,
      'parent_file_id': parent,
      'type': 'folder',
      'name': name,
      'check_name_mode': 'refuse',
    });
    return driveId(result['file_id']);
  }

  Future<Map> _batch(
    String path,
    Map<String, Object?> body, {
    String? shareToken,
  }) async {
    final result = await _request('/adrive/v2/batch', {
      'resource': 'file',
      'requests': [
        {
          'id': '0',
          'method': 'POST',
          'url': path,
          'headers': {'Content-Type': 'application/json'},
          'body': body,
        },
      ],
    }, shareToken: shareToken);
    final row = (result['responses'] as List).single;
    final status = row['status'] as int;
    if (status < 200 || status >= 300 || row['body']?['code'] != null) {
      throw StateError('阿里云盘未完成文件操作');
    }
    return row['body'] as Map? ?? {};
  }

  Future<String> copy(String folder, AliShare share, AliShareFile file) async {
    final result = await _batch('/file/copy', {
      'file_id': file.id,
      'share_id': share.id,
      'auto_rename': true,
      'to_parent_file_id': folder,
      'to_drive_id': account,
    }, shareToken: await _api._shareToken(share));
    if (result['exist'] == true ||
        result['drive_id'] != null && result['drive_id'] != account) {
      throw StateError('无法确认新副本');
    }
    return driveId(result['file_id']);
  }

  @override
  Future<void> trash(String fileId) async {
    await _batch('/recyclebin/trash', {'drive_id': account, 'file_id': fileId});
  }

  Future<Uri?> _original(String id) async {
    final data = await _request('/v2/file/get_download_url', {
      'drive_id': account,
      'file_id': id,
      'expire_sec': 14400,
    });
    final uri = _aliMedia(data['url'] ?? data['download_url']);
    if (uri == null) return null;
    await _api._probeFile(uri);
    return uri;
  }

  Future<CozyPlayback?> play(String id) async {
    final results = await (
      _original(id).onError((Object _, StackTrace _) => null),
      _request('/v2/file/get_video_preview_play_info', {
        'drive_id': account,
        'file_id': id,
        'category': 'live_transcoding',
        'url_expire_sec': 14400,
      }).then(_aliStreams).onError((Object _, StackTrace _) => <String, Uri>{}),
    ).wait;
    return drivePlayback(results.$1, results.$2, _aliHeaders);
  }
}

const _aliHeaders = {'Referer': 'https://www.alipan.com/'};

Uri? _aliMedia(Object? raw) {
  if (raw is! String) return null;
  final uri = Uri.tryParse(raw);
  if (uri == null ||
      uri.scheme != 'https' ||
      uri.userInfo.isNotEmpty ||
      uri.hasPort ||
      ![
        '.aliyundrive.com',
        '.alipan.com',
        '.aliyuncs.com',
        '.aliyundrive.net',
      ].any(uri.host.endsWith)) {
    return null;
  }
  return uri;
}

Map<String, Uri> _aliStreams(Map result) {
  final rows = result['video_preview_play_info']?['live_transcoding_task_list'];
  if (rows is! List) return {};
  final streams = <({int height, String name, Uri uri})>[];
  for (final row in rows.whereType<Map>()) {
    if (row['status'] != null && row['status'] != 'finished') continue;
    final url = _aliMedia(row['url']);
    if (url == null) continue;
    final h = int.tryParse('${row['template_height'] ?? row['height']}') ?? 0;
    final label = h > 0 ? '${h}p' : '${row['template_id'] ?? "转码"}';
    streams.add((height: h, name: label, uri: url));
  }
  streams.sort((a, b) => b.height.compareTo(a.height));
  return {for (final entry in streams) entry.name: entry.uri};
}
