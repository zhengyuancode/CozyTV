import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';

import 'package:http/http.dart' as http;

import 'cloud_index.dart';
import 'cloud_media.dart';
import 'media_probe.dart';
import 'models.dart';
import 'quark_login.dart';

part 'quark_temporary.dart';
part 'quark_file_stream.dart';
part 'quark_original_read.dart';
part 'quark_mount.dart';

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
  const QuarkShareError(this.message, {this.code});
  final int? code;
  final String message;

  @override
  String toString() => message;
}

/// Resolves shared files using read-only provider requests.
class CozyQuarkShare {
  CozyQuarkShare(
    this.share, {
    http.Client? client,
    this.session,
    this.alternatives = const [],
    this.alternativeClient,
  }) : _client = client ?? http.Client(),
       _id = share.url.pathSegments.last;
  final CozyCloudShare share;
  final List<CozyCloudShare> alternatives;
  final http.Client Function()? alternativeClient;
  final _hashes = <String, String>{};
  final _direct = <String, Uri>{};
  final _previewRanks = <Uri, int>{};
  final _others = <CozyQuarkShare>{};
  CozyQuarkShare? _chosen;

  final String? Function()? session;
  final http.Client _client;
  final String _id;
  String? _token;
  _QuarkFileStream? _originalStream;
  bool _closed = false;
  final _sizes = <String, int>{};

  final _uhd = <String>{};
  bool isUhdCandidate(QuarkShareFile file) =>
      _uhd.contains(file.id) ||
      RegExp(
        r'4k|2160p|uhd|3840[x×]',
        caseSensitive: false,
      ).hasMatch(file.name);
  final _durations = <String, Duration>{};
  final _listed = <String, ({String folder, int page, QuarkShareFile file})>{};

  // A 3840-wide scope film can have fewer than 2160 encoded lines.
  // Rank by reported dimensions before falling back to provider tier names.
  static (String, int) _quality(Map item, Map info, String fallback) {
    final tier =
        '${info['resolution'] ?? info['resoultion'] ?? item['resolution'] ?? item['resoultion'] ?? ''}'
            .toLowerCase()
            .trim();
    final dimensions = RegExp(r'^(\d{3,5})\s*[x×]\s*(\d{3,5})$')
        .firstMatch(tier);
    final w =
        int.tryParse('${info['width'] ?? item['width'] ?? dimensions?[1]}') ??
        0;
    final h =
        int.tryParse('${info['height'] ?? item['height'] ?? dimensions?[2]}') ??
        int.tryParse(RegExp(r'^(\d{3,4})p$').firstMatch(tier)?[1] ?? '') ??
        0;
    if (w >= 3840 && h > 0 && h < 2160) return ('$w×$h', 2160);
    if (h > 0) return ('${h}p', h);
    if (w >= 3840) return ('$w 宽', 2160);
    return switch (tier) {
      '4k' || 'four_k' || 'uhd' => ('4K', 2160),
      '2k' || 'two_k' => ('2K', 1440),
      'super' => ('超清', 1080),
      'high' => ('高清', 720),
      'normal' => ('标清', 480),
      'low' => ('流畅', 360),
      _ => (fallback, 0),
    };
  }

  static bool _allowed(Map row, String id) =>
      (row['fid'] == null || row['fid'] == id) &&
      ['accessable', 'accessible', 'available', 'success'].every(
        (key) => !const {'false', '0'}.contains('${row[key]}'.toLowerCase()),
      );

  static Duration? _fileDuration(Map row) {
    for (final metadata in [
      row,
      row['video_info'],
      row['video_metadata'],
    ].whereType<Map>()) {
      final ms =
          double.tryParse('${metadata['duration_ms']}') ??
          (double.tryParse('${metadata['duration']}') ?? 0) * 1000;
      if (ms >= 1 && ms <= const Duration(days: 1).inMilliseconds) {
        return Duration(milliseconds: ms.round());
      }
    }
    return null;
  }

  static Map? _responseMap(List<int> bytes) {
    try {
      final value = jsonDecode(utf8.decode(bytes));
      return value is Map ? value : null;
    } on FormatException {
      return null;
    }
  }

  // Declare CozyTV and the desktop drive media protocol it implements.
  // The API and all its byte-range reads must agree on the media client.
  static final _driveHeaders = {
    ..._webHeaders,
    'User-Agent':
        'CozyTV/0.1 (${Platform.operatingSystem}; compatible; quark-cloud-drive/2.5.20)',
  };

  static const _webHeaders = {
    'User-Agent': 'Mozilla/5.0',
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
      limit: endpoint == 'detail' ? 2 * 1024 * 1024 : 512 * 1024,
      timeout: const Duration(seconds: 8),
    );
    if (response.$1 == 401) throw const QuarkLoginRequired();
    final data = _responseMap(response.$2);
    final code = int.tryParse('${data?['code']}');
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
      throw QuarkShareError(
        '夸克无法$action（HTTP ${response.$1}$status）',
        code: code,
      );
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
        if (size != null && size > 0) _sizes[id] = size;
        final file = (
          id: id,
          name: name,
          token: token is String ? token : '',
          folder: isFolder,
        );
        files.add(file);
        if (!isFolder) {
          if ((int.tryParse("${row['video_width']}") ?? 0) >= 3840 ||
              (int.tryParse("${row['video_height']}") ?? 0) >= 2160) {
            _uhd.add(id);
          }
          _direct.remove(id);
          _hashes.remove(id);
          final hash = '${row["md5"] ?? row["md5_str"] ?? ""}'.toLowerCase();
          if (RegExp(r'^[a-f0-9]{32}$').hasMatch(hash) &&
              hash != '00000000000000000000000000000000') {
            _hashes[id] = hash;
          }
          if (_fileLink(row, id) case final direct?) _direct[id] = direct;
          _listed[id] = (folder: folder, page: page, file: file);
          if (_fileDuration(row) case final duration?) {
            _durations[id] = duration;
          }
        }
      }
    }
    final meta = response['metadata'];
    final total = meta is Map ? meta['_total'] : null;
    return (
      files: files,
      hasMore: total is int ? page * size < total : rows.length == size,
    );
  }

  // Look for the same episode only. Do not use search titles, filenames
  // or directory positions alone to match another share. No additional saves.
  Future<({String label, int height, Uri url})?> _alternative(
    QuarkShareFile selected,
    bool Function() active,
  ) async {
    final size = _sizes[selected.id];
    final hash = _hashes[selected.id];
    final duration = _durations[selected.id];
    if (size == null || (hash == null && duration == null)) return null;
    final sessionAtStart = session?.call();
    final candidates = alternatives
        .where(
          (s) =>
              s.provider == CozyCloudProvider.quark &&
              s.url != share.url &&
              parseCozyCloudShare(s.url.toString(), code: s.code) == s,
        )
        .take(4)
        .iterator;
    final result = Completer<({String label, int height, Uri url})?>();
    final attempts = <CozyQuarkShare>[];
    ({String label, int height, Uri url})? best;
    CozyQuarkShare? owner;
    bool live() =>
        !result.isCompleted &&
        !_closed &&
        active() &&
        session?.call() == sessionAtStart;
    void finish() {
      if (result.isCompleted) return;
      if (!live() || best == null) {
        result.complete(null);
        return;
      }
      _chosen?.close();
      _chosen = owner;
      result.complete(best);
    }

    Future<void> check(CozyCloudShare other) async {
      final drive = CozyQuarkShare(
        other,
        session: () => sessionAtStart,
        client: alternativeClient?.call(),
      );
      attempts.add(drive);
      _others.add(drive);
      try {
        // Limit per-share work even for very large or cyclic directories.
        var folder = '0';
        var page = 1;
        final files = <QuarkShareFile>[];
        for (var request = 0; request < 4; request++) {
          final current = await drive.list(folder: folder, page: page);
          if (!live()) return;
          if (page == 1 &&
              !current.hasMore &&
              current.files.length == 1 &&
              current.files.single.folder) {
            folder = current.files.single.id;
            continue;
          }
          files.addAll(current.files);
          if (!current.hasMore) break;
          page++;
        }
        final matches = files.where((f) {
          if (f.folder || drive._sizes[f.id] != size) return false;
          if (hash != null && drive._hashes[f.id] != null) {
            return drive._hashes[f.id] == hash;
          }
          return f.name == selected.name &&
              duration != null &&
              duration > const Duration(seconds: 150) &&
              drive._durations[f.id] == duration;
        });
        if (matches.length != 1) return;
        final media = await drive.playback(matches.single);
        if (!live()) return;
        final original = media.kind == CozyPlaybackKind.originalFile;
        final label =
            media.renditions.entries
                .where((e) => e.value == media.url)
                .firstOrNull
                ?.key ??
            '';
        final height = drive._previewRanks[media.url] ?? 0;
        if (!original &&
            (height < 720 ||
                duration == null ||
                media.previewDuration == null ||
                (duration - media.previewDuration!).abs() >
                    const Duration(seconds: 5))) {
          return;
        }
        final rank = original ? 10000 : height;
        if (rank <= (best?.height ?? 0)) return;
        owner = drive;
        best = (
          label: original ? '其他线路原画' : '其他线路 $label',
          height: rank,
          url: media.url,
        );
        // A fast 720p result must not mask a full UHD option on the
        // other worker. Keep the best result even if a later line stalls.
        if (rank >= 2160) finish();
      } catch (_) {
        // Preserve the working rendition on a network failure or mismatch.
      }
    }

    Future<void> worker() async {
      while (live() && candidates.moveNext()) {
        await check(candidates.current);
      }
    }

    final jobs = [worker(), worker()];
    unawaited(Future.wait(jobs).then((_) => finish()));
    final timer = Timer(const Duration(seconds: 5), finish);
    try {
      return await result.future;
    } finally {
      timer.cancel();
      for (final drive in attempts) {
        _others.remove(drive);
        if (!identical(drive, _chosen)) drive.close();
      }
    }
  }

  // Re-read the original directory page once. Never substitute a file by
  // name or list position if the share has changed.
  Future<CozyPlayback> _withRefresh(
    QuarkShareFile video,
    Future<CozyPlayback> Function(QuarkShareFile) resolve,
  ) async {
    final listed = _listed[video.id];
    try {
      try {
        return await resolve(listed?.file ?? video);
      } on QuarkShareError catch (error) {
        if (error.code != 41020) rethrow;
        _token = null;
        if (listed == null) rethrow;
        final page = await list(folder: listed.folder, page: listed.page);
        final fresh = page.files
            .where((f) => !f.folder && f.id == video.id)
            .firstOrNull;
        if (fresh == null) throw const QuarkShareError('分享目录已变化，请重新选择文件');
        return await resolve(fresh);
      }
    } on QuarkLoginRequired {
      _token = null;
      rethrow;
    }
  }

  /// Request only the selected shared file. No save, copy or delete operations.
  Future<CozyPlayback> playback(
    QuarkShareFile video, {
    bool originalOnly = false,
  }) => _withRefresh(video, (file) async {
    final cookie = session?.call();
    String? issue;
    int? issueCode;
    final direct = _direct[file.id];
    final size = _sizes[file.id];
    if (direct != null && size != null) {
      final media = await _checkFileLink(direct, size, _client);
      if (media != null && !_closed && session?.call() == cookie) return media;
      _direct.remove(file.id);
      if (_closed || session?.call() != cookie) {
        throw const QuarkLoginRequired();
      }
    }
    if (cookie != null && cookie.isNotEmpty && !file.folder) {
      final token = await _shareToken();
      try {
        _QuarkFileStream? candidate;
        CozyPlayback? original;
        try {
          original = await _original(
            file,
            token,
            _QuarkFileStream.forMediaRequest(cookie),
            localStream: (url, grant) async {
              final stream = await _QuarkFileStream.open(
                _client,
                url,
                grant,
                originalSize: size,
              );
              candidate = stream;
              return stream.address;
            },
          );
          if (_closed || session?.call() != cookie) {
            throw const QuarkLoginRequired();
          }
          if (original != null) {
            final previous = _originalStream;
            _originalStream = candidate;
            candidate = null;
            await previous?.close();
          }
        } finally {
          await candidate?.close();
        }
        if (original != null) return original;
        issue = '夸克未返回可验证的原文件地址';
      } on QuarkLoginRequired {
        rethrow;
      } on QuarkShareError catch (error) {
        if (originalOnly) rethrow;
        issue = error.message;
        issueCode = error.code;
      } on TimeoutException {
        issue = '原文件请求超时';
      } on StateError {
        issue = '原文件分段读取失败';
      } on FormatException {
        issue = '原文件格式或分段校验失败';
      } on Exception {
        issue = '原文件请求失败';
      }
    }
    if (originalOnly) throw QuarkShareError(issue ?? '请先登录夸克网盘');
    try {
      return await _preview(
        file,
        originalIssue: issue,
        originalIssueCode: issueCode,
      );
    } on QuarkShareError catch (error) {
      if (issue == null) rethrow;
      throw QuarkShareError('$issue。${error.message}', code: error.code);
    }
  });

  Future<CozyPlayback?> _original(
    QuarkShareFile video,
    String? shareToken,
    String cookie, {
    int? expectedSize,
    Future<Uri> Function(Uri url, String grant)? localStream,
  }) async {
    List<String> grants = const [];
    final (status, bytes) = await readCloudResponse(
      _client,
      'POST',
      Uri.https('drive-pc.quark.cn', '/1/clouddrive/file/download', {
        'pr': 'ucpro',
        'fr': 'pc',
        if (shareToken != null) 'entry': 'ft' else 'uc_param_str': '',
      }),
      headers: {
        ..._webHeaders,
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
      onSetCookies: localStream == null ? null : (values) => grants = values,
      timeout: const Duration(seconds: 5),
    );
    if (status == 401) throw const QuarkLoginRequired();
    final result = _responseMap(bytes);
    final code = int.tryParse('${result?['code']}');
    if (status != 200 || result == null || code != 0) {
      if (code == 23018) {
        final message = result?['msg'] ?? result?['message'];
        final sizeLimited =
            message is String &&
            (message.toLowerCase().contains('file size limit') ||
                message.contains('文件大小'));
        final bytes = message is String
            ? int.tryParse(
                RegExp(
                      r'file size limit\s*\[(\d{1,15})\]',
                      caseSensitive: false,
                    ).firstMatch(message)?.group(1) ??
                    '',
              )
            : null;
        final limit = bytes != null && bytes > 0 && bytes % 1048576 == 0
            ? '（${bytes ~/ 1048576} MiB）'
            : '';
        throw QuarkShareError(
          sizeLimited ? '夸克原文件超出此接口的大小限制$limit（23018）' : '夸克限制了原文件直连（23018）',
          code: code,
        );
      }
      final detail = code == null || code == 0 ? '' : '，接口代码 $code';
      throw QuarkShareError('夸克无法获取原文件（HTTP $status$detail）', code: code);
    }
    final data = result['data'];
    if (data is Map && !_allowed(data, video.id)) return null;
    final files = switch (data) {
      List items => items,
      {'list': final List items} => items,
      {'files': final List items} => items,
      Map item => [item],
      _ => const [],
    };
    for (final item in files.whereType<Map>()) {
      if (item['fid'] != video.id) continue;
      final url = _fileLink(item, video.id);
      if (url == null) continue;
      // A fresh, domain-scoped grant for this file stays in memory.
      // No login cookie, provider URL or grant is forwarded to the player.
      final grant = _QuarkFileStream.grantFor(url, grants);
      final local = grant != null && localStream != null
          ? await localStream(url, grant)
          : null;
      final original = CozyPlayback(
        local ?? url,
        headers: _webHeaders,
        kind: CozyPlaybackKind.originalFile,
      );
      final probe = CozyMediaProbe(client: local == null ? _client : null);
      try {
        await probe.check(
          original,
          timeout: const Duration(seconds: 9),
          allowsAddress: local == null
              ? _isFileHost
              : (address) => address == local,
          requireFileRange: true,
          expectedSize:
              expectedSize ??
              _sizes[video.id] ??
              int.tryParse('${item['size']}'),
        );
        return original;
      } finally {
        probe.close();
      }
    }
    return null;
  }

  static Uri? _fileLink(Map row, String id) {
    if (!_allowed(row, id)) return null;
    for (final field in ['download_url', 'dlink']) {
      final value = row[field];
      if (value is! String) continue;
      final url = Uri.tryParse(value);
      if (url != null && _isFileHost(url)) return url;
    }
    return null;
  }

  static Future<CozyPlayback?> _checkFileLink(
    Uri url,
    int size,
    http.Client client,
  ) async {
    final media = CozyPlayback(
      url,
      headers: _webHeaders,
      kind: CozyPlaybackKind.originalFile,
    );
    final probe = CozyMediaProbe(client: client);
    try {
      await probe.check(
        media,
        allowsAddress: _isFileHost,
        requireFileRange: true,
        expectedSize: size,
        timeout: const Duration(seconds: 5),
      );
      return media;
    } catch (_) {
      return null;
    } finally {
      probe.close();
    }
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
  }) => _withRefresh(
    video,
    (file) => _preview(file, authorizedPreview: authorizedPreview),
  );

  Future<CozyPlayback> _preview(
    QuarkShareFile video, {
    String? originalIssue,
    int? originalIssueCode,
    Future<Uri?> Function(Uri)? authorizedPreview,
  }) async {
    CozyPlayback previewMedia(
      Uri uri, {
      Map<String, Uri> choices = const {},
      Duration? duration,
    }) => CozyPlayback(
      uri,
      headers: _webHeaders,
      kind: CozyPlaybackKind.sharePreview,
      sourceDuration: _durations[video.id],
      previewDuration: duration,
      originalIssue: originalIssue,
      originalIssueCode: originalIssueCode,
      renditions: choices,
    );

    bool allowed(Map item) => _allowed(item, video.id);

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
        final playback = previewMedia(uri);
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
    if (data is Map && allowed(data)) {
      final choices = <String, Uri>{};
      final heights = <String, int>{};
      final durations = <String, Duration>{};
      var longest = Duration.zero;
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
        if (!allowed(item) || !allowed(entry)) continue;
        final url = Uri.tryParse('${entry['url'] ?? entry['play_url'] ?? ''}');
        if (url == null || !_allowsPreview(url) || choices.containsValue(url)) {
          continue;
        }
        final (label, quality) = _quality(
          item,
          entry,
          '预览 ${choices.length + 1}',
        );
        final duration = _fileDuration(entry) ?? _fileDuration(item);
        if (choices.containsKey(label) &&
            (duration == null ||
                duration <= (durations[label] ?? Duration.zero))) {
          continue;
        }
        if (duration != null) {
          durations[label] = duration;
          if (duration > longest) longest = duration;
        }
        choices[label] = url;
        heights[label] = quality;
      }
      // A higher resolution may only cover the first two minutes. Prefer
      // comparable runtimes before comparing heights, keeping manual options.
      if (choices.isNotEmpty) {
        int rank(String label) {
          final duration = durations[label];
          if (duration == null) return 1;
          if (longest - duration > const Duration(seconds: 5)) return 0;
          final file = _durations[video.id];
          if (file != null && file - duration > const Duration(seconds: 5)) {
            return 1;
          }
          return 2;
        }

        final best = choices.keys.reduce((a, b) {
          if (rank(a) != rank(b)) return rank(a) > rank(b) ? a : b;
          return heights[a]! >= heights[b]! ? a : b;
        });
        _previewRanks
          ..clear()
          ..[choices[best]!] = heights[best]!;
        return previewMedia(
          choices[best]!,
          choices: choices,
          duration: durations[best],
        );
      }
    }
    if (data case {'preview_url': final String address} when allowed(data)) {
      final candidate = Uri.tryParse(address);
      if (candidate != null && _allowsPreviewFallback(candidate)) {
        final playback = previewMedia(candidate);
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
    if (data is Map && !allowed(data)) {
      throw const QuarkShareError('夸克未授权此文件的分享预览，请切换线路');
    }
    throw const QuarkShareError('夸克未返回可用的视频流，重试将刷新分享授权，也可切换线路');
  }

  // Share previews have their own CDN. Never use this exception for
  // authenticated downloads, saved video or media-grant requests.
  bool _allowsPreview(Uri uri) =>
      allowsCloudMedia(CozyCloudProvider.quark, uri) ||
      (uri.scheme == 'https' &&
          !uri.hasPort &&
          uri.userInfo.isEmpty &&
          !uri.hasFragment &&
          RegExp(r'^video-preview-[a-z0-9-]+\.drive\.quark\.cn$')
              .hasMatch(uri.host));

  bool _allowsPreviewFallback(Uri uri) =>
      _allowsPreview(uri) ||
      (uri.scheme == 'https' &&
          !uri.hasPort &&
          uri.userInfo.isEmpty &&
          uri.host == 'dl-c-zb-u.drive.quark.cn');

  void close() {
    _closed = true;
    for (final other in _others) {
      other.close();
    }
    _chosen?.close();
    unawaited(_originalStream?.close());
    _client.close();
  }
}
