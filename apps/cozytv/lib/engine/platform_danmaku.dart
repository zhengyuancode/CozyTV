part of 'danmaku.dart';

/// Keep a small sliding window. Segment numbers are zero-based locally.
class OnlineComments {
  OnlineComments.whole(this.source, this.items) : _index = null, _read = null;
  OnlineComments._(this.source, this._index, this._read) : items = const [];

  final String source;
  List<CozyComment> items;
  final int Function(int milliseconds)? _index;
  final Future<List<CozyComment>> Function(int index)? _read;
  final _cache = <int, List<CozyComment>>{};
  int? _current;
  int _revision = 0;
  bool get segmented => _read != null;

  Future<bool> update(Duration position) async {
    if (_index == null) return false;
    final current = _index(position.inMilliseconds);
    if (current == _current || current < 0) return false;
    _current = current;
    final revision = ++_revision;
    await Future.wait(
      [current, current + 1].map((index) async {
        if (_cache.containsKey(index)) return;
        try {
          final list = await _read!(index);
          if (revision == _revision) _cache[index] = list;
        } catch (_) {
          // A missing segment should not take down the entire track.
        }
      }),
    );
    if (revision != _revision) return false;
    _cache.removeWhere((key, _) => key < current - 1 || key > current + 1);
    final unique = <CozyComment>{for (final chunk in _cache.values) ...chunk};
    items = unique.toList()
      ..sort((a, b) => a.milliseconds.compareTo(b.milliseconds));
    return true;
  }
}

const _browser =
    'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) AppleWebKit/537.36 (KHTML, like Gecko) Chrome/131.0.0.0 Safari/537.36';

class _Platforms {
  _Platforms(this.client);
  final http.Client client;

  Future<List<int>> _get(
    Uri url, {
    Map<String, String> headers = const {},
    String? form,
  }) async {
    final (status, data) = await readCloudResponse(
      client,
      form == null ? 'GET' : 'POST',
      url,
      headers: {'User-Agent': _browser, ...headers},
      body: form,
      limit: 4 * 1024 * 1024,
      timeout: const Duration(seconds: 6),
    );
    if (status != 200) throw const FormatException('弹幕接口不可用');
    return data;
  }

  Future<Map> _json(Uri url) async =>
      jsonDecode(utf8.decode(await _get(url))) as Map;

  Future<OnlineComments?> find(
    String title,
    String episode,
    String year,
    Duration position,
  ) async {
    final number = CozyDanmakuClient.episodeNumber(episode);
    final search = await _json(
      Uri.https('api.so.360kan.com', '/index', {
        'force_v': '1',
        'kw': title,
        'from': '',
        'pageno': '1',
        'v_ap': '1',
        'tab': 'all',
      }),
    );
    final rows = search['data']?['longData']?['rows'];
    if (rows is! List) return null;
    final matches = rows.whereType<Map>().where((row) {
      if (!cozyTitleMatches(title, '${row['titleTxt'] ?? ''}')) return false;
      if (RegExp(r'^\d{4}$').hasMatch(year) &&
          row['year'] != null &&
          '${row['year']}' != year) {
        return false;
      }
      return (number == null ? {'1'} : {'2', '4'}).contains('${row['cat_id']}');
    }).toList();
    if (matches.length != 1) return null;
    final show = matches.single;
    final links = show['playlinks'];
    final tried = <String>{};
    for (final site in ['${show['seriesSite']}', 'qq', 'qiyi', 'youku']) {
      if (!{'qq', 'qiyi', 'youku'}.contains(site) || !tried.add(site)) continue;
      if ((links is! Map || !links.containsKey(site)) &&
          site != show['seriesSite']) {
        continue;
      }
      try {
        final raw = number == null
            ? links[site]
            : await _episode(show, site, number);
        if (raw is! String) continue;
        final url = Uri.tryParse(raw);
        if (url == null ||
            !{'http', 'https'}.contains(url.scheme) ||
            url.userInfo.isNotEmpty ||
            url.hasPort) {
          continue;
        }
        // Catalog URLs are data only. Never fetch an arbitrary link or forward its query.
        final track = await switch (site) {
          'qq' => _tencent(url),
          'qiyi' => _iqiyi(url),
          _ => _youku(url),
        };
        await track.update(position);
        if (track.items.isNotEmpty) return track;
      } catch (_) {
        continue;
      }
    }
    return null;
  }

  Future<String?> _episode(Map show, String site, int number) async {
    var list = show['seriesSite'] == site ? show['seriesPlaylinks'] : null;
    if (list is! List || list.length < number) {
      final id = show['en_id'];
      if (id is! String || !RegExp(r'^[a-zA-Z0-9_-]{1,80}$').hasMatch(id)) {
        return null;
      }
      final response = await _json(
        Uri.https('api.so.360kan.com', '/episodesv2', {
          'v_ap': '1',
          's': jsonEncode([
            {'cat_id': '${show['cat_id']}', 'ent_id': id, 'site': site},
          ]),
        }),
      );
      final series = (response['data'] as List).single;
      if (series['site'] != site || series['ent_id'] != id) return null;
      final html = series['seriesHTML'];
      list = html['seriesPlaylinks'] ?? html['series_playlinks'];
    }
    if (list is! List || list.length < number) return null;
    final item = list[number - 1];
    if (item is String) return item;
    if (item is! Map) return null;
    final explicit =
        item['playlink_num'] ??
        RegExp(r'^cont_out_\d+_\d+_(\d+)$')
            .firstMatch('${item["c"]}')
            ?.group(1);
    if (explicit != null && int.tryParse('$explicit') != number) return null;
    return item['url'] as String?;
  }

  Future<OnlineComments> _tencent(Uri link) async {
    if (link.host != 'v.qq.com') throw const FormatException();
    final id = RegExp(r'^/x/(?:cover/[\w-]+|page)/([a-zA-Z0-9]{11})\.html$')
        .firstMatch(link.path)
        ?.group(1);
    if (id == null) throw const FormatException();
    const host = 'dm.video.qq.com';
    final base = await _json(Uri.https(host, '/barrage/base/$id'));
    final segments = <({int start, String name})>[];
    for (final row in (base['segment_index'] as Map).values.take(2000)) {
      final start = int.tryParse('${row['segment_start']}');
      final name = row['segment_name'];
      if (start != null &&
          start >= 0 &&
          name is String &&
          RegExp(r'^[a-zA-Z0-9_/-]{1,120}$').hasMatch(name)) {
        segments.add((start: start, name: name));
      }
    }
    segments.sort((a, b) => a.start.compareTo(b.start));
    return OnlineComments._(
      '腾讯视频',
      (time) => segments.lastIndexWhere((s) => s.start <= time),
      (n) async {
        if (n >= segments.length) return [];
        final data = await _json(
          Uri.https(host, '/barrage/segment/$id/${segments[n].name}'),
        );
        return _milliseconds(data['barrage_list'], 'time_offset');
      },
    );
  }

  Future<OnlineComments> _iqiyi(Uri link) async {
    if (!{'www.iqiyi.com', 'm.iqiyi.com', 'iqiyi.com'}.contains(link.host)) {
      throw const FormatException();
    }
    final slug = RegExp(r'^/v_(\w+)\.html$').firstMatch(link.path)?.group(1);
    if (slug == null) throw const FormatException();
    final info = await _json(
      Uri.https('pcw-api.iq.com', '/api/decode/$slug', {
        'platformId': '3',
        'modeCode': 'intl',
        'langCode': 'sg',
      }),
    );
    final id = '${info['data']}';
    if (!RegExp(r'^[1-9]\d{3,19}$').hasMatch(id)) throw const FormatException();
    final tail = id.substring(id.length - 4);
    return OnlineComments._('爱奇艺', (time) => time ~/ 300000, (n) async {
      final url = Uri.https(
        'cmts.iqiyi.com',
        '/bullet/${tail.substring(0, 2)}/${tail.substring(2)}/${id}_300_${n + 1}.z',
      );
      return _parseIqiyi(await _get(url));
    });
  }

  Future<OnlineComments> _youku(Uri link) async {
    if (link.host != 'v.youku.com') throw const FormatException();
    final vid = link.path == '/video'
        ? link.queryParameters['vid']
        : RegExp(r'^/v_show/id_([\w=-]+)\.html$')
              .firstMatch(link.path)
              ?.group(1);
    if (vid == null || !RegExp(r'^X[\w-]{5,50}={0,2}$').hasMatch(vid)) {
      throw const FormatException();
    }
    final session = _YoukuSession(this, vid);
    return OnlineComments._('优酷', (time) => time ~/ 60000, session.read);
  }
}

CozyComment? _comment(int? ms, Object? message) {
  if (ms == null || ms < 0 || ms > 86400000 || message is! String) return null;
  final text = message.replaceAll(RegExp(r'\s+'), ' ').trim();
  return text.isEmpty
      ? null
      : (milliseconds: ms, text: String.fromCharCodes(text.runes.take(96)));
}

List<CozyComment> _milliseconds(Object? rows, String key) {
  if (rows is! List) return [];
  return [
    for (final row in rows.whereType<Map>().take(12000))
      if (_comment(int.tryParse('${row[key]}'), row['content'])
          case final value?)
        value,
  ];
}

Future<List<CozyComment>> _parseIqiyi(List<int> bytes) => Isolate.run(() async {
  final output = <int>[];
  await for (final chunk in Stream.value(bytes).transform(ZLibDecoder())) {
    if (output.length + chunk.length > 8 * 1024 * 1024) {
      throw const FormatException('弹幕过大');
    }
    output.addAll(chunk);
  }
  final xml = XmlDocument.parse(utf8.decode(output));
  final items = <CozyComment>[];
  for (final node in xml.findAllElements('bulletInfo').take(12000)) {
    final time = double.tryParse(node.getElement('showTime')?.innerText ?? '');
    if (time == null || !time.isFinite || time < 0 || time > 86400) continue;
    final item = _comment(
      (time * 1000).round(),
      node.getElement('content')?.innerText,
    );
    if (item != null) items.add(item);
  }
  return items;
});

/// Public web guest session, held only for the current episode. Never uses
/// account storage, browser cookies, the video URL, or the user's filename.
class _YoukuSession {
  _YoukuSession(this.api, this.vid);
  final _Platforms api;
  final String vid;
  static const _host = 'acs.youku.com';
  static const _app = '24679788';
  final _random = Random.secure();
  late final _guid = base64Url.encode(
    List.generate(18, (_) => _random.nextInt(256)),
  );
  Future<({String token, String cookies})>? _session;
  DateTime? _created;

  Future<({String token, String cookies})> _guest() async {
    final req = http.Request(
      'GET',
      Uri.https(_host, '/h5/mtop.com.youku.aplatform.weakget/1.0/', {
        'jsv': '2.5.1',
        'appKey': _app,
      }),
    )..followRedirects = false;
    req.headers['User-Agent'] = _browser;
    final response = await api.client
        .send(req)
        .timeout(const Duration(seconds: 6));
    await response.stream.listen(null).cancel();
    final raw = response.headers['set-cookie'] ?? '';
    String cookie(String key) {
      final value = RegExp('(?:^|,\\s*)$key=([^;,\\s]+)')
          .firstMatch(raw)
          ?.group(1);
      if (response.statusCode != 200 || value == null || value.length > 1024) {
        throw const FormatException();
      }
      return value;
    }

    final key = cookie('_m_h5_tk');
    final enc = cookie('_m_h5_tk_enc');
    return (
      token: key.split('_').first,
      cookies: '_m_h5_tk=$key; _m_h5_tk_enc=$enc',
    );
  }

  String _digest(String value) => md5.convert(utf8.encode(value)).toString();

  Future<List<CozyComment>> read(int index) async {
    if (_created == null ||
        DateTime.now().difference(_created!) > const Duration(minutes: 10)) {
      _session = _guest();
      _created = DateTime.now();
    }
    final guest = await _session!;
    const method = 'mopen.youku.danmu.list';
    final now = DateTime.now().millisecondsSinceEpoch;
    final fields = {
      'ctime': now,
      'ctype': 10004,
      'cver': 'v1.0',
      'guid': _guid,
      'mat': index,
      'mcount': 1,
      'pid': 0,
      'sver': '3.1.0',
      'type': 1,
      'vid': vid,
    };
    final msg = base64Encode(utf8.encode(jsonEncode(fields)));
    final data = jsonEncode({
      ...fields,
      'msg': msg,
      'sign': _digest('${msg}MkmC9SoIw6xCkSKHhJ7b5D2r51kBiREr'),
    });
    final url = Uri.https(_host, '/h5/$method/1.0/', {
      'jsv': '2.5.6',
      'appKey': _app,
      't': '$now',
      'sign': _digest('${guest.token}&$now&$_app&$data'),
      'api': method,
      'v': '1.0',
      'type': 'originaljson',
      'dataType': 'jsonp',
      'timeout': '20000',
      'jsonpIncPrefix': 'utility',
    });
    final bytes = await api._get(
      url,
      headers: {
        'Cookie': guest.cookies,
        'Referer': 'https://v.youku.com/',
        'Content-Type': 'application/x-www-form-urlencoded',
      },
      form: Uri(queryParameters: {'data': data}).query,
    );
    final response = jsonDecode(utf8.decode(bytes));
    final raw = response['data']?['result'];
    final result = raw is String ? jsonDecode(raw) : raw;
    return _milliseconds(result?['data']?['result'], 'playat');
  }
}
