part of 'quark_share.dart';

bool isQuarkExcerpt(Duration? actual, Duration? expected) =>
    actual != null &&
    actual > Duration.zero &&
    expected != null &&
    expected > const Duration(minutes: 4) &&
    actual <= const Duration(seconds: 150) &&
    expected - actual > const Duration(seconds: 30);

// One parser for account checks and playback. Only generated labels and
// fixed rejection reasons can appear in the report, never a provider URL.
class _QuarkTiers {
  final streams = <({Uri url, String label, int rank})>[];
  final denied = <String>{};
  final deniedHd = <String>{};
  final reasons = <String>{};
  String get summary => {
    for (final stream in streams) stream.label,
    if (denied.isNotEmpty) '未开放 ${denied.join("、")}',
    ...reasons,
  }.join('，');

  _QuarkTiers(dynamic data, String id, Duration? expected) {
    if (data is! Map || !CozyQuarkShare._allowed(data, id)) {
      reasons.add('文件不可用');
      return;
    }
    final rows = data['video_list'];
    if (rows is! List || rows.isEmpty) {
      reasons.add(rows is List ? '无档位' : '未识别画质列表');
      return;
    }
    for (final item in rows.whereType<Map>()) {
      final info = item['video_info'] is Map ? item['video_info'] as Map : item;
      if ((item['fid'] != null && item['fid'] != id) ||
          (info['fid'] != null && info['fid'] != id)) {
        reasons.add('文件标识不符');
        continue;
      }
      final (label, rank) = CozyQuarkShare._quality(
        item,
        info,
        '转码 ${streams.length + 1}',
      );
      if (!CozyQuarkShare._allowed(item, id) ||
          !CozyQuarkShare._allowed(info, id)) {
        denied.add(label);
        if (rank >= 720) deniedHd.add(label);
        continue;
      }
      Uri? uri;
      var reason = '无地址';
      for (final raw in [
        info['url'],
        info['play_url'],
        if (!identical(info, item)) item['play_url'],
      ]) {
        if (raw is! String || raw.trim().isEmpty) continue;
        var link = Uri.tryParse(raw.trim());
        if (link == null ||
            !link.hasAuthority ||
            link.hasPort ||
            link.userInfo.isNotEmpty ||
            link.hasFragment) {
          reason = '地址格式异常';
          continue;
        }
        // Some players accept cleartext CDN links. Only try an HTTPS upgrade
        // on the exact same allowlisted origin, with no cleartext fallback.
        if (link.scheme == 'http' || link.scheme.isEmpty) {
          link = link.replace(scheme: 'https');
        }
        if (!allowsCloudMedia(CozyCloudProvider.quark, link)) {
          final host = link.host;
          reason = host.endsWith('.drive.quark.cn')
              ? (host.startsWith('video-preview-') ? '预览域名' : '未识别网盘节点')
              : host.endsWith('.quark.cn')
              ? '未识别夸克节点'
              : '地址未通过校验';
          continue;
        }
        uri = link;
        break;
      }
      if (uri == null) {
        reasons.add('$label $reason');
        continue;
      }
      final duration =
          CozyQuarkShare._fileDuration(info) ??
          CozyQuarkShare._fileDuration(item);
      if (isQuarkExcerpt(duration, expected)) {
        reasons.add('$label 仅预览');
        continue;
      }
      streams.add((url: uri, label: label, rank: rank));
    }
    if (summary.isEmpty) reasons.add('未识别档位');
  }
}

/// One account, one active playback. All mutations use a fixed Quark host.
/// The session cookie and signed playback URLs never enter the cleanup record.
class QuarkTemporaryDrive {
  QuarkTemporaryDrive(
    this._cookie, {
    required this.read,
    required this.write,
    http.Client? client,
    this.now = DateTime.now,
    this.onMaintenanceNeeded,
  }) : _client = client ?? http.Client();
  final String _cookie;
  final http.Client _client;
  final Future<String?> Function(String key) read;
  final Future<void> Function(String key, String? value) write;
  String? _key;
  RandomAccessFile? _lock;
  static final _busy = <String>{};
  String? _savedId;
  Uri? _copyLink;
  List<String> _copyGrants = const [];
  String? _sourcePixels;
  String? get sourcePixels => _sourcePixels;
  bool _viaMount = false;
  bool get viaMount => _viaMount;
  bool _mountFailed = false;
  bool get mountFailed => _mountFailed;
  String? _denied;
  String? get deniedTiers => _denied;

  Future<String?> _mountConfig() async =>
      read('${_key ?? await _account()}.mount');
  Future<bool> hasMount() async => await _mountConfig() != null;
  Future<void> setMount(QuarkMount? mount) async =>
      write('${_key ?? await _account()}.mount', mount?._encode());

  Future<Uri?> _mountedOriginal(String id) async {
    final record = _copy!;
    final size = record['size'];
    if (record['fid'] != id ||
        record['batch'] == null ||
        size is! int ||
        size <= 0) {
      return null;
    }
    final config = await _mountConfig();
    if (config == null || _disposed) return null;
    _progress?.call('正在核对挂载原画…');
    final mount = QuarkMount._decode(config);
    final url = mount._file(record['batch'], record['name']);
    final candidate = await _QuarkFileStream.open(
      _client,
      url,
      null,
      dav: (mount: mount, size: size),
    );
    final probe = CozyMediaProbe();
    try {
      await probe.check(
        CozyPlayback(candidate.address),
        timeout: const Duration(seconds: 8),
        allowsAddress: (address) => address == candidate.address,
        requireFileRange: true,
        expectedSize: size,
      );
      if (_disposed) return null;
      await _stream?.close();
      _stream = candidate;
      _viaMount = true;
      return candidate.address;
    } finally {
      probe.close();
      if (!identical(candidate, _stream)) await candidate.close();
    }
  }

  Map? _copy;
  int? get originalBytes => _copy?['size'] as int?;
  _QuarkFileStream? _stream;
  final _renditionStreams = <_QuarkFileStream>[];

  Future<void> _closeRenditions() async {
    final old = _renditionStreams.toList();
    _renditionStreams.clear();
    await Future.wait(old.map((stream) => stream.close()));
  }

  static const _projectFormat = 'fmp4_av,m3u8,dolby_vision';
  bool _projectUnavailable = false;
  QuarkShareError? _limitedOriginal;
  String? _source;
  bool _disposed = false;
  void Function(String)? _progress;
  final DateTime Function() now;
  final void Function()? onMaintenanceNeeded;
  final _records = <Map>[];
  static const retention = Duration(hours: 24);
  static const capacity = 2;

  Future<void> _loadRecords() async {
    final raw = await read(_key!);
    _records.clear();
    if (raw == null) return;
    final decoded = jsonDecode(raw);
    // Pre-cache versions persisted one cleanup intent without a share key.
    _records.addAll(decoded is Map ? [decoded] : (decoded as List).cast<Map>());
    if (_records.any((r) => r['account'] != _key)) {
      _records.clear();
      throw const QuarkShareError('无法验证临时文件归属');
    }
  }

  Future<void> _persist() async {
    if (_lock == null) throw StateError('临时目录未锁定');
    await write(_key!, _records.isEmpty ? null : jsonEncode(_records));
  }

  Future<void> _drop(Map record) async {
    _records.remove(record);
    await _persist();
  }

  Future<void> _touch(Map record) async {
    record.remove('released');
    record['used'] = now().millisecondsSinceEpoch;
    _records.remove(record);
    _records.insert(0, record);
    await _persist();
  }

  bool _candidate(Map record) =>
      record['identity'] != null &&
      record['used'] is int &&
      record['emptyOnly'] != true &&
      record['protected'] != true &&
      record['deleteSubmitted'] != true &&
      record['task'] != null;

  Iterable<Map> _due() sync* {
    final cutoff = now().subtract(retention).millisecondsSinceEpoch;
    var retained = 0;
    for (final r in _records) {
      if (r['protected'] == true) continue;
      if (_candidate(r) &&
          r['released'] != true &&
          r['used'] > cutoff &&
          retained++ < capacity) {
        continue;
      }
      yield r;
    }
  }

  bool _uhdSource = false;
  bool _usedProject = false;
  bool get canTryProject =>
      _savedId != null && !_usedProject && !_projectUnavailable && !_disposed;

  bool get sessionOnly =>
      _key?.startsWith('cozytv.quark.temp.session.') ?? false;

  Future<String> _account() async {
    // Use the exact same first-party request and success criteria as QR login.
    // This wrapper borrows _client. Its lifetime is owned by this drive.
    final ({String? uid})? profile;
    try {
      profile = await CozyQuarkLogin(_client).account(_cookie);
    } on FormatException {
      throw const QuarkShareError('夸克未返回有效账号资料，已暂停转存和清理，请重新登录后再试');
    } on StateError {
      throw const QuarkShareError('夸克账号服务暂不可用，已暂停转存和清理');
    } on TimeoutException {
      throw const QuarkShareError('核对夸克账号超时，请稍后重试');
    } on http.ClientException {
      throw const QuarkShareError('无法连接夸克账号服务，请检查网络后重试');
    }
    if (profile == null) throw const QuarkLoginRequired();
    final uid = profile.uid;
    // Keep existing UID-based permissions and records. When only a nickname
    // is returned, isolate by the exact, server-validated login instead.
    final key = uid != null
        ? 'cozytv.quark.temp.v1.${sha256.convert(utf8.encode(uid))}'
        : 'cozytv.quark.temp.session.${sha256.convert(utf8.encode(_cookie))}';
    if (_key != null && _key != key) {
      throw const QuarkShareError('夸克账号已改变，已暂停操作');
    }
    return _key = key;
  }

  Future<bool?> enabled() async {
    final value = await read('${_key ?? await _account()}.enabled');
    return value == null ? null : value == 'yes';
  }

  Future<void> setEnabled(bool value) async =>
      write('${_key ?? await _account()}.enabled', value ? 'yes' : 'no');

  Future<bool> pending() async => await read(_key ?? await _account()) != null;

  // Also protect files in other running macOS windows. The OS releases the
  // advisory lock if the process dies, allowing cleanup on the next launch.
  Future<void> _acquire() async {
    if (_lock != null) return;
    final key = await _account();
    const busy = QuarkShareError('另一个播放窗口正在使用临时目录，请稍后重试');
    if (!_busy.add(key)) throw busy;
    RandomAccessFile? handle;
    try {
      handle = await File('${Directory.systemTemp.path}/$key.lock')
          .open(mode: FileMode.append);
      await handle.lock(FileLock.exclusive);
      _lock = handle;
    } catch (_) {
      _busy.remove(key);
      await handle?.close();
      throw busy;
    }
  }

  Future<void> _unlock() async {
    final handle = _lock;
    if (handle == null) return;
    _lock = null;
    try {
      await handle.close();
    } finally {
      _busy.remove(_key);
    }
  }

  Future<dynamic> _api(
    String path, {
    Map<String, String> query = const {},
    Map<String, Object>? body,
    void Function(List<String>)? onSetCookies,
    bool nativeMedia = false,
    Duration timeout = const Duration(seconds: 8),
  }) async {
    assert(
      !nativeMedia || path == 'file/download' || path == 'file/v2/play/project',
    );
    final (status, bytes) = await readCloudResponse(
      _client,
      body == null ? 'GET' : 'POST',
      Uri.https(
        path == 'file/v2/play/project' ? 'drive.quark.cn' : 'drive-pc.quark.cn',
        '/1/clouddrive/$path',
        {'pr': 'ucpro', 'fr': 'pc', 'uc_param_str': '', ...query},
      ),
      headers: {
        ...CozyQuarkShare._webHeaders,
        'Origin': 'https://pan.quark.cn',
        'Accept': 'application/json, text/plain, */*',
        if (nativeMedia) ...CozyQuarkShare._driveHeaders,
        'Cookie': onSetCookies == null || path == 'file/sort'
            ? _cookie
            : _QuarkFileStream.forMediaRequest(_cookie),
        if (body != null) 'Content-Type': 'application/json',
      },
      body: body == null ? null : jsonEncode(body),
      onSetCookies: onSetCookies,
      limit: path == 'file/sort' ? 2 * 1024 * 1024 : 512 * 1024,
      timeout: timeout,
    );
    if (status == 401) throw const QuarkLoginRequired();
    final result = CozyQuarkShare._responseMap(bytes);
    final code = int.tryParse('${result?['code']}');
    if (status != 200 || code != 0 || result == null) {
      final action = switch (path) {
        'file/download' => '获取原文件',
        'file/delete' => '清理临时文件',
        'file/v2/play' => '获取普通转码',
        'file/v2/play/project' => '获取备用转码',
        'task' => '查询转存任务',
        'file/sort' => '核对临时目录',
        'file' => '创建临时目录',
        _ => '转存当前视频',
      };
      if (path == 'file/v2/play/project' && status == 400 && code == 14018) {
        _projectUnavailable = true;
        throw const QuarkShareError('夸克未接受备用转码请求（14018）', code: 14018);
      }
      throw QuarkShareError(
        '夸克无法$action（HTTP $status${code == null ? '' : '，接口代码 $code'}）',
        code: code,
      );
    }
    return result['data'];
  }

  static String _id(dynamic value) {
    if (value is! String || value == '0' || value.trim().isEmpty) {
      throw const QuarkShareError('夸克未返回有效文件标识');
    }
    return value;
  }

  Future<List<Map>> _list(
    String parent, {
    String? target,
    void Function(List<String>)? onFileGrants,
  }) async {
    final files = <Map>[];
    for (var page = 1; page <= 30; page++) {
      List<String> grants = const [];
      final data = await _api(
        'file/sort',
        onSetCookies: target == null ? null : (values) => grants = values,
        query: {
          'pdir_fid': parent,
          '_page': '$page',
          '_size': '100',
          '_fetch_total': '1',
          '_fetch_sub_dirs': '0',
          '_sort': 'file_type:asc,file_name:asc',
        },
      );
      if (data is! Map || data['list'] is! List) break;
      final rows = data['list'] as List;
      if (rows.any(
        (r) =>
            r is! Map ||
            r['fid'] == null ||
            r['file_name'] is! String ||
            (r['pdir_fid'] != null && r['pdir_fid'].toString() != parent),
      )) {
        break;
      }
      if (target != null && rows.any((row) => row['fid'] == target)) {
        onFileGrants?.call(grants);
      }
      files.addAll(rows.cast<Map>());
      if (rows.length < 100) return files;
    }
    throw const QuarkShareError('无法完整核对夸克目录，已停止操作');
  }

  Future<String> _folder(
    String parent,
    String name, {
    required bool create,
  }) async {
    final matches = (await _list(parent))
        .where((row) => row['file_name'] == name);
    if (matches.length == 1 && matches.single['dir'] == true) {
      return _id(matches.single['fid']);
    }
    if (!create) throw const _StaleCopy('上次的临时目录已移走或更名');
    if (matches.isNotEmpty || _disposed) {
      throw const QuarkShareError('临时目录已改变，请检查网盘');
    }
    return _createFolder(parent, name);
  }

  Future<String> _createFolder(String parent, String name) async {
    final data = await _api(
      'file',
      body: {
        'pdir_fid': parent,
        'file_name': name,
        'dir_path': '',
        'dir_init_lock': false,
      },
    );
    return _id(data?['fid']);
  }

  Future<String> _directory({required bool create}) async {
    final root = await _folder('0', 'CozyTV', create: create);
    return _folder(root, '临时播放', create: create);
  }

  // Keep task ID until the result has been verified. A crash while waiting
  // must never cause a filename-based deletion.
  Future<String> _finish(Map record) async {
    if (record['fid'] != null) return _id(record['fid']);
    if (record['task'] == null) {
      throw const QuarkShareError('转存结果未知，请核对 CozyTV/临时播放 后移除本机记录。不会按文件名删除。');
    }
    final elapsed = Stopwatch()..start();
    for (var i = 0; i < 32 && elapsed.elapsed.inSeconds < 25; i++) {
      if (i > 0) {
        await Future<void>.delayed(Duration(milliseconds: i < 5 ? 500 : 1000));
      }
      if (_disposed && i > 2) break;
      _progress?.call('正在等待夸克转存完成（${elapsed.elapsed.inSeconds} 秒）…');
      final task = await _api(
        'task',
        query: {'task_id': _id(record['task']), 'retry_index': '$i'},
      );
      if (task is! Map ||
          (task['task_id'] != null &&
              task['task_id'].toString() != record['task'])) {
        break;
      }
      if (task['status'] == 3 || task['status'] == '3') {
        record['emptyOnly'] = true;
        await _persist();
        throw const QuarkShareError('转存没有完成，请检查网盘可用空间和分享权限');
      }
      // The provider can assign a target ID before copying has finished.
      if (task['status'] != null && task['status'].toString() != '2') continue;
      final save = task['save_as'];
      final ids = save is Map ? save['save_as_top_fids'] : null;
      if (ids is List && ids.length == 1) {
        final id = _id(ids.single);
        if (id == record['source'] ||
            id == record['folder'] ||
            (record['before'] as List).contains(id)) {
          break;
        }
        record['fid'] = id;
        await _persist();
        return id;
      }
    }
    throw const QuarkShareError('未确认转存结果，请稍后在网盘账号中检查临时文件');
  }

  bool _matches(Map row, Map record) =>
      row['dir'] == false &&
      row['file_name'] == record['name'] &&
      (record['size'] == null ||
          int.tryParse('${row['size']}') == record['size']);

  // A legacy record points directly to 临时播放. New records must additionally
  // prove ownership of the per-transfer directory, even after a restart.
  Future<bool> _hasBatch(Map record) async {
    final rows = await _list(_id(record['parent']));
    final matches = rows.where(
      (row) =>
          row['fid'] == record['folder'] || row['file_name'] == record['batch'],
    );
    if (matches.isEmpty) return false;
    if (matches.length != 1 ||
        matches.single['dir'] != true ||
        matches.single['file_name'] != record['batch'] ||
        matches.single['fid'] != record['folder']) {
      throw const _StaleCopy('上次的转存目录已改变');
    }
    return true;
  }

  Future<void> _retire(Map record) async {
    // Never submit a folder deletion for old, shared or non-empty folders.
    if (record['batch'] != null &&
        await _hasBatch(record) &&
        (await _list(_id(record['folder']))).isEmpty) {
      await _delete(_id(record['folder']));
    }
    await _drop(record);
  }

  Future<void> _delete(String id) async {
    await _api(
      'file/delete',
      body: {
        'action_type': 2,
        'filelist': [id],
        'exclude_fids': <String>[],
      },
    );
  }

  Future<bool> _checkFolder(Map record) async {
    if (record['account'] != _key || _lock == null) {
      throw const QuarkShareError('无法验证临时文件归属');
    }
    final parent = await _directory(create: false);
    final folder = _id(record['folder']);
    if (record['batch'] == null) {
      if (folder != parent) throw const _StaleCopy('上次的临时目录已更换');
    } else {
      if (parent != record['parent'] ||
          folder == parent ||
          !_batchPattern.hasMatch(record['batch'] as String)) {
        throw const _StaleCopy('上次的转存目录无法核实');
      }
      if (!await _hasBatch(record)) {
        if (record['deleteSubmitted'] == true || record['emptyOnly'] == true) {
          return false;
        }
        throw const _StaleCopy('上次的转存目录已不存在');
      }
    }
    return true;
  }

  Future<void> _cleanup(Map record) async {
    if (!await _checkFolder(record)) return _drop(record);
    if (record['emptyOnly'] == true) return _retire(record);
    final folder = _id(record['folder']);
    final parent = record['parent'] ?? folder;
    final id = await _finish(record);
    final rows = (await _list(folder)).where((r) => r['fid'] == id);
    if (rows.isEmpty && record['deleteSubmitted'] == true) {
      return _retire(record);
    }
    if (rows.isEmpty) throw const _StaleCopy('在原目录找不到上次转存的文件');
    if (rows.length != 1 || !_matches(rows.single, record)) {
      throw const _StaleCopy('上次转存的文件名、大小或类型已改变');
    }
    if (id == folder ||
        id == parent ||
        id == record['source'] ||
        (record['before'] as List).contains(id)) {
      throw const QuarkShareError('无法验证临时文件归属');
    }
    await _delete(id);
    record['deleteSubmitted'] = true;
    await _persist();
    for (var i = 0; i < 3; i++) {
      if (i > 0) await Future<void>.delayed(const Duration(milliseconds: 350));
      if (!(await _list(folder)).any((r) => r['fid'] == id)) {
        return _retire(record);
      }
    }
    throw const QuarkShareError('夸克尚未确认清理完成，将在下次启动时重试');
  }

  // The QR session belongs only on the first-party API. Ask for a fresh
  // scoped media grant. The player sees only our per-file loopback URL.
  Future<Uri?> _nativeOriginal(
    String id,
    int size, {
    void Function(String)? report,
  }) async {
    if (_disposed || size <= 0) return null;
    List<String> grants = const [];
    final data = await _api(
      'file/download',
      nativeMedia: true,
      body: {
        'fids': [id],
      },
      onSetCookies: (values) => grants = values,
      timeout: const Duration(seconds: 5),
    );
    if (data is Map && !CozyQuarkShare._allowed(data, id)) return null;
    final items = switch (data) {
      List entries => entries,
      {'list': final List entries} || {'files': final List entries} => entries,
      Map entry => [entry],
      _ => const [],
    };
    for (final item in items.whereType<Map>()) {
      if (_disposed || item['fid'] != id) continue;
      if (!CozyQuarkShare._allowed(item, id)) {
        report?.call('未获文件授权');
        return null;
      }
      if (item['size'] != null && int.tryParse('${item["size"]}') != size) {
        report?.call('文件大小不符');
        return null;
      }
      final link = CozyQuarkShare._fileLink(item, id);
      if (link == null) {
        report?.call('无受信原文件地址');
        continue;
      }
      return _verifiedOriginal(
        link,
        size,
        grants,
        nativeMedia: true,
        report: report,
      );
    }
    return null;
  }

  Future<Uri?> _verifiedOriginal(
    Uri link,
    int size,
    List<String> grants, {
    bool nativeMedia = false,
    void Function(String)? report,
  }) async {
    final grant = _QuarkFileStream.grantFor(link, grants);
    if (!nativeMedia && grant == null) {
      return (await CozyQuarkShare._checkFileLink(link, size, _client))?.url;
    }
    final candidate = await _QuarkFileStream.open(
      _client,
      link,
      grant,
      nativeMedia: nativeMedia,
      originalSize: size,
    );
    final probe = CozyMediaProbe();
    try {
      await probe.check(
        CozyPlayback(candidate.address),
        timeout: const Duration(seconds: 6),
        allowsAddress: (address) => address == candidate.address,
        requireFileRange: true,
        expectedSize: size,
      );
      if (_disposed) return null;
      _renditionStreams.add(candidate);
      return candidate.address;
    } on StateError catch (error) {
      final status = RegExp(r'HTTP [0-9]{3}').firstMatch(error.message)?[0];
      report?.call('原画分段 ${status ?? "读取失败"}');
      return null;
    } on Exception {
      report?.call('原画分段校验失败');
      return null;
    } finally {
      probe.close();
      if (!_renditionStreams.contains(candidate)) await candidate.close();
    }
  }

  /// Read only the two most recently tracked copies. Never expose provider
  /// messages, file names, account identifiers or playback URLs in this report.
  Future<String> checkSavedQuality({
    bool compareReads = false,
    Future<String> Function(CozyPlayback)? decode,
  }) async {
    if (_lock != null || _source != null || _disposed) {
      throw const QuarkShareError('正在播放');
    }
    await _account();
    await _loadRecords();
    final reports = <String>[];
    for (final record in _records.where(_candidate).take(capacity)) {
      if (_disposed) break;
      final id = record['fid'];
      if (id is! String || id == record['source'] || record['size'] is! int) {
        continue;
      }
      List<String> fileGrants = const [];
      final rows = await _list(
        _id(record['folder']),
        target: id,
        onFileGrants: (values) => fileGrants = values,
      );
      final row = rows.where((r) => r['fid'] == id).singleOrNull;
      if (row == null || !_matches(row, record)) continue;
      final report = <String>['副本 ${reports.length + 1}'];
      final candidates = <({int rank, Uri url, List<String> grants})>[];
      final width = int.tryParse('${row["video_width"]}') ?? 0;
      final height = int.tryParse('${row["video_height"]}') ?? 0;
      if (width > 0 && height > 0) report.add('源 $width×$height');
      if (CozyQuarkShare._fileLink(row, id) case final direct?) {
        if (decode == null) {
          report.add('目录提供原画候选');
        } else {
          final link = await _verifiedOriginal(
            direct,
            record['size'] as int,
            fileGrants,
          );
          if (link != null) {
            candidates.add((rank: 100001, url: link, grants: const <String>[]));
            report.add('目录原画已核验');
          } else {
            report.add('目录地址未通过核验');
          }
        }
      }
      for (final route in ['原文件', 'fmp4,m3u8', 'fmp4', 'm3u8', '原生转码']) {
        if (route == '原生转码' && candidates.any((c) => c.rank >= 2160)) break;
        if (_disposed) break;
        try {
          final direct = route == '原文件';
          final project = route == '原生转码';
          List<String> grants = const [];
          final data = await _api(
            direct
                ? 'file/download'
                : project
                ? 'file/v2/play/project'
                : 'file/v2/play',
            nativeMedia: project,
            body: direct
                ? {
                    'fids': [id],
                  }
                : {
                    'fid': id,
                    'resolutions': 'normal,low,high,super,2k,4k',
                    'supports': project ? _projectFormat : route,
                  },
            onSetCookies: (values) => grants = values,
          );
          if (direct) {
            final items = switch (data) {
              List entries => entries,
              {'list': final List entries} ||
              {'files': final List entries} => entries,
              Map entry => [entry],
              _ => const [],
            };
            final url = items
                .whereType<Map>()
                .where((r) => r['fid'] == id)
                .map((r) => CozyQuarkShare._fileLink(r, id))
                .nonNulls
                .firstOrNull;
            if (url != null) {
              candidates.add((rank: 100000, url: url, grants: grants));
            }
            report.add(url != null ? '已返回原文件地址' : '无原文件地址');
            continue;
          }
          final tiers = _QuarkTiers(
            data,
            id,
            CozyQuarkShare._fileDuration(row),
          );
          for (final stream in tiers.streams) {
            candidates.add((
              rank: stream.rank,
              url: project
                  ? await _serveRendition(stream.url, grants, nativeMedia: true)
                  : stream.url,
              grants: project ? const <String>[] : grants,
            ));
          }
          report.add('$route ${tiers.summary}');
        } on QuarkShareError catch (e) {
          report.add('$route ${e.code ?? "不可用"}');
          if (route == '原文件' && e.code == 23018 && !_disposed) {
            try {
              final link = await _nativeOriginal(
                id,
                record['size'] as int,
                report: report.add,
              );
              if (link != null) {
                candidates.add((
                  rank: 100000,
                  url: link,
                  grants: const <String>[],
                ));
              }
              report.add(link == null ? '原生通道无有效原画' : '原生通道原画已核验');
            } on QuarkLoginRequired {
              rethrow;
            } on QuarkShareError catch (error) {
              report.add('原生通道 ${error.code ?? "不可用"}');
            } on Exception {
              report.add('原生通道核验失败');
            }
          }
        } on TimeoutException {
          report.add('$route 超时');
        }
      }
      try {
        if (!_disposed && decode != null && candidates.isNotEmpty) {
          candidates.sort((a, b) => b.rank.compareTo(a.rank));
          final best = candidates.first;
          final url = await _serveRendition(
            best.url,
            best.grants,
            originalSize: best.rank == 100000 ? record['size'] as int : null,
          );
          if (best.rank >= 100000) {
            report.add('原画 ${record['size']} 字节');
            final local = _renditionStreams
                .where((s) => s.address == url)
                .firstOrNull;
            if (compareReads && local != null) {
              report.add(await local.compareReads());
            }
          }
          report.add(
            await decode(
              CozyPlayback(url, headers: CozyQuarkShare._webHeaders),
            ),
          );
        }
      } finally {
        await _closeRenditions();
      }
      reports.add(report.join(' · '));
    }
    return reports.isEmpty ? '暂无可核对的转存副本' : reports.join('\n');
  }

  Future<Uri> _serveRendition(
    Uri url,
    List<String> grants, {
    int? originalSize,
    bool nativeMedia = false,
  }) async {
    final grant = _QuarkFileStream.grantFor(url, grants);
    if (grant == null && !nativeMedia) return url;
    final stream = await _QuarkFileStream.open(
      _client,
      url,
      grant,
      nativeMedia: nativeMedia,
      originalSize: originalSize,
    );
    if (_disposed) {
      await stream.close();
      throw const QuarkShareError('已退出播放');
    }
    _renditionStreams.add(stream);
    return stream.address;
  }

  Future<void> forgetPending() async {
    if (_lock != null) throw const QuarkShareError('正在播放，暂不能移除记录');
    await _acquire();
    try {
      await write(_key!, null);
    } finally {
      await _unlock();
    }
  }

  Future<void> cleanPending({bool expiredOnly = false}) async {
    if (_lock != null) throw const QuarkShareError('播放中，暂不清理');
    await _acquire();
    try {
      await _loadRecords();
      Object? firstError;
      for (final record in (expiredOnly ? _due() : _records).toList()) {
        if (_disposed) break;
        try {
          if (record['protected'] == true) {
            throw const _StaleCopy('临时文件已改变');
          }
          await _cleanup(record);
        } on _StaleCopy catch (error) {
          record['protected'] = true;
          await _persist();
          firstError ??= error;
        } on QuarkShareError catch (error) {
          firstError ??= error;
        }
      }
      if (!expiredOnly && firstError != null) throw firstError;
    } finally {
      await _unlock();
    }
  }

  static final _batchPattern = RegExp(r'^play_[0-9a-f]{24}$');

  Future<void> _checkNewFolder(String folder) async {
    // A just-created folder may not have reached the listing endpoint yet.
    for (var attempt = 0; ; attempt++) {
      try {
        if ((await _list(folder)).isNotEmpty) {
          throw const QuarkShareError('新目录中已有文件，已取消转存');
        }
        return;
      } on QuarkShareError catch (error) {
        if (error.code != 21001 || attempt >= 3 || _disposed) rethrow;
        await Future<void>.delayed(Duration(milliseconds: 300 << attempt));
      }
    }
  }

  Future<String?> _reuse(
    String identity,
    QuarkShareFile video,
    int? size,
  ) async {
    for (final record in _records.toList()) {
      if (record['identity'] != identity ||
          record['source'] != video.id ||
          record['name'] != video.name ||
          record['size'] != size ||
          record['protected'] == true ||
          record['emptyOnly'] == true ||
          record['deleteSubmitted'] == true) {
        continue;
      }
      try {
        if (!await _checkFolder(record)) continue;
        final id = await _finish(record);
        if (id == video.id ||
            id == record['folder'] ||
            id == record['parent'] ||
            (record['before'] as List).contains(id)) {
          throw const QuarkShareError('无法验证临时文件归属');
        }
        _copy = record;
        await _verifyCopy(id);
        await _touch(record);
        return id;
      } on _StaleCopy {
        // Never delete an object which has been moved or edited by the user.
        record['protected'] = true;
        _copy = null;
        await _persist();
      }
    }
    return null;
  }

  Future<String> _save(CozyQuarkShare share, QuarkShareFile video) async {
    final listed = share._listed[video.id];
    if (listed == null ||
        listed.file.folder ||
        listed.file.name != video.name ||
        share.session?.call() != _cookie ||
        _disposed) {
      throw const QuarkShareError('请重新进入夸克分享选择视频');
    }
    if (await enabled() != true) throw const QuarkShareError('临时转存未开启');
    await _acquire();
    await _loadRecords();
    final identity = sha256
        .convert(utf8.encode(jsonEncode([share._id, video.id])))
        .toString();
    final existing = await _reuse(identity, video, share._sizes[video.id]);
    if (existing != null) return existing;
    if (_disposed || share.session?.call() != _cookie) {
      throw const QuarkShareError('临时转存已取消');
    }
    final token = await share._shareToken();
    _progress?.call('正在核对临时目录…');
    final parent = await _directory(create: true);
    final before = await _list(parent);
    final random = Random.secure();
    final batch =
        'play_${List.generate(12, (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0')).join()}';
    if (await enabled() != true ||
        _disposed ||
        before.any((r) => r['file_name'] == batch) ||
        share.session?.call() != _cookie) {
      throw const QuarkShareError('临时转存已取消');
    }
    final folder = await _createFolder(parent, batch);
    if (folder == parent || before.any((r) => r['fid'] == folder)) {
      throw const QuarkShareError('未能创建独立的空目录，已取消转存');
    }
    // A lost response cannot prove which file was created. Record intent
    // first so recovery can alert the user without guessing by filename.
    final record = <String, dynamic>{
      'identity': identity,
      'used': now().millisecondsSinceEpoch,
      'emptyOnly': true,
      'account': _key,
      'parent': parent,
      'batch': batch,
      'folder': folder,
      'source': video.id,
      'name': video.name,
      'size': share._sizes[video.id],
      'before': <String>[parent, ...before.map((r) => _id(r['fid']))],
    };
    _records.insert(0, record);
    await _persist();
    await _checkNewFolder(folder);
    record.remove('emptyOnly');
    await _persist();
    if (_disposed || share.session?.call() != _cookie) {
      await _discardEmpty(record);
      throw const QuarkShareError('临时转存已取消');
    }
    _progress?.call('正在转存当前视频…');
    final dynamic result;
    try {
      result = await _api(
        'share/sharepage/save',
        body: {
          'fid_list': [video.id],
          'fid_token_list': [listed.file.token],
          'to_pdir_fid': folder,
          'pwd_id': share._id,
          'stoken': token,
          'pdir_fid': listed.folder,
          'scene': 'link',
        },
      );
    } on QuarkLoginRequired {
      await _discardEmpty(record);
      rethrow;
    } on QuarkShareError catch (error) {
      // A definite provider rejection did not create a task.
      if (error.code != null && error.code != 0) {
        await _discardEmpty(record);
      }
      rethrow;
    }
    if (result is! Map || result['task_id'] == null) {
      throw const QuarkShareError('夸克未返回任务编号，请核对临时目录');
    }
    record['task'] = _id(result['task_id'].toString());
    await _persist();
    final id = await _finish(record);
    _copy = record;
    await _verifyCopy(id);
    return id;
  }

  Future<void> _discardEmpty(Map record) async {
    record['emptyOnly'] = true;
    await _persist();
    try {
      await _cleanup(record);
    } catch (_) {
      // Keep the original error and retry only this empty folder on launch.
    }
  }

  // The save task can complete before the file is visible to the media
  // endpoints. Re-read only this folder, never pick a new file by name.
  Future<void> _verifyCopy(String id) async {
    final record = _copy!;
    for (final delay in [0, 300, 700, 1500, 2500]) {
      if (delay > 0) await Future<void>.delayed(Duration(milliseconds: delay));
      if (_disposed) throw const QuarkShareError('已退出播放');
      List<String> grants = const [];
      final match = (await _list(
        record['folder'] as String,
        target: id,
        onFileGrants: (values) => grants = values,
      )).where((row) => row['fid'] == id);
      if (match.isEmpty) continue;
      if (match.length == 1 && _matches(match.single, record)) {
        final w = int.tryParse('${match.single["video_width"]}') ?? 0;
        final h = int.tryParse('${match.single["video_height"]}') ?? 0;
        _sourcePixels = w > 0 && h > 0 ? '$w × $h' : null;
        _uhdSource = w >= 3840 || h >= 2160;
        // Signed links belong to this verified copy, never to the cleanup log.
        _copyLink = CozyQuarkShare._fileLink(match.single, id);
        _copyGrants = _copyLink == null ? const [] : grants;
        return;
      }
      throw const _StaleCopy('临时文件与所选视频不符');
    }
    if (now().millisecondsSinceEpoch - (record['used'] as int) > 60000) {
      throw const _StaleCopy('未找到上次的临时文件');
    }
    throw const QuarkShareError('转存任务已完成，临时目录还看不到该副本，请稍后重试');
  }

  Future<CozyPlayback> _resolve(
    CozyQuarkShare share,
    QuarkShareFile video, {
    required bool projectOnly,
  }) async {
    for (var attempt = 0; ; attempt++) {
      try {
        return await _resolveOnce(share, video, projectOnly: projectOnly);
      } on _QuarkCopyPending {
        if (attempt >= 3 || _disposed) {
          throw const QuarkShareError(
            '临时目录中有副本，但夸克播放接口仍找不到文件（21001），请稍后重试或换线',
            code: 21001,
          );
        }
        _progress?.call('夸克暂时无法读取副本，正在重试（${attempt + 1}/3）…');
        await Future<void>.delayed(Duration(milliseconds: 500 << attempt));
        if (_disposed || share.session?.call() != _cookie) {
          throw const QuarkShareError('登录或播放已切换');
        }
        await _verifyCopy(_savedId!);
      }
    }
  }

  Future<CozyPlayback> _resolveOnce(
    CozyQuarkShare share,
    QuarkShareFile video, {
    required bool projectOnly,
  }) async {
    final source = '${share._id}/${video.id}';
    if (_disposed ||
        (_source != null && _source != source) ||
        share.session?.call() != _cookie ||
        (projectOnly && !canTryProject)) {
      throw const QuarkShareError('网盘播放已切换');
    }
    _source = source;
    final id = _savedId ??= await _save(share, video);
    if (_disposed) throw const QuarkShareError('已退出播放');
    if (_disposed || share.session?.call() != _cookie) {
      throw const QuarkShareError('登录或播放已切换');
    }
    await _closeRenditions();
    final expected = share._durations[video.id];
    final choices = <String, Uri>{};
    final heights = <String, int>{};
    final issues = <String>[];
    final denied = <String>{};
    _denied = null;
    _viaMount = false;
    _mountFailed = false;
    final preferProject = projectOnly || (_usedProject && !_projectUnavailable);
    var missingOriginal = false;
    QuarkShareError? originalFailure;
    bool active() => !_disposed && share.session?.call() == _cookie;
    if (!preferProject && _copyLink != null && _copy!['size'] is int) {
      final direct = await _verifiedOriginal(
        _copyLink!,
        _copy!['size'] as int,
        _copyGrants,
      );
      if (!active()) throw const QuarkShareError('网盘播放已切换');
      if (direct != null) {
        choices['原画'] = direct;
      } else {
        _copyLink = null;
      }
    }
    // Reconnecting to the same verified copy cannot change the provider's
    // size limit. A new playback session can check again.
    if (!preferProject && choices.isEmpty && _limitedOriginal != null) {
      originalFailure = _limitedOriginal;
      issues.add(originalFailure!.message);
    } else if (!preferProject && choices.isEmpty) {
      _progress?.call('已转存，正在检查原画…');
      try {
        final original = await share._original(
          (id: id, token: '', name: video.name, folder: false),
          null,
          _QuarkFileStream.forMediaRequest(_cookie),
          expectedSize: share._sizes[video.id],
          localStream: (url, grant) async {
            await _stream?.close();
            final stream = await _QuarkFileStream.open(
              _client,
              url,
              grant,
              originalSize: _copy?['size'] as int?,
            );
            _stream = stream;
            return stream.address;
          },
        );
        if (original != null) {
          choices['原画'] = original.url;
        } else {
          issues.add('原画地址不可用');
        }
      } on QuarkLoginRequired {
        rethrow;
      } on QuarkShareError catch (e) {
        originalFailure = e;
        if (e.code == 23018 && active() && _copy?['size'] is int) {
          try {
            final link = await _nativeOriginal(id, _copy!['size'] as int);
            if (link != null && active()) {
              choices['原画'] = link;
              originalFailure = null;
            }
          } on QuarkLoginRequired {
            rethrow;
          } on QuarkShareError catch (error) {
            if (error.code == 23018) _limitedOriginal = e;
          } on Exception {
            // Keep the approved transcodes if the original cannot be verified.
          }
        }
        missingOriginal = e.code == 21001;
        issues.add(e.message);
      } catch (_) {
        issues.add('原画分段校验未通过');
      }
    }
    // The mount is an independently authorized view of this verified copy.
    // Neither login cookies nor share grants go to the mount.
    if (!preferProject &&
        !missingOriginal &&
        choices.isEmpty &&
        !_disposed &&
        share.session?.call() == _cookie) {
      try {
        final url = await _mountedOriginal(id);
        if (url != null) {
          choices['原画'] = url;
          originalFailure = null;
        }
      } catch (_) {
        _mountFailed = true;
        issues.add('挂载原文件未通过检查');
      }
    }
    // Read only the saved file. Never replay the save POST when the provider
    // has no playable rendition yet or when the player rejects a stream.
    final target = _uhdSource || share.isUhdCandidate(video) ? 2160 : 720;
    for (final format in [
      if (!preferProject) 'fmp4',
      if (!preferProject && !choices.containsKey('原画')) 'fmp4,m3u8',
      if (!preferProject && originalFailure?.code == 23018) 'm3u8',
      _projectFormat,
    ]) {
      final project = format == _projectFormat;
      if (_disposed || share.session?.call() != _cookie) {
        throw const QuarkShareError('已退出播放或登录已改变');
      }
      // A low-resolution default is not evidence that the saved file has
      // no higher authorized renditions. Keep this response as a fallback.
      final supplement = format != 'fmp4' && choices.isNotEmpty;
      if (project && (_projectUnavailable || choices.containsKey('原画'))) break;
      if (supplement && heights.values.any((h) => h >= target)) {
        break;
      }
      final added = <String>{};
      if (project && missingOriginal && choices.isEmpty) {
        throw const _QuarkCopyPending();
      }
      _progress?.call(project ? '正在检查备用转码…' : '正在获取可用画质…');
      try {
        List<String> grants = const [];
        final data = await _api(
          project ? 'file/v2/play/project' : 'file/v2/play',
          nativeMedia: project,
          onSetCookies: (values) => grants = values,
          timeout: Duration(seconds: !project && format != 'fmp4' ? 3 : 8),
          body: {
            'fid': id,
            'resolutions': 'normal,low,high,super,2k,4k',
            'supports': format,
          },
        );
        if (data == null) continue;
        if (data is! Map || !CozyQuarkShare._allowed(data, id)) {
          issues.add('夸克未授权播放此文件');
          break;
        }
        final tiers = _QuarkTiers(data, id, expected);
        denied.addAll(tiers.deniedHd);
        if (tiers.streams.isEmpty) issues.add(tiers.summary);
        for (final (:label, :rank, url: uri) in tiers.streams) {
          if (choices.containsValue(uri)) continue;
          if (choices.containsKey(label) ||
              (supplement && heights.values.any((h) => h == rank))) {
            continue;
          }
          added.add(label);
          heights[label] = rank;
          choices[label] = uri;
        }
        // Either endpoint can return HLS even when we request fMP4.
        if (project || grants.isNotEmpty) {
          for (final label in added) {
            choices[label] = await _serveRendition(
              choices[label]!,
              grants,
              nativeMedia: project,
            );
          }
        }
        if (added.isNotEmpty && !supplement) _usedProject = project;
      } on QuarkLoginRequired {
        if (choices.isEmpty) rethrow;
      } on QuarkShareError catch (error) {
        if (error.code == 21001 && choices.isEmpty && !project) {
          throw const _QuarkCopyPending();
        }
        issues.add(error.message);
      } on FormatException {
        issues.add('转码响应过大或格式异常');
      } on TimeoutException {
        issues.add('转码请求超时');
      } on http.ClientException {
        issues.add('转码服务连接失败');
      }
    }
    if (!preferProject &&
        active() &&
        !choices.containsKey('原画') &&
        share.alternatives.isNotEmpty &&
        !heights.values.any((h) => h >= target)) {
      _progress?.call('正在检查同一文件的其他线路…');
      final alternate = await share._alternative(video, active);
      if (alternate != null &&
          !heights.values.any((h) => h >= alternate.height)) {
        choices[alternate.label] = alternate.url;
        heights[alternate.label] = alternate.height;
        originalFailure = null;
      }
    }
    if (!active()) throw const QuarkShareError('网盘播放已切换');
    if (choices.isEmpty) {
      final reason = issues.isEmpty ? '' : '。${issues.toSet().join('。')}';
      throw QuarkShareError('已转存，未取得可用的完整视频$reason');
    }
    denied.removeAll(choices.keys);
    if (!choices.containsKey('原画') &&
        denied.isNotEmpty &&
        !heights.values.any((h) => h >= 720)) {
      _denied = denied.join('、');
    }
    final labels = heights.keys.toList()
      ..sort((a, b) => heights[b]!.compareTo(heights[a]!));
    final ordered = <String, Uri>{
      if (choices['原画'] case final original?) '原画': original,
      for (final label in labels) label: choices[label]!,
    };
    return CozyPlayback(
      ordered.values.first,
      headers: CozyQuarkShare._webHeaders,
      kind: CozyPlaybackKind.temporaryFile,
      sourceDuration: expected,
      originalIssue: originalFailure?.message,
      originalIssueCode: originalFailure?.code,
      renditions: ordered,
    );
  }

  Future<CozyPlayback>? _request;
  Future<CozyPlayback> playback(
    CozyQuarkShare share,
    QuarkShareFile video, {
    bool projectOnly = false,
    void Function(String)? onProgress,
  }) async {
    if (_request != null) throw const QuarkShareError('正在处理上一条转存请求');
    try {
      _progress = onProgress;
      return await (_request = _resolve(
        share,
        video,
        projectOnly: projectOnly,
      ));
    } finally {
      _request = null;
      _progress = null;
    }
  }

  Future<void>? _closing;
  Future<void> close({bool cleanAfterPlayback = false}) =>
      _closing ??= _close(cleanAfterPlayback);

  Future<void> _close(bool cleanAfterPlayback) async {
    _disposed = true;
    try {
      try {
        await _request;
      } catch (_) {}
      await _stream?.close();
      await _closeRenditions();
      if (_lock != null && _savedId != null) {
        if (cleanAfterPlayback) {
          _copy!['released'] = true;
          await _persist();
        } else {
          await _touch(_copy!);
        }
      }
    } catch (_) {
      // The account page and the next launch can retry with the same ID.
    } finally {
      await _unlock();
      _client.close();
      // A failed sweep must not schedule itself in a tight loop.
      if (_source != null && _records.isNotEmpty && _due().isNotEmpty) {
        onMaintenanceNeeded?.call();
      }
    }
  }
}

class _QuarkCopyPending implements Exception {
  const _QuarkCopyPending();
}

class _StaleCopy extends QuarkShareError {
  const _StaleCopy(this.reason) : super('$reason，已保留网盘文件');
  final String reason;
}
