import 'dart:async';
import 'dart:collection';

import 'cloud_media.dart';
import 'cozy_engine.dart';
import 'models.dart';
import 'source_discovery.dart';
import 'title_match.dart';

class CozySearchHit {
  CozySearchHit(this.source, this.video);
  final CozySource source;
  final CozyVideo video;
  late final bool isCloud = _classifyCloud();

  // Use only metadata already returned by search. Mixed titles with a
  // regular option stay in the ordinary list, with all their lines intact.
  bool _classifyCloud() {
    if (source.isCloudCatalog || isCloudUrl(source.api)) return true;
    if (video.lines.isNotEmpty) {
      return video.lines.every(
        (line) =>
            isCloudLineName(line.name) ||
            line.episodes.isNotEmpty &&
                line.episodes.every(
                  (episode) =>
                      isCloudLineName(episode.flag) || isCloudUrl(episode.url),
                ),
      );
    }
    if (isCloudLineName(source.name)) return true;
    final link = video.id.contains('://') ? Uri.tryParse(video.id) : null;
    return link != null && isCloudUrl(link);
  }
}

class CozySearchSource {
  CozySearchSource(this.source);
  final CozySource source;
  int page = 0;
  int pages = 0;
  int count = 0;
  String? error;
  bool loading = false;
}

/// Shared lanes bound physical work even across cancelled/replaced searches.
/// drpy uses its own serial lane; slow scripts never hold up HTTP sources.
class CozyGlobalSearch {
  CozyGlobalSearch(
    this.engine, {
    this.browse,
    int concurrency = 6,
    this.lookAhead = false,
    this.timeout = const Duration(seconds: 25),
    this.scriptTimeout = const Duration(seconds: 60),
  }) : _available = concurrency.clamp(1, 8);

  final bool lookAhead;
  final CozyEngine engine;
  final Future<CozyPage> Function(CozySource, String, int)? browse;
  final Duration timeout;
  final Duration scriptTimeout;
  final _waiting = Queue<Completer<void>>();
  int _available;
  Future<void> _scripts = Future.value();

  Future<void> _acquire() {
    if (_available > 0) {
      _available--;
      return Future.value();
    }
    final ticket = Completer<void>();
    _waiting.addLast(ticket);
    return ticket.future;
  }

  void _release() {
    if (_waiting.isEmpty) {
      _available++;
    } else {
      _waiting.removeFirst().complete();
    }
  }

  CozySearchRun create(
    String query,
    List<CozySource> sources, {
    void Function()? onChanged,
    bool suggestSimilar = false,
    bool filterTitles = false,
  }) {
    final unique = <String, CozySource>{};
    for (final source in sources) {
      unique.putIfAbsent(cozySourceIdentity(source), () => source);
    }
    return CozySearchRun._(
      this,
      query.trim(),
      unique.values.toList(),
      onChanged,
      suggestSimilar,
      filterTitles,
    );
  }

  Future<void> _schedule(
    CozySearchRun run,
    CozySearchSource state, {
    String? fragment,
  }) {
    final script = state.source.isScript && !state.source.isNetease;
    final previous = script ? _scripts : _acquire();
    final next = previous.then((_) async {
      if (run.cancelled) return;
      if (fragment != null) {
        if (run._matched.isNotEmpty || run._similar.isNotEmpty) return;
        run.batchTotal++;
      } else {
        state.error = null;
      }
      state.loading = true;
      run._notify();
      try {
        final source = state.source;
        final number = fragment == null ? state.page + 1 : 1;
        final query = fragment ?? run.query;
        final request =
            browse?.call(source, query, number) ??
            engine.browse(source, query: query, page: number);
        final page = await request.timeout(script ? scriptTimeout : timeout);
        if (run.cancelled) return;
        if (fragment == null) {
          state.page = page.page;
          state.pages = page.pages;
        }
        for (final video in page.videos) {
          final exact = cozyTitleMatches(run.query, video.title);
          final contains =
              run.filterTitles &&
              !exact &&
              cozyTitleContains(run.query, video.title);
          final similar =
              (run.filterTitles || run.suggestSimilar) &&
              !exact &&
              !contains &&
              cozyFuzzySearch(run.query, video.title);
          if ((run.filterTitles || fragment != null) &&
              !exact &&
              !contains &&
              !similar) {
            continue;
          }
          final key =
              '${cozySourceIdentity(state.source)}:${video.id.isEmpty ? '${video.title}:${video.poster}' : video.id}';
          if (run._seen.add(key)) {
            final hit = CozySearchHit(state.source, video);
            run._hits.add(hit);
            (exact
                    ? run._matched
                    : contains
                    ? run._contained
                    : similar
                    ? run._similar
                    : run._other)
                .add(hit);
            state.count++;
          }
        }
      } catch (error) {
        if (!run.cancelled && fragment == null) state.error = '$error';
      } finally {
        state.loading = false;
        if (!run.cancelled) {
          run.completed++;
          run._notify();
        }
      }
    });
    if (script) {
      _scripts = next;
    } else {
      return next.whenComplete(_release);
    }
    return next;
  }
}

class CozySearchRun {
  CozySearchRun._(
    this._owner,
    this.query,
    List<CozySource> sources,
    this._onChanged,
    this.suggestSimilar,
    this.filterTitles,
  ) : sources = sources
          .where((s) => s.supported)
          .map(CozySearchSource.new)
          .toList(),
      skipped = sources.where((s) => !s.supported).length;

  final CozyGlobalSearch _owner;
  final String query;
  final bool suggestSimilar, filterTitles;
  final List<CozySearchSource> sources;
  final int skipped;
  final void Function()? _onChanged;
  final _hits = <CozySearchHit>[];
  final _matched = <CozySearchHit>[];
  final _contained = <CozySearchHit>[];
  final _other = <CozySearchHit>[];
  final _similar = <CozySearchHit>[];
  int _probedSources = 0;
  final _seen = <String>{};
  List<CozySearchHit> get hits => List.unmodifiable(_hits);
  List<CozySearchHit> get matchedHits =>
      List.unmodifiable([..._matched, ..._contained]);
  bool get showingSimilar =>
      _matched.isEmpty && _contained.isEmpty && _similar.isNotEmpty;
  List<CozySearchHit> get primaryHits =>
      showingSimilar ? List.unmodifiable(_similar) : matchedHits;
  List<CozySearchHit> get otherHits =>
      List.unmodifiable([if (!showingSimilar) ..._similar, ..._other]);
  bool running = false;
  bool cancelled = false;
  int completed = 0;
  int batchTotal = 0;
  int get failures => sources.where((s) => s.error != null).length;
  bool get hasMore => sources.any((s) => s.page > 0 && s.page < s.pages);
  bool _started = false;
  int _activeBatches = 0;

  // A background refresh can finish while the user is reading results.
  Future<void> addSources(Iterable<CozySource> incoming) async {
    if (!_started || cancelled || query.isEmpty) return;
    final known = sources.map((s) => cozySourceIdentity(s.source)).toSet();
    final extra = [
      for (final source in incoming)
        if (source.supported && known.add(cozySourceIdentity(source)))
          CozySearchSource(source),
    ];
    sources.addAll(extra);
    await _batch(extra, append: true);
  }

  void _notify() => _onChanged?.call();

  Future<void> start() async {
    if (_started || cancelled) return;
    _started = true;
    if (query.isEmpty) return;
    await _batch(sources.toList());
  }

  Future<void> loadMore() =>
      _batch(sources.where((s) => s.page > 0 && s.page < s.pages).toList());
  Future<void> retryFailed() =>
      _batch(sources.where((s) => s.error != null).toList());

  Future<void> _batch(
    List<CozySearchSource> batch, {
    bool append = false,
  }) async {
    if ((running && !append) || cancelled || batch.isEmpty) return;
    if (!running) {
      completed = 0;
      batchTotal = 0;
    }
    _activeBatches++;
    running = true;
    batchTotal += batch.length;
    _notify();
    try {
      await Future.wait(
        batch.map((state) async {
          final first = state.page == 0;
          await _owner._schedule(this, state);
          // Queue at most one extra page behind all other initial requests.
          if (_owner.lookAhead &&
              first &&
              !cancelled &&
              state.error == null &&
              state.page == 1 &&
              state.pages > 1 &&
              !state.source.isScript &&
              !_matched.any((hit) => identical(hit.source, state.source))) {
            batchTotal++;
            await _owner._schedule(this, state);
          }
          // Probe only the first three responsive HTTP sources, behind
          // normal queries in the same queue. Never change their page cursor.
          if (first &&
              suggestSimilar &&
              !cancelled &&
              !state.source.isScript &&
              state.error == null &&
              _probedSources < 3 &&
              _matched.isEmpty &&
              _contained.isEmpty &&
              _similar.isEmpty) {
            _probedSources++;
            for (final fragment in cozySearchFragments(query)) {
              if (cancelled ||
                  _matched.isNotEmpty ||
                  _contained.isNotEmpty ||
                  _similar.isNotEmpty) {
                break;
              }
              await _owner._schedule(this, state, fragment: fragment);
            }
          }
        }),
      );
    } finally {
      _activeBatches--;
      if (!cancelled) {
        running = _activeBatches > 0;
        _notify();
      }
    }
  }

  /// Retains displayed hits and suppresses stale replies. In-flight transports
  /// finish under their own limits; queued work is skipped before dispatch.
  void cancel() {
    if (cancelled) return;
    cancelled = true;
    running = false;
    _notify();
  }
}
