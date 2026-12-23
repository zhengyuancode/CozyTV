import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/engine/danmaku_sync.dart';
import 'package:cozytv/ui/danmaku.dart';
import 'package:cozytv/ui/danmaku_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response json(Object value) =>
    http.Response.bytes(utf8.encode(jsonEncode(value)), 200);
http.Response mango(int ms) => json({
  'status': 0,
  'data': {
    'items': [
      {'time': ms + 123, 'content': '你好'},
    ],
  },
});
void main() {
  test(
    'Youku trailer stage must not capture the following full episode ID',
    () async {
      final client = CozyDanmakuClient(
        client: MockClient(
          (r) async => http.Response.bytes(
            utf8.encode(
              jsonEncode([
                {'stage': 1, 'videoType': '预告'},
                {
                  'stage': 2,
                  'videoType': '正片',
                  'action': {'type': 'JUMP_TO_VIDEO', 'value': 'vid002'},
                },
              ]),
            ),
            200,
          ),
        ),
      );
      addTearDown(client.close);
      final episodes = await client.episodes('youku:series');
      expect(episodes.single.cid, 'vid002');
      expect(episodes.single.label, '第2集');
    },
  );
  test('ignore trailers and unavailable platforms, check exact episode, year, season and length', () async {
    final pages = <String>[];
    final client = CozyDanmakuClient(
      client: MockClient((r) async {
        if (r.url.host == 'search.video.iqiyi.com') {
          return json({
            'data': {
              'docinfos': [
                for (final ch in ['片花,10', '电视剧,2'])
                  {
                    'albumDocInfo': {
                      'siteId': 'iqiyi',
                      'albumId': ch.startsWith('片花') ? 123 : 456,
                      'channel': ch,
                      'albumTitle': '两京十五日',
                      'videoinfos': [
                        {
                          'tvId': 12345200,
                          'itemNumber': 1,
                          'timeLength': 2767,
                          'initialIssueTime': '2026-11-20',
                        },
                      ],
                    },
                  },
              ],
            },
          });
        }
        if (r.url.host == 'cmts.iqiyi.com') {
          pages.add(r.url.path);
          final t = r.url.path.endsWith('_1.z') ? 3.25 : 303;
          return http.Response.bytes(
            zlib.encode(
              utf8.encode(
                '<danmu><bulletInfo><content>无时间</content></bulletInfo>'
                '<bulletInfo><showTime>bad</showTime><content>错误</content></bulletInfo>'
                '<bulletInfo><showTime>$t</showTime><content>出发</content></bulletInfo></danmu>',
              ),
            ),
            200,
          );
        }
        return http.Response('', 503);
      }),
    );
    addTearDown(client.close);
    Future<List<DanmakuTrack>> match({
      String title = '两京十五日',
      String ep = '第01集',
      String year = '2026',
      int length = 2767,
    }) => client.matchTracks(
      title,
      ep,
      platforms: DanmakuPlatform.values.toSet(),
      video: CozyTimeline(durationMs: length * 1000),
      year: year,
      positionMs: 0,
    );
    expect(await match(title: '另一部片'), isEmpty);
    expect(await match(ep: '第2集'), isEmpty);
    expect(await match(ep: 'S02E01'), isEmpty);
    expect(await match(year: '2025'), isEmpty);
    expect(await match(length: 120), isEmpty);
    expect(pages, isEmpty);
    final result = await match();
    expect(result.single.episode.platform, DanmakuPlatform.iqiyi);
    expect(result.single.comments.map((c) => c.milliseconds), [3250, 303000]);
    expect(pages, contains('/bullet/52/00/12345200_300_1.z'));
  });

  test(
    'seek discards stale results and retries an unavailable segment',
    () async {
      final blocked = Completer<http.Response>();
      final calls = <int>[];
      final client = CozyDanmakuClient(
        client: MockClient((r) async {
          final ms = int.parse(r.url.queryParameters['time']!);
          calls.add(ms);
          if (ms == 300000) return blocked.future;
          if (ms == 720000 && calls.where((c) => c == ms).length == 1) {
            return http.Response('', 503);
          }
          return mango(ms);
        }),
      );
      addTearDown(client.close);
      final track = await client.track(
        DanmakuEpisode.platform(
          DanmakuPlatform.mango,
          '123',
          '1',
          album: '888',
        ),
        0,
      );
      expect(await track.at(5000), isFalse);
      expect(calls.length, 2);
      final old = track.at(300000);
      expect(await track.at(720000), isTrue);
      expect(track.incomplete, isTrue);
      expect(await track.at(720000), isTrue);
      expect(track.incomplete, isFalse);
      blocked.complete(mango(300000));
      expect(await old, isFalse);
      expect(track.comments.map((c) => c.milliseconds), [
        660123,
        720123,
        780123,
      ]);
    },
  );

  test('merge orders comments and only collapses near duplicates', () {
    final a = DanmakuTrack(
      DanmakuEpisode.platform(DanmakuPlatform.qq, 'abc', '1'),
      [(milliseconds: 500, text: 'A B'), (milliseconds: 3000, text: 'ab')],
    );
    final b = DanmakuTrack(
      DanmakuEpisode.platform(DanmakuPlatform.mango, '123', '1'),
      [(milliseconds: 250, text: '开场'), (milliseconds: 1100, text: 'ab')],
    );
    expect(
      combineDanmaku(
        [a, b],
        const CozyTimeline(),
        automatic: true,
      ).map((c) => c.text),
      ['开场', 'A B', 'ab'],
    );
  });

  testWidgets(
    'switch and combine matched providers without restarting playback',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'cozytv.onlineComments': true,
        'cozytv.multiPlatformComments': true,
      });
      final client = CozyDanmakuClient(
        client: MockClient((r) async {
          final url = r.url;
          if (url.path.endsWith('/type')) {
            return json({
              'code': 0,
              'data': {
                'result': [
                  {'season_id': 42, 'title': '剧名'},
                ],
              },
            });
          }
          if (url.path.endsWith('/season')) {
            return json({
              'result': {
                'episodes': [
                  {'cid': 100, 'title': '1'},
                ],
              },
            });
          }
          if (url.path == '/100.xml') {
            return http.Response('<i><d p="2.5">hello</d></i>', 200);
          }
          if (url.host == 'search.youku.com') {
            return json({
              'pageComponentList': [
                {
                  'commonData': {
                    'titleDTO': {'displayName': '剧名'},
                    'feature': '2025',
                    'leftButtonDTO': {
                      'action': {
                        'value': 'https://www.mgtv.com/b/123/456.html',
                      },
                    },
                  },
                },
              ],
            });
          }
          if (url.host == 'pcweb.api.mgtv.com') {
            return json({
              'data': {
                'list': [
                  {
                    'video_id': 456,
                    'isIntact': 1,
                    't1': '第1集',
                    'time': '40:00',
                  },
                ],
              },
            });
          }
          if (url.host == 'galaxy.bz.mgtv.com') {
            return mango(int.parse(url.queryParameters['time']!));
          }
          return http.Response('', 503);
        }),
      );
      final dm = CozyDanmaku(client: client)..reset('剧名', '第01集');
      addTearDown(dm.dispose);
      await dm.load();
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: dm.button(active: true))),
      );
      Future<void> tap(String name) async {
        await tester.tap(find.text(name));
        await tester.pumpAndSettle();
      }

      await tap('弹幕设置');
      expect(find.text('选择弹幕来源，可多选合并'), findsOneWidget);
      final first = dm.comments.length == 1 ? '哔哩哔哩' : '芒果TV';
      await tap(first == '芒果TV' ? '哔哩哔哩' : '芒果TV');
      expect(dm.comments.length, 3);
      await tap(first);
      expect(dm.comments.length, first == '芒果TV' ? 1 : 2);
      final local = dm.comments.toList();
      final host = CozyDanmakuSettings()
        ..localPlatforms =
            DanmakuPlatform.bili.roomBit | DanmakuPlatform.mango.roomBit;
      addTearDown(host.dispose);
      dm.settings.followOffset(0, style: host.style);
      await tester.pumpAndSettle();
      expect(find.text('弹幕来源跟随房主'), findsOneWidget);
      expect(dm.comments, hasLength(3));
      host.localPlatforms = DanmakuPlatform.qq.roomBit;
      dm.settings.followOffset(0, style: host.style);
      await tester.pumpAndSettle();
      expect(dm.comments, local);
      dm.settings.followOffset(null);
      await tester.pumpAndSettle();
      expect(dm.comments, local);
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      await tap('自定义搜索');
      expect(find.text('与当前弹幕合并'), findsOneWidget);
      await tap('全部平台');
      await tester.tap(find.text('腾讯视频').last);
      await tester.pumpAndSettle();
      expect(find.textContaining('从腾讯视频加载分集和弹幕'), findsOneWidget);
    },
  );
}
