import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/source_checker.dart';

CozySource source({int type = 1, String api = 'https://example.com/api'}) =>
    CozySource(id: api, name: 'Test', api: Uri.parse(api), type: type);

void main() {
  test('manifest success with dead fragment stays uncertain and is not imported as playable', () async {
    final engine = CozyHttpEngine(
      client: MockClient(
        (_) async => http.Response(
          jsonEncode({
            'list': [
              {
                'vod_id': 1,
                'vod_name': 'Test',
                'vod_play_url': r'E1$https://media.test/index.m3u8',
              },
            ],
          }),
          200,
        ),
      ),
    );
    final checker = CozySourceChecker(
      engine: engine,
      client: MockClient((r) async {
        if (r.url.host == 'media.test') {
          return http.Response(
            '#EXTM3U\n#EXTINF:2,\nhttps://dead.test/part.jpeg',
            200,
          );
        }
        throw http.ClientException('Failed host lookup');
      }),
    );
    addTearDown(engine.close);
    addTearDown(checker.close);
    final result = await checker.check(source());
    expect(result.status, CozySourceStatus.uncertain);
    expect(result.shouldRemove, isFalse);
    expect(result.message, contains('dead.test'));
  });

  for (final status in [404, 410, 403, 429, 500]) {
    test('HTTP $status only repeated 404/410 authorize removal', () async {
      var calls = 0;
      final engine = CozyHttpEngine(
        client: MockClient((_) async {
          calls++;
          return http.Response('', status);
        }),
      );
      final checker = CozySourceChecker(engine: engine);
      addTearDown(engine.close);
      addTearDown(checker.close);
      final result = await checker.check(source());
      expect(calls, 2);
      expect(result.shouldRemove, status == 404 || status == 410);
    });
  }
  test('transient 404 followed by a valid empty list is retained', () async {
    var calls = 0;
    final engine = CozyHttpEngine(
      client: MockClient(
        (_) async => ++calls == 1
            ? http.Response('', 404)
            : http.Response('{"list":[]}', 200),
      ),
    );
    final checker = CozySourceChecker(engine: engine);
    addTearDown(engine.close);
    addTearDown(checker.close);
    expect((await checker.check(source())).status, CozySourceStatus.uncertain);
  });
  test('unsupported plugins are retained and never requested', () async {
    final engine = CozyHttpEngine(
      client: MockClient((_) async => throw StateError('must not request')),
    );
    final checker = CozySourceChecker(engine: engine);
    addTearDown(engine.close);
    addTearDown(checker.close);
    expect(
      (await checker.check(source(type: 3))).status,
      CozySourceStatus.unsupported,
    );
    expect((await checker.check(source(api: 'invalid'))).shouldRemove, isTrue);
  });
  test('timeouts, network failures and malformed data are retained', () async {
    for (final handler in <Future<http.Response> Function(http.Request)>[
      (_) async => throw TimeoutException('network'),
      (_) async => throw http.ClientException('offline'),
      (_) async => http.Response('not json', 200),
    ]) {
      final engine = CozyHttpEngine(client: MockClient(handler));
      final checker = CozySourceChecker(engine: engine);
      addTearDown(engine.close);
      addTearDown(checker.close);
      expect(
        (await checker.check(source())).status,
        CozySourceStatus.uncertain,
      );
    }
  });
  test(
    'checks detail and real media prefix; HTML masquerading as HLS is retained',
    () async {
      for (final body in [
        '#EXTM3U\n#EXTINF:2,\nclip.ts',
        '<html>blocked</html>',
      ]) {
        final engine = CozyHttpEngine(
          client: MockClient(
            (_) async => http.Response(
              jsonEncode({
                'list': [
                  {
                    'vod_id': 1,
                    'vod_name': 'Test',
                    'vod_play_url': r'E1$https://media.example/test.m3u8',
                  },
                ],
              }),
              200,
            ),
          ),
        );
        final checker = CozySourceChecker(
          engine: engine,
          client: MockClient((request) async {
            expect(
              request.headers['Range'],
              request.url.path.endsWith('.ts')
                  ? 'bytes=0-4095'
                  : 'bytes=0-65535',
            );
            return request.url.path.endsWith('.ts')
                ? http.Response.bytes([0x47, ...List.filled(187, 0)], 206)
                : http.Response(body, 206);
          }),
        );
        addTearDown(engine.close);
        addTearDown(checker.close);
        expect(
          (await checker.check(source())).status,
          body.startsWith('#EXTM3U')
              ? CozySourceStatus.reachable
              : CozySourceStatus.uncertain,
        );
      }
    },
  );
  test(
    'cancellation stops the batch without returning partial cleanup results',
    () async {
      var cancelled = false;
      final engine = CozyHttpEngine(
        client: MockClient((_) async {
          cancelled = true;
          return http.Response('{"list":[]}', 200);
        }),
      );
      final checker = CozySourceChecker(engine: engine);
      addTearDown(engine.close);
      addTearDown(checker.close);
      final results = await checker.checkAll([
        source(),
        source(api: 'https://other.example/api'),
      ], isCancelled: () => cancelled);
      expect(results, isEmpty);
    },
  );
  test(
    'adult categories still block a source whose media sample fails',
    () async {
      final engine = CozyHttpEngine(
        client: MockClient((request) async {
          if (request.url.host == 'media.example') {
            return http.Response('denied', 403);
          }
          if (request.url.queryParameters['ac'] == 'list') {
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'class': [
                    {'type_id': 1, 'type_name': '日本无码'},
                  ],
                }),
              ),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'list': [
                {
                  'vod_id': 1,
                  'vod_name': 'Test',
                  'vod_play_url': r'E1$https://media.example/blocked.m3u8',
                },
              ],
            }),
            200,
          );
        }),
      );
      final checker = CozySourceChecker(engine: engine);
      addTearDown(engine.close);
      addTearDown(checker.close);
      final result = await checker.check(source());
      expect(result.status, CozySourceStatus.unsafe);
      expect(result.message, contains('不符合收录条件'));
    },
  );
  test(
    'category safety runs alongside the media sample without delaying it',
    () async {
      var lookedUpCategories = false;
      final engine = CozyHttpEngine(
        client: MockClient((request) async {
          if (request.url.queryParameters['ac'] == 'list') {
            lookedUpCategories = true;
            return http.Response(jsonEncode({'class': <Object>[]}), 200);
          }
          if (request.url.host == 'media.example') {
            return http.Response.bytes(
              utf8.encode('INVALID-PLAYLIST'),
              200,
            );
          }
          return http.Response(
            jsonEncode({
              'list': [
                {
                  'vod_id': 1,
                  'vod_name': 'Test',
                  'vod_play_url': r'E1$https://media.example/live.m3u8',
                },
              ],
            }),
            200,
          );
        }),
      );
      final checker = CozySourceChecker(engine: engine);
      addTearDown(engine.close);
      addTearDown(checker.close);
      final result = await checker.check(source());
      expect(lookedUpCategories, isTrue);
      expect(result.status, CozySourceStatus.uncertain);
    },
  );
}
