import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:http/http.dart' as http;

import 'cloud_index.dart';
import 'cloud_transfer.dart';
import 'quark_login.dart';

class QuarkDriveFailure implements Exception {
  const QuarkDriveFailure(this.path, this.status, this.code);
  final String path;
  final int status;
  final int? code;

  @override
  String toString() {
    if (path == 'file/v2/play/project' && status == 400 && code == 14018) {
      return '夸克未接受备用转码请求（14018），请稍后再试或换线';
    }
    final action = switch (path) {
      'account/info' => '核对账号',
      'file/sort' => '读取临时目录',
      'file' => '创建临时目录',
      'share/sharepage/save' || 'task' => '临时转存',
      _ => '获取网盘视频',
    };
    return '夸克$action失败（HTTP $status${code == null ? "" : "，代码 $code"}）';
  }
}

class QuarkDrive implements TemporaryDrive {
  QuarkDrive._(this._client, this._headers, this.account);
  final http.Client _client;
  final Map<String, String> _headers;
  @override
  final String account;
  @override
  CozyCloudProvider get provider => CozyCloudProvider.quark;
  @override
  String get root => '0';

  static Future<QuarkDrive> open(
    http.Client client,
    Map<String, String> headers,
  ) async {
    final cookie = headers['Cookie']!;
    final profile = await CozyQuarkLogin(client).account(cookie);
    if (profile == null) {
      throw const QuarkDriveFailure('account/info', 401, null);
    }
    // Nicknames are not unique. Scope consent to this login if no UID exists.
    final account = profile.uid == null
        ? 'session_${sha256.convert(utf8.encode(cookie))}'
        : driveId(profile.uid);
    return QuarkDrive._(client, headers, account);
  }

  Future<Map> _call(
    String path, {
    Map<String, String> query = const {},
    Map? body,
  }) async {
    final (status, bytes) = await readCloudResponse(
      _client,
      body == null ? 'GET' : 'POST',
      Uri.https('drive-pc.quark.cn', '/1/clouddrive/$path', {
        'pr': 'ucpro',
        'fr': 'pc',
        'uc_param_str': '',
        ...query,
      }),
      headers: {
        ..._headers,
        'Origin': 'https://pan.quark.cn',
        if (body != null) 'Content-Type': 'application/json',
      },
      body: body == null ? null : jsonEncode(body),
      timeout: const Duration(seconds: 7),
    );
    final dynamic result;
    try {
      result = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw QuarkDriveFailure(path, status, null);
    }
    final code = result is Map ? int.tryParse('${result['code']}') : null;
    if (status != 200 || result is! Map || code != 0) {
      throw QuarkDriveFailure(path, status, code);
    }
    return result;
  }

  @override
  Future<List<DriveEntry>> list(String parent) async {
    final entries = <DriveEntry>[];
    for (var page = 1; page <= 10; page++) {
      final response = await _call(
        'file/sort',
        query: {
          'pdir_fid': parent,
          '_page': '$page',
          '_size': '100',
          '_fetch_total': '1',
          '_sort': 'file_type:asc,updated_at:desc',
        },
      );
      final rows = response['data']['list'] as List;
      for (final item in rows) {
        if (item['pdir_fid'] != null && '${item['pdir_fid']}' != parent) {
          throw StateError('夸克临时目录不一致');
        }
        entries.add((
          id: driveId(item['fid']),
          name: item['file_name'] as String,
          folder: item['dir'] as bool,
          size: int.tryParse('${item['size']}'),
        ));
      }
      final total = int.tryParse('${response['metadata']?['_total']}');
      if (total == null ? rows.length < 100 : entries.length >= total) {
        return entries;
      }
      if (rows.isEmpty) break;
    }
    throw StateError('无法核对完整临时目录');
  }

  @override
  Future<String> mkdir(String parent, String name) async {
    final result = await _call(
      'file',
      body: {
        'pdir_fid': parent,
        'file_name': name,
        'dir_path': '',
        'dir_init_lock': false,
      },
    );
    return driveId(result['data']['fid']);
  }

  Future<String> save(
    String folder,
    String share,
    String token,
    String file,
    String fileToken, {
    required String parent,
  }) async {
    final result = await _call(
      'share/sharepage/save',
      body: {
        'fid_list': [file],
        'fid_token_list': [fileToken],
        'to_pdir_fid': folder,
        'pwd_id': share,
        'stoken': token,
        'pdir_fid': parent,
        'scene': 'link',
      },
    );
    final task = driveId(result['data']['task_id']);
    final clock = Stopwatch()..start();
    for (var i = 0; i < 10 && clock.elapsed.inSeconds < 10; i++) {
      if (i > 0) await Future<void>.delayed(const Duration(milliseconds: 600));
      final progress = await _call(
        'task',
        query: {'task_id': task, 'retry_index': '$i'},
      );
      final data = progress['data'] as Map;
      if (data['task_id'] != null && '${data['task_id']}' != task) {
        throw StateError('转存任务不一致');
      }
      if (data['status'] != null) {
        final state = '${data['status']}';
        if (state == '3' || state == '4') throw StateError('转存未完成');
        if (state != '2') continue;
      }
      final target = data['save_as']?['to_pdir_fid'];
      if (target != null && '$target' != folder) throw StateError('转存目录不一致');
      final files = data['save_as']?['save_as_top_fids'];
      if (files is List && files.length == 1) return driveId(files.single);
    }
    throw StateError('夸克未确认转存完成');
  }

  Future<Map> streams(String id, {bool project = false}) async {
    final result = await _call(
      project ? 'file/v2/play/project' : 'file/v2/play',
      body: {
        'fid': id,
        'resolutions': 'normal,low,high,super,2k,4k',
        'supports': project ? 'fmp4_av,m3u8,dolby_vision' : 'fmp4',
      },
    );
    return result['data'] as Map? ?? const {};
  }

  @override
  Future<void> trash(String fileId) async {
    final result = await _call(
      'file/delete',
      body: {
        'action_type': 2,
        'filelist': [fileId],
        'exclude_fids': [],
      },
    );
    final task = result['data']?['task_id'];
    if (task == null) return;
    for (var i = 0; i < 4; i++) {
      await Future<void>.delayed(const Duration(milliseconds: 400));
      final progress = await _call(
        'task',
        query: {'task_id': driveId(task), 'retry_index': '$i'},
      );
      if ('${progress['data']?['status']}' == '2') return;
    }
    throw StateError('夸克尚未确认清理完成');
  }
}
