import 'dart:async';
import 'dart:convert';

import 'package:cozytv/engine/cloud_catalog.dart';
import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/source_checker.dart';
import 'package:cozytv/engine/source_discovery.dart';
import 'package:cozytv/ui/source_manager.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

http.Response _json(Object body) =>
    http.Response.bytes(utf8.encode(jsonEncode(body)), 200);

void main() {
  test('fast sources enter before retry, persistent timeouts never pause proven sources', () async {
    var calls = 0;
    var stuck = false;
    final seen = <String>[];
    final catalog = CozyCloudCatalog(
      client: MockClient((r) async {
        final host = r.url.host;
        if (host == 'raw.githubusercontent.com') {
          return _json({
            'sites': [
              for (final name in ['slow', 'fast'])
                {'name': name, 'type': 1, 'api': 'https://$name.example/vod'},
            ],
          });
        }
        if (host == 'media.example') return http.Response('0000ftypisom', 206);
        if (host == 'slow.example') {
          calls++;
          if (calls <= 2 || stuck) throw TimeoutException('offline');
          expect(seen, contains('fast'));
        }
        if (host == 'slow.example' || host == 'fast.example') {
          return _json({
            'list': [
              {
                'vod_id': 1,
                'vod_name': 'film',
                'vod_play_url': r'HD$https://media.example/sample.mp4',
              },
            ],
          });
        }
        return http.Response('offline', 404);
      }),
    );
    addTearDown(catalog.close);
    await catalog.update(
      onVerified: () {
        seen.add(catalog.searchSources([]).last.name);
      },
    );
    expect(seen, ['fast', 'slow']);
    final slow = catalog.managedSources.singleWhere((s) => s.name == 'slow');
    stuck = true;
    calls = 0;
    final report = await catalog.update();
    expect(calls, 4);
    expect(
      report.singleWhere((item) => item.source == slow.id).status,
      contains('超时'),
    );
    expect(catalog.failures(slow), 0);
    expect(catalog.searchSources([]).map((s) => s.name), contains('slow'));
  });

  test(
    'built-in repositories share one run and only proven sources enter search',
    () async {
      final requests = <http.Request>[];
      final catalog = CozyCloudCatalog(
        client: MockClient((req) async {
          requests.add(req);
          final url = req.url;
          if (url.host == 'raw.githubusercontent.com') {
            if (url.path.endsWith('jingjian.json')) {
              return _json({
                'api_site': {
                  'example': {'api': 'https://moon.example'},
                },
              });
            }
            if (url.path.endsWith('tvbox.json')) {
              return _json({'sites': []});
            }
            if (url.path.endsWith('dianshi.json')) {
              return http.Response('bad config', 502);
            }
            if (url.path.endsWith('jsm.json')) {
              return _json({
                'sites': [
                  {
                    'name': '新目录',
                    'type': 3,
                    'api': 'csp_Wogg',
                    'key': 'new',
                    'ext': 'https://new.example',
                  },
                  {
                    'name': '坏目录',
                    'type': 3,
                    'api': 'csp_Wogg',
                    'ext': 'https://broken.example',
                  },
                  {
                    'name': '脚本',
                    'type': 3,
                    'api': 'https://never.example/script.js',
                  },
                  {'type': 1, 'api': 'https://127.0.0.1/private'},
                  {'type': 1, 'api': 'http://never.example/api'},
                  {
                    'type': 1,
                    'api': 'https://never.example/api',
                    'searchable': 0,
                  },
                ],
              });
            }
            return _json({
              'sites': [
                {
                  'name': '普通',
                  'type': 1,
                  'api': 'https://api.example/vod?ac=list',
                  'header': {'Cookie': 'ignored'},
                },
                {'name': '重复', 'type': 1, 'api': 'https://api.example/vod/'},
                {
                  'name': '重复目录',
                  'type': 3,
                  'api': 'csp_PanWebShare',
                  'ext': 'https://new.example',
                },
                {'name': '失效媒体', 'type': 1, 'api': 'https://dead.example/vod'},
              ],
            });
          }
          if (url.host == 'moon.example') {
            return http.Response('offline', 503);
          }
          if (url.host == 'new.example') {
            return http.Response.bytes(
              utf8.encode(
                url.path.endsWith('/1.html')
                    ? '<a href="https://pan.quark.cn/s/test">分享</a>'
                    : '<a href="/voddetail/1.html" title="奥本海默"></a>',
              ),
              200,
            );
          }
          if (url.host == 'api.example' || url.host == 'dead.example') {
            return _json({
              'list': [
                {
                  'vod_id': 1,
                  'vod_name': '样片',
                  'vod_play_url': url.host == 'api.example'
                      ? r'HD$https://media.example/sample.mp4'
                      : r'HD$https://media.example/bad.mp4',
                },
              ],
            });
          }
          if (url.host == 'media.example' && url.path == '/sample.mp4') {
            return http.Response('0000ftypisom', 206);
          }
          return http.Response('unavailable', 404);
        }),
      );
      addTearDown(catalog.close);
      final run = catalog.update();
      expect(catalog.update(), same(run));
      expect(catalog.searchSources([]), hasLength(6));
      await run;
      expect(
        requests.where((r) => r.url.host == 'raw.githubusercontent.com'),
        hasLength(cozyCatalogRepositories.length),
      );
      expect(
        requests.any(
          (r) =>
              r.url.host == 'moon.example' &&
              r.url.path == '/api.php/provide/vod/',
        ),
        isTrue,
      );
      expect(requests.map((r) => r.url.host), isNot(contains('never.example')));
      expect(requests.map((r) => r.url.host), isNot(contains('127.0.0.1')));
      expect(
        requests.any(
          (r) => r.headers.containsKey('cookie') || r.followRedirects,
        ),
        isFalse,
      );
      expect(
        requests.where((r) => r.url.host == 'media.example'),
        hasLength(2),
      );
      expect(
        catalog.managedSources.skip(6).map((s) => s.name),
        unorderedEquals(['新目录', '普通']),
      );
      final restored = CozyCloudCatalog(
        client: MockClient((request) async {
          expect(request.url.host, 'api.example');
          expect(request.url.queryParameters['wd'], '测试');
          expect(request.followRedirects, isFalse);
          return _json({
            'list': [
              {'vod_id': 2, 'vod_name': '测试'},
            ],
          });
        }),
      )..restore(catalog.snapshot);
      final fallback = CozyHttpEngine();
      addTearDown(fallback.close);
      final ordinary = restored.managedSources.singleWhere(
        (s) => s.name == '普通',
      );
      final page = await restored
          .engineFor(ordinary, fallback)
          .browse(ordinary, query: '测试');
      expect(page.videos.single.title, '测试');
      addTearDown(restored.close);
      expect(
        restored.searchSources([]).map((s) => s.name),
        containsAll(['新目录', '普通']),
      );
      expect(restored.snapshot, isNot(contains('broken.example')));
      final local = CozySource(
        id: 'local',
        name: '自定义',
        api: Uri.parse('https://api.example/vod/'),
      );
      final selected = restored.searchSources([local]);
      expect(selected.first, same(local));
      expect(restored.engineFor(local, fallback), same(fallback));
      expect(selected.map((s) => s.name), isNot(contains('普通')));
      expect(restored.due, isFalse);
    },
  );

  test('pause on third failure, survive restart, recover, and ignore GitHub outages', () async {
    var online = true;
    var healthy = false;
    Future<http.Response> handler(http.Request req) async {
      if (!online) throw http.ClientException('offline');
      if (req.url.host == 'raw.githubusercontent.com') {
        return _json({'sites': []});
      }
      if (!healthy) return http.Response('offline', 503);
      return http.Response.bytes(
        utf8.encode(
          req.url.path.endsWith('/1.html')
              ? '<a href="https://pan.quark.cn/s/test">分享</a>'
              : '<a href="/voddetail/1.html" title="奥本海默"></a>',
        ),
        200,
      );
    }

    final catalog = CozyCloudCatalog(client: MockClient(handler));
    addTearDown(catalog.close);
    final source = CozyCloudCatalog.sources.first;
    await catalog.update();
    await catalog.update();
    expect(catalog.failures(source), 2);
    expect(catalog.searchSources([]), contains(source));
    online = false;
    final before = catalog.snapshot;
    await expectLater(catalog.update(), throwsFormatException);
    expect(catalog.snapshot, before);
    online = true;
    await catalog.update();
    final restored = CozyCloudCatalog(client: MockClient(handler))
      ..restore(catalog.snapshot);
    addTearDown(restored.close);
    expect(restored.searchSources([]), isEmpty);
    final local = source.withDiscovery(id: 'manual');
    expect(restored.searchSources([local]), [local]);
    healthy = true;
    final report = await restored.update();
    expect(report.first.status, contains('已恢复'));
    expect(restored.failures(source), 0);
    expect(restored.searchSources([]), contains(source));
    expect(restored.searchSources([local]), hasLength(6));
  });

  test('one import verifies shared endpoints once and stages mirror updates until confirmed', () async {
    final requests = <Uri>[];
    final client = MockClient((r) async {
      expect(r.headers['cookie'], isNull);
      expect(r.headers['authorization'], isNull);
      requests.add(r.url);
      switch (r.url.host) {
        case 'raw.githubusercontent.com':
          return _json({
            'sites': [
              {'name': '普通', 'type': 1, 'api': 'https://api.example/vod/'},
              {'name': '重复', 'type': 1, 'api': 'https://api.example/vod?pg=2'},
              {
                'name': '玩偶',
                'key': '玩偶',
                'api': 'csp_Wogg',
                'type': 3,
                'ext': 'https://new.example',
              },
              {
                'name': '已关闭',
                'key': '木偶',
                'api': 'csp_PanWebShare',
                'type': 3,
                'ext': 'https://disabled.example',
              },
              {
                'name': '新目录',
                'key': 'new',
                'api': 'csp_Wogg',
                'type': 3,
                'ext': {
                  'site': ['https://bad.example', 'https://working.example'],
                },
              },
            ],
          });
        case 'api.example':
          return _json({
            'list': [
              {
                'vod_id': 1,
                'vod_name': 'film',
                'vod_play_url': r'HD$https://media.example/sample.mp4',
              },
            ],
          });
        case 'media.example':
          return http.Response('0000ftypisom', 206);
        case 'new.example':
        case 'working.example':
          return http.Response.bytes(
            utf8.encode(
              r.url.path.contains('detail')
                  ? '<a href="https://pan.quark.cn/s/item">分享</a>'
                  : '<a href="/voddetail/1.html" title="奥本海默"></a>',
            ),
            200,
          );
        default:
          return http.Response('no', 404);
      }
    });
    final catalog = CozyCloudCatalog(client: client);
    addTearDown(catalog.close);
    for (final source in CozyCloudCatalog.sources.skip(1)) {
      catalog.setEnabled(source, false);
    }
    final discovery = CozySourceDiscovery(catalog: catalog, client: client);
    addTearDown(discovery.close);
    final before = catalog.snapshot;
    final report = await discovery.discover([
      Uri.parse(cozyDefaultRepository),
      Uri.parse('https://github.com/qist/tvbox/blob/master/jsm.json'),
    ]);
    expect(
      requests.where((u) => u.host == 'raw.githubusercontent.com'),
      hasLength(1),
    );
    expect(requests.where((u) => u.host == 'media.example'), hasLength(1));
    expect(requests.any((u) => u.host == 'disabled.example'), isFalse);
    expect(
      report.accepted.map((s) => s.name),
      unorderedEquals(['新目录', '玩偶哥哥', '普通']),
    );
    expect(report.localAccepted, isEmpty);
    expect(catalog.snapshot, before);
    expect(report.applyUpdates().map((r) => r.status), contains('已更新目录地址'));
    final restored = CozyCloudCatalog()..restore(catalog.snapshot);
    addTearDown(restored.close);
    expect(restored.due, isFalse);
    final previous = CozyCloudCatalog.sources.first.withDiscovery(
      id: 'discovered:old',
    );
    expect(catalog.snapshot, isNot(contains('bad.example')));
    final stale = CozySource(
      id: 'discovered:stale',
      name: '旧镜像',
      type: 3,
      ext: 'cozytv:catalog:wogg',
      api: Uri.https('www.wogg.live'),
    );
    expect(restored.configuredSources([previous, stale]), hasLength(8));
    expect(
      restored
          .searchSources([previous])
          .map((s) => restored.addressFor(s).host),
      unorderedEquals(['api.example', 'working.example', 'new.example']),
    );
    restored.setEnabled(CozyCloudCatalog.sources.first, false);
    expect(restored.searchSources([previous]), hasLength(2));
  });

  test('custom repositories survive upgrades and the former defaults gain the fifth feed', () {
    final defaults = cozyRepositories(null);
    expect(defaults, hasLength(5));
    expect(cozyRepositories(defaults.take(4).toList()), defaults);
    final custom = [
      'https://raw.githubusercontent.com/user/repo/main/custom.json',
    ];
    expect(cozyRepositories(custom), [...defaults, ...custom]);
    expect(cozyRepositories([cozyDefaultRepository]), defaults);
    expect(
      cozyRepositories([
        'https://github.com/qist/tvbox/blob/master/jsm.json',
        ...custom,
        ...custom,
        'bad',
      ]),
      [...defaults, ...custom],
    );
    expect(cozyRepositories([]), defaults);
    final many = List.generate(
      10,
      (i) => 'https://raw.githubusercontent.com/example/repo/main/$i.json',
    );
    expect(cozyRepositories(many), [...defaults, ...many]);
  });

  test(
    'a source that fails the short first pass is rechecked with the full budget',
    () async {
      var failuresLeft = 2;
      var requests = 0;
      final catalog = CozyCloudCatalog(
        client: MockClient((request) async {
          requests++;
          final host = request.url.host;
          if (host == 'slow.example') {
            if (failuresLeft > 0) {
              failuresLeft--;
              return http.Response('busy', 403);
            }
            return _json({
              'list': [
                {
                  'vod_id': 1,
                  'vod_name': 'film',
                  'vod_play_url': r'HD$https://media.example/sample.mp4',
                },
              ],
            });
          }
          if (host == 'media.example') {
            return http.Response('0000ftypisom', 206);
          }
          return http.Response('offline', 404);
        }),
      );
      addTearDown(catalog.close);
      final plan = catalog.plan({
        Uri.parse('https://raw.githubusercontent.com/u/r/main/list.json'): [
          {'name': 'slow', 'type': 1, 'api': 'https://slow.example/vod'},
        ],
      });
      final source = plan.sources.firstWhere(
        (s) => s.api.host == 'slow.example',
      );
      final result = await plan.check(source, () => false);
      expect(result.status, CozySourceStatus.reachable);
      expect(failuresLeft, 0);
      expect(requests, greaterThan(2));
    },
  );

  test('a cancelled background update cannot overwrite a foreground import', () async {
      final wait = Completer<http.Response>();
      final catalog = CozyCloudCatalog(client: MockClient((r) => wait.future));
      addTearDown(catalog.close);
      final before = catalog.snapshot;
      final background = catalog.update(repositories: [cozyDefaultRepository]);
      catalog.cancelBackgroundUpdate();
      wait.complete(_json({'sites': []}));
      await expectLater(background, throwsStateError);
      expect(catalog.snapshot, before);
      expect(catalog.updating, isFalse);
    },
  );

  testWidgets('settings persist global and per-source controls independently', (
    tester,
  ) async {
    final catalog = CozyCloudCatalog();
    addTearDown(catalog.close);
    SharedPreferences.setMockInitialValues({});
    await tester.pumpWidget(
      MaterialApp(home: CozySourceManager(cloudCatalog: catalog)),
    );
    await tester.pumpAndSettle();
    expect(find.text('自动维护'), findsNothing);
    expect(find.text('检测更新'), findsNothing);
    expect(find.text('发现并导入可用源'), findsOneWidget);
    await tester.tap(find.text('自动检查并添加可用源'));
    await tester.pumpAndSettle();
    final toggle = find.descendant(
      of: find.widgetWithText(Card, '玩偶哥哥'),
      matching: find.byType(Switch),
    );
    await tester.ensureVisible(toggle);
    await tester.tap(toggle);
    await tester.pumpAndSettle();
    final restored = CozyCloudCatalog()
      ..restore(
        (await SharedPreferences.getInstance()).getString(
          'cozytv.cloudCatalog',
        ),
      );
    addTearDown(restored.close);
    expect(restored.automatic, isFalse);
    expect(restored.due, isFalse);
    expect(restored.searchSources([]), hasLength(5));
    restored.automatic = true;
    expect(restored.due, isTrue);
    expect(
      restored.searchSources([]),
      isNot(contains(CozyCloudCatalog.sources.first)),
    );
    expect(tester.takeException(), isNull);
  });
}
