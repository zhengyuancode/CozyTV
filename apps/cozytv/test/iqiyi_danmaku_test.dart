import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/engine/danmaku_sync.dart';
import 'package:cozytv/ui/danmaku.dart';
import 'package:cozytv/ui/danmaku_search.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  const title = '哈哈哈哈哈特别篇';
  const platforms = {DanmakuPlatform.iqiyi};
  late CozyDanmakuClient client;
  late List<String> requests;
  setUp(() {
    requests = [];
    client = CozyDanmakuClient(
      client: MockClient((request) async {
        final url = request.url;
        if (url.host == 'search.video.iqiyi.com') {
          final videos = [
            {
              'tvId': 306,
              'itemNumber': 1,
              'subTitle': '第3期下 年会',
              'year': 20261221,
            },
            {
              'tvId': 305,
              'itemNumber': 2,
              'itemTitle': '第3期上',
              'year': 20261220,
            },
            {
              'tvId': 204,
              'itemNumber': 3,
              'itemshortTitle': '第2期下',
              'year': 20261214,
            },
            {
              'tvId': 203,
              'itemNumber': 4,
              'itemTitle': '节目第2期上',
              'year': 20261213,
            },
            {
              'tvId': 102,
              'itemNumber': 5,
              'subTitle': '第1期（下） 回家',
              'year': 20261207,
            },
            {
              'tvId': 101,
              'itemNumber': 6,
              'itemshortTitle': '第1期',
              'itemTitle': '第一期上 出发',
              'initialIssueTime': '2026-12-06 11:50:01',
            },
            {
              'tvId': 109,
              'itemNumber': 7,
              'itemshortTitle': '第1期加更 好友',
              'year': 20261208,
            },
            {
              'tvId': 110,
              'itemNumber': 8,
              'itemTitle': '精编回顾',
              'year': 20261209,
            },
          ];
          final albums = [
            (111, title, '综艺,6', 1),
            (222, '哈哈哈哈哈第6季', '综艺,6', 1),
            (333, '今天又看了$title', '原创,27', 2),
            (444, '$title祖蓝返场', '综艺,6', 2),
            (555, '$title人物解说', '教育,12', 1),
            (666, '无关作品', '综艺,6', 1),
          ];
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'data': {
                  'docinfos': [
                    for (final a in albums)
                      {
                        'albumDocInfo': {
                          'siteId': 'iqiyi',
                          'channel': a.$3,
                          'albumId': a.$1,
                          'albumTitle': a.$2,
                          'videoDocType': a.$4,
                          'itemTotalNumber': videos.length,
                          'videoinfos': videos,
                        },
                      },
                  ],
                },
              }),
            ),
            200,
          );
        }
        if (url.host == 'cmts.iqiyi.com') {
          final id = url.pathSegments.last.split('_').first;
          requests.add(id);
          final seconds = url.path.endsWith('_1.z') ? 1 : 301;
          return http.Response.bytes(
            zlib.encode(
              utf8.encode(
                '<danmu><bulletInfo><showTime>$seconds</showTime><content>$id</content></bulletInfo></danmu>',
              ),
            ),
            200,
          );
        }
        return http.Response('', 404);
      }),
    );
  });
  tearDown(() => client.close());

  testWidgets('tapping either half requests only its own bullet files', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(800, 900));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final key = GlobalKey<NavigatorState>();
    await tester.pumpWidget(
      MaterialApp(navigatorKey: key, home: const Scaffold()),
    );
    for (final (part, id) in [('上', '101'), ('下', '102')]) {
      requests.clear();
      final selection = showDialog<DanmakuSelection>(
        context: key.currentState!.overlay!.context,
        builder: (_) => DanmakuSearchDialog(
          client: client,
          title: title,
          filter: '第1期',
          positionMs: () => 0,
          allPlatforms: true,
          canMerge: false,
          current: DanmakuEpisode.platform(DanmakuPlatform.iqiyi, '306', '1'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('搜索弹幕'));
      await tester.pumpAndSettle();
      final row = find.textContaining('第1期$part ·');
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      await tester.tap(row);
      // The actual compressed XML decoder runs in an isolate.
      for (
        var i = 0;
        i < 100 && find.byType(DanmakuSearchDialog).evaluate().isNotEmpty;
        i++
      ) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 10)),
        );
        await tester.pump(const Duration(milliseconds: 100));
      }
      expect(requests.toSet(), {id});
      expect(find.byType(DanmakuSearchDialog), findsNothing);
      final choice = await selection;
      expect(choice?.episode.cid, id);
      expect(choice?.track.comments.first.text, id);
    }
  });

  test(
    'only matching works, with other seasons available by base name',
    () async {
      expect((await client.catalog(title, platforms)).single.id, 'iqiyi:111');
      expect((await client.catalog('哈哈哈哈哈', platforms)).map((e) => e.id), [
        'iqiyi:111',
        'iqiyi:222',
      ]);
    },
  );

  test(
    'issue metadata overrides reverse list positions and distinguishes parts',
    () async {
      final show = (await client.catalog(title, platforms)).single;
      final eps = await client.episodes(show.id);
      expect(eps.map((e) => e.cid), [
        '101',
        '102',
        '109',
        '203',
        '204',
        '305',
        '306',
        '110',
      ]);
      expect(eps.first.label, '第1期上 · 2026-12-06 · 出发');
      expect(eps.last.label, '2026-12-09 · 精编回顾');
      expect(eps.last.number, isNull);
      expect(eps.where((e) => e.matches('第1集')).map((e) => e.cid), [
        '101',
        '102',
        '109',
      ]);
      expect(eps.where((e) => e.matches('第一期（下）')).single.cid, '102');
      expect(eps.where((e) => e.matches('20261206')).single.cid, '101');
      expect(eps.first.canMergeWith(eps[1]), isFalse);
      expect(eps.first.canMergeWith(eps[2]), isFalse);
      final chosen = await client.track(eps.first, 0);
      expect(requests.toSet(), {'101'});
      expect(chosen.comments.first.text, '101');
    },
  );

  test(
    'legacy reversed history is repaired only with explicit issue evidence',
    () async {
      SharedPreferences.setMockInitialValues({
        'cozytv.onlineComments': true,
        'cozytv.multiPlatformComments': true,
      });
      final dm = CozyDanmaku(client: client)..reset(title, '第1集');
      addTearDown(dm.dispose);
      final old = {
        'tracks': [
          {
            'p': 'iqiyi',
            'id': '306',
            'album': '',
            'title': '1',
            'subtitle': '',
            'seconds': 0,
          },
        ],
      };
      await dm.load(restore: old);
      expect(requests, isEmpty);
      expect(dm.status, contains('无法确认期数'));
      dm.reset(title, '第1期上');
      await dm.load(restore: old);
      expect(requests.toSet(), {'101'});
      expect(dm.comments.first.text, '101');
    },
  );

  test(
    'ambiguous issue is not guessed and exact part and date survive restore',
    () async {
      Future<List<DanmakuTrack>> match(String label) => client.matchTracks(
        title,
        label,
        platforms: platforms,
        video: const CozyTimeline(),
        positionMs: 0,
      );
      expect(await match('第1集'), isEmpty);
      expect(await match('第1期'), isEmpty);
      expect(requests, isEmpty);
      expect((await match('2026-12-06')).single.episode.cid, '101');
      expect((await match('第1期下')).single.episode.cid, '102');
      SharedPreferences.setMockInitialValues({
        'cozytv.onlineComments': true,
        'cozytv.multiPlatformComments': true,
      });
      final dm = CozyDanmaku(client: client)..reset(title, '第1期上');
      addTearDown(dm.dispose);
      await dm.load();
      expect(dm.comments.first.text, '101');
      final snapshot = dm.snapshot();
      dm.reset(title, '第1期上');
      requests.clear();
      await dm.load(restore: snapshot);
      expect(requests.toSet(), {'101'});
      expect(dm.comments.first.text, '101');
      expect(dm.snapshot()['tracks'], snapshot['tracks']);
    },
  );
}
