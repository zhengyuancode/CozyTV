part of 'cloud_catalog.dart';

const _limit = 96;

String _identity(CozySource source) {
  if (source.isCloudCatalog) return source.api.host;
  if (source.type != 0 && source.type != 1) return cozySourceIdentity(source);
  // The collection adapter overrides these query parameters on every request.
  final uri = source.api;
  final params = Map.of(uri.queryParametersAll)
    ..removeWhere((key, _) => const {'ac', 'pg'}.contains(key));
  return cozySourceIdentity(
    CozySource(
      id: '',
      name: '',
      type: source.type,
      api: uri.replace(
        path: uri.path.replaceFirst(RegExp(r'/+$'), ''),
        queryParameters: params,
      ),
    ),
  );
}

CozySource _verifiedSource(CozySource source, Uri uri) => CozySource(
  id: source.id,
  name: source.name,
  type: source.type,
  ext: source.ext,
  api: uri,
  origins: source.origins,
);

class _Candidate {
  _Candidate(this.source);
  final CozySource source;
  final mirrors = <Uri>{};
}

typedef _Repository = ({String url, List<Map> sites});

extension _Maintenance on CozyCloudCatalog {
  Future<_Repository?> _readSites(String url) async {
    final raw = cozyRepositoryUri(url);
    final [owner, repo, branch, ...path] = raw.pathSegments;
    final api = Uri.https(
      'api.github.com',
      '/repos/$owner/$repo/contents/${path.join("/")}',
      {'ref': branch},
    );
    for (final uri in [
      raw,
      api,
      if (cozyRepositoryCdn(raw) case final cdn?) cdn,
    ]) {
      if (_closed) return null;
      try {
        final data = jsonDecode((await _read(uri)).replaceFirst('\uFEFF', ''));
        if (data is Map<String, dynamic>) {
          return (
            url: url,
            sites: cozyConfigSites(data).whereType<Map>().take(500).toList(),
          );
        }
      } catch (_) {
        // Try GitHub's other endpoint independently for each repository.
      }
    }
    return null;
  }

  List<_Candidate> _candidates(
    Iterable<_Repository> repos, {
    bool foreground = false,
  }) {
    final items = {for (final s in managedSources) s.id: _Candidate(s)};
    final hosts = {
      for (final s in managedSources.where((s) => s.isCloudCatalog))
        for (final uri in _mirrors(s)) uri.host: s.id,
    };
    final keys = {
      for (final (i, entry) in _catalogs.indexed)
        '${entry.adapter.toLowerCase()}:${entry.key}':
            CozyCloudCatalog.sources[i].id,
    };
    final entries = cozyInterleave(
      repos.map((repo) => repo.sites.map((entry) => (repo, entry))),
    ).toList();
    // A large collection feed must not crowd out directories from later feeds.
    bool directory(Map e) =>
        e['api'].toString().toLowerCase().startsWith('csp_');
    for (final (repo, entry) in [
      ...entries.where((e) => directory(e.$2)),
      ...entries.where((e) => !directory(e.$2)),
    ]) {
      if ('${entry['searchable']}' == '0') continue;
      final type = int.tryParse('${entry['type']}');
      final api = '${entry['api'] ?? ''}'.trim();
      final key = '${entry['key'] ?? ''}'.trim();
      final name = '${entry['name'] ?? key}'.trim();
      if (api.length > 2048 || key.length > 128 || name.length > 128) {
        continue;
      }
      if (type == 3) {
        final web = cozyWebSource(entry, cozyRepositoryUri(repo.url));
        if (web != null) {
          if (items.length < _limit) {
            final id = 'auto:${_identity(web)}';
            items.putIfAbsent(id, () => _Candidate(web.withDiscovery(id: id)));
          }
          continue;
        }
        final mirrors = CozyCloudCatalog.fromTvbox(
          entry,
          Uri.parse(repo.url),
        ).toList();
        if (mirrors.isEmpty) continue;
        final first = mirrors.first;
        final tag =
            '${api.toLowerCase()}:${key.isEmpty ? first.api.host : key}';
        final id =
            keys[tag] ??
            mirrors.map((s) => hosts[s.api.host]).nonNulls.firstOrNull ??
            'auto:$tag';
        if (!items.containsKey(id) && items.length >= _limit) continue;
        final item = items.putIfAbsent(
          id,
          () => _Candidate(first.withDiscovery(id: id)),
        );
        for (final mirror in mirrors) {
          if (hosts.putIfAbsent(mirror.api.host, () => id) == id) {
            item.mirrors.add(mirror.api);
          }
        }
        keys[tag] = id;
      } else if ((type == 0 || type == 1) && items.length < _limit) {
        // Only foreground discovery can handle custom request headers.
        if (foreground &&
            entry['header'] is Map &&
            (entry['header'] as Map).isNotEmpty) {
          continue;
        }
        final uri = Uri.tryParse(api);
        if (uri == null || !_isHttpsHost(uri) || uri.hasFragment) continue;
        final source = CozySource(
          id: '',
          name: name.isEmpty ? uri.host : name,
          api: uri,
          type: type!,
          origins: [repo.url],
        );
        try {
          final id = 'auto:${_identity(source)}';
          items.putIfAbsent(id, () => _Candidate(source.withDiscovery(id: id)));
        } on FormatException {
          // Malformed percent encoding in this entry must not stop a run.
          continue;
        }
      }
    }
    // Verify new directories before long queues of collection API checks.
    final active = items.values;
    return [
      ...active.where(
        (item) =>
            item.source.isCloudCatalog && item.source.id.startsWith('auto:'),
      ),
      ...active.where(
        (item) =>
            !item.source.isCloudCatalog || !item.source.id.startsWith('auto:'),
      ),
    ];
  }

  Future<(Uri?, CozySourceCheck?)> _test(
    _Candidate candidate,
    CozySourceChecker checker, {
    bool Function()? stopped,
  }) async {
    final source = candidate.source;
    if (!source.isCloudCatalog) {
      final result = await checker.check(source);
      if (result.timedOut) throw TimeoutException('源检测超时');
      return (
        result.status == CozySourceStatus.reachable ? source.api : null,
        result,
      );
    }
    final previous = addressFor(source);
    final mirrors = {
      if (candidate.mirrors.contains(previous)) previous,
      ...candidate.mirrors.take(3),
      ..._mirrors(source),
    };
    var timedOut = false;
    for (final uri in mirrors) {
      if (_closed || (stopped?.call() ?? false)) break;
      try {
        if (await _probeOrigin(source, uri)) return (uri, null);
      } on TimeoutException {
        timedOut = true;
      } catch (_) {
        // Retain a working old mirror if the new one fails.
      }
    }
    if (timedOut) throw TimeoutException('目录检测超时');
    return (null, null);
  }

  Future<List<CozyCatalogUpdate>> _update(
    void Function()? onVerified,
    Iterable<String> repositories,
    int generation,
  ) async {
    bool stopped() => _closed || generation != _generation;
    final unique = repositories
        .take(cozyRepositoryLimit)
        .map((url) => cozyRepositoryUri(url).toString())
        .toSet();
    final repos = await Future.wait(unique.map(_readSites));
    if (stopped()) throw StateError('检测已取消');
    if (repos.nonNulls.isEmpty) {
      _retryAfter = DateTime.now().add(const Duration(hours: 1));
      throw const FormatException('无法读取社区配置');
    }
    final candidates = _candidates(repos.nonNulls)
        .where((c) => enabled(c.source))
        .toList();
    final results = List<Uri?>.filled(candidates.length, null);
    final pending = <int>{};
    final added = <String>{};
    Future<void> pass(List<int> indices, {required bool retry}) async {
      final checker = CozySourceChecker(
        engine: _collectionEngine,
        client: _collectionClient,
        catalog: this,
        timeout: Duration(seconds: retry ? 10 : 5),
        budget: Duration(seconds: retry ? 45 : 12),
      );
      var cursor = 0;
      Future<void> worker() async {
        while (!stopped() && cursor < indices.length) {
          final i = indices[cursor++];
          final item = candidates[i];
          final source = item.source;
          if (!enabled(source)) continue;
          try {
            results[i] = (await _test(item, checker, stopped: stopped)).$1;
          } on TimeoutException {
            pending.add(i);
            continue;
          } catch (_) {
            // A malformed response only affects this source.
            continue;
          }
          // Make verified new sources searchable without waiting on slower ones.
          final uri = results[i];
          if (!stopped() &&
              uri != null &&
              source.id.startsWith('auto:') &&
              enabled(source) &&
              !_discovered.containsKey(source.id)) {
            if (source.isCloudCatalog) _working[source.id] = uri;
            _discovered[source.id] = _verifiedSource(source, uri);
            added.add(source.id);
            onVerified?.call();
          }
        }
      }

      try {
        await Future.wait(List.generate(retry ? 3 : 5, (_) => worker()));
      } finally {
        checker.close();
      }
    }

    await pass(List.generate(candidates.length, (i) => i), retry: false);
    if (!stopped() && pending.isNotEmpty) {
      final retry = pending.toList();
      pending.clear();
      await pass(retry, retry: true);
    }
    if (stopped()) throw StateError('检测已取消');

    return _record(candidates, results, pending, added);
  }

  List<CozyCatalogUpdate> _record(
    List<_Candidate> candidates,
    List<Uri?> results,
    Set<int> pending,
    Set<String> added, {
    bool complete = true,
  }) {
    final reports = <CozyCatalogUpdate>[];
    for (final (index, candidate) in candidates.indexed) {
      final source = candidate.source;
      final id = source.id;
      if (!enabled(source)) continue;
      final isNew =
          added.contains(id) ||
          (id.startsWith('auto:') && !_discovered.containsKey(id));
      final uri = results[index];
      if (pending.contains(index)) {
        reports.add((source: id, status: '复查仍超时，保留原状态'));
        continue;
      }
      if (uri == null && isNew) continue;
      final String status;
      if (uri == null) {
        final count = _failures[id] = (failures(source) + 1).clamp(
          1,
          CozyCloudCatalog.pauseAfter,
        );
        status = count >= CozyCloudCatalog.pauseAfter
            ? '已暂停，后续继续检测'
            : '本次抽检未通过';
      } else {
        final changed = addressFor(source) != uri;
        final recovered = failures(source) >= CozyCloudCatalog.pauseAfter;
        _failures.remove(id);
        if (source.isCloudCatalog) {
          _aliases[id] = {
            uri.host,
            if (!isNew) addressFor(source).host,
            ...?_aliases[id],
          }.take(12).toList();
          _working[id] = uri;
          if (!id.startsWith('auto:')) _verified[id] = uri;
        }
        if (id.startsWith('auto:')) {
          _discovered[id] = _verifiedSource(source, uri);
        }
        status = isNew
            ? '已加入搜索'
            : recovered
            ? '已恢复搜索'
            : changed
            ? '已更新目录地址'
            : '抽检通过';
      }
      reports.add((source: source.id, status: status));
    }
    if (complete) {
      _checkedAt = DateTime.now();
      _retryAfter = null;
    }
    return reports;
  }
}

/// Foreground discovery uses the same mirror grouping, public transport and
/// health policy as background updates. No state changes until the dialog accepts.
class CozyCatalogPlan {
  CozyCatalogPlan._(this._catalog, List<_Candidate> candidates) {
    for (final item in candidates) {
      final source = item.source;
      _covered.add(_identity(source));
      if (source.isCloudCatalog) {
        _covered.addAll(
          {...item.mirrors, ..._catalog._mirrors(source)}.map((u) => u.host),
        );
      }
      if (_catalog.enabled(source)) _items[source] = item;
    }
  }

  final CozyCloudCatalog _catalog;
  final _items = <CozySource, _Candidate>{};
  final _covered = <String>{};
  final _addresses = <CozySource, Uri>{};
  Iterable<CozySource> get sources => _items.keys;
  bool covers(CozySource source) => _covered.contains(_identity(source));
  bool manages(CozySource source) => _items.containsKey(source);

  Future<CozySourceCheck> check(
    CozySource source,
    bool Function() stopped,
  ) async {
    final item = _items[source]!;
    // A short first pass keeps the import responsive; the second pass gives the
    // sources whose probe was inconclusive a budget that is not shared with a
    // hundred neighbours.
    const stages = [
      (Duration(seconds: 5), Duration(seconds: 12)),
      (Duration(seconds: 8), Duration(seconds: 30)),
    ];
    CozySourceCheck? failure;
    for (final (request, budget) in stages) {
      if (stopped()) break;
      final checker = CozySourceChecker(
        engine: _catalog._collectionEngine,
        client: _catalog._collectionClient,
        catalog: _catalog,
        timeout: request,
        budget: budget,
      );
      try {
        final (uri, result) = await _catalog._test(
          item,
          checker,
          stopped: stopped,
        );
        if (uri != null) {
          _addresses[source] = uri;
          return CozySourceCheck(source, CozySourceStatus.reachable, '抽检通过');
        }
        if (result != null) failure = result;
      } on TimeoutException {
        failure ??= CozySourceCheck(
          source,
          CozySourceStatus.uncertain,
          '复查超时，保留原状态',
          timedOut: true,
        );
      } catch (e) {
        failure ??= CozySourceCheck(
          source,
          CozySourceStatus.uncertain,
          '检测失败，保留原状态：$e',
        );
      } finally {
        checker.close();
      }
      // A definite verdict is final. An inconclusive one gets the longer
      // budget, because sharing the queue with a hundred sources makes a
      // healthy site look slow without making it broken.
      if (failure != null &&
          (failure.shouldRemove ||
              failure.status == CozySourceStatus.unsupported)) {
        break;
      }
    }
    return failure ??
        CozySourceCheck(
          source,
          CozySourceStatus.uncertain,
          source.isCloudCatalog ? '未找到可解析的分享' : '未找到可访问的媒体',
        );
  }

  List<CozyCatalogUpdate> commit(
    Iterable<CozySourceCheck> checks, {
    required bool complete,
  }) {
    final done = checks.where((c) => manages(c.source)).toList();
    return _catalog._record(
      [for (final check in done) _items[check.source]!],
      [for (final check in done) _addresses[check.source]],
      {
        for (final (i, check) in done.indexed)
          if (check.timedOut) i,
      },
      {},
      complete: complete,
    );
  }
}

// Borrow the public-only transport. Do not accept redirects, headers or
// executable adapters from manifests. Bound the collection response as well.
class _CollectionClient extends http.BaseClient {
  _CollectionClient(this.transport);
  final Future<http.Client> Function() transport;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    if (!_isHttpsHost(request.url)) {
      throw const FormatException('需要公开 HTTPS 地址');
    }
    request.followRedirects = false;
    final client = await transport();
    final response = await client.send(request);
    var size = 0;
    return http.StreamedResponse(
      response.stream.map((chunk) {
        size += chunk.length;
        if (size > 2 * 1024 * 1024) throw const FormatException('抽检响应过大');
        return chunk;
      }),
      response.statusCode,
      headers: response.headers,
    );
  }
}
