import 'dart:async';
import 'dart:convert';

import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/ui/danmaku.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

http.Response json(Object value) =>
    http.Response.bytes(utf8.encode(jsonEncode(value)), 200);

void main() {
  bool includeThird = false;
  late List<Uri> requests;
  late CozyDanmakuClient client;
  Completer<http.Response>? pending;

  setUp(() {
    SharedPreferences.setMockInitialValues({'cozytv.onlineComments': true});
    includeThird = false;
    requests = [];
    pending = null;
    client = CozyDanmakuClient(
      client: MockClient((request) async {
        final url = request.url;
        requests.add(url);
        if (url.path.endsWith('/type')) {
          final title = url.queryParameters['keyword'];
          if (title == '异常' ||
              title == '电影' &&
                  url.queryParameters['search_type'] == 'media_bangumi') {
            return http.Response('', 503);
          }
          return json({
            'code': 0,
            'data': {
              'result': [
                if (title == '剧名') ...[
                  {
                    'season_id': 41,
                    'title': '<em>剧名</em> 第一季',
                    'pubtime': 946684800,
                    'ep_size': 12,
                  },
                  {'season_id': 42, 'title': '剧名 第二季'},
                  {'season_id': '../1', 'title': '无效'},
                ],
                if (title == '电影') {'season_id': 43, 'title': '电影（修复版）'},
              ],
            },
          });
        }
        if (url.path.endsWith('/season')) {
          return json({
            'result': {
              'episodes': [
                if (url.queryParameters['season_id'] == '43')
                  {'cid': 88, 'title': '正片'}
                else ...[
                  {'cid': 100, 'title': '1', 'long_title': '出发'},
                  {'cid': 103, 'title': '2', 'long_title': '再会'},
                  if (includeThird)
                    {'cid': 735, 'title': '3', 'long_title': '新篇'},
                  {'cid': 101, 'title': '10', 'long_title': '还乡'},
                  {'cid': 102, 'title': '番外', 'long_title': '故人归'},
                  {'cid': 'bad', 'title': '坏数据'},
                ],
              ],
            },
          });
        }
        if (pending != null) return pending!.future;
        if (url.path == '/101.xml') return http.Response('<i/>', 200);
        return http.Response('<i><d p="2.5">${url.path}</d></i>', 200);
      }),
    );
  });

  Future<CozyDanmaku> mount(
    WidgetTester tester, {
    String name = '第09集.mkv',
  }) async {
    final dm = CozyDanmaku(client: client)
      ..reset('错误片名', name, line: '/private/第二季');
    addTearDown(dm.dispose);
    await dm.load();
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: dm.button(active: true))),
    );
    return dm;
  }

  Future<void> tap(WidgetTester tester, String text) async {
    await tester.ensureVisible(find.text(text));
    await tester.pumpAndSettle();
    await tester.tap(find.text(text));
    await tester.pumpAndSettle();
  }

  test('manual lookup accepts ambiguous titles and named specials, keeps filter local', () async {
    addTearDown(client.close);
    expect(await client.searchShows('https://private.test/?token=x'), isEmpty);
    expect(requests, isEmpty);
    final shows = await client.searchShows(' 剧名 ');
    expect(shows.map((s) => s.title), ['剧名 第一季', '剧名 第二季']);
    expect(shows.first.description, '2000 · 12 集');
    final items = await client.episodes(shows.last.id);
    expect(items, hasLength(4));
    for (final input in ['第１集', '01', 'EP01', '第一话', '出发']) {
      expect(
        items.where((e) => e.matches(input)).single.cid,
        '100',
        reason: input,
      );
    }
    expect(items.where((e) => e.matches('故人')).single.cid, '102');
    expect(items.where((e) => e.matches('')), hasLength(4));
    expect(requests, hasLength(3));
    expect(requests.last.queryParameters, {'season_id': '42'});
    await expectLater(client.searchShows('异常'), throwsStateError);
  });

  test('manual fallback reuses a successful catalog and season after an automatic episode miss', () async {
    addTearDown(client.close);
    expect(await client.online('剧名', '第09集', line: '第一季'), isEmpty);
    final count = requests.length;
    expect(requests.any((r) => r.path.endsWith('/season')), isTrue);
    final shows = await client.searchShows('剧名');
    final rows = await client.episodes(shows.first.id);
    expect(rows.first.label, '第1集 · 出发');
    expect(requests, hasLength(count));
  });

  testWidgets(
    'tap episode 3 after episode 2 uses the actual cid and restores it',
    (tester) async {
      includeThird = true;
      final dm = await mount(tester);
      Future<void> choose(String n, String label) async {
        await tap(tester, '自定义搜索');
        final fields = find.byType(TextField);
        await tester.enterText(fields.first, '剧名');
        await tester.enterText(fields.last, n);
        await tap(tester, '搜索弹幕');
        await tap(tester, '剧名 第一季');
        await tap(tester, '第$n集 · $label');
      }

      await choose('2', '再会');
      expect(dm.comments.single.text, '/103.xml');
      await choose('3', '新篇');
      expect(dm.comments.single.text, '/735.xml');
      final state = dm.snapshot();
      dm.reset('错误片名', '第09集.mkv');
      await dm.load(restore: state);
      await tester.pumpAndSettle();
      expect(dm.comments.single.text, '/735.xml');
      expect(requests.last.path, '/735.xml');
    },
  );

  testWidgets(
    'manual correction loads only the selected comments and keeps them during quality change',
    (tester) async {
      final dm = await mount(tester);
      expect(find.text('未匹配到同名同集弹幕'), findsOneWidget);
      await tap(tester, '自定义搜索');
      final fields = find.byType(TextField);
      expect(tester.widget<TextField>(fields.first).controller!.text, '错误片名');
      expect(tester.widget<TextField>(fields.last).controller!.text, '9');
      await tester.enterText(fields.first, '剧名');
      await tester.enterText(fields.last, '第1集');
      await tap(tester, '搜索弹幕');
      await tap(tester, '剧名 第二季');
      expect(find.text('第1集 · 出发'), findsOneWidget);
      expect(find.text('第10集 · 还乡'), findsNothing);
      final count = requests.length;
      await tester.enterText(fields.last, '故人');
      await tester.pumpAndSettle();
      expect(requests, hasLength(count));
      await tap(tester, '番外 · 故人归');
      expect(dm.comments.single, (milliseconds: 2500, text: '/102.xml'));
      expect(dm.status, isNull);
      expect(requests.last.host, 'comment.bilibili.com');
      expect(
        requests
            .where((u) => u.path.endsWith('/type'))
            .map((u) => u.queryParameters['keyword'])
            .toSet(),
        {'错误片名', '剧名'},
      );
      await dm.load();
      expect(dm.comments.single.text, '/102.xml');
      await tap(tester, '自定义搜索');
      await tester.enterText(fields.last, '10');
      await tap(tester, '搜索弹幕');
      await tap(tester, '剧名 第一季');
      await tap(tester, '第10集 · 还乡');
      expect(find.textContaining('这一集暂无弹幕'), findsOneWidget);
      await tester.tap(find.byIcon(Icons.close));
      await tester.pumpAndSettle();
      expect(dm.comments.single.text, '/102.xml');
      dm.reset('其他', '第02集');
      await dm.load();
      expect(dm.comments, isEmpty);
    },
  );

  testWidgets(
    'adjacent choices keep the tapped ID and label through loading and reopening',
    (tester) async {
      final dm = await mount(tester);
      Future<void> open() async {
        await tap(tester, '自定义搜索');
        await tester.enterText(find.byType(TextField).first, '剧名');
        if (find.text('集数或集名').evaluate().isNotEmpty) {
          await tap(tester, '按集数或集名筛选');
        }
        await tap(tester, '搜索弹幕');
        await tap(tester, '剧名 第一季');
      }

      await open();
      await tap(tester, '第1集 · 出发');
      expect(dm.comments.single.text, '/100.xml');
      await open();
      final row = find.widgetWithText(ListTile, '第2集 · 再会');
      await tester.ensureVisible(row);
      await tester.pumpAndSettle();
      final previous = pending = Completer<http.Response>();
      await tester.tap(find.text('第1集 · 出发'));
      await tester.pump();
      expect(requests.last.path, '/100.xml');
      pending = Completer<http.Response>();
      await tester.tap(row);
      await tester.pump();
      expect(tester.widget<ListTile>(row).selected, isTrue);
      expect(requests.last.path, '/103.xml');
      previous.complete(http.Response('<i><d p="2">stale</d></i>', 200));
      await tester.pump();
      expect(tester.widget<ListTile>(row).selected, isTrue);
      pending!.complete(http.Response('<i><d p="2">second</d></i>', 200));
      await tester.pumpAndSettle();
      expect(dm.comments.single.text, 'second');
      expect(find.text('已选 哔哩哔哩 · 第2集 · 再会'), findsOneWidget);
      await open();
      expect(tester.widget<ListTile>(row).selected, isTrue);
      expect(
        tester
            .widget<ListTile>(find.widgetWithText(ListTile, '第1集 · 出发'))
            .selected,
        isFalse,
      );
    },
  );

  testWidgets(
    'film ignores previous filename and episode filter on compact screen',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(320, 570));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      final dm = await mount(tester);
      await tap(tester, '自定义搜索');
      await tester.enterText(find.byType(TextField).first, '电影');
      await tap(tester, '按集数或集名筛选');
      expect(find.byType(TextField), findsOneWidget);
      await tap(tester, '搜索弹幕');
      await tap(tester, '正片');
      expect(dm.comments.single.text, '/88.xml');
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'late response after episode switch cannot replace newer source comments',
    (tester) async {
      final dm = await mount(tester, name: '非标准番外.mkv');
      await tap(tester, '自定义搜索');
      await tester.enterText(find.byType(TextField).first, '电影');
      await tap(tester, '搜索弹幕');
      pending = Completer<http.Response>();
      await tester.tap(find.text('正片'));
      await tester.pump();
      dm.reset('新影片', '02');
      await dm.load(inline: '[{"t":1,"m":"new"}]');
      pending!.complete(http.Response('<i><d p="1">old</d></i>', 200));
      await tester.pumpAndSettle();
      expect(dm.comments.single.text, 'new');
      expect(find.text('自定义搜索'), findsNothing);
    },
  );

  testWidgets('no manual lookup before opt-in', (tester) async {
    SharedPreferences.setMockInitialValues({});
    await mount(tester);
    expect(find.text('自定义搜索'), findsNothing);
    expect(find.text('联网匹配弹幕'), findsOneWidget);
    expect(requests, isEmpty);
  });
}
