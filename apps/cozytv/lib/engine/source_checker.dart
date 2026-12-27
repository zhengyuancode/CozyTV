import 'dart:async';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'cozy_engine.dart';
import 'cloud_catalog.dart';
import 'content_safety.dart';
import 'models.dart';
import 'hls_preparer.dart';

enum CozySourceStatus { reachable, unavailable, uncertain, unsupported, unsafe }

class CozySourceCheck {
  const CozySourceCheck(
    this.source,
    this.status,
    this.message, {
    this.timedOut = false,
  });
  final bool timedOut;
  final CozySource source;
  final CozySourceStatus status;
  final String message;
  bool get shouldRemove =>
      status == CozySourceStatus.unavailable ||
      status == CozySourceStatus.unsafe;
}

/// Probe without switching the user's selected source. Only repeatable,
/// definitive endpoint failures authorize automatic removal.
class CozySourceChecker {
  CozySourceChecker({
    required this.engine,
    http.Client? client,
    CozyCloudCatalog? catalog,
    this.timeout = const Duration(seconds: 10),
    this.budget = const Duration(seconds: 45),
  }) : _client = client ?? http.Client(),
       _catalog = catalog ?? CozyCloudCatalog(client: client),
       _ownsCatalog = catalog == null;
  final CozyEngine engine;
  final http.Client _client;
  final CozyCloudCatalog _catalog;
  final bool _ownsCatalog;
  final Duration timeout;
  final Duration budget;
  bool _closed = false;
  late final _probe = CozyHlsPreparer(client: _client, filterAds: false);

  Future<CozySourceCheck> check(CozySource source) async {
    final nameReason = cozySourceNameSafety(source);
    if (nameReason != null) {
      return CozySourceCheck(source, CozySourceStatus.unsafe, nameReason);
    }
    if (source.isCloudCatalog) {
      try {
        if (await _catalog.probe(source).timeout(budget) && !_closed) {
          return CozySourceCheck(
            source,
            CozySourceStatus.reachable,
            '搜索、详情和网盘分享解析通过',
          );
        }
      } catch (_) {
        // A transient mirror or fixture failure does not justify deletion.
      }
      return CozySourceCheck(
        source,
        CozySourceStatus.uncertain,
        '抽样未找到可解析的网盘分享，已保留',
      );
    }
    final deadline = DateTime.now().add(budget);
    Duration remaining({bool script = false}) {
      final value = deadline.difference(DateTime.now());
      if (value <= Duration.zero) throw TimeoutException('单源检测达到时间上限');
      final cap = script ? budget : timeout;
      return value < cap ? value : cap;
    }

    Future<String?>? safety;

    Future<String?> safetyCheck() async {
      try {
        final limit = remaining();
        final categoryLimit = limit < const Duration(seconds: 6)
            ? limit
            : const Duration(seconds: 6);
        final categories = await engine
            .categories(source)
            .timeout(categoryLimit);
        return cozyCategorySafetyReason(categories);
      } catch (_) {
        // Failure to read categories is inconclusive and never flags a source.
        return null;
      }
    }

    Future<CozySourceCheck?> blockedByCategory() async {
      final pending = safety;
      if (pending == null) return null;
      final reason = await pending;
      return reason == null
          ? null
          : CozySourceCheck(source, CozySourceStatus.unsafe, reason);
    }

    if (!source.supportedType) {
      return CozySourceCheck(
        source,
        CozySourceStatus.unsupported,
        '${source.unsupportedReason}，已保留',
      );
    }
    if (!source.supported || source.api.host.isEmpty) {
      return CozySourceCheck(source, CozySourceStatus.unavailable, '接口地址无效');
    }
    var timedOut = false;
    CozyPage? page;
    int? previousStatus;
    for (var attempt = 0; attempt < 2; attempt++) {
      if (_closed) {
        return CozySourceCheck(source, CozySourceStatus.uncertain, '检测已取消');
      }
      try {
        page = await engine
            .browse(
              source,
              query: source.type == 4 || source.isWebRule ? '奥本海默' : '',
            )
            .timeout(remaining(script: source.isScript));
        break;
      } catch (e) {
        timedOut |= e is TimeoutException;
        if (source.isScript && e is TimeoutException) {
          return CozySourceCheck(
            source,
            CozySourceStatus.uncertain,
            '脚本检测达到时间上限，已保留：$e',
          );
        }
        final status = e is CozyHttpException ? e.statusCode : null;
        if (attempt == 1) {
          if ((status == 404 || status == 410) && status == previousStatus) {
            return CozySourceCheck(
              source,
              CozySourceStatus.unavailable,
              '两次检测接口均返回 HTTP $status',
            );
          }
          return CozySourceCheck(
            source,
            CozySourceStatus.uncertain,
            '接口检测未通过，已保留：$e',
            timedOut: timedOut,
          );
        }
        previousStatus = status;
      }
    }
    if (_closed) {
      return CozySourceCheck(source, CozySourceStatus.uncertain, '检测已取消');
    }
    if (source.type == 0 || source.type == 1) {
      // Category safety runs alongside the media sample; awaiting it in front
      // of the sample used to spend most of a small budget on a request that
      // does not affect the sample itself. The verdict is applied below.
      safety = safetyCheck();
    }
    // Search-only catalogs may have no front page.
    if (!_closed && page != null && page.videos.isEmpty && source.type != 4) {
      try {
        page = await engine
            .browse(source, query: source.isWebRule ? '海贼王' : '奥本海默')
            .timeout(remaining(script: source.isScript));
      } catch (e) {
        timedOut |= e is TimeoutException;
        // Failure to find the sample is inconclusive.
      }
    }
    if (page == null || page.videos.isEmpty) {
      final blocked = await blockedByCategory();
      if (blocked != null) return blocked;
      return CozySourceCheck(
        source,
        CozySourceStatus.uncertain,
        '接口可访问但内容为空，已保留',
        timedOut: timedOut,
      );
    }
    String? lastFailure;
    // A single broken movie must not invalidate a whole source.
    for (final video in page.videos.take(3)) {
      if (_closed || DateTime.now().isAfter(deadline)) break;
      try {
        final detail = await engine
            .detail(source, video.id)
            .timeout(remaining(script: source.isScript));
        final episodes = [
          for (final line in detail.lines)
            if (line.episodes.isNotEmpty) line.episodes.first,
          for (final line in detail.lines) ...line.episodes.skip(1).take(2),
        ].take(3);
        for (final episode in episodes) {
          if (_closed || DateTime.now().isAfter(deadline)) break;
          try {
            final playback = await engine
                .play(source, episode)
                .timeout(remaining(script: source.isScript));
            if (await _mediaReachable(playback, remaining())) {
              final blocked = await blockedByCategory();
              if (blocked != null) return blocked;
              return CozySourceCheck(
                source,
                CozySourceStatus.reachable,
                '列表、详情及媒体抽样可访问；HLS 已检查首个分片（未验证解码播放）',
              );
            }
            lastFailure = '媒体响应未通过抽样';
          } catch (error) {
            timedOut |= error is TimeoutException;
            lastFailure = '播放解析或媒体探测失败：$error';
          }
        }
      } catch (error) {
        timedOut |= error is TimeoutException;
        lastFailure = '详情解析失败：$error';
      }
    }
    final blocked = await blockedByCategory();
    if (blocked != null) return blocked;
    return CozySourceCheck(
      source,
      CozySourceStatus.uncertain,
      '接口可访问，抽样未找到可访问直链；已保留${lastFailure == null ? '' : '（$lastFailure）'}',
      timedOut: timedOut || !DateTime.now().isBefore(deadline),
    );
  }

  Future<bool> _mediaReachable(CozyPlayback media, Duration limit) async {
    final prepared = await _probe.prepare(media, timeout: limit);
    await prepared.close();
    return true;
  }

  Future<List<CozySourceCheck>> checkAll(
    List<CozySource> sources, {
    void Function(CozySourceCheck result, int completed, int total)? onProgress,
    void Function(CozySource source, int index, int total)? onStart,
    bool Function()? isCancelled,
    Future<CozySourceCheck> Function(CozySource source)? probe,
  }) async {
    final snapshot = List<CozySource>.of(sources);
    final results = List<CozySourceCheck?>.filled(snapshot.length, null);
    // The JS runtime has a single mailbox. Only start its next deadline
    // when the previous script is finished, without blocking HTTP probes.
    final scripts = <int>[];
    final network = <int>[];
    for (var i = 0; i < snapshot.length; i++) {
      (snapshot[i].isScript ? scripts : network).add(i);
    }
    var completed = 0;
    bool stopped() => _closed || (isCancelled?.call() ?? false);
    Future<void> worker(Iterator<int> queue) async {
      while (!stopped() && queue.moveNext()) {
        final index = queue.current;
        final source = snapshot[index];
        onStart?.call(source, index + 1, snapshot.length);
        if (stopped()) return;
        final result = await (probe ?? check)(source);
        if (stopped()) return;
        results[index] = result;
        completed++;
        onProgress?.call(result, completed, snapshot.length);
      }
    }

    // Reserve one lane for JS. Mobile devices have less headroom for
    // concurrent sockets and playlist decoding.
    final limit = Platform.isIOS || Platform.isAndroid ? 4 : 6;
    final queue = network.iterator;
    await Future.wait([
      if (scripts.isNotEmpty) worker(scripts.iterator),
      for (
        var i = 0;
        i < (scripts.isEmpty ? limit : limit - 1) && i < network.length;
        i++
      )
        worker(queue),
    ]);
    return stopped() ? [] : results.whereType<CozySourceCheck>().toList();
  }

  void close() {
    _closed = true;
    if (_ownsCatalog) _catalog.close();
    _client.close();
  }
}
