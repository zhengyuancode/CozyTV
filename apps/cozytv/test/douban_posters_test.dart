import 'dart:convert';

import 'package:cozytv/engine/douban_posters.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'only a unique full title and release year supplies a cached poster',
    () async {
      var requests = 0;
      const old = 'https://img9.doubanio.com/view/photo/old.jpg';
      const current = 'https://img3.doubanio.com/view/photo/current.jpg';
      final service = CozyDoubanPosters(
        client: MockClient((request) async {
          requests++;
          expect(request.url.queryParameters['q'], '可能的爱');
          expect(request.headers['cookie'], isNull);
          return http.Response(
            jsonEncode([
              {
                'title': '可能的爱',
                'year': '2015',
                'id': '1',
                'type': 'movie',
                'img': old,
              },
              {
                'title': '可能的爱',
                'year': '2026',
                'id': '2',
                'type': 'movie',
                'img': current,
              },
              {
                'title': '不可能的爱',
                'year': '2026',
                'id': '3',
                'type': 'movie',
                'img': old,
              },
              {
                'title': '可能的爱',
                'year': '2026',
                'id': '4',
                'type': 'book',
                'img': old,
              },
            ]),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      addTearDown(service.close);
      expect(
        await Future.wait([
          service.find('可能的爱', year: '2026'),
          service.find('可能的爱', year: '2026'),
        ]),
        [current, current],
      );
      expect(await service.find('可能的爱', year: '2026'), current);
      expect(requests, 1);
      expect(await service.find('可能的爱'), isEmpty);
      expect(await service.find('可能的爱', year: '2025'), isEmpty);
    },
  );
}
