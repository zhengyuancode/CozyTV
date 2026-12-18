import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/danmaku.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

http.Response jsonReply(Object value) =>
    http.Response.bytes(utf8.encode(jsonEncode(value)), 200);
http.Response catalog(String site, String url) => jsonReply({
  'data': {
    'longData': {
      'rows': [
        {'titleTxt': '测试续集', 'cat_id': 2, 'seriesSite': site},
        {
          'titleTxt': '测试',
          'cat_id': 2,
          'seriesSite': site,
          'seriesPlaylinks': [
            {'url': 'https://example.invalid/episode1'},
            {'url': url},
          ],
        },
      ],
    },
  },
});

void main() {
  final requests = <http.Request>[];
  setUp(requests.clear);
  CozyDanmakuClient mock(http.Response Function(http.Request) handler) {
    final api = CozyDanmakuClient(
      client: MockClient((r) async {
        requests.add(r);
        return handler(r);
      }),
    );
    addTearDown(api.close);
    return api;
  }

  test(
    'Tencent selects exact year and episode, reuses prefetch and follows seeks',
    () async {
      final api = mock((r) {
        switch (r.url.path) {
          case '/index':
            return jsonReply({
              'data': {
                'longData': {
                  'rows': [
                    for (final year in ['2022', '2023'])
                      {
                        'cat_id': 2,
                        'year': year,
                        'titleTxt': '测试',
                        'en_id': 'id$year',
                        'playlinks': {'qq': 'entry'},
                      },
                  ],
                },
              },
            });
          case '/episodesv2':
            final id = jsonDecode(r.url.queryParameters['s']!).single['ent_id'];
            return jsonReply({
              'data': [
                {
                  'site': 'qq',
                  'ent_id': id,
                  'seriesHTML': {
                    'seriesPlaylinks': [
                      {'url': 'https://v.qq.com/x/cover/a/wrong.html'},
                      {
                        'url': 'https://v.qq.com/x/cover/a/i0045u918s5.html?tracking=skip',
                      },
                    ],
                  },
                },
              ],
            });
          case '/barrage/base/i0045u918s5':
            return jsonReply({
              'segment_index': {
                for (var n = 0; n < 40; n++)
                  '$n': {
                    'segment_start': '${30000 * n}',
                    'segment_name': 'v1/$n',
                  },
              },
            });
          default:
            final n = int.parse(r.url.pathSegments.last);
            final row = {'time_offset': '${30000 * n + 52}', 'content': 'test'};
            return jsonReply({
              'barrage_list': [
                row,
                row,
                {'content': 'bad'},
              ],
            });
        }
      });
      final track = await api.match(
        '测试',
        'private.S01E02.1080P.mkv',
        year: '2023',
      );
      expect(track!.source, '腾讯视频');
      expect(track.items.map((item) => item.milliseconds), [52, 30052]);
      expect(requests[1].url.queryParameters['s'], contains('id2023'));
      await track.update(const Duration(seconds: 32));
      expect(requests.length, 6);
      await track.update(const Duration(minutes: 11));
      expect(track.items.map((item) => item.milliseconds), [660052, 690052]);
      for (final r in requests) {
        expect(r.url.toString(), isNot(contains('private')));
        expect(r.url.toString(), isNot(contains('tracking')));
        expect(r.followRedirects, isFalse);
      }
    },
  );

  test('iQiyi decodes zlib XML and continues past missing segments', () async {
    final api = mock((r) {
      if (r.url.path == '/index') {
        return catalog('qiyi', 'http://www.iqiyi.com/v_123z.html');
      }
      if (r.url.path == '/api/decode/123z') return jsonReply({'data': 123456});
      if (r.url.path != '/bullet/34/56/123456_300_2.z') {
        return http.Response('', 404);
      }
      return http.Response.bytes(
        zlib.encode(
          utf8.encode(
            '<danmu><bulletInfo><content>好 &amp; 看</content><showTime>315.25</showTime></bulletInfo></danmu>',
          ),
        ),
        200,
      );
    });
    final track = await api.match(
      '测试',
      '某片第02集.mkv',
      position: const Duration(minutes: 5),
    );
    expect(track!.source, '爱奇艺');
    expect(track.items.single, (milliseconds: 315250, text: '好 & 看'));
  });

  test(
    'Youku guest session stays on its own host, timestamps are milliseconds',
    () async {
      final api = mock((r) {
        if (r.url.path == '/index') {
          return catalog(
            'youku',
            'https://v.youku.com/video?vid=XMjk4ODAyMzIyOA==',
          );
        }
        if (r.method == 'GET') {
          return http.Response(
            '{}',
            200,
            headers: {
              'set-cookie': '_m_h5_tk=test_1; Path=/, _m_h5_tk_enc=enc; Path=/',
            },
          );
        }
        final msg = jsonDecode(Uri.splitQueryString(r.body)['data']!);
        return jsonReply({
          'data': {
            'result': jsonEncode({
              'data': {
                'result': [
                  {'content': 'hello', 'playat': msg['mat'] * 60000 + 500},
                ],
              },
            }),
          },
        });
      });
      final track = await api.match('测试', '02.mkv');
      expect(track!.source, '优酷');
      expect(track.items.last.milliseconds, 60500);
      expect(requests.length, 4);
      for (final r in requests) {
        if (r.method == 'POST') {
          expect(r.url.host, 'acs.youku.com');
          expect(r.headers['cookie'], '_m_h5_tk=test_1; _m_h5_tk_enc=enc');
        } else {
          expect(r.headers['cookie'], isNull);
        }
      }
    },
  );

  test(
    'a hostile catalog link cannot redirect the client, fallback still works',
    () async {
      final api = mock((r) {
        if (r.url.path == '/index') {
          return catalog(
            'qq',
            'https://v.qq.com.example.org/x/page/i0045u918s5.html',
          );
        }
        if (r.url.path.endsWith('/season')) {
          return jsonReply({
            'result': {
              'episodes': [
                {'title': '2', 'cid': 123},
              ],
            },
          });
        }
        if (r.url.host == 'comment.bilibili.com') {
          return http.Response('<i><d p="0">ok</d></i>', 200);
        }
        return jsonReply({
          'code': 0,
          'data': {
            'result': [
              {'title': '测试', 'season_id': 1},
            ],
          },
        });
      });
      final track = await api.match('测试', '2');
      expect(track!.source, '哔哩哔哩');
      expect(requests.map((r) => r.url.host).toSet(), {
        'api.so.360kan.com',
        'api.bilibili.com',
        'comment.bilibili.com',
      });
    },
  );

  test('online matching rejects private titles and searches the catalog before Bilibili', () async {
    final api = mock(
      (_) => jsonReply({
        'code': 0,
        'data': {'result': []},
      }),
    );
    for (final name in [
      'private.mp4',
      '分享文件',
      'https://example.org/a',
      'folder\\file',
    ]) {
      expect(await api.match(name, '2'), isNull);
    }
    expect(requests, isEmpty);
    expect(await api.match('测试', '2'), isNull);
    expect(requests.map((r) => r.url.host).toSet().toList(), [
      'api.so.360kan.com',
      'api.bilibili.com',
    ]);
  });
}
