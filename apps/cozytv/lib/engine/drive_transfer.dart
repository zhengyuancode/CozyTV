import 'dart:async';
import 'dart:convert';
import 'dart:math';

import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

import 'cloud_index.dart';
import 'cloud_media.dart';
import 'drive_session.dart';
import 'quark_share.dart' show DriveOriginalStream;
import 'models.dart';
import 'public_share.dart';
import 'media_probe.dart';

/// Only a confirmed single-file copy in a newly created, random directory
/// qualifies for reuse or cleanup. A lost POST response is never retried.
class DriveTransfer {
  DriveTransfer(
    this.session,
    this.prefs, {
    this.probeClient,
    this.readMount,
    this.now = DateTime.now,
  });
  final http.Client? probeClient;
  final Future<String?> Function()? readMount;
  DriveOriginalStream? _mounted;
  bool serves(Uri uri) => _mounted?.address == uri;
  final DriveSession session;
  final SharedPreferences prefs;
  final DateTime Function() now;
  bool get uc => session.provider == CozyCloudProvider.uc;
  String get _prefix => '${session.scope}.copy.';
  static final _busy = <String>{};
  static final _active = <String, int>{};
  String? _playing;
  final _played = <String>{};
  Set<String> get played => Set.unmodifiable(_played);
  bool _closed = false;
  bool? get enabled => prefs.getBool('${session.scope}.auto');
  Future<void> enable(bool value) async {
    if (!await prefs.setBool('${session.scope}.auto', value)) {
      throw const DriveProblem('无法保存自动转存设置');
    }
  }

  void release() {
    unawaited(_mounted?.close());
    _mounted = null;
    final key = _playing;
    if (key != null) {
      if ((_active[key] ?? 0) <= 1) {
        _active.remove(key);
      } else {
        _active[key] = _active[key]! - 1;
      }
    }
    _playing = null;
  }

  void close() {
    _closed = true;
    release();
  }

  void _check() {
    if (_closed || enabled != true) throw const DriveProblem('未开启自动转存或已退出播放');
  }

  String _id(Object? raw) {
    if ((raw is String || raw is int) &&
        RegExp(r'^[a-zA-Z0-9_-]{1,128}$').hasMatch('$raw') &&
        !{'0', '-1', 'null'}.contains('$raw')) {
      return '$raw';
    }
    throw const DriveProblem('网盘未返回有效文件标识');
  }

  static final _batch = RegExp(r'^CozyTV_play_[a-f0-9]{24}$');
  String _name(Map row) => '${row[uc ? "file_name" : "server_filename"] ?? ""}';
  String _fid(Map row) => _id(row[uc ? 'fid' : 'fs_id']);
  bool _dir(Map row) => uc ? row['dir'] == true : row['isdir'] == 1;
  bool _file(Map row) => uc ? row['dir'] == false : row['isdir'] == 0;

  Future<List<Map>> _list(String parent, {int page = 1}) async {
    final data = await session.call(
      'list',
      query: uc
          ? {
              'pdir_fid': parent,
              '_page': '$page',
              '_size': '100',
              '_sort': 'file_type:asc,updated_at:desc',
            }
          : {
              'dir': parent,
              'page': '$page',
              'num': '100',
              'order': 'time',
              'desc': '1',
            },
    );
    final rows = data['list'];
    if (rows is! List || rows.any((r) => r is! Map)) {
      throw const DriveProblem('网盘目录无法核对');
    }
    return rows.cast<Map>();
  }

  Future<void> _verifyFolder(Map record, {int retries = 0}) async {
    final batch = record['batch'];
    if (record['scope'] != session.scope ||
        batch is! String ||
        !_batch.hasMatch(batch)) {
      throw const DriveProblem('无法确认临时目录归属');
    }
    for (int page = 1; page <= 10; page++) {
      final list = await _list(uc ? '0' : '/', page: page);
      for (final row in list) {
        if (_name(row) == batch &&
            _dir(row) &&
            _fid(row) == record['folder'] &&
            (uc
                ? (row['pdir_fid'] == null || row['pdir_fid'] == '0')
                : row['path'] == '/$batch')) {
          return;
        }
      }
      if (list.length < 100) break;
    }
    if (retries > 0) {
      await Future<void>.delayed(const Duration(milliseconds: 450));
      _check();
      return _verifyFolder(record, retries: retries - 1);
    }
    throw const DriveProblem('临时目录已改变，已停止操作');
  }

  Future<List<Map>> _contents(Map record) =>
      _list(uc ? _id(record['folder']) : '/${record["batch"]}');
  Future<Map> _verify(Map record, {bool wait = false}) async {
    final fid = _id(record['copy']);
    for (int i = 0; ; i++) {
      final rows = await _contents(record);
      if (rows.isEmpty && wait && i < 3) {
        await Future<void>.delayed(Duration(milliseconds: 350 << i));
        continue;
      }
      if (rows.length == 1) {
        final row = rows.single;
        final name = _name(row);
        if (_file(row) &&
            _fid(row) == fid &&
            driveHash(name) == record['name'] &&
            !name.contains(RegExp(r'[/\\\x00-\x1f]')) &&
            name != '.' &&
            name != '..' &&
            (record['size'] == 0 ||
                int.tryParse('${row["size"]}') == record['size']) &&
            (uc
                ? row['pdir_fid'] == record['folder']
                : row['path'] == '/${record["batch"]}/$name')) {
          return row;
        }
      }
      throw const DriveProblem('无法核实临时副本，请检查网盘中的 CozyTV_play_ 目录');
    }
  }

  Future<void> _store(String key, Map record) async {
    if (!await prefs.setString(key, jsonEncode(record))) {
      throw const DriveProblem('保存临时文件记录失败');
    }
  }

  Future<Map<String, Object>> _authorization(DriveSelection f) async {
    final id = f.share.url.pathSegments.last;
    if (uc) {
      final auth = await session.call(
        'token',
        body: {'pwd_id': id, 'passcode': f.share.code},
      );
      final token = auth['stoken'];
      if (token is! String || token.isEmpty) {
        throw const DriveProblem('UC 分享授权失败');
      }
      final data = await session.call(
        'detail',
        query: {
          'pwd_id': id,
          'stoken': token,
          'pdir_fid': f.folder,
          '_page': '${f.page}',
          '_size': '50',
        },
      );
      final rows = data['list'];
      if (rows is! List) throw const DriveProblem('UC 分享目录无法核实');
      final item = rows
          .whereType<Map>()
          .where((r) => r['fid'] == f.id && _name(r) == f.name && _file(r))
          .firstOrNull;
      final ft = item?['share_fid_token'];
      if (ft is! String ||
          ft.isEmpty ||
          (f.size > 0 && item?['size'] != f.size)) {
        throw const DriveProblem('UC 分享文件已变化，请重新选择');
      }
      return {
        'fid_list': [f.id],
        'fid_token_list': [ft],
        'pwd_id': id,
        'stoken': token,
        'pdir_fid': f.folder,
        'scene': 'link',
      };
    }
    if (int.tryParse(f.id) == null || f.owner == null || f.shareId == null) {
      throw const DriveProblem('缺少百度分享信息');
    }
    var key = '';
    if (f.share.code.isNotEmpty) {
      final auth = await session.call(
        'verify',
        query: {'surl': id.substring(1)},
        body: {'pwd': f.share.code},
      );
      if (auth['randsk'] is! String || auth['randsk'].isEmpty) {
        throw const DriveProblem('百度提取码验证失败');
      }
      key = Uri.decodeComponent(auth['randsk']);
    }
    return {'fsidlist': '[${f.id}]', 'sekey': key};
  }

  Future<String> _save(
    DriveSelection f,
    Map<String, Object> auth,
    Map record,
    String key,
  ) async {
    final result = await session.call(
      'save',
      query: uc
          ? {}
          : {
              'shareid': f.shareId!,
              'from': f.owner!,
              'ondup': 'fail',
              'async': '0',
            },
      body: {
        ...auth,
        if (uc)
          'to_pdir_fid': record['folder']
        else
          'path': '/${record["batch"]}',
      },
    );
    if (!uc) {
      final rows = result['extra']?['list'];
      if (rows is List && rows.length == 1 && rows.single is Map) {
        final dest = rows.single;
        if (dest['from_fs_id'] != null && '${dest["from_fs_id"]}' != f.id) {
          throw const DriveProblem('转存来源不匹配');
        }
        if (dest['to'] != null &&
            dest['to'] != '/${record["batch"]}/${f.name}') {
          throw const DriveProblem('百度转存目标不匹配');
        }
        return _id(dest['to_fs_id']);
      }
      throw const DriveProblem('百度未确认转存结果，请在网盘检查临时目录');
    }
    record['task'] = _id(result['task_id']);
    await _store(key, record);
    return _finish(record);
  }

  Future<String> _finish(Map record) async {
    for (int i = 0; i < 12; i++) {
      if (i > 0) await Future<void>.delayed(const Duration(milliseconds: 550));
      final result = await session.call(
        'task',
        query: {'task_id': _id(record['task']), 'retry_index': '$i'},
      );
      if (result['task_id'] != null && result['task_id'] != record['task']) {
        break;
      }
      if ('${result["status"]}' == '2') {
        final ids = result['save_as']?['save_as_top_fids'];
        if (ids is List && ids.length == 1) return _id(ids.single);
        break;
      }
      if (!{'0', '1'}.contains('${result["status"]}')) break;
    }
    throw const DriveProblem('UC 还未确认转存，重试会继续检查同一任务');
  }

  Future<CozyPlayback> play(DriveSelection f) async {
    _check();
    if (session.provider != f.share.provider || !_busy.add(session.scope)) {
      throw const DriveProblem('请等待网盘完成上一项操作');
    }
    final key = '$_prefix${driveHash(jsonEncode([f.share.url.path, f.id]))}';
    try {
      final raw = prefs.getString(key);
      final Map record;
      Map<String, Object>? auth;
      if (raw != null) {
        record = jsonDecode(raw) as Map;
        if (record['name'] != driveHash(f.name) || record['size'] != f.size) {
          throw const DriveProblem('分享文件已变化，请换线');
        }
        await _verifyFolder(record);
        if (record['copy'] == null && uc && record['task'] != null) {
          record['copy'] = await _finish(record);
        }
      } else {
        auth = await _authorization(f);
        final random = Random.secure();
        final batch =
            'CozyTV_play_${List.generate(12, (_) => random.nextInt(256).toRadixString(16).padLeft(2, "0")).join()}';
        _check();
        final created = await session.call(
          'create',
          query: uc ? {} : {'a': 'commit'},
          body: uc
              ? {
                  'pdir_fid': '0',
                  'file_name': batch,
                  'dir_path': '',
                  'dir_init_lock': false,
                }
              : {
                  'path': '/$batch',
                  'isdir': '1',
                  'block_list': '[]',
                  'rtype': '0',
                },
        );
        final folder = _fid(created);
        if (folder == f.id || (!uc && created['path'] != '/$batch')) {
          throw const DriveProblem('无法确认新建目录');
        }
        record = <String, dynamic>{
          'prepared': true,
          'scope': session.scope,
          'batch': batch,
          'folder': folder,
          'name': driveHash(f.name),
          'size': f.size,
          'used': now().millisecondsSinceEpoch,
        };
        await _store(key, record);
        await _verifyFolder(record, retries: 2);
      }
      if (record['prepared'] == true &&
          record['copy'] == null &&
          record['task'] == null) {
        auth ??= await _authorization(f);
        if ((await _contents(record)).isNotEmpty) {
          throw const DriveProblem('转存目录非空，已停止操作');
        }
        _check();
        // Persist the boundary before sending a non-idempotent request.
        record.remove('prepared');
        await _store(key, record);
        _check();
        record['copy'] = await _save(f, auth, record, key);
      }
      if (record['copy'] == null) {
        throw const DriveProblem('上次转存结果未知，已停止重复提交，请检查网盘临时目录');
      }
      final id = _id(record['copy']);
      if (id == f.id || id == record['folder']) {
        throw const DriveProblem('副本标识异常');
      }
      record['used'] = now().millisecondsSinceEpoch;
      await _store(key, record);
      await _verify(record, wait: true);
      _check();
      release();
      _playing = key;
      _played.add(key);
      _active[key] = (_active[key] ?? 0) + 1;
      try {
        final media = await _media(
          id,
          f.size,
          record['folder'] as String,
          f.name,
          record['batch'] as String,
        );
        _check();
        return media;
      } catch (_) {
        release();
        rethrow;
      }
    } finally {
      _busy.remove(session.scope);
    }
  }

  Future<CozyPlayback> _media(
    String id,
    int size,
    String folder,
    String name,
    String batch,
  ) async {
    bool allowed(Uri u) => allowsCloudMedia(session.provider, u);
    final headers = {
      'Referer': 'https://${session.provider.host}/',
      'User-Agent': 'Mozilla/5.0',
    };
    try {
      final response = await session.call(
        'original',
        query: uc
            ? {}
            : {'method': 'filemetas', 'fsids': '[$id]', 'dlink': '1'},
        body: uc
            ? {
                'fids': [id],
              }
            : null,
      );
      final files = response['list'];
      if (files is List) {
        for (final row in files.whereType<Map>()) {
          if (_fid(row) != id || !_granted(row)) continue;
          final url = Uri.tryParse('${row[uc ? "download_url" : "dlink"]}');
          if (url == null || !allowed(url)) continue;
          final original = CozyPlayback(
            url,
            headers: headers,
            kind: CozyPlaybackKind.originalFile,
          );
          final probe = CozyMediaProbe(client: probeClient);
          try {
            await probe.check(
              original,
              allowsAddress: allowed,
              requireFileRange: true,
              expectedSize: size,
              timeout: const Duration(seconds: 9),
            );
            return original;
          } finally {
            probe.close();
          }
        }
      }
    } catch (_) {
      if (!uc) throw const DriveProblem('百度已转存，原文件暂不可读取，可重试或换线');
    }
    if (!uc) throw const DriveProblem('百度已转存，未提供原画地址');
    _check();
    if (readMount != null && size > 0) {
      try {
        final config = await readMount!();
        if (config != null && !_closed && enabled == true) {
          final stream = await DriveOriginalStream.openUc(
            config,
            batch,
            name,
            size,
            upstream: probeClient,
          );
          if (!_closed && enabled == true) {
            _mounted = stream;
            return CozyPlayback(
              stream.address,
              kind: CozyPlaybackKind.originalFile,
              renditions: {'挂载原画': stream.address},
            );
          }
          await stream.close();
        }
      } catch (_) {
        // The read-only mount must never block the ordinary playback route.
      }
      _check();
    }
    final choices = <int, Uri>{};
    final data = await session.call(
      'play',
      body: {
        'fid': id,
        'resolutions': 'low,normal,high,super,2k,4k',
        'supports': 'fmp4,m3u8',
      },
    );
    final entries = data['video_list'];
    if (entries is List && _granted(data)) {
      for (final row in entries.whereType<Map>()) {
        final info = row['video_info'] ?? row;
        if (info is! Map ||
            !_granted(row) ||
            !_granted(info) ||
            [
              row['fid'],
              info['fid'],
              data['fid'],
            ].any((v) => v != null && v != id)) {
          continue;
        }
        final url = Uri.tryParse('${info["url"] ?? info["play_url"]}');
        final height = int.tryParse('${info["height"]}') ?? 0;
        final seconds = double.tryParse('${info["duration"]}');
        if (url == null ||
            !allowed(url) ||
            (seconds != null && seconds > 0 && seconds <= 150)) {
          continue;
        }
        choices.putIfAbsent(height, () => url);
      }
    }
    if (choices.isEmpty) throw const DriveProblem('UC 已转存，未取得可用的完整视频');
    return _ordered(choices, headers);
  }

  CozyPlayback _ordered(Map<int, Uri> choices, Map<String, String> headers) {
    final ordered = {
      for (final h in choices.keys.toList()..sort((a, b) => b.compareTo(a)))
        h == 0 ? '转码' : '${h}p': choices[h]!,
    };
    return CozyPlayback(
      ordered.values.first,
      headers: headers,
      renditions: ordered,
    );
  }

  static bool _granted(Map data) => [
    'accessable',
    'accessible',
    'success',
    'finish',
  ].every((k) => !{'false', '0'}.contains('${data[k]}'.toLowerCase()));

  Future<void> clean({
    bool expiredOnly = true,
    Set<String> released = const {},
  }) async {
    if (!_busy.add(session.scope)) {
      throw const DriveProblem('网盘正在处理播放请求，请稍后再清理');
    }
    try {
      DriveProblem? skipped;
      for (final key
          in prefs.getKeys().where((k) => k.startsWith(_prefix)).toList()) {
        if (_closed || _active.containsKey(key)) continue;
        try {
          final record = jsonDecode(prefs.getString(key)!) as Map;
          if (expiredOnly &&
              (enabled != true ||
                  !released.contains(key) &&
                      record['used'] >
                          now()
                              .subtract(const Duration(hours: 24))
                              .millisecondsSinceEpoch)) {
            continue;
          }
          await _verifyFolder(record);
          final rows = await _contents(record);
          if (rows.isNotEmpty) {
            if (record['copy'] == null) throw const DriveProblem('转存结果未确认，未清理');
            final row = await _verify(record);
            if (_closed) return;
            await _delete(_fid(row), row['path']);
          } else if (record['task'] != null && record['copy'] == null) {
            continue;
          }
          if (_closed) return;
          await _verifyFolder(record);
          if ((await _contents(record)).isNotEmpty) continue;
          await _delete(_id(record['folder']), '/${record["batch"]}');
          await prefs.remove(key);
        } on DriveProblem catch (e) {
          skipped ??= e;
        }
      }
      if (skipped != null) throw skipped;
    } finally {
      _busy.remove(session.scope);
    }
  }

  Future<void> _delete(String id, Object? path) async {
    final response = await session.call(
      'delete',
      query: uc ? {} : {'opera': 'delete', 'async': '0'},
      body: uc
          ? {
              'action_type': 2,
              'filelist': [id],
              'exclude_fids': <String>[],
            }
          : {
              'filelist': jsonEncode([path]),
            },
    );
    if (!uc &&
        response['info'] is List &&
        (response['info'] as List).any((v) => v['errno'] != 0)) {
      throw const DriveProblem('百度未确认清理结果');
    }
  }
}
