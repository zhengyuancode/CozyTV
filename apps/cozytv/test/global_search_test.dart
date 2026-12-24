import 'dart:async';

import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/global_search.dart';
import 'package:cozytv/engine/models.dart';
import 'package:flutter_test/flutter_test.dart';

class SearchEngine extends CozyHttpEngine {
  SearchEngine(this.handler);
  final Future<CozyPage> Function(CozySource, String, int) handler;
  @override
  Future<CozyPage> browse(
    CozySource source, {
    String query = '',
    int page = 1,
  }) => handler(source, query, page);
}

CozySource source(String key, {bool script = false}) => CozySource(
  id: key,
  name: key,
  api: Uri.parse('https://$key.test/${script ? 'drpy2.min.js' : 'api'}'),
  type: script ? 3 : 1,
  ext: script ? 'https://$key.test/rule.js' : '',
);
CozyPage page(String title, {int number = 1, int pages = 1}) =>
    CozyPage([CozyVideo(id: 'same-id', title: title)], number, pages);

void main() {
  test('catalogue search ranks an exact title before a contained season and discards noise', () async {
    final engine = SearchEngine(
      (s, q, n) async => CozyPage(
        [
          const CozyVideo(id: '5', title: '哈哈哈哈哈 第五季'),
          const CozyVideo(id: '0', title: '哈哈哈哈哈'),
          const CozyVideo(id: '1', title: '哈哈哈啊哈 第五季'),
          const CozyVideo(id: 'x', title: '无关内容'),
        ],
        1,
        1,
      ),
    );
    addTearDown(engine.close);
    final run = CozyGlobalSearch(engine)
        .create('哈哈哈哈哈', [source('a')], filterTitles: true);
    await run.start();
    expect(run.primaryHits.map((e) => e.video.id), ['0', '5']);
    expect(run.otherHits.single.video.id, '1');
  });
  test(
    'empty literal results trigger bounded typo recovery with isolated paging',
    () async {
      final calls = <String>[];
      final engine = SearchEngine((s, q, n) async {
        calls.add(q);
        if (q == '两京十伍日') return CozyPage([], 1, 1);
        return CozyPage(
          [
            const CozyVideo(id: '1', title: '两京十五日'),
            const CozyVideo(id: '2', title: '两京旧事'),
          ],
          1,
          200,
        );
      });
      addTearDown(engine.close);
      final run = CozyGlobalSearch(engine)
          .create('两京十伍日', [source('a')], suggestSimilar: true);
      await run.start();
      expect(calls, ['两京十伍日', '两京']);
      expect(run.showingSimilar, isTrue);
      expect(run.primaryHits.single.video.title, '两京十五日');
      expect(run.matchedHits, isEmpty);
      expect(run.otherHits, isEmpty);
      expect(run.completed, run.batchTotal);
      expect(run.hasMore, isFalse);
    },
  );

  test(
    'an exact match supersedes suggestions and stops followup searches',
    () async {
      final calls = <String>[];
      final engine = SearchEngine((s, q, n) async {
        calls.add(q);
        return page(s.id == 'a' ? '三体世界' : '三体世介');
      });
      addTearDown(engine.close);
      final run = CozyGlobalSearch(engine)
          .create('三体世介', [source('a')], suggestSimilar: true);
      await run.start();
      expect(run.showingSimilar, isTrue);
      await run.addSources([source('b')]);
      expect(run.showingSimilar, isFalse);
      expect(run.primaryHits.single.video.title, '三体世介');
      expect(run.otherHits.single.video.title, '三体世界');
      expect(calls, ['三体世介', '三体世介']);
    },
  );
  test(
    'classify drive-only search hits without guessing from movie titles',
    () {
      final ordinary = source('movies');
      final drive = CozyLine('线路 1', [
        CozyEpisode('1', Uri.parse('https://pan.quark.cn/s/abc')),
      ]);
      final stream = CozyLine('线路 2', [
        CozyEpisode('2', Uri.parse('https://video.test/2.m3u8')),
      ]);
      CozySearchHit hit(
        List<CozyLine> lines, {
        String id = '1',
        CozySource? from,
      }) => CozySearchHit(
        from ?? ordinary,
        CozyVideo(id: id, title: '网盘上的故事', lines: lines),
      );
      expect(hit([]).isCloud, isFalse);
      expect(hit([drive]).isCloud, isTrue);
      expect(hit([drive, stream]).isCloud, isFalse);
      expect(hit([CozyLine('百度网盘', stream.episodes)]).isCloud, isTrue);
      expect(hit([], id: 'https://www.alipan.com/s/abc').isCloud, isTrue);
      expect(
        hit([], id: 'https://pan.quark.cn.example.org/s/abc').isCloud,
        isFalse,
      );
      expect(hit([], from: source('quark', script: true)).isCloud, isTrue);
      expect(
        hit(
          [stream],
          from: CozySource(
            id: 'pomo',
            name: '目录',
            api: Uri.https('catalog.test'),
            type: 3,
            ext: 'cozytv:catalog:pomo',
          ),
        ).isCloud,
        isTrue,
      );
    },
  );

  test('fast workers drain the queue and new sources join once during a slow search', () async {
    final slow = Completer<CozyPage>();
    final calls = <String>[];
    final engine = SearchEngine((s, query, n) async {
      calls.add(s.id);
      if (s.id == 'slow') return slow.future;
      return page(query);
    });
    addTearDown(engine.close);
    final run = CozyGlobalSearch(
      engine,
      concurrency: 2,
    ).create('film', [source('slow'), source('a'), source('b')]);
    final done = run.start();
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['slow', 'a', 'b']);
    await run.addSources([source('a'), source('new'), source('new')]);
    expect(run.running, isTrue);
    expect(run.matchedHits, hasLength(3));
    slow.complete(page('film'));
    await done;
    expect(run.running, isFalse);
    expect(run.completed, 4);
    run.cancel();
    await run.addSources([source('late')]);
    expect(calls, ['slow', 'a', 'b', 'new']);
  });

  test('only look ahead once when the first page has no exact hit', () async {
    final engine = SearchEngine(
      (s, query, n) async => CozyPage(
        [CozyVideo(id: '$n', title: n == 2 ? query : 'extra')],
        n,
        3,
      ),
    );
    addTearDown(engine.close);
    final run = CozyGlobalSearch(
      engine,
      lookAhead: true,
    ).create('film', [source('a')]);
    await run.start();
    expect(run.matchedHits.single.video.id, '2');
    expect(run.otherHits, hasLength(1));
    expect(run.hasMore, isTrue);
    await run.loadMore();
    expect(run.hits, hasLength(3));
  });

  test(
    'source substring and broad results are separated across pages',
    () async {
      final engine = SearchEngine(
        (s, query, number) async => CozyPage(
          [
            if (number == 1) const CozyVideo(id: 'exact', title: '可能的爱'),
            if (number == 1) const CozyVideo(id: 'negative', title: '不可能的爱'),
            if (number == 2) const CozyVideo(id: 'quality', title: '可能的爱 [HD]'),
            const CozyVideo(id: 'unrelated', title: '遇见你我的爱'),
          ],
          number,
          2,
        ),
      );
      addTearDown(engine.close);
      final run = CozyGlobalSearch(engine).create('可能的爱', [source('a')]);
      await run.start();
      expect(run.matchedHits.map((h) => h.video.id), ['exact']);
      expect(run.otherHits.map((h) => h.video.id), ['negative', 'unrelated']);
      expect(run.hasMore, isTrue);
      await run.loadMore();
      expect(run.matchedHits.map((h) => h.video.id), ['exact', 'quality']);
      expect(run.otherHits.length, 2);
      expect(run.hits.length, 4);
    },
  );

  test(
    'all sources, incremental hits, distinct origins and independent failures',
    () async {
      final slow = Completer<CozyPage>();
      final engine = SearchEngine((source, query, number) async {
        expect(query, '电影');
        if (source.id == 'slow') return slow.future;
        if (source.id == 'broken') throw StateError('offline');
        return page('same-title');
      });
      addTearDown(engine.close);
      final run = CozyGlobalSearch(engine).create(' 电影 ', [
        source('fast'),
        source('slow'),
        source('broken'),
        source('fast'),
        CozySource(
          id: 'plugin',
          name: 'Plugin',
          api: Uri.parse('csp_Test'),
          type: 3,
        ),
      ]);
      final done = run.start();
      await Future<void>.delayed(Duration.zero);
      expect(run.running, isTrue);
      expect(run.hits.single.source.id, 'fast');
      expect(run.failures, 1);
      expect(run.skipped, 1);
      expect(run.sources.length, 3);
      slow.complete(page('same-title'));
      await done;
      expect(run.hits.map((hit) => hit.source.id), ['fast', 'slow']);
      expect(run.completed, 3);
      expect(run.running, isFalse);
    },
  );

  test('bounded lanes survive cancellation and skip old queued work', () async {
    final slow = Completer<CozyPage>();
    final calls = <String>[];
    final engine = SearchEngine((s, query, number) async {
      calls.add('$query:${s.id}');
      if (query == 'old') {
        return slow.future;
      }
      return page('new');
    });
    addTearDown(engine.close);
    final search = CozyGlobalSearch(engine, concurrency: 1);
    final old = search.create('old', [source('a'), source('b')]);
    final oldDone = old.start();
    await Future<void>.delayed(Duration.zero);
    old.cancel();
    final fresh = search.create('new', [source('c')]);
    final newDone = fresh.start();
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['old:a']);
    slow.complete(page('stale'));
    await Future.wait([oldDone, newDone]);
    expect(calls, ['old:a', 'new:c']);
    expect(old.hits, isEmpty);
    expect(fresh.hits.single.video.title, 'new');
  });

  test('script lane is serial and does not block HTTP results', () async {
    final gate = Completer<CozyPage>();
    final calls = <String>[];
    final engine = SearchEngine((s, query, number) async {
      calls.add(s.id);
      return s.id == 'js1' ? gate.future : page(s.id);
    });
    addTearDown(engine.close);
    final run = CozyGlobalSearch(engine, concurrency: 1).create('test', [
      source('js1', script: true),
      source('js2', script: true),
      source('http'),
    ]);
    final done = run.start();
    await Future<void>.delayed(Duration.zero);
    expect(calls, ['js1', 'http']);
    expect(run.hits.single.source.id, 'http');
    gate.complete(page('js1'));
    await done;
    expect(calls, ['js1', 'http', 'js2']);
  });

  test('per-source paging and failed-page retry retain earlier hits', () async {
    var failSecond = true;
    final requests = <String>[];
    final engine = SearchEngine((s, query, number) async {
      requests.add('${s.id}:$number');
      if (s.id == 'a' && number == 2 && failSecond) {
        throw StateError('temporary');
      }
      return CozyPage(
        [CozyVideo(id: '${s.id}:$number', title: '${s.id}:$number')],
        number,
        s.id == 'a' ? 2 : 1,
      );
    });
    addTearDown(engine.close);
    final run = CozyGlobalSearch(engine)
        .create('test', [source('a'), source('b')]);
    await run.start();
    expect(run.hits.length, 2);
    expect(run.hasMore, isTrue);
    await run.loadMore();
    expect(run.hits.length, 2);
    expect(run.failures, 1);
    failSecond = false;
    await run.retryFailed();
    expect(run.hits.length, 3);
    expect(run.hasMore, isFalse);
    expect(run.failures, 0);
    expect(requests.where((r) => r.startsWith('b:')).length, 1);
  });
}
