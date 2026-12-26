import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/danmaku_sync.dart';

import 'package:cozytv/engine/watch_history.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/engine/douban_recommendations.dart';
import 'package:cozytv/engine/hls_preparer.dart';
import 'package:cozytv/ui/danmaku.dart';
import 'package:cozytv/ui/cozy_player.dart';
import 'package:cozytv/ui/watch_history_page.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  test('merged sources retain vote order at the same time', () {
    final a = DanmakuTrack(
      DanmakuEpisode.platform(DanmakuPlatform.qq, 'abc', '3'),
      parseCozyDanmaku('[{"t":2,"text":"normal"}]'),
    );
    final b = DanmakuTrack(
      DanmakuEpisode.platform(DanmakuPlatform.bili, '735', '3'),
      parseCozyDanmaku('[{"t":2,"text":"liked","likes":99}]'),
    );
    expect(
      combineDanmaku([a, b], const CozyTimeline(), automatic: false).first.text,
      'liked',
    );
  });
  test('playback probes content after the cue, rewrites the playable list and cleans up', () async {
    final paths = <String>[];
    final preparer = CozyHlsPreparer(
      client: MockClient((r) async {
        paths.add(r.url.path);
        if (r.url.path.endsWith('ts')) {
          return http.Response.bytes([0x47, ...List.filled(187, 0)], 206);
        }
        return http.Response(
          '#EXTM3U\n#EXT-X-CUE-OUT:10\n#EXTINF:10,\nad.ts\n#EXT-X-CUE-IN\n#EXTINF:6,\nmovie.ts\n#EXT-X-ENDLIST',
          200,
        );
      }),
    );
    addTearDown(preparer.close);
    final media = await preparer.prepare(
      CozyPlayback(Uri.parse('https://cdn.test/file.m3u8')),
    );
    expect(paths, ['/file.m3u8', '/movie.ts']);
    final file = File.fromUri(media.media.url);
    expect(await file.readAsString(), contains('https://cdn.test/movie.ts'));
    expect(await file.readAsString(), isNot(contains('ad.ts')));
    await media.close();
    expect(await file.exists(), isFalse);
  });
  final episode = CozyEpisode(
    '第3集',
    Uri.parse('https://a.test/3?token=private'),
  );
  final line = CozyLine('B', [episode]);
  WatchEntry saved({String share = '', int seconds = 155}) =>
      WatchEntry.capture(
        source: CozySource(
          id: 's',
          name: '片库',
          api: Uri.parse('https://a.test?key=private'),
        ),
        video: const CozyVideo(id: 'https://share.test/private', title: '剧名'),
        share: share,
        line: line,
        episode: episode,
        position: Duration(seconds: seconds),
        duration: const Duration(hours: 1),
        done: false,
        comments: {'offset': 320},
      );
  setUp(
    () => SharedPreferences.setMockInitialValues({
      'search': ['unchanged'],
      'cozytv.onlineComments': true,
      WatchHistory.key: ['bad', '{}'],
    }),
  );
  test(
    'entry keeps the exact line, ignores corrupted rows and excludes URLs',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await WatchHistory.change(add: saved());
      await WatchHistory.change(add: saved(seconds: 320));
      final record = WatchHistory.read(prefs).single;
      expect(record.position.inSeconds, 320);
      expect(record.comments?['offset'], 320);
      expect(
        record.resolve([
          CozyLine('A', [episode]),
          line,
        ]),
        episode,
      );
      expect(
        record.resolve([
          CozyLine('A', [episode]),
        ]),
        isNull,
      );
      final rotated = CozyEpisode('第3集', Uri.parse('https://new.test/3'));
      expect(
        record.resolve([
          CozyLine('B', [rotated]),
        ]),
        rotated,
      );
      expect(
        record.resolve([
          CozyLine('B', [rotated, rotated]),
        ]),
        isNull,
      );
      expect(
        saved(share: 'drive').resolve([
          CozyLine('B', [rotated]),
        ]),
        isNull,
      );
      expect(
        prefs.getStringList(WatchHistory.key)!.single,
        isNot(contains('private')),
      );
      await WatchHistory.change(remove: record.key);
      expect(WatchHistory.read(prefs), isEmpty);
      expect(prefs.getStringList('search'), ['unchanged']);
    },
  );
  testWidgets('history clear confirmation does not affect search', (
    tester,
  ) async {
    final prefs = await SharedPreferences.getInstance();
    await WatchHistory.change(add: saved());
    await tester.pumpWidget(MaterialApp(home: WatchHistoryPage(prefs)));
    expect(find.text('剧名'), findsOneWidget);
    await tester.tap(find.text('清空'));
    await tester.pumpAndSettle();
    await tester.tap(find.widgetWithText(FilledButton, '清空'));
    await tester.pumpAndSettle();
    expect(find.text('暂无观看历史'), findsOneWidget);
    expect(prefs.getStringList('search'), ['unchanged']);
  });
  test(
    'episode 3 uses selected ID on reload, rejecting episode 2 XML',
    () async {
      final client = CozyDanmakuClient(
        client: MockClient((r) async {
          expect(r.url.path, '/735.xml');
          return http.Response(
            '<i><chatid>735</chatid><d p="2">third</d></i>',
            200,
          );
        }),
      );
      final dm = CozyDanmaku(client: client)..reset('剧名', '第3集');
      addTearDown(dm.dispose);
      final snapshot = dm.snapshot();
      snapshot['tracks'] = [
        {
          'p': 'bili',
          'id': '735',
          'title': '3',
          'album': '',
          'subtitle': '',
          'seconds': 3600,
        },
      ];
      (snapshot['style'] as Map)['visible'] = false;
      await dm.load(restore: snapshot);
      expect(dm.comments.single.text, 'third');
      expect(dm.settings.visible, isFalse);
      await dm.load();
      expect(dm.comments.single.text, 'third');
      expect(
        () => parseCozyDanmaku(
          '<i><chatid>734</chatid><d p="1">other</d></i>',
          expectedCid: '735',
        ),
        throwsFormatException,
      );
    },
  );
  test('better votes win only within the same millisecond', () {
    final comments = parseCozyDanmaku(
      jsonEncode([
        {'t': 1, 'm': 'first'},
        {'t': 1, 'm': 'popular', 'like_count': 5},
        {'t': 1.01, 'm': 'later', 'likes': 500},
        {'t': 1, 'm': 'second'},
      ]),
    );
    expect(comments.map((c) => c.text), [
      'popular',
      'first',
      'second',
      'later',
    ]);
    expect(
      parseCozyDanmaku('<i><d p="3">a</d><d p="3" weight="5">b</d></i>')
          .first
          .text,
      'b',
    );
  });
  test('programme position holds during an ad, supports deliberate rewind', () {
    final clock = ProgrammeClock();
    Duration s(int v) => Duration(seconds: v);
    expect(clock.update(s(388)), s(388));
    expect(clock.holding, isFalse);
    expect(clock.update(s(0)), s(388));
    expect(clock.holding, isTrue);
    expect(clock.update(s(30)), s(388));
    expect(clock.holding, isTrue);
    expect(clock.update(s(389)), s(389));
    expect(clock.holding, isFalse);
    clock.reset();
    expect(clock.update(s(0)), s(0));
    expect(clock.holding, isFalse);
  });
  test('only complete explicit VOD cue pairs are stripped', () {
    const sample =
        '#EXTM3U\n#EXTINF:3,\nstart.ts\n#EXT-X-CUE-OUT:10\n#EXTINF:10,\nad.ts\n#EXT-X-CUE-IN\n#EXT-X-DISCONTINUITY\n#EXTINF:5,\nend.ts\n#EXT-X-ENDLIST';
    expect(withoutCueAds(sample), isNot(contains('ad.ts')));
    expect(withoutCueAds(sample), contains('end.ts'));
    expect(withoutCueAds(sample.replaceAll('#EXT-X-CUE-IN', '')), isNull);
    expect(withoutCueAds(sample.replaceAll('#EXT-X-ENDLIST', '')), isNull);
    expect(
      withoutCueAds(
        sample.replaceAll('#EXT-X-CUE-OUT:10', '#EXT-X-DISCONTINUITY'),
      ),
      isNull,
    );
  });
  test('ratings and cache are isolated by Douban category', () async {
    final calls = <String>[];
    final client = CozyDoubanRecommendations(
      feed: DoubanFeed.general,
      client: MockClient((r) async {
        final q = r.url.queryParameters;
        calls.add('${q['type']}/${q['tag']}');
        return http.Response(
          '{"subjects":[{"id":"1","title":"tv","rate":"8.9"}]}',
          200,
        );
      }),
    );
    addTearDown(client.close);
    for (final category in [...DoubanCategory.values, DoubanCategory.movie]) {
      client.category = category;
      expect((await client.load()).items.single.rating, '8.9');
    }
    expect(calls, ['movie/热门', 'tv/热门', 'tv/综艺', 'tv/日本动画', 'tv/纪录片']);
  });
}
