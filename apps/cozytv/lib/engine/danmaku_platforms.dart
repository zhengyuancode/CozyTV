part of 'danmaku.dart';

enum DanmakuPlatform {
  bili('哔哩哔哩', 1),
  qq('腾讯视频', 2),
  iqiyi('爱奇艺', 4),
  youku('优酷', 8),
  mango('芒果TV', 16),
  bahamut('巴哈姆特动画疯', 32),
  sohu('搜狐视频', 64),
  aiyifan('爱壹帆', 128),
  dandan('弹弹play', 256),
  hanju('韩剧TV', 512),
  renren('人人视频', 1024),
  acfun('AcFun', 2048);

  const DanmakuPlatform(this.label, this.roomBit);
  // Stable wire values, independent of display order.
  final int roomBit;
  final String label;
  static DanmakuPlatform forShow(String id) =>
      values.firstWhere((p) => id.startsWith('${p.name}:'), orElse: () => bili);
}

typedef _Page = Future<List<CozyComment>> Function(int index);

/// Keep a sliding window so long shows and seeks don't download the entire
/// episode. A late page can fill the cache but cannot overwrite a newer seek.
class DanmakuTrack {
  DanmakuTrack(this.episode, this.comments) : _step = 0, _fetch = null;
  DanmakuTrack._segments(this.episode, this._step, this._fetch)
    : comments = const [];
  final DanmakuEpisode episode;
  List<CozyComment> comments;
  final _Page? _fetch;
  final int _step;
  int _current = -1;
  final _pages = <int, Future<List<CozyComment>>>{};
  int _rev = 0;
  bool incomplete = false;
  Future<bool> at(int ms, {bool retry = false}) async {
    final fetch = _fetch;
    if (fetch == null) return false;
    final index = ms.clamp(0, 86400000) ~/ _step;
    if (retry) {
      _pages.clear();
    } else if (index == _current && !incomplete) {
      return false;
    }
    _current = index;
    final rev = ++_rev;
    final end = episode.timeline.durationMs ?? 86400000;
    _pages.removeWhere((k, _) => (k - index).abs() > 2);
    final indices = [
      index,
      if (index > 0) index - 1,
      if ((index + 1) * _step < end) index + 1,
    ];
    final rows = await Future.wait(
      indices.map((n) async {
        final future = _pages.putIfAbsent(n, () => fetch(n));
        try {
          return await future;
        } catch (_) {
          if (identical(_pages[n], future)) _pages.remove(n);
          return null;
        }
      }),
    );
    if (rev != _rev) return false;
    incomplete = rows.first == null;
    if (rows.every((row) => row == null)) {
      _current = -1;
      comments = const [];
      throw StateError('弹幕分段暂不可用');
    }
    final merged = _RankedComments();
    for (final page in rows.whereType<List<CozyComment>>()) {
      merged.append(page);
    }
    comments = merged.result();
    return true;
  }
}

List<CozyComment> combineDanmaku(
  Iterable<DanmakuTrack> tracks,
  CozyTimeline video, {
  required bool automatic,
}) {
  final all = _RankedComments();
  for (final track in tracks) {
    final offset = automatic
        ? calibrateDanmaku(track.episode.timeline, video).offsetMs
        : 0;
    all.append(track.comments, offset: offset);
  }
  final seen = <String, int>{};
  final spaces = RegExp(r'\s+');
  return all.result().where((c) {
    final key = c.text.toLowerCase().replaceAll(spaces, '');
    if (c.milliseconds - (seen[key] ?? -5000) < 2000) return false;
    seen[key] = c.milliseconds;
    return true;
  }).toList();
}

int _int(Object? v) => int.tryParse('$v') ?? 0;
int _seconds(Object? v) {
  final parts = '$v'.split(':');
  final n = parts.fold<int>(0, (sum, p) => sum * 60 + _int(p));
  return n > 0 && n <= 86400 ? n : 0;
}

Iterable<Map> _maps(dynamic items) =>
    items is List ? items.whereType<Map>() : const <Map>[];
String _text(Object? s) => s is String ? s.trim() : '';
String _str(Object? s) => s == null ? '' : '$s'.trim();
String _plain(Object? raw) =>
    parseFragment(raw == null ? '' : '$raw').text?.trim() ?? '';

String? _yearOf(Object? value) {
  if (value == null) return null;
  if (value is num) {
    final n = value.toInt();
    if (n >= 1900 && n <= 2100) return '$n';
    if (n > 100000000000) {
      final year = DateTime.fromMillisecondsSinceEpoch(
        n,
        isUtc: true,
      ).add(const Duration(hours: 8)).year;
      if (year >= 1880 && year <= 2100) return '$year';
    } else if (n > 100000000) {
      final year = DateTime.fromMillisecondsSinceEpoch(
        n * 1000,
        isUtc: true,
      ).add(const Duration(hours: 8)).year;
      if (year >= 1880 && year <= 2100) return '$year';
    }
  }
  return RegExp(r'(?:18|19|20)\d{2}').firstMatch('$value')?[0];
}

int? _milliseconds(Object? value) {
  final n = value is num
      ? value.toDouble()
      : double.tryParse(value == null ? '' : '$value');
  if (n == null || !n.isFinite || n < 0) return null;
  final ms = n.round();
  return ms <= 86400000 ? ms : null;
}

int? _secondsMs(Object? value) {
  final n = value is num
      ? value.toDouble()
      : double.tryParse(value == null ? '' : '$value');
  if (n == null || !n.isFinite || n < 0 || n > 86400) return null;
  return (n * 1000).round();
}

CozyComment? _comment(int? milliseconds, Object? raw, {String? text}) {
  if (milliseconds == null || milliseconds < 0 || milliseconds > 86400000) {
    return null;
  }
  final value = (text ?? _str(raw)).replaceAll(RegExp(r'\s+'), ' ').trim();
  if (value.isEmpty) return null;
  return (
    milliseconds: milliseconds,
    text: String.fromCharCodes(value.runes.take(96)),
  );
}

// Variety search results are newest first. itemNumber is the position
// in that result, not an episode number. Keep the issue and part together.
final _issueMark = RegExp(
  r'第\s*([0-9零〇一二两三四五六七八九十百]+)\s*期'
  r'(?:\s*[（(【\[]?\s*(加更版?|会员版|彩蛋|先导片?|预告|花絮|上|中|下)[）)】\]]?)?',
);
typedef _Issue = ({int number, String part});

_Issue? _issue(String label) {
  final match = _issueMark.firstMatch(cozyHalfWidth(label));
  if (match == null) return null;
  final number = CozyEpisodeMatch.parse('第${match[1]}期').number;
  return number == null ? null : (number: number, part: match[2] ?? '');
}

String? _issueDate(String raw) {
  final match = RegExp(r'^((?:19|20)\d\d)[-./]?(\d\d)[-./]?(\d\d)(?!\d)')
      .firstMatch(raw);
  if (match == null) return null;
  final text = '${match[1]}-${match[2]}-${match[3]}';
  return DateTime.tryParse(text)?.toIso8601String().startsWith(text) == true
      ? text
      : null;
}

List<CozyComment> _messages(Iterable<Map> rows, String timeKey) {
  final result = _RankedComments();
  for (final item in rows.take(5000)) {
    final time = int.tryParse('${item[timeKey]}');
    final text = _text(item['content']).replaceAll(RegExp(r'\s+'), ' ');
    if (time == null || time < 0 || time > 86400000 || text.isEmpty) continue;
    result.add((
      milliseconds: time,
      text: String.fromCharCodes(text.runes.take(96)),
    ), item);
  }
  return result.result();
}

String _aesEncryptBase64(String plain, String key, String iv) {
  final cipher =
      PaddedBlockCipherImpl(PKCS7Padding(), CBCBlockCipher(AESEngine()))..init(
        true,
        PaddedBlockCipherParameters(
          ParametersWithIV(KeyParameter(utf8.encode(key)), utf8.encode(iv)),
          null,
        ),
      );
  return base64Encode(cipher.process(Uint8List.fromList(utf8.encode(plain))));
}

List<int> _aesDecryptBytes(List<int> data, String key, String iv) {
  final cipher = CBCBlockCipher(AESEngine())
    ..init(
      false,
      ParametersWithIV(KeyParameter(utf8.encode(key)), utf8.encode(iv)),
    );
  return cipher.process(Uint8List.fromList(data));
}

class _Platforms {
  _Platforms(this.client);
  final http.Client client;
  static const _ua =
      'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';
  final _fallback = <String, List<DanmakuEpisode>>{};
  Future<List<int>> _bytes(
    Uri uri, {
    String? body,
    Map<String, String> headers = const {},
    void Function(List<String>)? cookies,
  }) async {
    final r = await readCloudResponse(
      client,
      body == null ? 'GET' : 'POST',
      uri,
      headers: {'User-Agent': _ua, ...headers},
      onSetCookies: cookies,
      body: body,
      // A multi-season variety search includes the videos of every season.
      limit: (uri.host == 'search.video.iqiyi.com' ? 8 : 4) * 1024 * 1024,
      timeout: const Duration(seconds: 7),
    );
    if (r.$1 != 200) throw StateError('平台暂不可用');
    return r.$2;
  }

  Future<Map> _json(
    Uri url, {
    String? body,
    Map<String, String> headers = const {},
  }) async {
    final bytes = await _bytes(url, body: body, headers: headers);
    return bytes.length < 256 * 1024
        ? _decodeJson(bytes)
        : await _backgroundJson(bytes);
  }

  static Map _decodeJson(List<int> bytes) =>
      jsonDecode(utf8.decode(bytes)) as Map;
  static Future<Map> _backgroundJson(List<int> bytes) =>
      Isolate.run(() => _decodeJson(bytes));

  Future<List<DanmakuShow>> searchIqiyi(String title) async {
    final data = (await _json(
      Uri.https('search.video.iqiyi.com', '/o', {'if': 'html5', 'key': title}),
    ))['data'];
    final result = <DanmakuShow>[];
    for (final row in _maps(data['docinfos'])) {
      final d = row['albumDocInfo'];
      if (d is! Map || d['siteId'] != 'iqiyi') continue;
      final channel = _text(d['channel']).split(',').first;
      if (_int(d['videoDocType']) == 2 ||
          const {'片花', '资讯', '娱乐', '短视频', '预告', '原创'}.contains(channel)) {
        continue;
      }
      final id = 'iqiyi:${d['albumId']}';
      final name = _text(d['albumTitle']);
      if (name.isEmpty || _int(d['albumId']) <= 0) continue;
      final variety = channel == '综艺';
      final eps = variety
          ? _iqVariety(d['videoinfos'])
          : _iqEpisodes(d['videoinfos'], false);
      if (eps.isEmpty) continue;
      _remember(id, eps);
      final year = RegExp(r'^(?:19|20)\d\d')
          .stringMatch('${d['videoinfos'][0]['initialIssueTime']}');
      final count = _int(d['itemTotalNumber']);
      result.add((
        id: id,
        title: name,
        description: [
          ?year,
          if (count > 1) variety ? '$count 段' : '$count 集',
        ].join(' · '),
      ));
    }
    return result;
  }

  void _remember(String id, List<DanmakuEpisode> eps) {
    if (_fallback.length >= 64) _fallback.remove(_fallback.keys.first);
    _fallback[id] = eps;
  }

  // The web catalog includes links to the original providers. Parse IDs only;
  // all requests below use fixed platform hosts, never the returned URL.
  Future<List<DanmakuShow>> searchCatalog(
    String title,
    Set<DanmakuPlatform> enabled,
  ) async {
    final data = await _json(
      Uri.https('search.youku.com', '/api/search', {'keyword': title}),
    );
    final result = <DanmakuShow>[];
    for (final card in _maps(data['pageComponentList'])) {
      final c = card['commonData'];
      if (c is! Map) continue;
      final name = _text(c['titleDTO']?['displayName']);
      if (name.isEmpty) continue;
      final url = Uri.tryParse(_text(c['leftButtonDTO']?['action']?['value']));
      final path = url?.path ?? '';
      String? id;
      switch (url?.host) {
        case 'v.qq.com':
          final cid = RegExp(r'^/x/cover/([a-zA-Z0-9]+)(?:/|\.html)')
              .firstMatch(path)?[1];
          if (cid != null) id = 'qq:$cid';
        case 'www.mgtv.com' || 'm.mgtv.com':
          final cid = RegExp(r'^/b/(\d+)/').firstMatch(path)?[1];
          if (cid != null) id = 'mango:$cid';
        case 'v.youku.com':
          final vid = RegExp(r'/id_([\w=-]+)\.html').firstMatch(path)?[1];
          if (vid == null) continue;
          id = 'youku:$vid';
          final eps = <DanmakuEpisode>[];
          if (card['componentMap'] case final Map parts) {
            for (final part in parts.values.whereType<Map>()) {
              if (part['componentId'] != 'Episodes') continue;
              for (final e in _maps(part['data'])) {
                final n = _int(e['showVideoStage']);
                if (n > 0 && _validVid(e['videoId'])) {
                  eps.add(
                    DanmakuEpisode.platform(
                      DanmakuPlatform.youku,
                      e['videoId'],
                      '$n',
                    ),
                  );
                }
              }
            }
          }
          if (eps.isEmpty && _int(c['episodeTotal']) <= 1) {
            eps.add(DanmakuEpisode.platform(DanmakuPlatform.youku, vid, '正片'));
          }
          _remember(id, eps);
      }
      if (id != null && enabled.contains(DanmakuPlatform.forShow(id))) {
        result.add((id: id, title: name, description: _text(c['feature'])));
      }
    }
    return result;
  }

  bool _validVid(Object? id) =>
      id is String && RegExp(r'^[\w=-]{3,80}$').hasMatch(id);

  List<DanmakuEpisode> _iqVariety(dynamic items) {
    final episodes = <String, DanmakuEpisode>{};
    for (final row in _maps(items)) {
      final id = _int(row['tvId']);
      if (id <= 0 || episodes.containsKey('$id')) continue;
      final titles = [
        for (final key in [
          'itemshortTitle',
          'subTitle',
          'subtitle',
          'itemTitle',
        ])
          if (_text(row[key]).isNotEmpty) cozyHalfWidth(_text(row[key])),
      ];
      final date =
          _issueDate('${row['year']}') ??
          _issueDate(_text(row['initialIssueTime']));
      final labels = titles.where(_issueMark.hasMatch).toList();
      final named =
          labels
              .where((s) => _issueMark.firstMatch(s)?[2] != null)
              .firstOrNull ??
          labels.firstOrNull;
      final issue = named == null ? null : _issue(named);
      final detail = named == null
          ? titles.firstOrNull ?? ''
          : named
                .substring(_issueMark.firstMatch(named)!.end)
                .replaceFirst(RegExp(r'^[\s:：·-]+'), '');
      if (issue == null && date == null && detail.isEmpty) continue;
      episodes['$id'] = DanmakuEpisode.platform(
        DanmakuPlatform.iqiyi,
        '$id',
        issue == null ? date ?? '节目' : '第${issue.number}期${issue.part}',
        subtitle: [
          if (issue != null && date != null) date,
          if (detail.isNotEmpty) detail,
        ].join(' · '),
        seconds: _seconds(row['timeLength']),
        isVariety: true,
      );
    }
    return episodes.values.toList()..sort((a, b) {
      final x = _issue(a.title), y = _issue(b.title);
      final order = (x?.number ?? 10000).compareTo(y?.number ?? 10000);
      if (order != 0) return order;
      int part(String? value) => switch (value) {
        '' => 0,
        '上' => 1,
        '中' => 2,
        '下' => 3,
        _ => 4,
      };
      final split = part(x?.part).compareTo(part(y?.part));
      return split != 0 ? split : a.label.compareTo(b.label);
    });
  }

  List<DanmakuEpisode> _iqEpisodes(dynamic items, bool full) => [
    for (final row in _maps(items))
      if (_int(row['tvId']) > 0 &&
          (!full ||
              row['contentType'] == null ||
              _int(row['contentType']) == 1))
        DanmakuEpisode.platform(
          DanmakuPlatform.iqiyi,
          '${row['tvId']}',
          '${row['itemNumber'] ?? row['order'] ?? '正片'}',
          subtitle: _text(row['subtitle'] ?? row['subTitle']),
          seconds: _seconds(row[full ? 'duration' : 'timeLength']),
        ),
  ];
  Future<List<DanmakuEpisode>> episodes(String id) async {
    final fallback = _fallback[id] ?? const <DanmakuEpisode>[];
    final cid = id.split(':').last;
    if (!_validVid(cid)) return [];
    try {
      switch (DanmakuPlatform.forShow(id)) {
        case DanmakuPlatform.iqiyi:
          if (fallback.length == 1 || fallback.firstOrNull?.isVariety == true) {
            return fallback;
          }
          final data = await _json(
            Uri.https('pcw-api.iqiyi.com', '/albums/album/avlistinfo', {
              'aid': cid,
              'page': '1',
              'size': '100',
            }),
          );
          final rows = _iqEpisodes(data['data']?['epsodelist'], true);
          if (rows.isNotEmpty) return rows;
        case DanmakuPlatform.qq:
          return await _qqEpisodes(cid);
        case DanmakuPlatform.mango:
          return await _mangoEpisodes(cid);
        case DanmakuPlatform.youku:
          final page = utf8.decode(
            await _bytes(Uri.https('v.youku.com', '/v_show/id_$cid.html')),
            allowMalformed: true,
          );
          final rows = <String, DanmakuEpisode>{
            for (final ep in fallback) ep.title: ep,
          };
          final re = RegExp(
            r'"stage":(\d+),(?:(?!"stage":)[^{}]){0,300}?"videoType":"正片","action":\{"type":"JUMP_TO_VIDEO","value":"([\w=-]+)"',
          );
          for (final m in re.allMatches(page)) {
            if (_validVid(m[2])) {
              // Never pair the stage of a trailer with the next video's ID.
              rows[m[1]!] ??= DanmakuEpisode.platform(
                DanmakuPlatform.youku,
                m[2]!,
                m[1]!,
              );
            }
          }
          return rows.values.toList()
            ..sort((a, b) => _int(a.title).compareTo(_int(b.title)));
        case DanmakuPlatform.bahamut:
          final rows = await _bahamutEpisodes(cid);
          if (rows.isNotEmpty) return rows;
        case DanmakuPlatform.sohu:
          final rows = await _sohuEpisodes(cid);
          if (rows.isNotEmpty) return rows;
        case DanmakuPlatform.aiyifan:
          final rows = await _aiyifanEpisodes(cid);
          if (rows.isNotEmpty) return rows;
        case DanmakuPlatform.dandan:
          final rows = await _dandanEpisodes(cid);
          if (rows.isNotEmpty) return rows;
        case DanmakuPlatform.hanju:
          final rows = await _hanjuEpisodes(cid);
          if (rows.isNotEmpty) return rows;
        case DanmakuPlatform.renren:
          final rows = await _renrenEpisodes(cid);
          if (rows.isNotEmpty) return rows;
        case DanmakuPlatform.acfun:
          return [DanmakuEpisode.platform(DanmakuPlatform.acfun, cid, '正片')];
        case DanmakuPlatform.bili:
          break;
      }
    } catch (_) {
      if (fallback.isEmpty) rethrow;
    }
    return fallback;
  }

  Future<List<DanmakuEpisode>> _qqEpisodes(String cid) async {
    final rows = <String, DanmakuEpisode>{};
    final contexts = [
      'cid=$cid&detail_page_type=1&req_from=web_vsite&req_from_second_type=&req_type=0',
    ];
    for (var i = 0; i < contexts.length && i < 8; i++) {
      final response = await _json(
        Uri.https(
          'pbaccess.video.qq.com',
          '/trpc.universal_backend_service.page_server_rpc.PageServer/GetPageData',
          {
            'video_appid': '3000010',
            'vversion_name': '8.2.96',
            'vversion_platform': '2',
          },
        ),
        headers: {
          'Content-Type': 'application/json; charset=utf-8',
          'Referer': 'https://v.qq.com/',
        },
        body: jsonEncode({
          'has_cache': 1,
          'page_params': {
            'req_from': 'web_vsite',
            'page_id': 'vsite_episode_list',
            'page_type': 'detail_operation',
            'id_type': '1',
            'cid': cid,
            'page_context': contexts[i],
            'detail_page_type': '1',
          },
        }),
      );
      for (final group in _maps(response['data']?['module_list_datas'])) {
        for (final module in _maps(group['module_datas'])) {
          final tabs = _text(module['module_params']?['tabs']);
          if (i == 0 && tabs.startsWith('[')) {
            for (final tab in _maps(jsonDecode(tabs))) {
              final context = _text(tab['page_context']);
              if (tab['selected'] != true &&
                  context.isNotEmpty &&
                  !contexts.contains(context)) {
                contexts.add(context);
              }
            }
          }
          for (final item in _maps(module['item_data_lists']?['item_datas'])) {
            final p = item['item_params'];
            if (p is! Map ||
                !_validVid(p['vid']) ||
                _int(p['is_trailer']) == 1) {
              continue;
            }
            final number = _text(p['title']);
            if (_int(p['duration']) > 0 &&
                _int(p['duration']) < 180 &&
                _int(number) == 0) {
              continue;
            }
            rows[p['vid']] = DanmakuEpisode.platform(
              DanmakuPlatform.qq,
              p['vid'],
              number,
              subtitle: _text(p['video_subtitle']),
              seconds: _seconds(p['duration']),
            );
          }
        }
      }
    }
    return rows.values.toList();
  }

  Future<List<DanmakuEpisode>> _mangoEpisodes(String cid) async {
    Future<Map> fetch(String month) => _json(
      Uri.https('pcweb.api.mgtv.com', '/variety/showlist', {
        'allowedRC': '1',
        'collection_id': cid,
        'month': month,
        'page': '1',
        '_support': '10000000',
      }),
      headers: {'Referer': 'https://www.mgtv.com/'},
    );
    final data = await fetch('');
    final rows = <String, Map>{};
    void add(Map page) {
      for (final e in _maps(page['data']?['list'])) {
        if (_int(e['video_id']) > 0 && _int(e['isIntact']) == 1) {
          rows['${e['video_id']}'] = e;
        }
      }
    }

    final months = _maps(data['data']?['tab_m'])
        .map((m) => _text(m['m']))
        .where((m) => RegExp(r'^\d{6}$').hasMatch(m))
        .take(12)
        .toList();
    for (var start = 0; start < months.length; start += 3) {
      final pages = await Future.wait(
        months
            .skip(start)
            .take(3)
            .map((m) => fetch(m).catchError((_) => <String, dynamic>{})),
      );
      for (final page in pages) {
        add(page);
      }
    }
    add(data);
    return [
      for (final e in rows.values)
        DanmakuEpisode.platform(
          DanmakuPlatform.mango,
          '${e['video_id']}',
          _text(e['t1']),
          subtitle: _text(e['t2']),
          seconds: _seconds(e['time']),
          album: cid,
        ),
    ];
  }

  void _checkVideo(Object? data, String id) {
    if (data is! Map) return;
    final vid = data['vid'] ?? data['video_id'] ?? data['videoId'];
    if (vid != null && '$vid'.isNotEmpty && '$vid' != id) {
      throw const FormatException('弹幕分段与所选剧集不匹配');
    }
  }

  Future<DanmakuTrack> open(DanmakuEpisode ep, int ms) async {
    final id = ep.cid;
    final DanmakuTrack track;
    switch (ep.platform) {
      case DanmakuPlatform.qq:
        final base = await _json(
          Uri.https('dm.video.qq.com', '/barrage/base/$id'),
        );
        _checkVideo(base, id);
        final index = base['segment_index'] as Map;
        final segments = <int, String>{};
        for (final item in index.values.whereType<Map>()) {
          final path = _text(item['segment_name']);
          if (RegExp(r'^[a-zA-Z0-9_/=-]+$').hasMatch(path)) {
            segments[_int(item['segment_start'])] = path;
          }
        }
        if (segments.isEmpty) throw StateError('本集没有弹幕分段');
        final keys = segments.keys.toList()..sort();
        final step = keys.length > 1 ? keys[1] - keys.first : 30000;
        track = DanmakuTrack._segments(ep, step, (i) async {
          final path = segments[i * step];
          if (path == null) return [];
          final data = await _json(
            Uri.https('dm.video.qq.com', '/barrage/segment/$id/$path'),
          );
          _checkVideo(data, id);
          return _messages(_maps(data['barrage_list']), 'time_offset');
        });
      case DanmakuPlatform.mango:
        track = DanmakuTrack._segments(ep, 60000, (i) async {
          final data = await _json(
            Uri.https('galaxy.bz.mgtv.com', '/rdbarrage', {
              'vid': id,
              'cid': ep.album,
              'time': '${i * 60000}',
            }),
          );
          if (data['status'] != 0) throw StateError('芒果TV 分段请求失败');
          _checkVideo(data['data'], id);
          return _messages(_maps(data['data']?['items']), 'time');
        });
      case DanmakuPlatform.iqiyi:
        final path = id.padLeft(4, '0');
        final n = path.length;
        track = DanmakuTrack._segments(ep, 300000, (i) async {
          final data = await _bytes(
            Uri.https(
              'cmts.iqiyi.com',
              '/bullet/${path.substring(n - 4, n - 2)}/${path.substring(n - 2)}/${id}_300_${i + 1}.z',
            ),
          );
          final xml = <int>[];
          await for (final part in Stream.value(
            data,
          ).transform(ZLibDecoder())) {
            if (xml.length + part.length > 6 * 1024 * 1024) {
              throw const FormatException('弹幕过大');
            }
            xml.addAll(part);
          }
          return _decodeAway(xml);
        });
      case DanmakuPlatform.youku:
        track = DanmakuTrack._segments(ep, 60000, (i) => _youkuPage(id, i));
      case DanmakuPlatform.bahamut:
        return DanmakuTrack(ep, await _bahamutComments(id));
      case DanmakuPlatform.sohu:
        track = DanmakuTrack._segments(ep, 300000, (i) => _sohuPage(ep, i));
      case DanmakuPlatform.aiyifan:
        return DanmakuTrack(ep, await _aiyifanComments(ep));
      case DanmakuPlatform.dandan:
        return DanmakuTrack(ep, await _dandanComments(id));
      case DanmakuPlatform.hanju:
        return DanmakuTrack(ep, await _hanjuComments(id));
      case DanmakuPlatform.renren:
        return DanmakuTrack(ep, await _renrenComments(id));
      case DanmakuPlatform.acfun:
        return DanmakuTrack(ep, await _acfunComments(id));
      case DanmakuPlatform.bili:
        throw ArgumentError('哔哩哔哩使用整集弹幕');
    }
    await track.at(ms);
    return track;
  }

  static Future<List<CozyComment>> _decodeAway(List<int> xml) =>
      Isolate.run(() => _decodeIqiyi(xml));
  static List<CozyComment> _decodeIqiyi(List<int> bytes) {
    final xml = XmlDocument.parse(utf8.decode(bytes));
    return _messages(
      xml
          .findAllElements('bulletInfo')
          .map(
            (e) => {
              'time': _secondsToMilliseconds(
                e.getElement('showTime')?.innerText,
              ),
              'content': e.getElement('content')?.innerText,
              'likes':
                  e.getElement('likeCount')?.innerText ??
                  e.getElement('upCount')?.innerText,
            },
          ),
      'time',
    );
  }

  // Anonymous web session scoped to this player and the Youku API host only.
  // No account cookies, device identifiers, or persistent storage.
  Future<({String header, String token, int until})>? _session;
  static const _acs = 'acs.youku.com';
  static const _appKey = '24679788';
  Future<({String header, String token, int until})> _guest() async {
    final cookies = <String, String>{};
    await _bytes(
      Uri.https(_acs, '/h5/mtop.com.youku.aplatform.weakget/1.0/', {
        'jsv': '2.5.1',
        'appKey': _appKey,
      }),
      cookies: (lines) {
        for (final line in lines) {
          final pair = line.split(';').first;
          final name = pair.split('=').first;
          if (name == '_m_h5_tk' || name == '_m_h5_tk_enc') {
            cookies[name] = pair.substring(name.length + 1);
          }
        }
      },
    );
    if (cookies.length != 2) throw StateError('优酷访客会话不可用');
    final parts = cookies['_m_h5_tk']!.split('_');
    return (
      header: cookies.entries.map((e) => '${e.key}=${e.value}').join('; '),
      token: parts.first,
      until: _int(parts.last),
    );
  }

  static String _digest(String data) =>
      md5.convert(utf8.encode(data)).toString();
  final _random = Random.secure();
  late final _guestId = base64Encode(
    List.generate(16, (_) => _random.nextInt(256)),
  );
  Future<List<CozyComment>> _youkuPage(String id, int index) async {
    final future = _session ??= _guest();
    try {
      final session = await future;
      final now = DateTime.now().millisecondsSinceEpoch;
      if (session.until > 0 && session.until < now) {
        if (identical(_session, future)) _session = null;
        throw StateError('优酷会话已过期');
      }
      final params = {
        'ctime': now,
        'ctype': 10004,
        'cver': 'v1.0',
        'guid': _guestId,
        'mat': index,
        'mcount': 1,
        'pid': 0,
        'sver': '3.1.0',
        'type': 1,
        'vid': id,
      };
      final msg = base64Encode(utf8.encode(jsonEncode(params)));
      final payload = jsonEncode({
        ...params,
        'msg': msg,
        'sign': _digest('${msg}MkmC9SoIw6xCkSKHhJ7b5D2r51kBiREr'),
      });
      const api = 'mopen.youku.danmu.list';
      final data = await _json(
        Uri.https(_acs, '/h5/$api/1.0/', {
          'jsv': '2.5.6',
          'appKey': _appKey,
          't': '$now',
          'sign': _digest('${session.token}&$now&$_appKey&$payload'),
          'api': api,
          'v': '1.0',
          'type': 'originaljson',
          'dataType': 'jsonp',
          'timeout': '20000',
          'jsonpIncPrefix': 'utility',
        }),
        headers: {
          'Cookie': session.header,
          'Referer': 'https://v.youku.com/',
          'Content-Type': 'application/x-www-form-urlencoded',
        },
        body: 'data=${Uri.encodeQueryComponent(payload)}',
      );
      final result = data['data']?['result'];
      if (result is! String) throw StateError('优酷暂时无法返回弹幕');
      final rows = jsonDecode(result)['data']?['result'];
      if (rows is! List) throw StateError('优酷暂无可用分段');
      return _messages(_maps(rows), 'playat');
    } catch (_) {
      if (identical(future, _session)) _session = null;
      rethrow;
    }
  }

  String _randomString(int length, String alphabet) => String.fromCharCodes(
    List.generate(
      length,
      (_) => alphabet.codeUnitAt(_random.nextInt(alphabet.length)),
    ),
  );

  // ── 巴哈姆特动画疯 ─────────────────────────────────────────────
  static const _bahamutUa = 'Anime/2.29.2 (iOS 18.0; iPhone15,2)';

  Future<List<DanmakuShow>> searchBahamut(String title) async {
    final data = await _json(
      Uri.https('api.gamer.com.tw', '/mobile_app/anime/v1/search.php', {
        'kw': title,
      }),
      headers: {'User-Agent': _bahamutUa, 'Accept': 'application/json'},
    );
    final root = data['data'];
    final raw = root is Map
        ? (root['anime'] ??
              (root['data'] is Map ? root['data']['anime'] : null))
        : root;
    final result = <DanmakuShow>[];
    for (final item in _maps(raw)) {
      final sn = _str(
        item['video_sn'] ?? item['videoSn'] ?? item['anime_sn'] ?? item['sn'],
      );
      final name = _plain(item['title'] ?? item['name']);
      if (sn.isEmpty || name.isEmpty) continue;
      final info = _plain(item['info'] ?? item['description']);
      final year = _yearOf(info);
      final count =
          int.tryParse(RegExp(r'共\s*(\d+)\s*集').firstMatch(info)?[1] ?? '') ??
          int.tryParse(RegExp(r'(\d+)\s*集').firstMatch(info)?[1] ?? '') ??
          0;
      result.add((
        id: 'bahamut:$sn',
        title: name,
        description: [?year, if (count > 1) '$count 集'].join(' · '),
      ));
    }
    return result;
  }

  Future<List<DanmakuEpisode>> _bahamutEpisodes(String cid) async {
    final data = await _json(
      Uri.https('api.gamer.com.tw', '/anime/v1/video.php', {'videoSn': cid}),
      headers: {'User-Agent': _bahamutUa, 'Accept': 'application/json'},
    );
    final root = data['data'] is Map ? data['data'] as Map : data;
    final anime = root['anime'] is Map ? root['anime'] as Map : root;
    final raw = anime['episodes'];
    Iterable<Map> rows = const [];
    if (raw is List) {
      rows = _maps(raw);
    } else if (raw is Map) {
      final zero = raw['0'];
      if (zero is List) {
        rows = _maps(zero);
      } else {
        final list = raw.values.whereType<List>().firstOrNull;
        rows = list == null ? raw.values.whereType<Map>() : _maps(list);
      }
    }
    final result = <DanmakuEpisode>[];
    var index = 0;
    for (final row in rows) {
      index++;
      final sn = _str(
        row['videoSn'] ?? row['video_sn'] ?? row['sn'] ?? row['videoId'],
      );
      if (sn.isEmpty) continue;
      final label = _str(
        row['episode'] ?? row['episodeNo'] ?? row['title'] ?? row['name'],
      );
      result.add(
        DanmakuEpisode.platform(
          DanmakuPlatform.bahamut,
          sn,
          label.isEmpty ? '$index' : label,
          seconds: _seconds(row['duration'] ?? row['length']),
        ),
      );
    }
    return result;
  }

  Future<List<CozyComment>> _bahamutComments(String cid) async {
    try {
      final data = await _json(
        Uri.https('api.gamer.com.tw', '/anime/v1/danmu.php', {
          'geo': 'TW,HK',
          'videoSn': cid,
        }),
        headers: {'User-Agent': _bahamutUa, 'Accept': 'application/json'},
      );
      final root = data['data'] is Map ? data['data'] as Map : data;
      Object? raw = root['danmu'];
      if (raw == null && root['data'] is Map) {
        raw = (root['data'] as Map)['danmu'];
      }
      raw ??= data['danmu'];
      final result = _RankedComments();
      for (final row in _maps(raw).take(5000)) {
        final t = double.tryParse(_str(row['time'] ?? row['t']));
        if (t == null || t < 0 || t > 864000) continue;
        final comment = _comment(
          (t * 100).round(),
          row['text'] ?? row['content'] ?? row['m'],
        );
        if (comment != null) result.add(comment, row);
      }
      return result.result();
    } catch (_) {
      return const [];
    }
  }

  // ── 搜狐视频 ───────────────────────────────────────────────────
  Future<List<DanmakuShow>> searchSohu(String title) async {
    final ts = DateTime.now().millisecondsSinceEpoch.toString();
    final fpc = _digest('sohu-${_random.nextDouble()}$ts');
    final code = _digest('$ts${fpc}vxWaXm3C5SA9&fpc');
    final data = await _json(
      Uri.https('m.so.tv.sohu.com', '/search/pc/keyword', {
        'key': title,
        'type': '1',
        'page': '1',
        'page_size': '20',
        'user_id': '',
        'tabsChosen': '0',
        'poster': '4',
        'tuple': '6',
        'extSource': '1',
        'show_star_detail': '3',
        'pay': '1',
        'hl': '3',
        'uid': '${DateTime.now().microsecondsSinceEpoch}',
        'passport': '',
        'plat': '-1',
        'ssl': '0',
        'fpc': fpc,
        'timeStamp': ts,
        'code': code,
      }),
      headers: {
        'Accept': 'application/json, text/plain, */*',
        'Referer': 'https://tv.sohu.com/',
        'Origin': 'https://tv.sohu.com',
      },
    );
    final result = <DanmakuShow>[];
    for (final item in _maps(data['data']?['items'])) {
      if (_int(item['is_trailer']) == 1 ||
          _text(item['corner_mark']?['text']) == '预告') {
        continue;
      }
      final aid = _str(item['aid'] ?? item['vid']);
      final name = _plain(
        item['album_name'] ?? item['video_name'] ?? item['title'],
      ).replaceAll('<<<', '').replaceAll('>>>', '');
      if (aid.isEmpty || name.isEmpty) continue;
      final year = _yearOf(item['meta'] ?? item['year']);
      result.add((
        id: 'sohu:$aid',
        title: name,
        description: [?year].join(' · '),
      ));
    }
    return result;
  }

  Future<List<DanmakuEpisode>> _sohuEpisodes(String cid) async {
    final bytes = await _bytes(
      Uri.https('pl.hd.sohu.com', '/videolist', {
        'playlistid': cid,
        'api_key': 'f351515304020cad28c92f70f002261c',
      }),
      headers: {'Referer': 'https://tv.sohu.com/'},
    );
    var text = decodeCozyText(bytes, encoding: 'gbk');
    final left = text.indexOf('('), right = text.lastIndexOf(')');
    if (left >= 0 && right > left) text = text.substring(left + 1, right);
    final data = jsonDecode(text) as Map;
    final rows = _maps(data['videos'] ?? data['data']?['videos']);
    final result = <DanmakuEpisode>[];
    var index = 0;
    for (final row in rows) {
      index++;
      final vid = _str(row['vid'] ?? row['videoId']);
      if (vid.isEmpty) continue;
      final label = _text(row['name'] ?? row['video_name'] ?? row['title']);
      result.add(
        DanmakuEpisode.platform(
          DanmakuPlatform.sohu,
          vid,
          label.isEmpty ? '$index' : label,
          seconds: _seconds(row['playLength'] ?? row['duration']),
          album: cid,
        ),
      );
    }
    return result;
  }

  Future<List<CozyComment>> _sohuPage(DanmakuEpisode ep, int index) async {
    try {
      final data = await _json(
        Uri.https('api.danmu.tv.sohu.com', '/dmh5/dmListAll', {
          'act': 'dmlist_v2',
          'vid': ep.cid,
          'aid': ep.album,
          'pct': '2',
          'time_begin': '${index * 300}',
          'time_end': '${(index + 1) * 300}',
          'dct': '1',
          'request_from': 'h5_js',
        }),
        headers: {
          'Referer': 'https://tv.sohu.com/',
          'Accept': 'application/json, text/plain, */*',
        },
      );
      final root = data['info'] ?? data['data'] ?? data;
      final rows = root is Map ? _maps(root['comments']) : _maps(root);
      final result = _RankedComments();
      for (final row in rows.take(5000)) {
        final comment = _comment(
          _secondsMs(row['v'] ?? row['time']),
          row['c'] ?? row['content'] ?? row['text'],
        );
        if (comment != null) result.add(comment, row);
      }
      return result.result();
    } catch (_) {
      return const [];
    }
  }

  // ── 爱壹帆 ─────────────────────────────────────────────────────
  static const _aiyifanBase = 'https://api.tripdata.app';
  static const _aiyifanCommon = <String, String>{
    'User-Agent': 'okhttp-okgo/jeasonlzy',
    'Accept-Language': 'zh-CN,zh;q=0.8',
    'Lat': '0.0',
    'Lng': '0.0',
    'BundleId': 'com.cqcsy.ifvod',
    'AppVersion': '1.7.8',
    'System': 'Android',
    'SystemVersion': '17',
    'DeviceInfo': 'Xiaomi 23127PN0CC',
    'DeviceId': '2da4a414036a4332782795a031dcab6b4',
    'Version': 'V3',
    'Lang': '0',
  };
  ({String pub, String priv, int until})? _aiyifanConfig;

  Future<({String pub, String priv, int until})> _aiyifanSigning({
    bool refresh = false,
  }) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    final cached = _aiyifanConfig;
    if (!refresh && cached != null && now < cached.until) return cached;
    final seconds = now ~/ 1000;
    final query = '_t=$seconds';
    final data = await _json(
      Uri.parse('$_aiyifanBase/api/home/config?$query'),
      headers: {
        ..._aiyifanCommon,
        'x-timestamp': '$seconds',
        'x-pub': '',
        'x-sign': _digest('$query${seconds}57688*1-331@'),
      },
    );
    final config = data['data']?['list']?['pConfig'];
    if (config is! Map) throw StateError('爱壹帆签名配置不可用');
    final pub = _str(config['publicKey']);
    final rawPrivate = config['privateKey'];
    final priv = rawPrivate is List
        ? _str(rawPrivate.firstOrNull)
        : _str(rawPrivate);
    if (pub.isEmpty || priv.isEmpty) throw StateError('爱壹帆签名配置不可用');
    final value = (pub: pub, priv: priv, until: now + 30 * 60 * 1000);
    _aiyifanConfig = value;
    return value;
  }

  Future<Map> _aiyifanJson(
    String method,
    String path, {
    Map<String, String> params = const {},
    Map<String, dynamic>? body,
  }) async {
    for (var attempt = 0; ; attempt++) {
      final config = await _aiyifanSigning(refresh: attempt > 0);
      final ts = DateTime.now().millisecondsSinceEpoch ~/ 1000;
      final query = method == 'GET'
          ? (params.isEmpty
                ? '_t=$ts'
                : params.entries
                      .map(
                        (e) =>
                            '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}',
                      )
                      .join('&'))
          : '_t=$ts';
      try {
        final data = await _json(
          Uri.parse('$_aiyifanBase$path?$query'),
          headers: {
            ..._aiyifanCommon,
            'x-timestamp': '$ts',
            'x-pub': config.pub,
            'x-sign': _digest('$query$ts${config.priv}'),
            if (body != null) 'Content-Type': 'application/json; charset=utf-8',
          },
          body: body == null ? null : jsonEncode(body),
        );
        if (_int(data['ret']) != 200) throw StateError('爱壹帆请求失败');
        return data;
      } catch (_) {
        if (attempt == 0) {
          _aiyifanConfig = null;
          continue;
        }
        rethrow;
      }
    }
  }

  Future<List<DanmakuShow>> searchAiyifan(String title) async {
    final data = await _aiyifanJson(
      'POST',
      '/api/List/GetTitleGetData',
      body: {'SearchCriteria': title},
    );
    final result = <DanmakuShow>[];
    for (final item in _maps(data['data']?['list'])) {
      final key = _str(item['mediaKey'] ?? item['mediaId']);
      final name = _plain(item['title'] ?? item['name']);
      if (key.isEmpty || name.isEmpty) continue;
      final year = _yearOf(
        item['year'] ??
            item['releaseTime'] ??
            item['publishTime'] ??
            item['releaseDate'],
      );
      final count = _int(
        item['episodes'] is List
            ? (item['episodes'] as List).length
            : item['episodes'] ?? item['episodeCount'],
      );
      result.add((
        id: 'aiyifan:$key',
        title: name,
        description: [?year, if (count > 1) '$count 集'].join(' · '),
      ));
    }
    return result;
  }

  Future<List<DanmakuEpisode>> _aiyifanEpisodes(String cid) async {
    final data = await _aiyifanJson(
      'POST',
      '/api/Video/VideoChooseGather',
      body: {'mediaKey': cid},
    );
    final rows = _maps(data['data']?['list']);
    final result = <DanmakuEpisode>[];
    var index = 0;
    for (final row in rows) {
      index++;
      final vid = _str(
        row['uniqueID'] ?? row['episodeId'] ?? row['episodeKey'],
      );
      if (vid.isEmpty) continue;
      final label = _text(row['episodeTitle'] ?? row['title'] ?? row['name']);
      final type = _str(row['videoType']);
      result.add(
        DanmakuEpisode.platform(
          DanmakuPlatform.aiyifan,
          vid,
          label.isEmpty ? '$index' : label,
          album: '$cid|${type.isEmpty ? '1' : type}',
        ),
      );
    }
    return result;
  }

  Future<List<CozyComment>> _aiyifanComments(DanmakuEpisode ep) async {
    try {
      final parts = ep.album.split('|');
      final data = await _aiyifanJson(
        'GET',
        '/api/Video/GetBarrages',
        params: {
          'mediaKey': parts.first,
          'videoId': ep.cid,
          'videoType': parts.length > 1 && parts[1].isNotEmpty ? parts[1] : '1',
        },
      );
      final result = _RankedComments();
      for (final row in _maps(data['data']?['list']).take(5000)) {
        final text = _text(row['contxt']).isNotEmpty
            ? _text(row['contxt'])
            : _text(row['content'] ?? row['text']);
        final comment = _comment(
          _secondsMs(row['second'] ?? row['time']),
          text,
        );
        if (comment != null) result.add(comment, row);
      }
      return result.result();
    } catch (_) {
      return const [];
    }
  }

  // ── 弹弹play ───────────────────────────────────────────────────
  static const _ddpUa = 'LogVar Danmu API/1.0';
  Uri _ddpUri(String path) =>
      Uri.https('api.danmaku.weeblify.app', '/ddp/v1', {'path': path});

  Future<List<DanmakuShow>> searchDandan(String title) async {
    final data = await _json(
      _ddpUri('/v2/search/anime?keyword=${Uri.encodeQueryComponent(title)}'),
      headers: {'User-Agent': _ddpUa, 'Accept': 'application/json'},
    );
    final result = <DanmakuShow>[];
    for (final item in _maps(data['animes'])) {
      final id = _str(item['animeId']);
      final name = _plain(item['animeTitle'] ?? item['title']);
      if (id.isEmpty || name.isEmpty) continue;
      final year = _yearOf(item['startDate']);
      final type = _text(item['typeDescription'] ?? item['type']);
      result.add((
        id: 'dandan:$id',
        title: name,
        description: [?year, if (type.isNotEmpty) type].join(' · '),
      ));
    }
    return result;
  }

  Future<List<DanmakuEpisode>> _dandanEpisodes(String cid) async {
    final data = await _json(
      _ddpUri('/v2/bangumi/$cid'),
      headers: {'User-Agent': _ddpUa, 'Accept': 'application/json'},
    );
    final rows = _maps(data['bangumi']?['episodes']);
    final result = <DanmakuEpisode>[];
    for (final row in rows) {
      final id = _str(row['episodeId']);
      if (id.isEmpty) continue;
      final label = _text(
        row['episodeTitle'] ?? row['episodeNumber'] ?? row['title'],
      );
      result.add(
        DanmakuEpisode.platform(
          DanmakuPlatform.dandan,
          id,
          label.isEmpty ? '正片' : label,
        ),
      );
    }
    return result;
  }

  Future<List<CozyComment>> _dandanComments(String cid) async {
    try {
      final data = await _bytes(
        _ddpUri('/v2/comment/$cid?from=0&withRelated=true&chConvert=0'),
        headers: {'User-Agent': _ddpUa, 'Accept': 'application/json'},
      );
      return parseCozyDanmaku(utf8.decode(data, allowMalformed: true));
    } catch (_) {
      return const [];
    }
  }

  // ── 韩剧TV ─────────────────────────────────────────────────────
  static const _hanjuUkKey = 'f349wghhe784tqwh';
  static const _hanjuUkIv = 'd3w8hf94fidk38lk';
  static const _hanjuResponseKey = '34F9Q53w/HJW8E6Q';
  static const _hanjuSaid = 'fb3597b87601d5a7';
  static const _letters =
      '0123456789ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz';
  late final _hanjuUid = _randomString(20, _letters);
  late final _hanjuOa = _randomString(16, '0123456789abcdef');
  late final _hanjuInit = DateTime.now().millisecondsSinceEpoch;

  Map<String, String> _hanjuTvHeaders() {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final payload = jsonEncode({
      'emu': 0,
      'ou': 0,
      'it': _hanjuInit,
      'iit': _hanjuInit,
      'bs': 0,
      'uid': _hanjuUid,
      'isp': '',
      'pc': 0,
      'tm': 50,
      'd8m': '0,0,0,0,0,0,14,7',
      'md': '23127PN0CC',
      'dn': '',
      'osv': '16',
      'br': 50,
      'rpc': 0,
      'scc': 1,
      'plc': 1,
      'toc': 5,
      'tsc': 7,
      'ts': ts,
      'nw': 2,
      'px': '0',
      'ai': _hanjuSaid,
      'oa': _hanjuOa,
      'dpc': 0,
      'dsc': 0,
      'qpc': 0,
      'apad': 0,
    });
    final uidHash = _digest(_hanjuUid);
    return {
      'version': 'a_22570',
      'version-name': '1.7.2',
      'channel': 'xiaomi',
      'app-type': 'ztv',
      'User-Agent': 'ZTV/1.7.2 (23127PN0CC; Android 16; Scale/2.00)',
      'said': _hanjuSaid,
      'di': _aesEncryptBase64(_hanjuUid, _hanjuUkKey, _hanjuUkIv),
      'token': '',
      'uid': '',
      'rp': _aesEncryptBase64(
        payload,
        uidHash.substring(0, 16),
        uidHash.substring(16, 32),
      ),
      'Accept-Encoding': 'identity',
      'Connection': 'Keep-Alive',
    };
  }

  Map _hanjuDecode(Map raw) {
    final data = raw['data'];
    if (data is! String) {
      return data is Map ? data : raw;
    }
    final outerKey = _str(raw['key']).isNotEmpty
        ? _str(raw['key'])
        : _digest('$_hanjuUid${raw['ts'] ?? ''}');
    final mix = _digest('$outerKey$_hanjuResponseKey');
    final bytes = _aesDecryptBytes(
      base64Decode(data),
      mix.substring(0, 16),
      mix.substring(16, 32),
    );
    var text = utf8
        .decode(bytes, allowMalformed: true)
        .replaceAll(RegExp(r'[\x00-\x08\x0b\x0c\x0e-\x1f\x7f]'), '');
    final start = text.indexOf('{'), end = text.lastIndexOf('}');
    if (start < 0 || end <= start) throw const FormatException('韩剧TV 响应无效');
    final decoded = jsonDecode(text.substring(start, end + 1));
    return decoded is Map ? decoded : <String, dynamic>{};
  }

  Future<Map> _hanjuTvGet(String path) async {
    final data = await _json(
      Uri.parse('https://api.xiawen.tv$path'),
      headers: _hanjuTvHeaders(),
    );
    return _hanjuDecode(data);
  }

  Future<List<DanmakuShow>> searchHanju(String title) async {
    final data = await _hanjuTvGet(
      '/api/v1/aggregate/search?key=${Uri.encodeQueryComponent(title)}&scope=101&page=1',
    );
    final seriesData = data['seriesData'];
    Iterable<Map> rows = const [];
    if (seriesData is Map) {
      rows = _maps(seriesData['seriesList'] ?? seriesData['series']);
    }
    if (rows.isEmpty) rows = _maps(data['seriesList'] ?? data['series']);
    final result = <DanmakuShow>[];
    for (final item in rows) {
      final sid = _str(
        item['sid'] ?? item['seriesId'] ?? item['series_id'] ?? item['id'],
      );
      final name = _plain(item['name'] ?? item['title']);
      if (sid.isEmpty || name.isEmpty) continue;
      final year = _yearOf(
        item['publishTime'] ??
            item['updateTime'] ??
            item['releaseTime'] ??
            item['year'],
      );
      final count = _int(item['totalEpisode'] ?? item['episodeCount']);
      result.add((
        id: 'hanju:$sid',
        title: name,
        description: [?year, if (count > 1) '$count 集'].join(' · '),
      ));
    }
    return result;
  }

  List<DanmakuEpisode> _hanjuEpisodeRows(Iterable<Map> rows) {
    final result = <DanmakuEpisode>[];
    var index = 0;
    for (final row in rows) {
      index++;
      final pid = _str(
        row['pid'] ?? row['eid'] ?? row['episodeId'] ?? row['id'],
      );
      if (pid.isEmpty) continue;
      final serial = _str(
        row['serialNo'] ?? row['serial_no'] ?? row['episodeNo'] ?? row['sort'],
      );
      final title = _text(row['title'] ?? row['name']);
      final number = serial.isEmpty ? '$index' : serial;
      result.add(
        DanmakuEpisode.platform(
          DanmakuPlatform.hanju,
          pid,
          number,
          subtitle: title == number ? '' : title,
        ),
      );
    }
    return result;
  }

  Future<List<DanmakuEpisode>> _hanjuEpisodes(String cid) async {
    try {
      final decoded = await _hanjuTvGet(
        '/api/v1/series/detail/query?sid=${Uri.encodeQueryComponent(cid)}',
      );
      final rows = _maps(decoded['episodes'] ?? decoded['data']?['episodes']);
      final result = _hanjuEpisodeRows(rows);
      if (result.isNotEmpty) return result;
    } catch (_) {
      // 继续尝试韩小圈接口。
    }
    try {
      final data = await _json(
        Uri.https('hxqapi.hiyun.tv', '/api/series/detail', {'sid': cid}),
        headers: {
          'vc': 'a_8280',
          'vn': '6.8.2',
          'ch': 'xiaomi',
          'app': 'hj',
          'User-Agent': 'HanjuTV/6.8.2 (Redmi Note 12; Android 14; Scale/2.00)',
        },
      );
      return _hanjuEpisodeRows(_maps(data['data']?['playItems']));
    } catch (_) {
      return const [];
    }
  }

  Future<List<CozyComment>> _hanjuComments(String cid) async {
    try {
      final data = await _hanjuTvGet(
        '/api/v1/bulletchat/episode/get?eid=${Uri.encodeQueryComponent(cid)}&prevId=0&fromAxis=0&toAxis=100000000&offset=0',
      );
      final rows = _maps(
        data['bulletchats'] ??
            (data['data'] is Map ? data['data']['bulletchats'] : null),
      );
      final result = _RankedComments();
      for (final row in rows.take(10000)) {
        final comment = _comment(
          _milliseconds(row['t'] ?? row['time']),
          row['con'] ?? row['content'] ?? row['text'],
        );
        if (comment != null) result.add(comment, row);
      }
      return result.result();
    } catch (_) {
      return const [];
    }
  }

  // ── 人人视频 ───────────────────────────────────────────────────
  static const _renrenSecret = 'cf65GPholnICgyw1xbrpA79XVkizOdMq';
  static const _renrenDevice = 'tWEtIN7JG2DTDkBBigvj6A%3D%3D';
  late final _renrenAli =
      'aY${_randomString(22, 'ABCDEFGHIJKLMNOPQRSTUVWXYZabcdefghijklmnopqrstuvwxyz0123456789+/')}';

  String _renrenSign(String path, int ts, Map<String, String> params) {
    final keys = params.keys.toList()..sort();
    final buffer = StringBuffer('${path}t$ts');
    for (final key in keys) {
      buffer
        ..write(key)
        ..write(params[key]);
    }
    return _digest('${buffer.toString()}$_renrenSecret');
  }

  Map<String, String> _renrenHeaders(
    String path,
    int ts,
    Map<String, String> params,
  ) => {
    'clientVersion': '1.2.2',
    'p': 'Android',
    'deviceid': _renrenDevice,
    'token': '',
    'aliid': _renrenAli,
    'umid': '',
    'clienttype': 'android_qwtv_RRSP',
    'pkt': 'rrmj',
    't': '$ts',
    'sign': _renrenSign(path, ts, params),
    'isAgree': '1',
    'et': '2',
    'Accept-Encoding': 'gzip',
    'User-Agent': 'okhttp/3.12.13',
  };

  Future<List<int>> _renrenBytes(
    String host,
    String path,
    Map<String, String> params,
  ) async {
    final ts = DateTime.now().millisecondsSinceEpoch;
    final query = params.isEmpty
        ? ''
        : '?${params.entries.map((e) => '${Uri.encodeQueryComponent(e.key)}=${Uri.encodeQueryComponent(e.value)}').join('&')}';
    return _bytes(
      Uri.parse('https://$host$path$query'),
      headers: _renrenHeaders(path, ts, params),
    );
  }

  Future<Map> _renrenJson(
    String host,
    String path,
    Map<String, String> params,
  ) async {
    final bytes = await _renrenBytes(host, path, params);
    final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
    return decoded is Map ? decoded : <String, dynamic>{};
  }

  Future<List<DanmakuShow>> searchRenren(String title) async {
    final data = await _renrenJson('api.gorafie.com', '/qwtv/search', {
      'searchWord': title,
      'num': '30',
      'searchNext': '',
      'well': 'match',
    });
    if (_str(data['code']) != '0000') return [];
    final result = <DanmakuShow>[];
    for (final item in _maps(data['data'])) {
      final id = _str(item['id'] ?? item['seriesId']);
      final name = _plain(item['title'] ?? item['name']);
      if (id.isEmpty || name.isEmpty) continue;
      final year = _yearOf(item['year']);
      final classify = _text(item['classify']);
      result.add((
        id: 'renren:$id',
        title: name,
        description: [?year, if (classify.isNotEmpty) classify].join(' · '),
      ));
    }
    return result;
  }

  Future<List<DanmakuEpisode>> _renrenEpisodes(String cid) async {
    final data = await _renrenJson('api.gorafie.com', '/qwtv/drama/details', {
      'isAgeLimit': 'false',
      'seriesId': cid,
      'episodeId': '',
      'clarity': 'HD',
      'caption': '0',
      'hevcOpen': '1',
    });
    if (_str(data['code']) != '0000') return [];
    final detail = data['data'];
    final rows = _maps(detail is Map ? detail['episodeList'] : null);
    final result = <DanmakuEpisode>[];
    var index = 0;
    for (final row in rows) {
      index++;
      final sid = _str(row['sid'] ?? row['episodeId']);
      if (sid.isEmpty) continue;
      final number = _str(
        row['episodeNo'] ?? row['episodeNumber'] ?? row['serialNo'],
      );
      final name = _text(row['title'] ?? row['name']);
      final label = number.isEmpty ? '$index' : number;
      result.add(
        DanmakuEpisode.platform(
          DanmakuPlatform.renren,
          sid,
          label,
          subtitle: name == label ? '' : name,
        ),
      );
    }
    return result;
  }

  Future<List<CozyComment>> _renrenComments(String cid) async {
    try {
      final parts = cid.split('-');
      final realId = parts.length > 1 ? parts[1] : cid;
      final bytes = await _renrenBytes(
        'static-dm.qwdjapp.com',
        '/v1/produce/danmu/EPISODE/$realId',
        const {},
      );
      final decoded = jsonDecode(utf8.decode(bytes, allowMalformed: true));
      Iterable<Map> rows = const [];
      if (decoded is List) {
        rows = _maps(decoded);
      } else if (decoded is Map) {
        final raw = decoded['data'] ?? decoded['danmus'] ?? decoded['list'];
        rows = raw is List ? _maps(raw) : decoded.values.whereType<Map>();
      }
      final result = _RankedComments();
      for (final row in rows.take(10000)) {
        final p = _str(row['p']).split(',').first;
        final comment = _comment(
          _secondsMs(p),
          row['d'] ?? row['content'] ?? row['m'] ?? row['text'],
        );
        if (comment != null) result.add(comment, row);
      }
      return result.result();
    } catch (_) {
      return const [];
    }
  }

  // ── AcFun ──────────────────────────────────────────────────────
  Future<List<DanmakuShow>> searchAcfun(String title) async {
    final data = await _json(
      Uri.https('www.acfun.cn', '/rest/pc-direct/search/video', {
        'keyword': title,
        'pCursor': '1',
        'sortType': '1',
      }),
      headers: {'Referer': 'https://www.acfun.cn/'},
    );
    final rows = _maps(
      data['videoList'] ??
          (data['data'] is Map ? data['data']['videoList'] : null),
    );
    final result = <DanmakuShow>[];
    for (final item in rows) {
      final id = _str(item['videoId'] ?? item['id'] ?? item['aid']);
      final name = _plain(item['title'] ?? item['emTitle'] ?? item['name']);
      if (id.isEmpty || name.isEmpty) continue;
      final year = _yearOf(item['ctime'] ?? item['createTime']);
      final seconds = _seconds(item['playDuration'] ?? item['duration']);
      result.add((
        id: 'acfun:$id',
        title: name,
        description: [
          ?year,
          if (seconds > 0)
            '${seconds ~/ 60}:${(seconds % 60).toString().padLeft(2, '0')}',
        ].join(' · '),
      ));
    }
    return result;
  }

  Future<List<CozyComment>> _acfunComments(String cid) async {
    try {
      final result = _RankedComments();
      var cursor = '1';
      var seen = 0;
      for (var page = 0; page < 8; page++) {
        final body =
            'resourceId=${Uri.encodeQueryComponent(cid)}'
            '&resourceType=9&enableAdvanced=true'
            '&pcursor=${Uri.encodeQueryComponent(cursor)}'
            '&count=200&sortType=2&asc=true';
        final data = await _json(
          Uri.https('www.acfun.cn', '/rest/pc-direct/new-danmaku/list'),
          headers: {
            'Content-Type': 'application/x-www-form-urlencoded',
            'Referer': 'https://www.acfun.cn/',
            'Origin': 'https://www.acfun.cn',
          },
          body: body,
        );
        final rows = _maps(data['danmakus']);
        for (final row in rows) {
          final comment = _comment(
            _milliseconds(row['position']),
            row['body'] ?? row['content'] ?? row['text'],
          );
          if (comment != null) result.add(comment, row);
        }
        seen += rows.length;
        final total = _int(data['totalCount']);
        final next = _str(data['pcursor']);
        if (rows.isEmpty ||
            next.isEmpty ||
            next == cursor ||
            (total > 0 && seen >= total)) {
          break;
        }
        cursor = next;
      }
      return result.result();
    } catch (_) {
      return const [];
    }
  }
}
