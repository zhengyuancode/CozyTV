import 'dart:convert';

import 'package:cozytv/engine/douban_recommendations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

http.Response collection(
  List<Map<String, Object>> items, {
  int start = 0,
  int? total,
}) => http.Response.bytes(
  utf8.encode(
    jsonEncode({
      'subject_collection_items': items,
      'start': start,
      'total': total ?? items.length,
    }),
  ),
  200,
);

void main() {
  test(
    'TV collections prefer the large poster and keep a distinct backup',
    () async {
      const large =
          'https://img3.doubanio.com/view/photo/m_ratio_poster/public/1.jpg';
      const small =
          'https://img3.doubanio.com/view/photo/s_ratio_poster/public/1.jpg';
      final api = CozyDoubanRecommendations(
        client: MockClient(
          (_) async => collection([
            for (final (id, pic) in [
              ('both', {'large': large, 'normal': small}),
              ('normal', {'normal': small}),
              ('invalid', {'large': 'http://example.org/1', 'normal': small}),
              ('same', {'large': large, 'normal': large}),
              ('missing', {'large': '', 'normal': 'invalid'}),
            ])
              {
                'id': id,
                'title': id,
                'card_subtitle': '2026 / 日本 / 动画',
                'pic': pic,
              },
          ]),
        ),
      );
      addTearDown(api.close);
      for (final category in DoubanCategory.values.where(
        (c) => c != DoubanCategory.movie,
      )) {
        api.category = category;
        final items = (await api.load()).items;
        expect(items.map((m) => (m.poster, m.fallbackPoster)), [
          (large, small),
          (small, ''),
          (small, ''),
          (large, ''),
          ('', ''),
        ], reason: category.label);
      }
    },
  );

  test(
    'recent first, keeping popularity within each window across New Year',
    () async {
      final api = CozyDoubanRecommendations(
        now: () => DateTime(2026, 1, 10),
        client: MockClient((request) async {
          expect(request.url.host, 'm.douban.com');
          expect(request.url.path, endsWith('/movie_hot_gaia/items'));
          return collection([
            {
              'id': 'old',
              'title': '经典',
              'year': '2012',
              'release_date': '01.09',
            },
            {'id': '90', 'title': '秋季', 'year': 2025, 'release_date': '11.01'},
            {
              'id': '1',
              'title': '跨年',
              'year': '2025',
              'release_date': '12.31',
              'rating': {'value': 8},
              'cover': {'url': 'https://example.org/1.jpg'},
            },
            {'id': '2', 'title': '新作', 'year': 2026, 'release_date': '01.08'},
            {'id': '3', 'title': '日期不全', 'year': 2026, 'release_date': '02.30'},
            {'id': '2', 'title': '重复'},
          ]);
        }),
      );
      addTearDown(api.close);
      final page = await api.load();
      expect(page.items.map((e) => e.id), ['1', '2', '90', '3', 'old']);
      expect(page.items.first.releaseLabel, '2025.12.31');
      expect(page.items.first.poster, 'https://example.org/1.jpg');
      expect(page.items.first.rating, '8.0');
      expect(page.items[3].releaseLabel, '2026');
      expect(page.hasMore, isFalse);
    },
  );

  test(
    'recent collections, refresh, expiry and general cache are independent',
    () async {
      final calls = <String>[];
      var now = DateTime(2026, 1, 10);
      final api = CozyDoubanRecommendations(
        now: () => now,
        client: MockClient((request) async {
          calls.add(request.url.pathSegments.reversed.elementAt(1));
          if (request.url.host == 'movie.douban.com') {
            return http.Response(
              '{"subjects":[{"id":"old","title":"general"}]}',
              200,
            );
          }
          return collection([
            {'id': '1', 'title': '榜单', 'card_subtitle': '2026 / 日本 / 动画'},
          ]);
        }),
      );
      addTearDown(api.close);
      for (final category in DoubanCategory.values) {
        api.category = category;
        expect((await api.load()).items.single.title, '榜单');
      }
      api.feed = DoubanFeed.general;
      expect((await api.load()).items.single.title, 'general');
      api.feed = DoubanFeed.recent;
      expect((await api.load()).items.single.title, '榜单');
      await api.load(refresh: true);
      now = now.add(const Duration(minutes: 16));
      await api.load();
      expect(calls, [
        'movie_hot_gaia',
        'tv_hot',
        'tv_variety_show',
        'tv_animation',
        'tv_documentary',
        'j',
        'tv_documentary',
        'tv_documentary',
      ]);
    },
  );

  test(
    'animation pages count only unique Japanese entries and use raw offsets',
    () async {
      final starts = <int>[];
      Map<String, Object> item(int id, String country) => {
        'id': id,
        'title': '动画$id',
        'card_subtitle': '2026 / $country / 动画',
      };
      final api = CozyDoubanRecommendations(
        pageSize: 2,
        client: MockClient((request) async {
          final offset = int.parse(request.url.queryParameters['start']!);
          starts.add(offset);
          return collection(
            offset == 0
                ? [item(1, '日本'), item(2, '中国大陆'), item(3, '日本')]
                : [item(1, '日本'), item(4, '日本')],
            start: offset,
            total: 5,
          );
        }),
      )..category = DoubanCategory.anime;
      addTearDown(api.close);
      final first = await api.load();
      expect(first.items.map((e) => e.id), ['1', '3']);
      expect(first.hasMore, isTrue);
      final last = await api.load(page: 2);
      expect(last.items.single.id, '4');
      expect(last.hasMore, isFalse);
      expect(starts, [0, 3]);
    },
  );

  test('recent collection failures remain visible and retryable', () async {
    var calls = 0;
    final api = CozyDoubanRecommendations(
      client: MockClient(
        (_) async => switch (++calls) {
          1 => http.Response('denied', 429),
          2 => http.Response('{}', 200),
          _ => collection([
            {'id': '1', 'title': '成功'},
          ]),
        },
      ),
    );
    addTearDown(api.close);
    await expectLater(api.load(), throwsStateError);
    await expectLater(api.load(), throwsFormatException);
    expect((await api.load()).items.single.title, '成功');
  });

  test('Douban offsets, real end of pagination and session cache', () async {
    var calls = 0;
    final api = CozyDoubanRecommendations(
      feed: DoubanFeed.general,
      pageSize: 2,
      client: MockClient((request) async {
        calls++;
        expect(request.headers['Referer'], 'https://movie.douban.com/explore');
        expect(request.url.queryParameters['page_limit'], '2');
        expect(request.url.queryParameters['tag'], '热门');
        final offset = int.parse(request.url.queryParameters['page_start']!);
        return http.Response(
          jsonEncode({
            'subjects': [
              {
                'id': '$offset',
                'title': '电影 $offset',
                'cover': 'https://img3.doubanio.com/poster.jpg',
                'rate': '8.5',
              },
              if (offset == 0) {'id': 'second', 'title': '第二部'},
            ],
          }),
          200,
          headers: {'content-type': 'application/json; charset=utf-8'},
        );
      }),
    );
    addTearDown(api.close);
    final first = await api.load();
    expect(first.items.first.title, '电影 0');
    expect(first.items.first.poster, 'https://img3.doubanio.com/poster.jpg');
    expect(first.items.first.rating, '8.5');
    expect(first.hasMore, isTrue);
    final next = await api.load(page: 2);
    expect(next.page, 2);
    expect(next.items.single.id, '2');
    expect(next.hasMore, isFalse);
    await api.load();
    expect(calls, 2);
    await api.load(refresh: true);
    expect(calls, 3);
  });

  test(
    'restriction and invalid responses are not cached as empty recommendations',
    () async {
      var calls = 0;
      final api = CozyDoubanRecommendations(
        feed: DoubanFeed.general,
        client: MockClient((_) async {
          calls++;
          return switch (calls) {
            1 => http.Response('denied', 403),
            2 => http.Response('{"wrong":[]}', 200),
            _ => http.Response('{"subjects":[]}', 200),
          };
        }),
      );
      addTearDown(api.close);
      await expectLater(api.load(), throwsStateError);
      await expectLater(api.load(), throwsFormatException);
      final page = await api.load();
      expect(page.items, isEmpty);
      expect(page.hasMore, isFalse);
      expect(calls, 3);
    },
  );
}
