import 'dart:convert';

import 'package:http/http.dart' as http;

import 'cloud_index.dart';
import 'cloud_transfer.dart';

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
    final (status, bytes) = await readCloudResponse(
      client,
      'GET',
      Uri.https('pan.quark.cn', '/account/info', {
        'fr': 'pc',
        'platform': 'pc',
      }),
      headers: headers,
      timeout: const Duration(seconds: 6),
    );
    final result = jsonDecode(utf8.decode(bytes));
    if (status != 200 || result is! Map || result['data'] is! Map) {
      throw StateError('无法核对夸克账号');
    }
    return QuarkDrive._(client, headers, driveId(result['data']['uid']));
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
    final result = jsonDecode(utf8.decode(bytes));
    if (status != 200 || result is! Map || result['code'] != 0) {
      throw StateError('夸克未完成临时播放操作');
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
        entries.add((
          id: driveId(item['fid']),
          name: item['file_name'] as String,
          folder: item['dir'] as bool,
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
    String fileToken,
  ) async {
    final result = await _call(
      'share/sharepage/save',
      body: {
        'fid_list': [file],
        'fid_token_list': [fileToken],
        'to_pdir_fid': folder,
        'pwd_id': share,
        'stoken': token,
        'pdir_fid': '0',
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
      final files = data['save_as']?['save_as_top_fids'];
      if (files is List && files.length == 1) return driveId(files.single);
    }
    throw StateError('夸克未确认转存完成');
  }

  Future<Map> streams(String id) async {
    final result = await _call(
      'file/v2/play',
      body: {
        'fid': id,
        'resolutions': 'normal,low,high,super,2k,4k',
        'supports': 'fmp4',
      },
    );
    return result['data'] as Map;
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
      if (progress['data']?['status'] == 1) return;
    }
    throw StateError('夸克尚未确认清理完成');
  }
}
