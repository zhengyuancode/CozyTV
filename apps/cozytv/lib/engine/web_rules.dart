import 'dart:async';
import 'dart:convert';

import 'package:html/dom.dart';
import 'package:html/parser.dart';
import 'package:http/http.dart' as http;

import 'models.dart';
import 'text_encoding.dart';

// Import only declarative fields. The manifest's jar, scripts, cookies,
// external parsers and arbitrary request headers are never used.
const _prefix = 'cozytv:xbpq:';
const _fields = [
  '搜索列表数组规则',
  '搜索片单图片',
  '搜索片单标题',
  '搜索片单链接',
  '线路列表数组规则',
  '选集列表数组规则',
  '选集标题',
  '选集链接',
  '简介详情',
  '搜索url',
  '搜索二次截取',
  '搜索数组',
  '搜索标题',
  '搜索链接',
  '搜索图片',
  '数组',
  '标题',
  '链接',
  '图片',
  '简介',
  '线路数组',
  '线路标题',
  '播放数组',
  '播放列表',
  '播放链接',
  '播放标题',
  '倒序',
  '编码',
];

bool _public(Uri u) =>
    u.scheme == 'https' &&
    !u.hasPort &&
    u.userInfo.isEmpty &&
    !u.host.endsWith('.local') &&
    !u.host.endsWith('.localhost') &&
    RegExp(r'^(?:[a-z0-9-]+\.)+[a-z]{2,63}$').hasMatch(u.host);

Uri? _origin(Object? value) {
  if (value is! String) return null;
  final u = Uri.tryParse(value.trim());
  if (u == null || !_public(u)) return null;
  return Uri.https(u.host, '/');
}

Map<String, String> _filter(Map raw) => {
  if (raw['搜索列表数组规则'] is String && raw['搜索链接'] is String) '搜索url': raw['搜索链接'],
  if (raw['是否反转选集序列'] == '1') '倒序': '1',
  if (raw['网页编码格式'] is String) '编码': raw['网页编码格式'],
  for (final key in _fields)
    if (raw[key] is String &&
        (raw[key] as String).length <= 2048 &&
        (raw[key] as String).trim().isNotEmpty)
      key: (raw[key] as String).trim(),
};

Uri? _home(Map raw) =>
    _origin(raw['主页url']) ??
    _origin(raw['分类url']) ??
    _origin(raw['搜索url']) ??
    _origin(raw['分类链接']) ??
    _origin(raw['搜索链接']);

CozySource? cozyWebSource(Map entry, Uri manifest) {
  if ('${entry['type']}' != '3') return null;
  final api = '${entry['api']}'.toLowerCase();
  var ext = entry['ext'];
  if (ext is String && ext.trimLeft().startsWith('{')) {
    try {
      ext = jsonDecode(ext);
    } on FormatException {
      return null;
    }
  }
  Uri? base;
  String rules = '{}';
  if (api == 'csp_xbpq' || api == 'csp_xyqhiker') {
    if (ext is Map) {
      base = _home(ext);
      rules = jsonEncode(_filter(ext));
    } else if (ext is String && ext.trim().isNotEmpty) {
      final ref = Uri.tryParse(ext.trim());
      if (ref == null) return null;
      base = manifest.resolveUri(ref);
      if (!_public(base) || !base.path.toLowerCase().endsWith('.json')) {
        return null;
      }
      rules = 'remote';
    }
  } else if (const {
    'csp_hdmoli',
    'csp_libvio',
    'csp_jpys',
    'csp_fengye',
    'csp_saohuo',
    'csp_czsapp',
    'csp_maccms',
    'csp_mac',
    'csp_mytv',
  }.contains(api)) {
    // Site-only plugins: require a real search form and a playable sample.
    final sites = ext is Map ? ext['site'] : ext;
    final values = sites is List ? sites : '$sites'.split(',');
    for (final value in values.take(4)) {
      base = _origin(value);
      if (base != null) break;
    }
  }
  if (base == null) return null;
  return CozySource(
    id: '${entry['key'] ?? base.host}',
    name: '${entry['name'] ?? base.host}',
    type: 3,
    api: base,
    ext: '$_prefix$rules',
    origins: [manifest.toString()],
  );
}

class CozyWebRules {
  CozyWebRules(this._client);
  final http.Client _client;
  final _loaded = <String, _Website>{};

  Future<String> _read(Uri uri, {String? encoding, bool github = false}) async {
    if (!_public(uri)) throw const FormatException('网页规则仅支持公开 HTTPS 地址');
    final request = http.Request('GET', uri)..followRedirects = false;
    if (github) request.headers['Accept'] = 'application/vnd.github.raw+json';
    final response = await _client
        .send(request)
        .timeout(const Duration(seconds: 10));
    final bytes = <int>[];
    final limit = github || uri.path.endsWith('.json')
        ? 128 * 1024
        : 2 * 1024 * 1024;
    final stream = StreamIterator(response.stream);
    try {
      if (response.statusCode != 200) {
        throw FormatException('网页规则请求返回 HTTP ${response.statusCode}');
      }
      while (await stream.moveNext().timeout(const Duration(seconds: 8))) {
        if (bytes.length + stream.current.length > limit) {
          throw const FormatException('网页规则响应过大');
        }
        bytes.addAll(stream.current);
      }
    } finally {
      unawaited(stream.cancel().catchError((Object _) {}));
    }
    return decodeCozyText(
      bytes,
      encoding: encoding,
      responseContentType: response.headers['content-type'],
    );
  }

  Future<_Website> _site(CozySource source) async {
    final key = '${source.api}|${source.ext}';
    final cached = _loaded[key];
    if (cached != null) return cached;
    var base = source.api;
    var text = source.ext.substring(_prefix.length);
    final remote = text == 'remote';
    if (remote) {
      try {
        text = await _read(base);
      } on Exception {
        final parts = base.pathSegments;
        if (base.host != 'raw.githubusercontent.com' || parts.length < 4) {
          rethrow;
        }
        text = await _read(
          Uri.https(
            'api.github.com',
            '/repos/${parts[0]}/${parts[1]}/contents/${parts.skip(3).join('/')}',
            {'ref': parts[2]},
          ),
          github: true,
        );
      }
    }
    final raw = jsonDecode(text);
    if (raw is! Map) throw const FormatException('网页规则必须是 JSON 对象');
    if (remote) {
      base = _home(raw) ?? (throw const FormatException('规则缺少 HTTPS 站点'));
    }
    if (!_public(base)) throw const FormatException('网页规则站点无效');
    if (_loaded.length >= 96) _loaded.remove(_loaded.keys.first);
    return _loaded[key] = _Website(base, _filter(raw));
  }

  Future<CozyPage> browse(CozySource source, String query, int page) async {
    final site = await _site(source);
    if (query.trim().isEmpty) return const CozyPage([], 1, 1);
    if (site.template == null) {
      final html = await _read(site.base, encoding: site.fields['编码']);
      site.discoverForm(parse(html));
    }
    final url = site.searchUri(query.trim(), page);
    return site.search(
      await _read(url, encoding: site.fields['编码']),
      url,
      page,
    );
  }

  Future<CozyVideo> detail(CozySource source, String id) async {
    final site = await _site(source);
    final uri = site.sameSite(id);
    if (uri == null) throw const FormatException('详情地址不属于当前站点');
    return site.detail(await _read(uri, encoding: site.fields['编码']), uri);
  }
}

// Literal start/end tokens, never user-supplied regular expressions.
Iterable<String> _blocks(String html, String? rule, {int limit = 150}) sync* {
  if (rule == null) return;
  final pair = rule.split('&&');
  if (pair.length != 2 || pair.first.isEmpty || pair.last.isEmpty) return;
  var start = 0;
  for (var i = 0; i < limit; i++) {
    final from = html.indexOf(pair.first, start);
    if (from < 0) break;
    final end = html.indexOf(pair.last, from + pair.first.length);
    if (end < 0) break;
    start = end + pair.last.length;
    yield html.substring(from, start);
  }
}

String _value(String html, String? rule) {
  if (rule == null) return '';
  final pair = rule.split('&&');
  if (pair.length != 2) return '';
  final left = pair[0];
  final pos = html.indexOf(left);
  if (pos < 0) return '';
  final offset = pos + left.length;
  final end = pair[1].isEmpty ? html.length : html.indexOf(pair[1], offset);
  if (end < offset || end - offset > 8192) return '';
  return parseFragment(html.substring(offset, end)).text?.trim() ?? '';
}

// XYQHiker's common Jsoup subset. Accept bounded descendant selectors
// and field names only; no pseudo selectors, expression evaluation or JS.
Iterable<Element> _select(Node root, String? spec) {
  if (spec == null || spec.isEmpty || spec.length > 160) return const [];
  final parts = spec.trim().split(RegExp(r'(?:\s*&&\s*|\s+)'));
  if (parts.length > 5 ||
      parts.any((p) => !RegExp(r'^[a-zA-Z0-9_.#-]+$').hasMatch(p))) {
    return const [];
  }
  try {
    final selector = parts.join(' ');
    return (root is Document
            ? root.querySelectorAll(selector)
            : (root as Element).querySelectorAll(selector))
        .take(500);
  } on FormatException {
    return const [];
  }
}

String _field(Element root, String? spec) {
  if (spec == null) return '';
  final parts = spec.split('&&');
  final attr = parts.removeLast();
  final path = parts.join('&&');
  final node = path.isEmpty || path == root.localName || path == 'body'
      ? root
      : _select(root, path).firstOrNull;
  if (node == null) return '';
  return attr.toLowerCase() == 'text'
      ? node.text.trim()
      : node.attributes[attr]?.trim() ?? '';
}

class _Website {
  _Website(this.base, this.fields) : template = fields['搜索url'];
  final Uri base;
  final Map<String, String> fields;
  String? template;

  Uri? sameSite(String? raw) {
    final uri = _link(raw, base);
    return uri?.origin == base.origin ? uri : null;
  }

  Uri? _link(String? raw, Uri relative) {
    if (raw == null ||
        raw.trim().isEmpty ||
        raw.startsWith('#') ||
        raw.length > 4096) {
      return null;
    }
    final ref = Uri.tryParse(raw.trim());
    if (ref == null) return null;
    final address = relative.resolveUri(ref);
    return _public(address) ? address.removeFragment() : null;
  }

  void discoverForm(Document doc) {
    for (final form in doc.querySelectorAll('form[action]')) {
      if ((form.attributes['method'] ?? 'get').toLowerCase() != 'get') continue;
      final field = form.querySelector(
        'input[name="wd"],input[name="keyword"],input[name="searchword"]',
      );
      final action = sameSite(form.attributes['action']);
      if (field == null || action == null) continue;
      template = action
          .replace(
            queryParameters: {
              ...action.queryParameters,
              field.attributes['name']!: '{wd}',
            },
          )
          .toString()
          .replaceAll('%7Bwd%7D', '{wd}');
      return;
    }
    throw const FormatException('未发现标准搜索表单，需补充搜索规则');
  }

  Uri searchUri(String query, int page) {
    final pattern = template!;
    if (!pattern.contains('{wd}') || pattern.contains(';post')) {
      throw const FormatException('当前仅支持带 {wd} 的 GET 搜索规则');
    }
    final path = pattern
        .replaceAll('{pg}', '$page')
        .replaceAll('{catePg}', '$page')
        .replaceAll('{wd}', Uri.encodeComponent(query));
    return sameSite(path) ?? (throw const FormatException('搜索地址必须与站点同源'));
  }

  CozyPage search(String html, Uri uri, int page) {
    final videos = <String, CozyVideo>{};
    void add(String? link, String? name, String? image) {
      final address = _link(link, uri);
      final title = name?.trim() ?? '';
      if (address == null ||
          address.origin != base.origin ||
          address == uri ||
          title.isEmpty ||
          title.length > 160 ||
          videos.length >= 100) {
        return;
      }
      final id = address.toString();
      final poster = _link(image, uri)?.toString() ?? '';
      if (videos.containsKey(id) &&
          (poster.isEmpty || videos[id]!.poster.isNotEmpty)) {
        return;
      }
      videos[id] = CozyVideo(id: id, title: title, poster: poster);
    }

    final array = fields['搜索数组'] ?? fields['数组'];
    if (array != null) {
      final section =
          _blocks(html, fields['搜索二次截取'], limit: 1).firstOrNull ?? html;
      for (final block in _blocks(section, array)) {
        String field(String key, String fallback) =>
            _value(block, fields['搜索$key'] ?? fields[key] ?? fallback);
        add(
          field('链接', 'href="&&"'),
          field('标题', 'title="&&"'),
          field('图片', 'data-original="&&"'),
        );
      }
    }
    if (videos.isEmpty) {
      final doc = parse(html);
      for (final row in _select(doc, fields['搜索列表数组规则']).take(100)) {
        add(
          _field(row, fields['搜索片单链接'] ?? 'a&&href'),
          _field(row, fields['搜索片单标题'] ?? 'a&&Text'),
          _field(row, fields['搜索片单图片'] ?? 'img&&src'),
        );
      }
      if (videos.isEmpty) {
        for (final link in doc.querySelectorAll('a[href]').take(1200)) {
          final href = link.attributes['href']!;
          if (!RegExp(
            r'/(?:voddetail|vod/detail|detail|movie|showdetail|video|v|film)/',
            caseSensitive: false,
          ).hasMatch(href)) {
            continue;
          }
          final img = link.querySelector('img');
          final name =
              link.attributes['title'] ??
              img?.attributes['alt'] ??
              link.text.trim();
          if (const ['详情', '详情 >', '立即播放', '查看详情'].contains(name)) continue;
          add(
            href,
            name,
            link.attributes['data-original'] ??
                link.attributes['data-src'] ??
                img?.attributes['data-original'] ??
                img?.attributes['data-src'] ??
                img?.attributes['src'],
          );
        }
      }
    }
    final paging = template!.contains('{pg}') || template!.contains('{catePg}');
    final more =
        paging && videos.isNotEmpty && page < 50 && html.contains('下一页');
    return CozyPage(videos.values.toList(), page, more ? page + 1 : page);
  }

  CozyVideo detail(String html, Uri uri) {
    final doc = parse(html);
    final lines = <CozyLine>[];
    final seen = <Uri>{};
    void line(String name, Iterable<(String?, String?)> items) {
      if (lines.length >= 30) return;
      final episodes = <CozyEpisode>[];
      final flag = name.isEmpty || name.length > 60
          ? '线路 ${lines.length + 1}'
          : name;
      for (final (href, label) in items.take(500)) {
        final url = _link(href, uri);
        if (url == null || url == uri) continue;
        final media = RegExp(
          r'\.(mp4|m3u8|mkv|webm)$',
          caseSensitive: false,
        ).hasMatch(url.path);
        if (!media && url.origin != base.origin) continue;
        if (!seen.add(url)) continue;
        final title = label?.trim() ?? '';
        episodes.add(
          CozyEpisode(
            title.isEmpty ? '第${episodes.length + 1}集' : title,
            url,
            flag: flag,
          ),
        );
      }
      if (episodes.isNotEmpty) {
        lines.add(
          CozyLine(
            flag,
            fields['倒序'] == '1' ? episodes.reversed.toList() : episodes,
          ),
        );
      }
    }

    if (fields.containsKey('选集列表数组规则')) {
      final groups = _select(doc, fields['线路列表数组规则']);
      final containers = groups.isEmpty
          ? [if (doc.body != null) doc.body!]
          : groups;
      for (final group in containers.take(30)) {
        line(
          _field(group, fields['线路标题']),
          _select(group, fields['选集列表数组规则']).map(
            (item) => (
              _field(item, fields['选集链接'] ?? 'href'),
              _field(item, fields['选集标题'] ?? 'Text'),
            ),
          ),
        );
      }
    }
    final labels = _blocks(
      html,
      fields['线路数组'],
      limit: 30,
    ).map((v) => _value(v, fields['线路标题'])).toList();
    for (final (i, group) in _blocks(html, fields['播放数组'], limit: 30).indexed) {
      line(
        i < labels.length ? labels[i] : '',
        _blocks(group, fields['播放列表'] ?? '<a&&</a>', limit: 500).map(
          (a) => (
            _value(a, fields['播放链接'] ?? 'href="&&"'),
            _value(a, fields['播放标题'] ?? '>&&</a>'),
          ),
        ),
      );
    }
    if (lines.isEmpty) {
      final tabs = doc.querySelectorAll(
        'a[href^="#playlist"],.module-tab-item,.play-source-tab',
      );
      final groups = doc.querySelectorAll(
        '.myui-content__list,.stui-content__playlist,.module-play-list-content,.playlist,.content_playlist,.anthology-list,.play-list,.player-list,.episodes',
      );
      for (final (i, group) in groups.take(30).indexed) {
        line(
          i < tabs.length ? tabs[i].text.trim() : '',
          group
              .querySelectorAll('a[href]')
              .map((a) => (a.attributes['href'], a.text)),
        );
      }
    }
    if (lines.isEmpty) {
      final byLine = <String, List<(String, String)>>{};
      for (final link in doc.querySelectorAll('a[href]').take(1500)) {
        final path = link.attributes['href']!;
        if (!RegExp(r'/(?:vodplay|play|vod/play)/').hasMatch(path)) continue;
        final flag = RegExp(r'(?:-|/sid/)(\d+)(?:-|/nid/)')
            .firstMatch(path)?[1];
        (byLine[flag ?? '1'] ??= []).add((path, link.text.trim()));
      }
      byLine.forEach((key, items) => line('线路 $key', items));
    }
    if (lines.isEmpty) throw const FormatException('页面没有匹配的选集或播放线路');
    final summary = fields.containsKey('简介详情') && doc.body != null
        ? _field(doc.body!, fields['简介详情'])
        : _value(html, fields['简介']);
    return CozyVideo(
      id: uri.toString(),
      title:
          doc.querySelector('h1')?.text.trim() ??
          doc.querySelector('title')?.text.trim() ??
          '',
      description: summary.isNotEmpty
          ? summary
          : doc
                    .querySelector(
                      '.vod_content,.content_desc,.detail-content,.sketch',
                    )
                    ?.text
                    .trim() ??
                '',
      lines: lines,
    );
  }
}
