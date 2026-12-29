import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

import 'network_path.dart';
import 'models.dart';
import 'web_rules.dart';
import 'text_encoding.dart';
import 'cloud_catalog.dart';
import 'netease_adapter.dart';
import 'drpy_runtime.dart';

// MoonTV/LunaTV stores MacCMS roots in a map, without the /vod action.
List<dynamic> cozyConfigSites(Map<String, dynamic> data) {
  if (data['sites'] is List) {
    return (data['sites'] as List).map((entry) {
      if (entry is! Map<String, dynamic> || {0, 1, 4}.contains(entry['type'])) {
        return entry;
      }
      // Only adapt explicit MacCMS endpoints, never infer a protocol from a host alone.
      final ext = entry['ext'];
      for (final value in [
        entry['api'],
        ext,
        if (ext is Map) ...[ext['api'], ext['url']],
      ]) {
        if (value is! String) continue;
        final uri = Uri.tryParse(value.trim());
        if (uri == null ||
            !{'http', 'https'}.contains(uri.scheme) ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty) {
          continue;
        }
        if (!RegExp(
          r'/(?:provide/+vod(?:/|$)|inc/api(?:json)?\.php$)',
          caseSensitive: false,
        ).hasMatch(uri.path)) {
          continue;
        }
        return {
          ...entry,
          'type':
              uri.path.contains('/at/xml') || uri.queryParameters['at'] == 'xml'
              ? 0
              : 1,
          'api': uri.toString(),
          'ext': '',
        };
      }
      return entry;
    }).toList();
  }
  final sites = data['api_site'];
  if (sites is! Map) throw const FormatException('配置中没有有效 sites 或 api_site');
  final entries = <Map<String, dynamic>>[];
  for (final entry in sites.entries) {
    final site = entry.value;
    if (site is! Map || site['api'] is! String) continue;
    final root = Uri.tryParse((site['api'] as String).trim());
    if (root == null ||
        !{'https', 'http'}.contains(root.scheme) ||
        root.host.isEmpty ||
        root.userInfo.isNotEmpty) {
      continue;
    }
    var path = root.path.replaceFirst(RegExp(r'/+$'), '');
    if (path.isEmpty) {
      path += '/api.php/provide/vod';
    }
    entries.add({
      'type': 1,
      'name': site['name'] ?? entry.key,
      'api': root.replace(path: '$path/').toString(),
    });
  }
  return entries;
}

class CozyHttpException implements Exception {
  const CozyHttpException(this.statusCode);
  final int statusCode;
  @override
  String toString() => '内容源返回 HTTP $statusCode';
}

abstract interface class CozyEngine {
  Future<List<CozySource>> importSources(Uri config);
  Future<CozyPage> browse(CozySource source, {String query = '', int page = 1});
  Future<List<String>> categories(CozySource source);
  Future<CozyVideo> detail(CozySource source, String id);
  CozyPlayback resolve(CozyEpisode episode);
  Future<CozyPlayback> play(CozySource source, CozyEpisode episode);
  void close();
}

/// CozyTV adapter for HTTP JSON and XML collection APIs.
class CozyHttpEngine implements CozyEngine {
  CozyHttpEngine({http.Client? client, CozyDrpyRuntime? drpy})
    : _client = client ?? PathClient(),
      _drpy = drpy ?? CozyDrpyRuntime();
  final CozyDrpyRuntime _drpy;
  final http.Client _client;
  late final _web = CozyWebRules(_client);
  late final _netease = CozyNeteaseAdapter((uri) => _get(uri));
  Future<String> _get(Uri uri, {Map<String, String> headers = const {}}) async {
    if (!{'http', 'https'}.contains(uri.scheme) || uri.host.isEmpty) {
      throw const FormatException('请输入有效的 HTTP/HTTPS 地址');
    }
    final response = await _client
        .get(uri, headers: headers)
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw CozyHttpException(response.statusCode);
    }
    return decodeCozyText(
      response.bodyBytes,
      responseContentType: response.headers['content-type'],
    ).replaceFirst('\uFEFF', '').trimLeft();
  }

  Map<String, dynamic> _json(String body) {
    final data = jsonDecode(body);
    if (data is! Map<String, dynamic>) {
      throw const FormatException('内容源应返回 JSON 对象');
    }
    return data;
  }

  @override
  Future<List<CozySource>> importSources(Uri config) async {
    final data = _json(await _get(config));
    final result = cozyConfigSites(data)
        .whereType<Map<String, dynamic>>()
        .expand((entry) {
          final web = cozyWebSource(entry, config);
          if (web != null) return [web];
          final catalog = CozyCloudCatalog.fromTvbox(entry, config).toList();
          if (catalog.isNotEmpty) return catalog;
          final raw = CozySource.fromJson(entry);
          return [
            CozySource.fromJson({
              ...raw.toJson(),
              'api': raw.api.toString().startsWith('csp_')
                  ? raw.api.toString()
                  : config.resolveUri(raw.api).toString(),
              if (raw.isDrpy) 'ext': config.resolve(raw.ext).toString(),
            }),
          ];
        })
        .toList();
    if (result.isEmpty) throw const FormatException('配置中没有站点');
    return result;
  }

  void _check(CozySource source) {
    if (!source.supported) {
      throw UnsupportedError(source.unsupportedReason);
    }
  }

  Uri _api(CozySource source, Map<String, String> params) => source.api.replace(
    queryParameters: {...source.api.queryParameters, ...params},
  );
  Future<CozyPage> _collection(
    CozySource source,
    Map<String, String> params,
    int page,
  ) async {
    final body = await _get(
      _api(source, {
        'ac': source.type == 0 ? 'videolist' : 'detail',
        ...params,
      }),
      headers: source.headers,
    );
    if (body.startsWith('<')) {
      final root = XmlDocument.parse(body).rootElement;
      final list = root.name.local == 'list' ? root : root.getElement('list');
      if (list == null) throw const FormatException('XML 接口没有返回影片 list 列表');
      final videos = list.findElements('video').map((video) {
        String? field(String name) => video.getElement(name)?.innerText.trim();
        final lines = video.getElement('dl')?.findElements('dd').toList() ?? [];
        return CozyVideo.fromJson({
          'vod_id': field('id'),
          'danmu': field('danmu') ?? field('danmaku'),
          'vod_name': field('name'),
          'vod_pic': field('pic'),
          'vod_content': field('des'),
          'vod_play_from': lines
              .map((line) => line.getAttribute('flag') ?? '')
              .join(r'$$$'),
          'vod_play_url': lines
              .map((line) => line.innerText.trim())
              .join(r'$$$'),
        });
      }).toList();
      return CozyPage(
        videos,
        page,
        int.tryParse(list.getAttribute('pagecount') ?? '') ?? page,
      );
    }
    final data = _json(body);
    if (source.type == 4) return _scriptPage(data, page);
    return CozyPage(
      _videos(data),
      page,
      int.tryParse('${data['pagecount']}') ?? page,
    );
  }

  @override
  Future<CozyPage> browse(
    CozySource source, {
    String query = '',
    int page = 1,
  }) async {
    _check(source);
    if (source.isWebRule) return _web.browse(source, query, page);
    if (source.type == 4) {
      final data = _json(
        await _get(
          _api(source, {
            'pg': '$page',
            if (query.trim().isNotEmpty) ...{
              'wd': query.trim(),
              'quick': 'false',
            },
          }),
          headers: source.headers,
        ),
      );
      return _scriptPage(data, page);
    }
    if (source.isNetease) return _netease.browse(query: query, page: page);
    if (source.isScript) {
      if (query.trim().isNotEmpty) {
        return _scriptPage(
          await _drpy.call(source, 'search', [query.trim(), false, page]),
          page,
        );
      }
      final home = await _drpy.call(source, 'home', [false]);
      final classes = home['class'];
      if (classes is! List || classes.isEmpty) {
        return _scriptPage(await _drpy.call(source, 'homeVod', ['']), page);
      }
      return _scriptPage(
        await _drpy.call(source, 'category', [
          '${(classes.first as Map)['type_id']}',
          page,
          false,
          <String, String>{},
        ]),
        page,
      );
    }
    return _collection(source, {
      'pg': '$page',
      if (query.trim().isNotEmpty) 'wd': query.trim(),
    }, page);
  }

  @override
  Future<List<String>> categories(CozySource source) async {
    _check(source);
    if (source.isCloudCatalog ||
        source.isWebRule ||
        source.isNetease ||
        source.isScript ||
        (source.type != 0 && source.type != 1)) {
      return const [];
    }
    final body = await _get(
      _api(source, {'ac': 'list', 'pg': '1'}),
      headers: source.headers,
    );
    if (body.startsWith('<')) {
      final root = XmlDocument.parse(body).rootElement;
      final list = root.name.local == 'class' ? root : root.getElement('class');
      return list
              ?.findElements('ty')
              .map((e) => e.innerText.trim())
              .where((name) => name.isNotEmpty)
              .toList() ??
          const [];
    }
    final data = _json(body);
    final raw = data['class'] ?? data['classes'] ?? data['types'];
    if (raw is! List) return const [];
    return [
      for (final entry in raw)
        if (entry is Map)
          '${entry['type_name'] ?? entry['name'] ?? ''}'.trim()
        else
          '$entry'.trim(),
    ].where((name) => name.isNotEmpty).toList();
  }

  List<CozyVideo> _videos(Map<String, dynamic> data) {
    if (data['list'] is! List) throw const FormatException('接口没有返回影片 list 列表');
    return (data['list'] as List)
        .whereType<Map<String, dynamic>>()
        .map(CozyVideo.fromJson)
        .toList();
  }

  CozyPage _scriptPage(Map<String, dynamic> data, int page) => CozyPage(
    (data['list'] as List? ?? [])
        .whereType<Map>()
        .map(
          (entry) => CozyVideo.fromJson(
            Map<String, dynamic>.from(entry),
            script: true,
          ),
        )
        .toList(),
    page,
    int.tryParse('${data['pagecount']}') ?? page,
  );

  @override
  Future<CozyVideo> detail(CozySource source, String id) async {
    _check(source);
    if (source.isWebRule) return _web.detail(source, id);
    if (source.isNetease) return _netease.detail(id);
    if (source.isScript) {
      final result = _scriptPage(await _drpy.call(source, 'detail', [id]), 1);
      if (result.videos.isEmpty) throw const FormatException('脚本返回的影片详情为空');
      return result.videos.first;
    }
    final videos = (await _collection(source, {'ids': id}, 1)).videos;
    if (videos.isEmpty) throw const FormatException('影片详情为空');
    final detail = videos.first;
    if (detail.lines.isNotEmpty &&
        detail.lines.every((line) => line.name.toLowerCase() == 'feifan') &&
        RegExp(r'/provide/vod/?$').hasMatch(source.api.path)) {
      try {
        final alternate = await _collection(source, {
          'ids': id,
          'from': 'ffm3u8',
        }, 1);
        for (final match in alternate.videos) {
          if (match.id != detail.id || match.title != detail.title) continue;
          final direct = match.lines.where(
            (l) => l.name.toLowerCase() == 'ffm3u8',
          );
          if (direct.isNotEmpty) {
            return CozyVideo(
              id: detail.id,
              title: detail.title,
              poster: detail.poster,
              year: detail.year,
              description: detail.description,
              lines: [...direct, ...detail.lines],
            );
          }
        }
      } catch (_) {
        // The original player page remains usable if the alternate isn't offered.
      }
    }
    return detail;
  }

  @override
  CozyPlayback resolve(CozyEpisode episode) {
    final path = episode.url.path.toLowerCase();
    if (!path.endsWith('.m3u8') && !path.endsWith('.mp4')) {
      throw UnsupportedError('此线路未识别为 m3u8/mp4 直链；网页解析和特殊源暂未接入');
    }
    return CozyPlayback(episode.url);
  }

  @override
  Future<CozyPlayback> play(CozySource source, CozyEpisode episode) async {
    if ((!source.isScript && source.type != 4) ||
        source.isNetease ||
        !episode.script) {
      final uri = episode.url;
      if (!{'http', 'https'}.contains(uri.scheme) || uri.host.isEmpty) {
        throw const FormatException('媒体地址无效');
      }
      // The URL may be an extensionless CDN endpoint. Detection checks bytes;
      // the player checks the actual stream. A filename is not a media format.
      return CozyPlayback(
        uri,
        danmaku: episode.danmaku,
        inlineDanmaku: episode.inlineDanmaku,
      );
    }
    final id = episode.playId ?? episode.url.toString();
    final result = source.type == 4
        ? _json(
            await _get(
              _api(source, {'play': id, 'flag': episode.flag}),
              headers: source.headers,
            ),
          )
        : await _drpy.call(source, 'play', [episode.flag, id, <String>[]]);
    final choices = <String, Uri>{};
    final urls = result['url'];
    void add(Object? label, Object? value) {
      if (value is! String || choices.length >= 64) return;
      final url = Uri.tryParse(value.trim());
      if (url == null ||
          !{'https', 'http'}.contains(url.scheme) ||
          url.host.isEmpty ||
          url.userInfo.isNotEmpty ||
          choices.containsValue(url)) {
        return;
      }
      final name = label?.toString().trim() ?? '';
      final key = name.isEmpty ? '线路 ${choices.length + 1}' : name;
      choices[choices.containsKey(key) ? '$key · ${choices.length + 1}' : key] =
          url;
    }

    void collect(Object? values) {
      if (values is Map) {
        if (values.containsKey('url')) {
          add(
            values['name'] ?? values['quality'] ?? values['label'],
            values['url'],
          );
        } else {
          values.forEach(add);
        }
      } else if (values is List) {
        for (var i = 0; i < values.length; i++) {
          final entry = values[i];
          if (entry is Map) {
            collect(entry);
          } else if (entry is String &&
              entry.startsWith(RegExp(r'https?://'))) {
            add(null, entry);
          } else if (i + 1 < values.length && values[i + 1] is String) {
            add(entry, values[++i]);
          }
        }
      }
    }

    final extra = result['urls'] ?? result['qualities'];
    if (urls is String && (extra is List || extra is Map)) {
      add('默认', urls);
    }
    collect(urls);
    collect(extra);
    final uri = urls is String && choices.isEmpty
        ? Uri.tryParse(urls.trim())
        : choices.values.firstOrNull;
    if (uri == null ||
        !{'http', 'https'}.contains(uri.scheme) ||
        uri.host.isEmpty) {
      throw const FormatException('规则没有返回可用的媒体地址');
    }
    final headers = <String, String>{
      if (source.isScript)
        ...await _drpy.transport.playbackHeaders(
          jsonEncode([source.api.toString(), source.ext, source.headers]),
          uri,
        ),
      if (result['header'] is Map)
        for (final e in (result['header'] as Map).entries)
          '${e.key}': '${e.value}',
    };
    final danmaku = sourceDanmaku(result) ?? episode.danmaku;
    choices.removeWhere(
      (_, url) => url.origin != uri.origin && headers.isNotEmpty,
    );
    return CozyPlayback(
      uri,
      headers: headers,
      danmaku: danmaku,
      inlineDanmaku:
          sourceInlineDanmaku(result['danmaku'] ?? result['danmu']) ??
          episode.inlineDanmaku,
      renditions: choices,
    );
  }

  @override
  void close() {
    _drpy.close();
    _client.close();
  }
}
