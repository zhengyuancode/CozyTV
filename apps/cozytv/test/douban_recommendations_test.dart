import 'dart:convert';

import 'package:cozytv/engine/douban_recommendations.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('Douban offsets, real end of pagination and session cache', () async {
    var calls = 0;
    final api = CozyDoubanRecommendations(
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
