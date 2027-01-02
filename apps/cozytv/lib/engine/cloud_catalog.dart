import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:html/parser.dart' as html;
import 'package:http/http.dart' as http;

import 'network_path.dart';
import 'cloud_index.dart';
import 'cozy_engine.dart';
import 'models.dart';
import 'web_rules.dart';
import 'source_checker.dart';
import 'source_discovery.dart'
    show
        cozyInterleave,
        cozyRepositoryLimit,
        cozyRepositoryCdn,
        cozySourceIdentity,
        cozyRepositoryUri,
        cozyCheckedRepository,
        cozyApiRepository;
import 'title_match.dart';

part 'catalog_maintenance.dart';

const cozyCatalogRepository =
    'https://github.com/ggllq656819/tvbox_source/blob/master/dianshi.json';

const cozyCatalogRepositories = [
  cozyCatalogRepository,
  cozyCheckedRepository,
  'https://github.com/qist/tvbox/blob/master/jsm.json',
  cozyApiRepository,
  'https://github.com/cyao2q/files/blob/master/xs.json',
];

const _catalogs = [
  (
    id: 'wogg',
    key: '玩偶',
    name: '玩偶哥哥',
    adapter: 'csp_Wogg',
    sites: ['woggpan.888484.xyz', 'www.wogg.live', 'wogg.xxooo.cf'],
  ),
  (
    id: 'muou',
    key: '木偶',
    name: '木偶哥哥',
    adapter: 'csp_PanWebShare',
    sites: ['www.muou.site', 'www.muou.asia', '666.666291.xyz'],
  ),
  (
    id: 'kuaiying',
    key: '快映',
    name: '快映',
    adapter: 'csp_PanWebShare',
    sites: ['xsayang.fun'],
  ),
  (
    id: 'duoduo',
    key: '多多',
    name: '多多影音',
    adapter: 'csp_PanWebShare',
    sites: ['tv.yydsys.top', 'tv.yydsys.cc', 'tv.214521.xyz'],
  ),
  (
    id: 'baling',
    key: '八零',
    name: '八零',
    adapter: 'csp_PanWebShare',
    sites: ['ogkk.nxog.eu.org'],
  ),
  (
    id: 'huajuan',
    key: '花卷',
    name: '花卷',
    adapter: 'csp_PanWebShareHJ',
    sites: ['www.huanjuanwp.shop'],
  ),
];

typedef CozyCatalogUpdate = ({String source, String status});

class CozyCloudCatalog {
  factory CozyCloudCatalog({
    http.Client? client,
    Future<String?> Function()? systemProxy,
  }) => CozyCloudCatalog._(client, systemProxy);

  CozyCloudCatalog._(this._client, this._systemProxy);

  http.Client? _client;
  final Future<String?> Function()? _systemProxy;
  Future<http.Client>? _openingClient;
  bool _closed = false;
  final _verified = <String, Uri>{};
  // Historical hosts identify previously imported mirrors. Never fetch them
  // on that basis alone, only a verified address is a playback candidate.
  final _aliases = <String, List<String>>{};
  int _network = -1;
  final _working = <String, Uri>{};
  Future<List<CozyCatalogUpdate>>? _updating;
  DateTime? _checkedAt;

  static final sources = List<CozySource>.unmodifiable(
    _catalogs.map(
      (entry) => CozySource(
        id: 'cozytv-catalog-${entry.id}',
        name: entry.name,
        type: 3,
        ext: entry.id == 'wogg' ? 'cozytv:catalog:wogg' : 'cozytv:catalog',
        api: Uri.https(entry.sites.first),
        origins: const [cozyCatalogRepository],
      ),
    ),
  );

  late final _collectionClient = _CollectionClient(_transport);
  CozyHttpEngine? _collections;
  CozyHttpEngine get _collectionEngine =>
      _collections ??= CozyHttpEngine(client: _collectionClient);

  // Use the same public HTTPS transport for verified collection APIs even
  // when restored from disk, before the first update of this session.
  CozyEngine engineFor(CozySource source, CozyEngine fallback) =>
      !source.isCloudCatalog && _discovered.containsKey(source.id)
      ? _collectionEngine
      : fallback;

  bool owns(CozySource source) => source.isCloudCatalog;
  bool isBundledMirror(CozySource source) =>
      source.isCloudCatalog &&
      (_verified.values.contains(source.api) ||
          _catalogs.any((entry) => entry.sites.contains(source.api.host)));

  static Iterable<CozySource> fromTvbox(Map entry, Uri manifest) sync* {
    if ('${entry['type']}' != '3') return;
    final adapter = '${entry['api']}'.trim().toLowerCase();
    if (!const {
      'csp_wogg',
      'csp_pomo',
      'csp_panwebshare',
      'csp_panwebsharehj',
      'csp_wobg',
      'csp_wo4k',
    }.contains(adapter)) {
      return;
    }
    for (final address in _catalogOrigins(entry['ext']).toSet().take(3)) {
      yield CozySource(
        id: 'cloud-catalog:${address.host}',
        name: '${entry['name'] ?? address.host}',
        api: address,
        type: 3,
        ext: switch (adapter) {
          'csp_wogg' => 'cozytv:catalog:wogg',
          'csp_pomo' => 'cozytv:catalog:pomo',
          _ => 'cozytv:catalog',
        },
        origins: [manifest.toString()],
      );
    }
  }

  Future<bool> probe(CozySource source) async {
    final origin = _parseOrigin(source.api.toString());
    if (origin == null) return false;
    return _probeOrigin(source, origin);
  }

  Future<bool> _probeOrigin(CozySource source, Uri origin) async {
    const sampleTitle = '奥本海默';
    final page = await _search(origin, sampleTitle, 1, adapter: source.ext);
    for (final video
        in page.videos
            .where((item) => cozyTitleMatches(sampleTitle, item.title))
            .take(2)) {
      if ((await shares(video)).isNotEmpty) return true;
    }
    return false;
  }

  Uri addressFor(CozySource source) => _verified[source.id] ?? source.api;
  static const pauseAfter = 3;
  final _discovered = <String, CozySource>{};
  final _failures = <String, int>{};
  final _excluded = <String>{};
  bool automatic = true;
  DateTime? _retryAfter;
  bool get updating => _updating != null;
  DateTime? get checkedAt => _checkedAt;
  bool get due =>
      automatic &&
      !updating &&
      (_retryAfter == null || !DateTime.now().isBefore(_retryAfter!)) &&
      (_checkedAt == null ||
          DateTime.now().difference(_checkedAt!) >= const Duration(days: 1));

  List<CozySource> get managedSources => [...sources, ..._discovered.values];
  int failures(CozySource source) => _failures[source.id] ?? 0;
  bool enabled(CozySource source) => !_excluded.contains(source.id);
  void setEnabled(CozySource source, bool value) {
    if (value) {
      _excluded.remove(source.id);
    } else {
      _excluded.add(source.id);
    }
  }

  Iterable<CozySource> configuredSources(Iterable<CozySource> local) sync* {
    // Keep explicit user settings. Old discovery results defer to a maintained
    // equivalent, so a stale copy cannot override its new mirror or switch.
    final aliases = <String, String>{
      for (final entry in _aliases.entries)
        for (final host in entry.value) host: entry.key,
      for (final s in managedSources.where((s) => s.isCloudCatalog))
        for (final uri in _mirrors(s)) uri.host: s.id,
    };
    final seen = <String>{};
    bool legacy(CozySource s) =>
        s.id.startsWith('discovered:') && s.headers.isEmpty && enabled(s);
    for (final source in [
      ...local.where((s) => !legacy(s)),
      ...managedSources,
      ...local.where(legacy),
    ]) {
      final key = _identity(source);
      if (seen.add(aliases[key] ?? key)) yield source;
    }
  }

  Iterable<CozySource> searchSources(Iterable<CozySource> local) =>
      configuredSources(local)
          .where((s) => enabled(s) && failures(s) < pauseAfter);

  Iterable<Uri> _mirrors(CozySource source) sync* {
    yield addressFor(source);
    final index = sources.indexOf(source);
    if (index >= 0) {
      for (final host in _catalogs[index].sites) {
        yield Uri.https(host);
      }
    }
  }

  String get snapshot => jsonEncode({
    'feedVersion': 3,
    'checkedAt': _checkedAt?.toIso8601String(),
    'verified': _verified.map((id, uri) => MapEntry(id, uri.toString())),
    'automatic': automatic,
    'discovered': _discovered.values.map((item) => item.toJson()).toList(),
    'aliases': _aliases,
    'failures': _failures,
    'excluded': _excluded.toList(),
  });

  void restore(String? saved) {
    if (saved == null) return;
    try {
      final data = jsonDecode(saved);
      if (data is! Map) return;
      final checked = DateTime.tryParse('${data['checkedAt']}');
      if (data['feedVersion'] == 3 &&
          checked != null &&
          !checked.isAfter(DateTime.now())) {
        _checkedAt = checked;
      }
      automatic = data['automatic'] != false;
      if (data['discovered'] case final List records) {
        for (final record in records.whereType<Map<String, dynamic>>().take(
          _limit,
        )) {
          try {
            final item = CozySource.fromJson(record);
            if (!item.id.startsWith('auto:') ||
                item.headers.isNotEmpty ||
                !item.supported ||
                item.isScript ||
                !_isHttpsHost(item.api)) {
              continue;
            }
            if (item.isCloudCatalog &&
                _parseOrigin(item.api.toString()) == null) {
              continue;
            }
            _discovered[item.id] = item;
          } on FormatException {
            continue;
          } on TypeError {
            continue;
          }
        }
      }
      if (data['excluded'] case final List ids) {
        _excluded.addAll(ids.whereType<String>());
      }
      for (final source in managedSources) {
        if (source.isCloudCatalog && data['aliases'] is Map) {
          if (data['aliases'][source.id] case final List hosts) {
            _aliases[source.id] = hosts.whereType<String>().take(12).toList();
          }
        }
        if (source.isCloudCatalog && data['verified'] is Map) {
          final address = _parseOrigin(data['verified'][source.id]);
          if (address != null) _verified[source.id] = address;
        }
        if (data['failures'] is Map) {
          final count = data['failures'][source.id];
          if (count is int && count > 0) {
            _failures[source.id] = count.clamp(1, pauseAfter);
          }
        }
      }
    } on FormatException {
      // A corrupt local snapshot falls back to the bundled addresses.
    }
  }

  int _generation = 0;

  void cancelBackgroundUpdate() {
    _generation++;
    _updating = null;
  }

  Future<List<CozyCatalogUpdate>> update({
    void Function()? onVerified,
    Iterable<String> repositories = cozyCatalogRepositories,
  }) {
    final generation = _generation;
    return _updating ??= _update(onVerified, repositories, generation)
        .whenComplete(() {
          if (_generation == generation) _updating = null;
        });
  }

  CozyCatalogPlan plan(Map<Uri, List<Map>> configs) => CozyCatalogPlan._(
    this,
    _candidates(
      configs.entries.map((e) => (url: e.key.toString(), sites: e.value)),
      foreground: true,
    ),
  );

  Future<CozyPage> browse(CozySource source, String query, int page) async {
    final index = sources.indexOf(source);
    if (!owns(source)) throw ArgumentError.value(source, 'source');
    if (_network != NetworkPath.shared.generation) {
      _working.clear();
      _network = NetworkPath.shared.generation;
    }
    final origins = {
      ?_working[source.id],
      ?_verified[source.id],
      if (index < 0)
        source.api
      else
        for (final host in _catalogs[index].sites) Uri.https(host),
    };
    final generation = _network;
    for (final origin in origins.take(3)) {
      try {
        final result = await _search(origin, query, page, adapter: source.ext);
        if (generation == NetworkPath.shared.generation) {
          _working[source.id] = origin;
        }
        return result;
      } catch (_) {
        if (generation == NetworkPath.shared.generation &&
            _working[source.id] == origin) {
          _working.remove(source.id);
        }
      }
    }
    throw StateError('目录暂不可用，请在源管理中重新发现并导入可用源');
  }

  Future<CozyPage> _search(
    Uri origin,
    String query,
    int page, {
    required String adapter,
  }) async {
    if (adapter == 'cozytv:catalog:pomo') {
      final uri = Uri.https(origin.host, '/', {
        'keyword': query,
        if (page > 1) 'page': '$page',
      });
      return _parsePomo(await _read(uri), origin, page);
    }
    final slashFirst = adapter != 'cozytv:catalog:wogg';
    final queryRoute = Uri.https(
      origin.host,
      page == 1
          ? '/index.php/vodsearch/-------------.html'
          : '/index.php/vodsearch/----------$page---.html',
      {'wd': query},
    );
    final pathRoute = Uri(
      scheme: 'https',
      host: origin.host,
      pathSegments: [
        'index.php',
        'vod',
        'search',
        if (page > 1) ...['page', '$page'],
        'wd',
        '$query.html',
      ],
    );
    final paths = slashFirst
        ? [pathRoute, queryRoute]
        : [queryRoute, pathRoute];
    Object? error;
    for (final uri in paths) {
      try {
        return _parseSearch(await _read(uri), origin, page);
      } catch (failure) {
        error = failure;
        // A network failure applies to every route on this host.
        if (failure is TimeoutException || failure is http.ClientException) {
          rethrow;
        }
      }
    }
    throw error!;
  }

  Future<List<CozyCloudShare>> shares(CozyVideo video) async {
    final uri = Uri.tryParse(video.id);
    if (uri == null || (!_isDetail(uri) && !_isPomoDetail(uri))) return [];
    final document = html.parse(await _read(uri));
    final shares = <Uri, CozyCloudShare>{};
    void add(String address, [String code = '']) {
      final share = parseCozyCloudShare(address, code: code);
      if (share != null) {
        final identity = Uri.https(share.url.host, share.url.path);
        final existing = shares[identity];
        if (existing == null ||
            (existing.code.isEmpty && share.code.isNotEmpty)) {
          shares[identity] = share;
        }
      }
    }

    void collect(String part, String fallback) {
      final text = part.replaceAll(r'\/', '/').replaceAll(r'\u0026', '&');
      final matches = _shareLink.allMatches(text).toList();
      for (var i = 0; i < matches.length; i++) {
        final match = matches[i];
        final end = i + 1 < matches.length ? matches[i + 1].start : text.length;
        final code = _code(text.substring(match.end, end));
        add(
          match.group(0)!,
          code.isEmpty && matches.length == 1 ? fallback : code,
        );
      }
    }

    for (final link in document.querySelectorAll(
      'a[href], [data-url], [data-clipboard-text], [data-link]',
    )) {
      final label = link.text.trim();
      final context = link.parent?.text.trim() ?? label;
      final afterLabel = context.startsWith(label)
          ? context.substring(label.length)
          : '';
      final code = _code(afterLabel);
      // Copy buttons often have href="#" plus a link and password in another attribute.
      for (final key in [
        'href',
        'data-url',
        'data-clipboard-text',
        'data-link',
      ]) {
        final value = link.attributes[key];
        if (value == null) continue;
        add(value, code);
        collect(value, code);
      }
    }
    final body = document.body;
    if (body != null) {
      for (final part in [
        body.text,
        ...body.querySelectorAll('script').map((node) => node.text),
      ]) {
        collect(part, '');
      }
    }
    // Some catalogs list dozens of mirrors for just one provider. Preserve
    // the first option for each provider before filling the remaining rows.
    final first = <CozyCloudProvider, CozyCloudShare>{};
    for (final share in shares.values) {
      first.putIfAbsent(share.provider, () => share);
    }
    return [
      ...first.values,
      ...shares.values.where((share) => first[share.provider] != share),
    ].take(20).toList();
  }

  Future<http.Client> _transport() async {
    if (_closed) throw StateError('网盘目录已关闭');
    return _client ?? await (_openingClient ??= _openClient());
  }

  Future<String> _read(Uri uri) async {
    final client = await _transport();
    final (status, bytes) = await readCloudResponse(
      client,
      'GET',
      uri,
      headers: {
        'User-Agent':
            'Mozilla/5.0 (Macintosh; Intel Mac OS X 10_15_7) '
            'AppleWebKit/537.36 Chrome/131.0.0.0 Safari/537.36',
        'Accept': switch (uri.host) {
          'api.github.com' => 'application/vnd.github.raw+json',
          'raw.githubusercontent.com' => 'application/json',
          _ => 'text/html,application/xhtml+xml,*/*;q=0.8',
        },
      },
      limit: 1024 * 1024,
      timeout: const Duration(seconds: 4),
    );
    if (status != 200) throw StateError('HTTP $status');
    return utf8.decode(bytes);
  }

  Future<http.Client> _openClient() async {
    final proxy = await _systemProxy?.call();
    if (_closed) throw StateError('网盘目录已关闭');
    return _client = _publicClient(proxy);
  }

  void close() {
    _closed = true;
    _collections?.close();
    _client?.close();
  }
}

final _shareLink = RegExp(
  r'https://(?:(?:(?:www\.)?(?:alipan|aliyundrive)\.com|pan\.quark\.cn|drive\.uc\.cn|(?:pan|yun)\.baidu\.com)/s/[A-Za-z0-9_-]+/?|(?:pan|yun)\.baidu\.com/share/init\?surl=[A-Za-z0-9_-]+)(?:[?&][A-Za-z0-9_%.-]+=[A-Za-z0-9_%.-]*)*',
  caseSensitive: false,
);
final _pwd = RegExp(
  r'^\s*[，,；;：:）)】\]]*\s*(?:提取码|访问码|密码)\s*[:：]?\s*([A-Za-z0-9]{4})\b',
);
String _code(String text) => _pwd.firstMatch(text)?.group(1) ?? '';

// Only consume site origins. Never load plugin binaries, account files or
// executable rules referenced by a third-party catalog.
Iterable<Uri> _catalogOrigins(Object? ext) sync* {
  if (ext is String) {
    final value = ext.trim();
    if (value.startsWith('{')) {
      try {
        ext = jsonDecode(value);
      } on FormatException {
        return;
      }
    } else {
      final parts = value.split(r'$$$');
      ext = parts.length > 1 ? parts[1] : value;
    }
  }
  final fields = ext is Map ? [ext['site'], ext['siteUrl']] : [ext];
  for (final field in fields) {
    for (final value in field is List ? field : [field]) {
      if (value is String) {
        final origin = _parseOrigin(value.trim());
        if (origin != null) yield origin;
      }
    }
  }
}

Uri? _parseOrigin(Object? value) {
  final uri = value is String ? Uri.tryParse(value) : null;
  if (uri == null ||
      !_isHttpsHost(uri) ||
      (uri.path.isNotEmpty && uri.path != '/') ||
      uri.hasQuery ||
      uri.hasFragment) {
    return null;
  }
  return Uri.https(uri.host);
}

bool _isHttpsHost(Uri uri) =>
    uri.scheme == 'https' &&
    !uri.hasPort &&
    uri.userInfo.isEmpty &&
    RegExp(r'^(?:[a-z0-9](?:[a-z0-9-]*[a-z0-9])?\.)+[a-z]{2,63}$')
        .hasMatch(uri.host);

bool _isDetail(Uri uri) =>
    _isHttpsHost(uri) &&
    !uri.hasQuery &&
    !uri.hasFragment &&
    RegExp(
      r'^/(?:index.php/)?(?:voddetail/|vod/detail/id/)[A-Za-z0-9_-]+\.html$',
    ).hasMatch(uri.path);

bool _isPomoDetail(Uri uri) =>
    _isHttpsHost(uri) &&
    !uri.hasQuery &&
    !uri.hasFragment &&
    RegExp(r'^/[1-9]\d{0,11}/?$').hasMatch(uri.path);

CozyPage _parsePomo(String text, Uri origin, int page) {
  final document = html.parse(text);
  final items = <String, CozyVideo>{};
  for (final link in document.querySelectorAll('a[href]').take(1200)) {
    final heading = link.querySelector('h3');
    if (heading == null) continue;
    final raw = link.attributes['href'];
    if (raw == null) continue;
    final ref = Uri.tryParse(raw);
    if (ref == null) continue;
    final url = origin.resolveUri(ref);
    if (url.origin != origin.origin || !_isPomoDetail(url)) continue;
    final title = heading.text.trim();
    if (title.isEmpty || title.length > 160) continue;
    final poster = Uri.tryParse(
      link.querySelector('img')?.attributes['src'] ?? '',
    );
    final id = url.toString();
    items[id] = CozyVideo(
      id: id,
      title: title,
      poster: poster != null && _isHttpsHost(poster) ? poster.toString() : '',
    );
  }
  if (items.isEmpty &&
      document.querySelector('input[name="keyword"]') == null) {
    throw const FormatException('未识别到泡沫目录');
  }
  final more = document
      .querySelectorAll('a[href]')
      .any((a) => a.attributes['rel'] == 'next' || a.text.trim() == '下一页');
  return CozyPage(items.values.toList(), page, more ? page + 1 : page);
}

CozyPage _parseSearch(String text, Uri origin, int page) {
  final document = html.parse(text);
  final items = <CozyVideo>[];
  final seen = <Uri>{};
  for (final link in document.querySelectorAll('a[href]')) {
    final path = Uri.tryParse(link.attributes['href'] ?? '');
    if (path == null) continue;
    final uri = origin.resolveUri(path);
    if (uri.origin != origin.origin || !_isDetail(uri)) continue;
    final title =
        (link.attributes['title'] ??
                link.querySelector('img')?.attributes['alt'] ??
                link.text)
            .trim();
    if (title.isEmpty || title.length > 160 || !seen.add(uri)) continue;
    items.add(CozyVideo(id: uri.toString(), title: title));
  }
  if (items.isEmpty &&
      !RegExp(r'没有找到|未找到相关|暂无搜索结果|没有搜索到').hasMatch(document.body?.text ?? '')) {
    throw const FormatException('未识别到影片搜索结果');
  }
  final hasNext = document
      .querySelectorAll('a[href]')
      .any(
        (link) => link.text.trim() == '下一页' || link.attributes['rel'] == 'next',
      );
  return CozyPage(items, page, hasNext ? page + 1 : page);
}

http.Client _publicClient(String? systemProxy) {
  return PathClient(
    label: '目录',
    configure: (client) {
      client.connectionTimeout = const Duration(seconds: 6);
      if (systemProxy != null) {
        client.findProxy = (uri) {
          final configured = HttpClient.findProxyFromEnvironment(uri);
          return configured == 'DIRECT' ? systemProxy : configured;
        };
      }
      client.connectionFactory = CatalogConnector().connect;
    },
  );
}

/// Shared by catalog search and verified collection sources. Share DNS work
/// only while pending so a VPN change cannot reuse a cached address list.
class CatalogConnector {
  CatalogConnector({
    this.lookup = InternetAddress.lookup,
    this.dial = connectCatalogTls,
  });

  final Future<List<InternetAddress>> Function(String) lookup;
  final Future<ConnectionTask<SecureSocket>> Function(
    InternetAddress,
    int,
    String,
  )
  dial;
  final _pending = <String, Future<List<InternetAddress>>>{};

  Future<ConnectionTask<Socket>> connect(
    Uri uri,
    String? proxyHost,
    int? proxyPort,
  ) async {
    if (!_isHttpsHost(uri)) throw const SocketException('需要公开 HTTPS 地址');
    final dns = Stopwatch()..start();
    final addresses = await (_pending[uri.host] ??= lookup(uri.host)
        .timeout(const Duration(seconds: 4))
        .whenComplete(() {
          _pending.remove(uri.host);
        }));
    NetworkStats.add('目录 DNS ${dns.elapsedMilliseconds} ms');
    final valid = addresses.where(_publicAddress).toSet().toList();
    if (valid.isEmpty) throw const SocketException('未解析到公网地址');
    // HttpClient performs CONNECT and TLS. Never race a configured proxy
    // against a direct connection.
    if (proxyHost != null) return Socket.startConnect(proxyHost, proxyPort!);
    if (valid.length == 1) return dial(valid.first, uri.port, uri.host);

    // Respect the system's first choice, but try the other family next.
    final other = valid.indexWhere((a) => a.type != valid.first.type);
    if (other > 1) valid.insert(1, valid.removeAt(other));
    final result = Completer<SecureSocket>();
    final active = <ConnectionTask<SecureSocket>>{};
    Timer? timer;
    var next = 0;
    var pending = 0;

    void stop() {
      timer?.cancel();
      for (final task in active) {
        task.cancel();
      }
    }

    Future<void> attempt() async {
      timer?.cancel();
      if (result.isCompleted || next >= valid.length) return;
      final address = valid[next++];
      pending++;
      // Bound speculative handshakes per origin. Only the winner receives
      // the HTTP request. Immediate failures release a slot without delay.
      if (next < valid.length && pending < 4) {
        timer = Timer(const Duration(milliseconds: 200), attempt);
      }
      ConnectionTask<SecureSocket>? task;
      try {
        task = await dial(address, uri.port, uri.host);
        active.add(task);
        if (result.isCompleted) task.cancel();
        final socket = await task.socket;
        if (result.isCompleted) {
          socket.destroy();
          return;
        }
        active.remove(task);
        result.complete(socket);
        stop();
      } catch (error, stack) {
        active.remove(task);
        pending--;
        if (result.isCompleted) return;
        if (next < valid.length) {
          unawaited(attempt());
        } else if (pending == 0) {
          result.completeError(error, stack);
        }
      }
    }

    unawaited(attempt());
    return ConnectionTask.fromSocket(result.future, () {
      if (result.isCompleted) return;
      result.completeError(const SocketException('目录连接已取消'));
      stop();
    });
  }
}

/// Connect to the validated IP but verify the certificate against the DNS name.
Future<ConnectionTask<SecureSocket>> connectCatalogTls(
  InternetAddress address,
  int port,
  String host,
) async {
  final clock = Stopwatch()..start();
  final family = address.type == InternetAddressType.IPv6 ? 'IPv6' : 'IPv4';
  final tcp = await Socket.startConnect(address, port);
  final tls = tcp.socket.then((socket) async {
    final elapsed = clock.elapsedMilliseconds;
    final secure = await SecureSocket.secure(socket, host: host);
    NetworkStats.add(
      '目录 $family TCP $elapsed ms · TLS ${clock.elapsedMilliseconds - elapsed} ms',
    );
    return secure;
  });
  return ConnectionTask.fromSocket(tls, tcp.cancel);
}

bool _publicAddress(InternetAddress address) {
  final bytes = address.rawAddress;
  if (address.type == InternetAddressType.IPv6) {
    return (bytes[0] & 0xe0) == 0x20 &&
        !(bytes[0] == 0x20 && bytes[1] <= 2) &&
        !(bytes[0] == 0x3f && bytes[1] == 0xff);
  }
  final a = bytes[0], b = bytes[1], c = bytes[2];
  // Clash, sing-box and Surge answer DNS with a fake-IP inside 198.18.0.0/15
  // and route that range through their own tunnel. It cannot reach an internal
  // service, and rejecting it used to drop every imported source while such a
  // proxy was running in TUN mode.
  if (a == 198 && (b == 18 || b == 19)) return true;
  return a > 0 &&
      a < 224 &&
      a != 10 &&
      a != 127 &&
      !(a == 100 && b >= 64 && b <= 127) &&
      !(a == 169 && b == 254) &&
      !(a == 172 && b >= 16 && b <= 31) &&
      !(a == 192 &&
          (b == 168 || b == 0 && (c == 0 || c == 2) || b == 88 && c == 99)) &&
      !(a == 198 && (b == 51 && c == 100)) &&
      !(a == 203 && b == 0 && c == 113);
}
