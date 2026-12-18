import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/ali_share.dart';
import 'package:cozytv/engine/cloud_catalog.dart';
import 'package:cozytv/engine/douban_posters.dart';
import 'package:cozytv/engine/source_discovery.dart';
import 'package:cozytv/engine/source_checker.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:cozytv/ui/home.dart';
import 'package:cozytv/ui/source_manager.dart';
import 'package:cozytv/ui/repository_settings.dart';
import 'package:cozytv/ui/network_image.dart';
import 'package:cozytv/engine/douban_recommendations.dart';

class TestRecommendations implements CozyRecommendations {
  TestRecommendations({this.poster = '', this.count = 1});
  final String poster;
  final int count;
  final calls = <int>[];
  bool failNext = false;
  @override
  Future<CozyRecommendationPage> load({
    int page = 1,
    bool refresh = false,
  }) async {
    calls.add(page);
    if (failNext) {
      failNext = false;
      throw StateError('recommendation failure');
    }
    return CozyRecommendationPage(
      [
        for (var i = 0; i < count; i++)
          CozyRecommendation(
            id: '$page-$i',
            title: i == 0 ? '推荐影片 $page' : '推荐影片 $page-$i',
            rating: '8.5',
            poster: poster,
          ),
      ],
      page,
      hasMore: page < 2,
    );
  }

  @override
  void close() {}
}

Finder movieTitle(String value) =>
    find.descendant(of: find.byType(Card), matching: find.text(value));

CozyAliShareClient testDrive() {
  final drive = CozyAliShareClient(
    client: MockClient((request) async {
      expect(request.url.path, endsWith('generate.do'));
      return http.Response(
        '{"content":{"data":{"codeContent":"qr","ck":"key","t":1}}}',
        200,
      );
    }),
  );
  addTearDown(drive.close);
  return drive;
}

CozyCloudCatalog movieCatalog(String title) {
  final catalog = CozyCloudCatalog(
    client: MockClient((request) async {
      final uri = request.url;
      if (uri.host != CozyCloudCatalog.sources.first.api.host) {
        return http.Response('<html></html>', 200);
      }
      if (uri.path.contains('detail')) {
        return http.Response(
          '<a href="https://www.alipan.com/s/fast">Share</a>',
          200,
        );
      }
      return http.Response.bytes(
        utf8.encode(
          '<a href="/index.php/voddetail/1.html" title="$title">Film</a>',
        ),
        200,
      );
    }),
  )..automatic = false;
  addTearDown(catalog.close);
  return catalog;
}

CozyCloudCatalog testCatalog() {
  final catalog = CozyCloudCatalog(
    client: MockClient(
      (request) async => http.Response(
        request.url.host == 'raw.githubusercontent.com'
            ? '{"sites":[]}'
            : '<html>暂无搜索结果</html>',
        200,
      ),
    ),
  );
  addTearDown(catalog.close);
  return catalog;
}

void main() {
  testWidgets('iPhone search suggestions fit above the software keyboard', (
    tester,
  ) async {
    tester.view.devicePixelRatio = 1;
    tester.view.physicalSize = const Size(375, 667);
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({
      'cozytv.searchHistory': ['长安十二时辰', '长安三万里', '长安诺', '长安'],
    });
    await tester.pumpWidget(
      MaterialApp(
        theme: ThemeData(platform: TargetPlatform.iOS),
        home: CozyHome(
          cloudCatalog: testCatalog(),
          recommendations: TestRecommendations(count: 20),
        ),
      ),
    );
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    await tester.enterText(find.byType(TextField), '长安');
    tester.view.viewInsets = const FakeViewPadding(bottom: 301);
    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
    expect(tester.getBottomLeft(find.text('长安十二时辰')).dy, lessThan(366));
    await tester.tap(find.text('长安十二时辰'));
    tester.view.resetViewInsets();
    await tester.pumpAndSettle();
    expect(find.text('全源搜索'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('search history persists, reopens a query and supports removal', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'cozytv.searchHistory': ['旧影片'],
    });
    await tester.pumpWidget(
      MaterialApp(
        home: CozyHome(
          cloudCatalog: testCatalog(),
          recommendations: TestRecommendations(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.enterText(find.byType(TextField), '新影片');
    await tester.testTextInput.receiveAction(TextInputAction.search);
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList('cozytv.searchHistory'), ['新影片', '旧影片']);
    await tester.tap(find.byTooltip('搜索历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('删除 新影片'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('旧影片'));
    await tester.pumpAndSettle();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '旧影片',
    );
    expect(prefs.getStringList('cozytv.searchHistory'), ['旧影片']);
    await tester.tap(find.byTooltip('搜索历史'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('清空历史'));
    await tester.pumpAndSettle();
    expect(prefs.getStringList('cozytv.searchHistory'), isEmpty);
  });

  testWidgets('search field suggests only history that starts with the input', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({
      'cozytv.searchHistory': ['长安十二时辰', '长安三万里', '梦回长安', 'Cozy Movie'],
    });
    await tester.pumpWidget(
      MaterialApp(
        home: CozyHome(
          cloudCatalog: testCatalog(),
          recommendations: TestRecommendations(),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final field = find.byType(TextField);
    expect(find.text('梦回长安'), findsNothing);
    await tester.tap(field);
    await tester.pumpAndSettle();
    expect(find.text('梦回长安'), findsOneWidget);
    await tester.enterText(field, 'cozy');
    await tester.pumpAndSettle();
    expect(find.text('Cozy Movie'), findsOneWidget);
    expect(find.text('长安十二时辰'), findsNothing);
    await tester.enterText(field, '长安');
    await tester.pumpAndSettle();
    expect(find.text('长安十二时辰'), findsOneWidget);
    expect(find.text('长安三万里'), findsOneWidget);
    expect(find.text('梦回长安'), findsNothing);
    await tester.tap(find.text('长安三万里'));
    await tester.pumpAndSettle();
    expect(find.text('全源搜索'), findsOneWidget);
    expect(tester.widget<TextField>(field).controller!.text, '长安三万里');
    expect(find.text('长安十二时辰'), findsNothing);
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getStringList('cozytv.searchHistory'), [
      '长安三万里',
      '长安十二时辰',
      '梦回长安',
      'Cozy Movie',
    ]);
  });

  testWidgets('recommendation rows remain complete after a window resize', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await tester.binding.setSurfaceSize(const Size(650, 740));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        home: CozyHome(
          cloudCatalog: testCatalog(),
          recommendations: TestRecommendations(count: 20),
        ),
      ),
    );
    await tester.pumpAndSettle();
    final grid = find.byType(GridView);
    int columns() =>
        (tester.widget<GridView>(grid).gridDelegate
                as SliverGridDelegateWithFixedCrossAxisCount)
            .crossAxisCount;
    expect(columns(), 4);
    await tester.binding.setSurfaceSize(const Size(1360, 900));
    await tester.pumpAndSettle();
    expect(columns(), 5);
    expect(
      tester.widget<GridView>(grid).childrenDelegate.estimatedChildCount,
      20,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'whole title results are visible by default; other returns require selection',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'cozytv.sources': jsonEncode([
          {'key': 'a', 'name': 'A', 'type': 1, 'api': 'https://a.test/api'},
        ]),
      });
      final engine = CozyHttpEngine(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'list': [
                {'vod_id': '1', 'vod_name': '可能的爱'},
                {'vod_id': '2', 'vod_name': '不可能的爱'},
                {'vod_id': '3', 'vod_name': '遇见你我的爱'},
              ],
            }),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          ),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: CozyHome(
            cloudCatalog: testCatalog(),
            engine: engine,
            recommendations: TestRecommendations(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '可能的爱');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(movieTitle('可能的爱'), findsOneWidget);
      expect(find.text('不可能的爱'), findsNothing);
      expect(find.text('遇见你我的爱'), findsNothing);
      expect(find.textContaining('1 条片名匹配'), findsOneWidget);
      await tester.tap(find.text('其他返回 (2)'));
      await tester.pumpAndSettle();
      expect(find.text('不可能的爱'), findsOneWidget);
      expect(movieTitle('可能的爱'), findsNothing);
      await tester.tap(find.text('片名匹配 (1)'));
      await tester.pumpAndSettle();
      expect(movieTitle('可能的爱'), findsOneWidget);
      expect(find.text('不可能的爱'), findsNothing);
    },
  );

  testWidgets(
    'recommendation Image uses image CDN headers, not Dart defaults',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(
        MaterialApp(
          home: CozyHome(
            cloudCatalog: testCatalog(),
            recommendations: TestRecommendations(
              poster: 'https://img3.doubanio.com/poster.jpg',
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      final image = tester.widget<Image>(find.byType(Image));
      final provider = image.image as CozyNetworkImage;
      expect(provider.headers['User-Agent'], startsWith('Mozilla/'));
      expect(provider.headers['Referer'], 'https://movie.douban.com/');
      expect(provider.headers['Accept'], contains('image/jpeg'));
    },
  );

  testWidgets(
    'home shows only recommendations, paginates and keeps the prior page on failure',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final recommendations = TestRecommendations();
      var contentCalls = 0;
      final engine = CozyHttpEngine(
        client: MockClient((_) async {
          contentCalls++;
          return http.Response('{"list":[]}', 200);
        }),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: CozyHome(
            cloudCatalog: testCatalog(),
            engine: engine,
            recommendations: recommendations,
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.text('推荐影片 1'), findsOneWidget);
      expect(find.text('豆瓣 8.5'), findsOneWidget);
      expect(find.text('发现并导入可用源'), findsNothing);
      expect(find.text('检测并清理'), findsNothing);
      expect(find.text('添加源'), findsNothing);
      expect(contentCalls, 0);
      recommendations.failNext = true;
      await tester.tap(find.byTooltip('下一页'));
      await tester.pumpAndSettle();
      expect(find.text('推荐影片 1'), findsOneWidget);
      expect(find.text('重试推荐'), findsOneWidget);
      await tester.tap(find.text('重试推荐'));
      await tester.pumpAndSettle();
      expect(find.text('推荐影片 2'), findsOneWidget);
      await tester.tap(find.byTooltip('上一页'));
      await tester.pumpAndSettle();
      expect(find.text('推荐影片 1'), findsOneWidget);
      expect(recommendations.calls, [1, 2, 2, 1]);
      await tester.tap(find.text('源管理'));
      await tester.pumpAndSettle();
      expect(find.text('添加内容源'), findsOneWidget);
      expect(find.text('发现并导入可用源'), findsOneWidget);
    },
  );

  testWidgets(
    'recommendation opens global title search instead of using Douban ID for playback',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'cozytv.sources': jsonEncode([
          {'key': 'a', 'name': 'A', 'type': 1, 'api': 'https://a.test/api'},
          {'key': 'b', 'name': 'B', 'type': 1, 'api': 'https://b.test/api'},
        ]),
      });
      final queried = <String>[];
      final engine = CozyHttpEngine(
        client: MockClient((request) async {
          queried.add(
            '${request.url.host}:${request.url.queryParameters['wd']}',
          );
          return http.Response('{"list":[]}', 200);
        }),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: CozyHome(
            cloudCatalog: testCatalog(),
            engine: engine,
            recommendations: TestRecommendations(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('推荐影片 1'));
      await tester.pumpAndSettle();
      expect(queried.toSet(), {'a.test:推荐影片 1', 'b.test:推荐影片 1'});
      expect(find.text('返回推荐'), findsOneWidget);
      await tester.tap(find.text('返回推荐'));
      await tester.pumpAndSettle();
      expect(find.text('推荐影片 1'), findsOneWidget);
    },
  );

  testWidgets(
    'search automatically aggregates sources and keeps partial results visible',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 1150));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({
        'cozytv.sources': jsonEncode([
          {
            'key': 'a',
            'name': 'Source A',
            'type': 1,
            'api': 'https://a.test/api',
          },
          {
            'key': 'b',
            'name': 'Source B',
            'type': 1,
            'api': 'https://b.test/api',
          },
        ]),
        'cozytv.selected': 'a',
      });
      final slow = Completer<http.Response>();
      final searched = <String>[];
      final engine = CozyHttpEngine(
        client: MockClient((request) async {
          if (request.url.queryParameters['wd'] == null) {
            return http.Response('{"list":[]}', 200);
          }
          searched.add(request.url.host);
          if (request.url.host == 'b.test') return slow.future;
          return http.Response(
            '''{"list":[{"vod_id":"same","vod_name":"Fast Movie"},
            {"vod_id":"2","vod_name":"Fast Movie [720p]"},
            {"vod_id":"3","vod_name":"Fast Movie [1080p]"},
            {"vod_id":"4","vod_name":"Fast Movie [4K]"}]}''',
            200,
          );
        }),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: CozyHome(
            cloudCatalog: movieCatalog('Fast Movie'),
            engine: engine,
            recommendations: TestRecommendations(),
            drive: testDrive(),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'Fast Movie');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 100));
      expect(searched.toSet(), {'a.test', 'b.test'});
      expect(movieTitle('Fast Movie'), findsNWidgets(2));
      expect(find.text('停止搜索'), findsOneWidget);
      slow.complete(
        http.Response(
          '{"list":[{"vod_id":"same","vod_name":"Fast Movie [HD]"}]}',
          200,
        ),
      );
      await tester.pumpAndSettle();
      expect(movieTitle('Fast Movie'), findsNWidgets(2));
      expect(find.text('Fast Movie [HD]'), findsOneWidget);
      expect(find.text('Source B'), findsOneWidget);
      expect(find.text('停止搜索'), findsNothing);
      expect(movieTitle('Fast Movie [4K]'), findsNothing);
      final aCard = find.ancestor(
        of: find.text('Source A'),
        matching: find.byType(Card),
      );
      final bCard = find.ancestor(
        of: find.text('Source B'),
        matching: find.byType(Card),
      );
      expect(aCard, findsOneWidget);
      expect(bCard, findsOneWidget);
      expect(tester.getTopLeft(aCard).dy, tester.getTopLeft(bCard).dy);
      await tester.tap(aCard);
      await tester.pumpAndSettle();
      expect(find.text('Source A · 4 条线路'), findsOneWidget);
      expect(find.text('Fast Movie [4K]'), findsOneWidget);
      expect(find.text('线路 4'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle();
      expect(movieTitle('Fast Movie [4K]'), findsNothing);
      expect(find.text('扫码登录阿里云盘'), findsNothing);
      final aliCard = find.ancestor(
        of: find.text('玩偶哥哥'),
        matching: find.byType(Card),
      );
      await tester.tap(aliCard);
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.pump(const Duration(milliseconds: 500));
      expect(find.text('扫码登录阿里云盘'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(find.text('打开分享'), findsOneWidget);
      await tester.pageBack();
      await tester.pumpAndSettle(const Duration(seconds: 2));
      expect(
        (await SharedPreferences.getInstance()).getString('cozytv.selected'),
        'a',
      );
      // Clearing the query returns to browsing without retaining global results.
      await tester.enterText(find.byType(TextField), '');
      await tester.testTextInput.receiveAction(TextInputAction.done);
      await tester.pumpAndSettle();
      expect(movieTitle('Fast Movie'), findsNothing);
      expect(find.textContaining('全源搜索 ·'), findsNothing);
    },
  );

  testWidgets(
    'only directory names appear in search, accounts stay in settings',
    (tester) async {
      await tester.binding.setSurfaceSize(const Size(800, 950));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      SharedPreferences.setMockInitialValues({});
      const poster = 'https://img3.doubanio.com/view/photo/fixture.jpg';
      final posters = CozyDoubanPosters(
        client: MockClient((request) async {
          expect(request.url.queryParameters['q'], '测试电影');
          return http.Response(
            jsonEncode([
              {
                'id': '1',
                'type': 'movie',
                'title': '测试电影',
                'year': '2026',
                'img': poster,
              },
            ]),
            200,
            headers: {'content-type': 'application/json; charset=utf-8'},
          );
        }),
      );
      addTearDown(posters.close);
      await tester.pumpWidget(
        MaterialApp(
          home: CozyHome(
            cloudCatalog: movieCatalog('测试电影'),
            recommendations: TestRecommendations(),
            cloudPosters: posters,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '测试电影');
      await tester.testTextInput.receiveAction(TextInputAction.search);
      await tester.pumpAndSettle();
      expect(movieTitle('测试电影'), findsOneWidget);
      expect(find.text('玩偶哥哥'), findsOneWidget);
      expect(find.text('阿里云盘'), findsNothing);
      expect(find.text('夸克网盘'), findsNothing);
      expect(find.text('百度网盘'), findsNothing);
      final covers = tester.widgetList<Image>(find.byType(Image));
      expect(covers.map((image) => (image.image as CozyNetworkImage).url), [
        poster,
      ]);
      await tester.tap(find.text('源管理'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('网盘账号'));
      await tester.pumpAndSettle();
      expect(find.text('夸克网盘'), findsOneWidget);
      expect(find.text('百度网盘'), findsNothing);
    },
  );

  testWidgets(
    'empty installation offers source import without a running engine',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      await tester.pumpWidget(const MaterialApp(home: CozySourceManager()));
      await tester.pumpAndSettle();
      expect(find.text('源管理'), findsOneWidget);
      expect(find.text('还没有配置内容源'), findsOneWidget);
      expect(find.text('添加内容源'), findsOneWidget);
      await tester.tap(find.text('添加内容源'));
      await tester.pumpAndSettle();
      expect(find.text('导入配置'), findsOneWidget);
      expect(find.text('添加接口'), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await tester.pump(const Duration(seconds: 2));
    },
  );
  testWidgets('cleanup persists removals and backup survives reopening', (
    tester,
  ) async {
    final sources = [
      {
        'key': 'bad',
        'name': 'Bad',
        'type': 1,
        'api': 'https://bad.example/api',
      },
      {
        'key': 'good',
        'name': 'Good',
        'type': 1,
        'api': 'https://good.example/api',
      },
      {'key': 'plugin', 'name': 'Plugin', 'type': 3, 'api': 'csp_test'},
    ];
    SharedPreferences.setMockInitialValues({
      'cozytv.sources': jsonEncode(sources),
      'cozytv.selected': 'good',
    });
    CozyHttpEngine engine() => CozyHttpEngine(
      client: MockClient(
        (r) async => r.url.host == 'bad.example'
            ? http.Response('', 404)
            : http.Response('{"list":[]}', 200),
      ),
    );
    await tester.pumpWidget(
      MaterialApp(home: CozySourceManager(engine: engine())),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('检测并清理'));
    await tester.pumpAndSettle();
    expect(find.text('检测完成 · 移除 1 个源'), findsOneWidget);
    final prefs = await SharedPreferences.getInstance();
    expect((jsonDecode(prefs.getString('cozytv.sources')!) as List).length, 2);
    expect(prefs.getString('cozytv.selected'), 'good');
    expect(prefs.containsKey('cozytv.cleanupBackup'), isTrue);
    await tester.tap(find.text('完成'));
    await tester.pumpAndSettle();
    await tester.pumpWidget(const SizedBox());
    await tester.pumpWidget(
      MaterialApp(home: CozySourceManager(engine: engine())),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复上次清理'));
    await tester.pumpAndSettle();
    expect((jsonDecode(prefs.getString('cozytv.sources')!) as List).length, 3);
    expect(prefs.containsKey('cozytv.cleanupBackup'), isFalse);
  });

  testWidgets('cancel keeps all sources and does not create a cleanup backup', (
    tester,
  ) async {
    final pending = Completer<http.Response>();
    var calls = 0;
    final engine = CozyHttpEngine(
      client: MockClient((_) async {
        calls++;
        return pending.future;
      }),
    );
    final sources = [
      {'key': 'a', 'name': 'A', 'type': 1, 'api': 'https://example.com/api'},
    ];
    SharedPreferences.setMockInitialValues({
      'cozytv.sources': jsonEncode(sources),
    });
    await tester.pumpWidget(
      MaterialApp(home: CozySourceManager(engine: engine)),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('检测并清理'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('取消检测'));
    await tester.pumpAndSettle();
    pending.complete(http.Response('', 404));
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(jsonDecode(prefs.getString('cozytv.sources')!), sources);
    expect(prefs.containsKey('cozytv.cleanupBackup'), isFalse);
    expect(calls, 1);
  });
  testWidgets(
    'removing the last source clears selection and offers adding sources',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'cozytv.sources': jsonEncode([
          {
            'key': 'bad',
            'name': 'Bad',
            'type': 1,
            'api': 'https://bad.example/api',
          },
        ]),
        'cozytv.selected': 'bad',
      });
      final engine = CozyHttpEngine(
        client: MockClient((_) async => http.Response('', 410)),
      );
      await tester.pumpWidget(
        MaterialApp(home: CozySourceManager(engine: engine)),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('检测并清理'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      expect(jsonDecode(prefs.getString('cozytv.sources')!), isEmpty);
      expect(prefs.getString('cozytv.selected'), isNull);
      expect(find.text('还没有配置内容源'), findsOneWidget);
      expect(find.text('恢复上次清理'), findsOneWidget);
    },
  );
  testWidgets(
    'GitHub discovery imports passing sources and preserves local source selection',
    (tester) async {
      SharedPreferences.setMockInitialValues({
        'cozytv.sources': jsonEncode([
          {
            'key': 'local',
            'name': 'Local note',
            'type': 1,
            'api': 'https://local.example/api',
          },
        ]),
        'cozytv.selected': 'local',
      });
      final homeEngine = CozyHttpEngine(
        client: MockClient((_) async => http.Response('{"list":[]}', 200)),
      );
      CozySourceDiscovery factory() {
        final engine = CozyHttpEngine(
          client: MockClient(
            (_) async => http.Response(
              jsonEncode({
                'list': [
                  {
                    'vod_id': 1,
                    'vod_name': 'Test',
                    'vod_play_url': r'E1$https://media.example/a.m3u8',
                  },
                ],
              }),
              200,
            ),
          ),
        );
        addTearDown(engine.close);
        return CozySourceDiscovery(
          client: MockClient(
            (_) async => http.Response(
              '{"sites":[{"key":"new","name":"New","type":1,"api":"https://source.example/api"},{"key":"plugin","type":3,"api":"csp_test"}]}',
              200,
            ),
          ),
          engine: engine,
          checker: CozySourceChecker(
            engine: engine,
            client: MockClient(
              (r) async => r.url.path.endsWith('.ts')
                  ? http.Response.bytes([0x47, ...List.filled(187, 0)], 206)
                  : http.Response('#EXTM3U\n#EXTINF:2,\nclip.ts', 206),
            ),
          ),
        );
      }

      await tester.pumpWidget(
        MaterialApp(
          home: CozySourceManager(
            engine: homeEngine,
            discoveryFactory: factory,
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('发现并导入可用源'));
      await tester.pumpAndSettle();
      expect(find.text('GitHub 公开源配置'), findsOneWidget);
      await tester.tap(find.text('开始发现'));
      await tester.pumpAndSettle();
      expect(find.text('公开源发现报告'), findsOneWidget);
      final prefs = await SharedPreferences.getInstance();
      final saved = jsonDecode(prefs.getString('cozytv.sources')!) as List;
      expect(saved.length, 2);
      expect(saved.first['name'], 'Local note');
      expect(saved.last['origins'], [
        cozyCheckedRepository,
        cozyApiRepository,
        cozyDefaultRepository,
        cozyRepositoryUri(cozyCatalogRepository).toString(),
        cozyRepositoryUri(cozyCatalogRepositories.last).toString(),
      ]);
      expect(prefs.getString('cozytv.selected'), 'local');
      final settings = RepositorySettings.read(prefs);
      expect(settings.confirmed, isTrue);
      expect(settings.active.map((uri) => uri.toString()), [
        cozyCheckedRepository,
        cozyApiRepository,
        cozyDefaultRepository,
        cozyRepositoryUri(cozyCatalogRepository).toString(),
        cozyRepositoryUri(cozyCatalogRepositories.last).toString(),
      ]);
      expect(prefs.containsKey('cozytv.discoveryBackup'), isTrue);
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('最近发现报告'));
      await tester.pumpAndSettle();
      expect(find.text('公开源发现报告'), findsOneWidget);
      await tester.tap(find.text('完成'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('发现并导入可用源'));
      await tester.pumpAndSettle();
      expect(find.text('GitHub 公开源配置'), findsNothing);
      expect(find.text('公开源发现报告'), findsOneWidget);
      expect(find.textContaining('新增 0'), findsOneWidget);
    },
  );

  testWidgets(
    'failed GitHub discovery keeps existing sources and creates a failure report',
    (tester) async {
      final original = jsonEncode([
        {
          'key': 'local',
          'name': 'Local',
          'type': 1,
          'api': 'https://local.example/api',
        },
      ]);
      SharedPreferences.setMockInitialValues({
        'cozytv.sources': original,
        'cozytv.selected': 'local',
      });
      final engine = CozyHttpEngine(
        client: MockClient((_) async => http.Response('{"list":[]}', 200)),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: CozySourceManager(
            engine: engine,
            discoveryFactory: () => CozySourceDiscovery(
              client: MockClient((_) async => http.Response('', 429)),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('发现并导入可用源'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('开始发现'));
      await tester.pumpAndSettle();
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('cozytv.sources'), original);
      expect(prefs.getString('cozytv.selected'), 'local');
      expect(prefs.containsKey('cozytv.discoveryBackup'), isFalse);
      final report =
          jsonDecode(prefs.getString('cozytv.discoveryReport')!) as Map;
      expect(
        (report['messages'] as List).where((m) => m.toString().contains('429')),
        hasLength(5),
      );
      expect(find.textContaining('429'), findsWidgets);
    },
  );
  testWidgets('cancelling repository discovery never commits partial results', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    final pending = Completer<http.Response>();
    final homeEngine = CozyHttpEngine(
      client: MockClient((_) async => http.Response('{"list":[]}', 200)),
    );
    await tester.pumpWidget(
      MaterialApp(
        home: CozySourceManager(
          engine: homeEngine,
          discoveryFactory: () =>
              CozySourceDiscovery(client: MockClient((_) => pending.future)),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('发现并导入可用源'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('开始发现'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('取消发现'));
    await tester.pumpAndSettle();
    pending.complete(http.Response('{"sites":[]}', 200));
    await tester.pumpAndSettle();
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.containsKey('cozytv.sources'), isFalse);
    expect(prefs.containsKey('cozytv.discoveryReport'), isFalse);
    expect(prefs.containsKey('cozytv.discoveryBackup'), isFalse);
  });
}
