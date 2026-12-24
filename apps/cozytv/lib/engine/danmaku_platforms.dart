part of 'danmaku.dart';

enum DanmakuPlatform {
  bili('哔哩哔哩', 1),
  qq('腾讯视频', 2),
  iqiyi('爱奇艺', 4),
  youku('优酷', 8),
  mango('芒果TV', 16);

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
}
