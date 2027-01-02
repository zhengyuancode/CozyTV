import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/io_client.dart';

import 'package:http/http.dart' as http;

import 'network_path.dart';
import 'cozy_engine.dart';
import 'cloud_catalog.dart';
import 'content_safety.dart';
import 'models.dart';
import 'web_rules.dart';
import 'source_checker.dart';

const cozyCheckedRepository =
    'https://raw.githubusercontent.com/WDXwang/maccms-source-checker/main/output/tvbox.json';

const cozyApiRepository =
    'https://raw.githubusercontent.com/vodtv/api/main/jingjian.json';

const cozyDefaultRepository =
    'https://raw.githubusercontent.com/qist/tvbox/master/jsm.json';

String cozySourceIdentity(CozySource source) {
  final keys = source.api.queryParametersAll.keys.toList()..sort();
  final uri = source.api.normalizePath().replace(
    path: source.api.path.replaceFirst(RegExp(r'(?<=/provide/vod)/$'), ''),
    fragment: '',
    queryParameters: {
      for (final key in keys) key: source.api.queryParametersAll[key]!,
    },
  );
  return jsonEncode([
    source.type,
    uri.removeFragment().toString(),
    if (source.type == 3) source.ext,
  ]);
}

Uri cozyRepositoryUri(String input) {
  final uri = Uri.parse(input.trim());
  if (uri.scheme != 'https' || uri.userInfo.isNotEmpty || uri.hasPort) {
    throw const FormatException('请填写 GitHub 公开配置文件的 HTTPS 地址');
  }
  if (uri.host == 'raw.githubusercontent.com' && uri.pathSegments.length >= 4) {
    return Uri(scheme: 'https', host: uri.host, pathSegments: uri.pathSegments);
  }
  final parts = uri.pathSegments;
  if (uri.host == 'github.com' && parts.length >= 5 && parts[2] == 'blob') {
    return Uri.https(
      'raw.githubusercontent.com',
      [parts[0], parts[1], ...parts.skip(3)].join('/'),
    );
  }
  throw const FormatException(
    '请使用 GitHub 文件页面或 raw.githubusercontent.com 文件地址',
  );
}

const cozyCustomRepositoryLimit = 10;
final cozyBuiltInRepositories = List<String>.unmodifiable({
  cozyCheckedRepository,
  cozyApiRepository,
  cozyDefaultRepository,
  ...cozyCatalogRepositories.map((url) => cozyRepositoryUri(url).toString()),
});

// Never disclose a user-provided repository path to a third-party cache.
Uri? cozyRepositoryCdn(Uri raw) {
  if (!cozyBuiltInRepositories.contains(raw.toString())) return null;
  final [owner, repo, branch, ...path] = raw.pathSegments;
  return Uri.https(
    'cdn.jsdelivr.net',
    '/gh/$owner/$repo@$branch/${path.join("/")}',
  );
}

int get cozyRepositoryLimit =>
    cozyBuiltInRepositories.length + cozyCustomRepositoryLimit;

/// Old versions persisted a snapshot (sometimes only qist). Always resolve
/// against the current defaults, even if the old snapshot was confirmed.
List<String> cozyRepositories(List<String>? saved) {
  final urls = cozyBuiltInRepositories.toSet();
  for (final input in saved ?? const <String>[]) {
    if (urls.length == cozyRepositoryLimit) break;
    try {
      urls.add(cozyRepositoryUri(input).toString());
    } on FormatException {
      // A malformed legacy entry must not prevent the other feeds from loading.
    }
  }
  return urls.toList();
}

/// Round-robin prevents a large first repository exhausting the candidate
/// budget before smaller ones have been considered.
Iterable<T> cozyInterleave<T>(Iterable<Iterable<T>> groups) sync* {
  final active = groups.map((g) => g.iterator).toList();
  while (active.isNotEmpty) {
    active.removeWhere((it) => !it.moveNext());
    for (final it in active) {
      yield it.current;
    }
  }
}

class CozyDiscoveryReport {
  CozyDiscoveryReport();
  final networkIssues = <String>{};
  final accepted = <CozySource>[];
  CozyCatalogPlan? _plan;
  final _managedChecks = <CozySourceCheck>[];
  bool _complete = false;
  List<CozySource> get localAccepted =>
      accepted.where((s) => !(_plan?.manages(s) ?? false)).toList();

  List<CozyCatalogUpdate> applyUpdates() {
    if (cancelled) return [];
    final checks = _managedChecks.toList();
    _managedChecks.clear();
    if (checks.isEmpty) return [];
    return _plan!.commit(checks, complete: _complete);
  }

  final messages = <String>[];
  final repositorySites = <String, int>{};
  int offlineCandidates = 0;
  int get repositoriesRead => repositorySites.length;
  int candidates = 0;
  int duplicates = 0;
  int skipped = 0;
  int blocked = 0;
  int notAdapted = 0;
  bool cancelled = false;
}

/// Fetches configs; supported drpy rules execute through the local JS host.
class CozySourceDiscovery {
  factory CozySourceDiscovery({
    http.Client? client,
    String? systemProxy,
    CozyEngine? engine,
    CozySourceChecker? checker,
    CozyCloudCatalog? catalog,
    Map<String, List<Map<String, dynamic>>> offlineSites = const {},
    int maxCandidates = 300,
    Duration timeout = const Duration(seconds: 15),
  }) {
    final actualEngine = engine ?? CozyHttpEngine();
    return CozySourceDiscovery._(
      client ??
          (systemProxy == null
              ? PathClient(label: '发现')
              : IOClient(
                  HttpClient()
                    ..findProxy = (uri) {
                      final proxy = HttpClient.findProxyFromEnvironment(uri);
                      return proxy == 'DIRECT' ? systemProxy : proxy;
                    },
                )),
      actualEngine,
      catalog,
      checker ?? CozySourceChecker(engine: actualEngine, catalog: catalog),
      engine == null,
      offlineSites,
      maxCandidates,
      timeout,
    );
  }
  CozySourceDiscovery._(
    this._client,
    this._engine,
    this._catalog,
    this._checker,
    this._ownsEngine,
    this._offlineSites,
    this.maxCandidates,
    this.timeout,
  );
  final http.Client _client;
  final CozyEngine _engine;
  final CozyCloudCatalog? _catalog;
  final CozySourceChecker _checker;
  final bool _ownsEngine;
  final Map<String, List<Map<String, dynamic>>> _offlineSites;
  final int maxCandidates;
  final Duration timeout;
  bool _closed = false;
  Completer<void>? _finish;
  int passed = 0;

  void finishEarly() {
    final finish = _finish;
    if (!_closed && passed > 0 && finish != null && !finish.isCompleted) {
      finish.complete();
    }
  }

  final networkIssues = <String>{};

  Future<Map<String, dynamic>> _fetch(
    Uri uri,
    CozyDiscoveryReport report,
  ) async {
    final cdn = cozyRepositoryCdn(uri);
    final api = _contentsApi(uri);
    for (final target in [uri, api, if (cdn != null) cdn]) {
      try {
        final data = await _read(target, rawApi: target == api);
        if (target == cdn) {
          report.messages.add(
            '${uri.pathSegments.take(2).join("/")}：已通过 jsDelivr 读取内置配置',
          );
        }
        return data;
      } catch (error) {
        if (_closed || target == cdn || (target == api && cdn == null)) rethrow;
        if (error is! IOException &&
            error is! http.ClientException &&
            error is! TimeoutException &&
            error is! CozyHttpException) {
          rethrow;
        }
      }
    }
    throw StateError('缺少仓库地址');
  }

  Uri _contentsApi(Uri uri) {
    final parts = uri.pathSegments;
    return Uri.https(
      'api.github.com',
      '/repos/${parts[0]}/${parts[1]}/contents/${parts.skip(3).join('/')}',
      {'ref': parts[2]},
    );
  }

  Future<Map<String, dynamic>> _read(Uri uri, {bool rawApi = false}) async {
    final deadline = DateTime.now().add(timeout);
    Duration remaining() {
      final value = deadline.difference(DateTime.now());
      if (value <= Duration.zero) throw TimeoutException('配置获取超时');
      return value;
    }

    final request = http.Request('GET', uri)..followRedirects = false;
    if (rawApi) request.headers['Accept'] = 'application/vnd.github.raw+json';
    final response = await _client.send(request).timeout(remaining());
    final chunks = StreamIterator(response.stream);
    final bytes = <int>[];
    try {
      if (response.statusCode != 200) {
        throw CozyHttpException(response.statusCode);
      }
      while (await chunks.moveNext().timeout(remaining())) {
        if (bytes.length + chunks.current.length > 1024 * 1024) {
          throw const FormatException('配置超过 1 MiB，已跳过');
        }
        bytes.addAll(chunks.current);
      }
    } finally {
      // A transport's cancellation cleanup must not stall the batch.
      unawaited(chunks.cancel().catchError((Object _) {}));
    }
    final result = jsonDecode(utf8.decode(bytes).replaceFirst('\uFEFF', ''));
    if (result is! Map<String, dynamic>) {
      throw const FormatException('配置中没有有效 sites 列表');
    }
    return {'sites': cozyConfigSites(result)};
  }

  Future<CozyDiscoveryReport> discover(
    List<Uri> repositories, {
    void Function(String message, int completed, int total)? onProgress,
    Set<String> blockedIdentities = const {},
  }) async {
    networkIssues.clear();
    passed = 0;
    final finish = _finish = Completer<void>();
    final report = CozyDiscoveryReport();
    final candidates = <String, CozySource>{};
    final urls = repositories.take(cozyRepositoryLimit).map((uri) {
      try {
        return cozyRepositoryUri(uri.toString());
      } on FormatException {
        return uri;
      }
    }).toSet();
    var fetched = 0;
    onProgress?.call('正在获取配置 0 / ${urls.length}', 0, 0);
    // Fetch independently, then merge in input order to keep precedence.
    final configs = await Future.wait(
      urls.map((uri) async {
        try {
          final configUri = cozyRepositoryUri(uri.toString());
          return (configUri, await _fetch(configUri, report), null);
        } catch (e) {
          final reason = switch (e) {
            TimeoutException() => '连接超时',
            CozyHttpException() => 'HTTP ${e.statusCode}',
            HandshakeException() => 'TLS 握手失败，请检查电视日期和证书',
            SocketException() when e.message.contains('Failed host lookup') =>
              '域名解析失败，请检查 DNS',
            SocketException() when e.osError?.errorCode == 104 => '连接被重置',
            http.ClientException() || IOException() => '网络不可达',
            _ => null,
          };
          if (reason != null) {
            final message =
                'GitHub 配置读取失败（raw.githubusercontent.com、api.github.com${cozyRepositoryCdn(uri) == null ? "" : "、cdn.jsdelivr.net"}）· $reason';
            networkIssues.add(message);
            report.networkIssues.add(message);
          }
          return (uri, <String, dynamic>{}, e);
        } finally {
          fetched++;
          if (!_closed) {
            onProgress?.call('正在获取配置 $fetched / ${urls.length}', 0, 0);
          }
        }
      }),
    );
    if (_closed) return report..cancelled = true;
    final feeds = {
      for (final (uri, data, error) in configs)
        if (error == null)
          uri: (data['sites'] as List).whereType<Map>().take(500).toList(),
    };
    for (final entry in feeds.entries) {
      report.repositorySites[entry.key.pathSegments.join('/')] =
          entry.value.length;
    }
    // Snapshots go through the same checks and block list as online sites.
    // Keep them out of repositorySites and the live refresh success count.
    for (final (uri, _, error) in configs) {
      if (error == null) continue;
      final local = _offlineSites[uri.toString()];
      if (local == null || local.isEmpty) continue;
      feeds[uri] = local;
      report.offlineCandidates += local.length;
    }
    if (report.offlineCandidates > 0) {
      networkIssues.add('已启用离线清单，正在检测 ${report.offlineCandidates} 个候选地址');
    }
    final plan = report._plan = _catalog?.plan(feeds);
    final covered = <String>{};
    for (final source in plan?.sources ?? const <CozySource>[]) {
      candidates[cozySourceIdentity(source)] = source;
    }
    var scanned = 0;
    for (final (configUri, _, error) in configs) {
      if (error != null) {
        report.messages.add('${configUri.path}：获取失败，$error');
      }
    }
    // Preserve malformed entries for per-item diagnostics in the importer.
    final groups = configs.where((c) => feeds.containsKey(c.$1)).map((c) {
      final entries = c.$3 == null ? c.$2['sites'] as List : feeds[c.$1]!;
      return entries.take(500).map((entry) => (c.$1, entry));
    });
    for (final (configUri, entry) in cozyInterleave(groups)) {
      if (_closed) break;
      if ((plan == null ? scanned : candidates.length) >= maxCandidates) {
        report.messages.add('候选达到 $maxCandidates 个上限，剩余条目未处理');
        break;
      }
      scanned++;
      try {
        if (entry is! Map<String, dynamic>) {
          throw const FormatException('站点不是 JSON 对象');
        }
        if (entry['searchable']?.toString() == '0') continue;
        final raw =
            cozyWebSource(entry, configUri) ?? CozySource.fromJson(entry);
        final safety = cozySourceNameSafety(raw);
        if (safety != null) {
          report.blocked++;
          continue;
        }
        final catalogSources = CozyCloudCatalog.fromTvbox(
          entry,
          configUri,
        ).toList();
        if (catalogSources.isNotEmpty) {
          for (final source in catalogSources) {
            final identity = cozySourceIdentity(source);
            if (blockedIdentities.contains(identity)) {
              report.blocked++;
              continue;
            }
            if (plan?.covers(source) == true) {
              if (!covered.add(identity)) report.duplicates++;
              continue;
            }
            final previous = candidates[identity];
            if (previous != null) report.duplicates++;
            candidates[identity] = previous == null
                ? source
                : previous.withDiscovery(
                    origins: {...previous.origins, ...source.origins}.toList(),
                  );
          }
          continue;
        }
        if (!raw.supportedType) {
          report.skipped++;
          report.notAdapted++;
          report.messages.add('${raw.name}：待适配，${raw.unsupportedReason}');
          continue;
        }
        if (raw.api.toString().isEmpty) {
          throw const FormatException('接口地址为空');
        }
        final source = CozySource(
          id: raw.id,
          name: raw.name,
          api: configUri.resolveUri(raw.api),
          type: raw.type,
          ext: raw.isDrpy ? configUri.resolve(raw.ext).toString() : raw.ext,
          headers: raw.headers,
          origins: [configUri.toString()],
        );
        if (!source.supported || source.api.host.isEmpty) {
          throw const FormatException('接口地址无效');
        }
        final identity = cozySourceIdentity(source);
        if (blockedIdentities.contains(identity)) {
          report.blocked++;
          continue;
        }
        if (plan?.covers(source) == true) {
          if (!covered.add(identity)) report.duplicates++;
          continue;
        }
        final previous = candidates[identity];
        if (previous != null) {
          report.duplicates++;
          candidates[identity] = previous.withDiscovery(
            origins: {...previous.origins, ...source.origins}.toList(),
          );
        } else {
          candidates[identity] = source;
        }
      } catch (e) {
        report.skipped++;
        report.messages.add('跳过无效站点：$e');
      }
    }
    report.candidates = candidates.length + report.skipped + report.duplicates;
    final results = <CozySource, CozySourceCheck>{};
    if (!_closed && candidates.isNotEmpty) {
      onProgress?.call('正在检测 0 / ${candidates.length}', 0, candidates.length);
      final batch = _checker.checkAll(
        candidates.values.toList(),
        isCancelled: () => _closed || finish.isCompleted,
        probe: (source) => plan != null && plan.manages(source)
            ? plan.check(source, () => _closed || finish.isCompleted)
            : _checker.check(source),
        onProgress: (result, completed, total) {
          results[result.source] = result;
          if (result.status == CozySourceStatus.reachable) passed++;
          onProgress?.call(
            '已检测 $completed / $total · 通过 $passed',
            completed,
            total,
          );
        },
      );
      await Future.any<void>([batch.then<void>((_) {}), finish.future]);
      // Retry a bounded number of failed probes once, off the busy queue. The
      // old filter only retried timeouts, which is exactly what a healthy but
      // slow source never reports after a short first pass.
      final slow = results.values
          .where(
            (r) =>
                r.status != CozySourceStatus.reachable &&
                !r.source.isScript &&
                !(plan?.manages(r.source) ?? false),
          )
          .take(6)
          .toList();
      if (!_closed && !finish.isCompleted && slow.isNotEmpty) {
        onProgress?.call(
          '正在复查 ${slow.length} 个未通过源',
          results.length,
          candidates.length,
        );
        await Future.any<void>([
          finish.future,
          Future.wait(
            slow.map((r) async {
              final retry = await _checker
                  .check(r.source)
                  .timeout(const Duration(seconds: 30), onTimeout: () => r);
              if (!_closed &&
                  !finish.isCompleted &&
                  retry.status == CozySourceStatus.reachable) {
                results[r.source] = retry;
                passed++;
              }
            }),
          ).then<void>((_) {}),
        ]);
      }
    }
    if (finish.isCompleted) {
      final remaining = candidates.length - results.length;
      report.skipped += remaining;
      report.messages.add('提前结束，剩余 $remaining 个源未完成检测');
    }
    for (final entry in candidates.entries) {
      if (_closed) break;
      final source = entry.value;
      final result = results[source];
      if (result == null) continue;
      final managed = plan?.manages(source) == true;
      if (managed) report._managedChecks.add(result);
      if (result.status == CozySourceStatus.reachable) {
        report.accepted.add(
          managed
              ? source
              : source.withDiscovery(
                  id: 'discovered:${entry.key}',
                  checkedAt: DateTime.now().toUtc().toIso8601String(),
                ),
        );
        report.messages.add(
          source.isCloudCatalog
              ? '${source.name}：通过，抽样网盘分享可解析（未验证登录播放）'
              : '${source.name}：通过，抽样媒体可访问（未验证解码）',
        );
      } else if (result.status == CozySourceStatus.unsafe) {
        report.blocked++;
        report.messages.add('${source.name}：${result.message}');
      } else {
        report.skipped++;
        report.messages.add(
          '${source.name}：跳过，${result.message.replaceAll('，已保留', '').replaceAll('；已保留', '')}',
        );
      }
    }
    report._complete = !finish.isCompleted && report.repositoriesRead > 0;
    report.cancelled = _closed;
    if (_closed) report.accepted.clear();
    return report;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _client.close();
    _checker.close();
    if (_ownsEngine) _engine.close();
  }
}

/// Keep local names/IDs and selection stable while updating discovery metadata.
List<CozySource> mergeDiscoveredSources(
  List<CozySource> existing,
  List<CozySource> accepted,
) {
  final result = List<CozySource>.of(existing);
  for (final source in accepted) {
    final index = result.indexWhere(
      (s) => cozySourceIdentity(s) == cozySourceIdentity(source),
    );
    if (index < 0) {
      result.add(source);
    } else {
      final local = result[index];
      result[index] = local.withDiscovery(
        origins: {...local.origins, ...source.origins}.toList(),
        checkedAt: source.checkedAt,
      );
    }
  }
  return result;
}
