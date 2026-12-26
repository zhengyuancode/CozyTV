import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:cozytv/engine/content_safety.dart';
import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/source_checker.dart';
import 'package:cozytv/engine/source_discovery.dart';

CozySource source(String name, {String api = 'https://source.example/api'}) =>
    CozySource(id: api, name: name, api: Uri.parse(api), type: 1);

http.Response jsonResponse(Map<String, dynamic> data) => http.Response.bytes(
  utf8.encode(jsonEncode(data)),
  200,
  headers: {'content-type': 'application/json; charset=utf-8'},
);

void main() {
  test('blocks explicit adult source names but keeps mainstream sources', () {
    for (final name in [
      '🔞滴滴资源',
      '🔞黑料资源',
      '🔞-老色逼-',
      '老色逼资源',
      '无码影院',
      '麻豆传媒',
      '91制片厂',
      '番号资源',
      'AV解说',
      'PornHub',
    ]) {
      expect(
        cozySourceNameSafety(source(name)),
        isNotNull,
        reason: 'should block $name',
      );
    }
    for (final name in [
      '量子资源',
      '非凡资源',
      '无尽采集',
      '豆瓣',
      '茶杯狐',
      '理论片资源',
      '伦理影院',
      '福利影视',
    ]) {
      expect(
        cozySourceNameSafety(source(name)),
        isNull,
        reason: 'should keep $name',
      );
    }
  });

  test('blocks explicit adult categories but keeps mainstream soft genres', () {
    for (final category in [
      '日本无码',
      '日本有码',
      '中字无码',
      '欧美性爱',
      '自拍偷拍',
      '探花系列',
      'SM调教',
      '黑料事件',
      '都市激情',
      '人妻纵情',
      '激情动漫',
      '麻豆传媒',
      '91制片厂',
      'AV解说',
    ]) {
      expect(
        cozyCategorySafetyReason([category]),
        isNotNull,
        reason: 'should block $category',
      );
    }
    for (final categories in [
      ['电影', '剧集', '综艺', '动漫'],
      ['伦理片', '动作片', '喜剧片'],
      ['理论片', '伦理', '港台三级', '韩国伦理', '西方伦理', '日本伦理'],
      ['福利', '国产剧', '中文字幕'],
    ]) {
      expect(
        cozyCategorySafetyReason(categories),
        isNull,
        reason: 'should keep $categories',
      );
    }
  });

  test('engine.categories parses JSON and XML class lists', () async {
    final jsonEngine = CozyHttpEngine(
      client: MockClient((request) async {
        expect(request.url.queryParameters['ac'], 'list');
        return jsonResponse({
          'class': [
            {'type_name': '电影'},
            {'type_name': '伦理片'},
          ],
        });
      }),
    );
    addTearDown(jsonEngine.close);
    expect(await jsonEngine.categories(source('Test')), ['电影', '伦理片']);

    final xmlEngine = CozyHttpEngine(
      client: MockClient((request) async {
        return http.Response.bytes(
          utf8.encode(
            '<rss><class><ty id="1">电影</ty><ty id="2">无码</ty></class></rss>',
          ),
          200,
          headers: {'content-type': 'application/xml; charset=utf-8'},
        );
      }),
    );
    addTearDown(xmlEngine.close);
    expect(await xmlEngine.categories(source('Test')), ['电影', '无码']);
  });

  test(
    'checker blocks adult names without network and adult categories',
    () async {
      final noRequest = MockClient((request) async {
        throw StateError('must not request ${request.url}');
      });
      final nameEngine = CozyHttpEngine(client: noRequest);
      final nameChecker = CozySourceChecker(engine: nameEngine);
      addTearDown(nameEngine.close);
      addTearDown(nameChecker.close);
      final byName = await nameChecker.check(source('🔞滴滴资源'));
      expect(byName.status, CozySourceStatus.unsafe);
      expect(byName.shouldRemove, isTrue);
      expect(byName.message, cozySafetyRejection);
      expect(byName.message, isNot(contains('成人')));

      final adultEngine = CozyHttpEngine(
        client: MockClient((request) async {
          return jsonResponse({
            'class': [
              {'type_name': '日本无码'},
            ],
            'list': [
              {
                'vod_id': 1,
                'vod_name': 'Test',
                'vod_play_url': r'E1$https://media.example/a.m3u8',
              },
            ],
          });
        }),
      );
      final adultChecker = CozySourceChecker(engine: adultEngine);
      addTearDown(adultEngine.close);
      addTearDown(adultChecker.close);
      final byCategory = await adultChecker.check(source('Neutral'));
      expect(byCategory.status, CozySourceStatus.unsafe);
      expect(byCategory.shouldRemove, isTrue);
      expect(byCategory.message, cozySafetyRejection);
      expect(byCategory.message, isNot(contains('无码')));
    },
  );

  test(
    'screens manual imports without dropping normal category sources',
    () async {
      final engine = CozyHttpEngine(
        client: MockClient((request) async {
          if (request.url.host == 'adult.example') {
            return jsonResponse({
              'class': [
                {'type_name': '自拍偷拍'},
              ],
            });
          }
          return jsonResponse({
            'class': [
              {'type_name': '伦理片'},
            ],
          });
        }),
      );
      final checker = CozySourceChecker(engine: engine);
      addTearDown(engine.close);
      addTearDown(checker.close);
      final screened = await cozyScreenSources(engine, [
        source('🔞滴滴资源', api: 'https://adult.example/api'),
        source('Neutral', api: 'https://adult.example/api?x=1'),
        source('普通资源', api: 'https://normal.example/api'),
      ]);
      expect(screened.allowed.map((s) => s.name), ['普通资源']);
      expect(screened.blocked.length, 2);
    },
  );

  test(
    'discovery skips blocked names, tombstones and adult categories',
    () async {
      const configUrl =
          'https://raw.githubusercontent.com/example/repo/main/sites.json';
      final configClient = MockClient((request) async {
        return jsonResponse({
          'sites': [
            {
              'key': 'good',
              'name': 'Good',
              'type': 1,
              'api': 'https://good.example/api',
            },
            {
              'key': 'adult-name',
              'name': '🔞黑料资源',
              'type': 1,
              'api': 'https://name.example/api',
            },
            {
              'key': 'adult-cat',
              'name': 'Neutral',
              'type': 1,
              'api': 'https://cat.example/api',
            },
            {
              'key': 'tomb',
              'name': 'Old',
              'type': 1,
              'api': 'https://tomb.example/api',
            },
          ],
        });
      });
      final engine = CozyHttpEngine(
        client: MockClient((request) async {
          if (request.url.host == 'cat.example') {
            return jsonResponse({
              'class': [
                {'type_name': '探花系列'},
              ],
              'list': [
                {
                  'vod_id': 1,
                  'vod_name': 'Test',
                  'vod_play_url': r'E1$https://media.example/a.m3u8',
                },
              ],
            });
          }
          return jsonResponse({
            'class': [
              {'type_name': '伦理片'},
            ],
            'list': [
              {
                'vod_id': 1,
                'vod_name': 'Test',
                'vod_play_url': r'E1$https://media.example/a.m3u8',
              },
            ],
          });
        }),
      );
      final checker = CozySourceChecker(
        engine: engine,
        client: MockClient(
          (request) async => request.url.path.endsWith('.ts')
              ? http.Response.bytes([0x47, ...List.filled(187, 0)], 206)
              : http.Response('#EXTM3U\n#EXTINF:2,\nclip.ts', 206),
        ),
      );
      final discovery = CozySourceDiscovery(
        client: configClient,
        engine: engine,
        checker: checker,
      );
      addTearDown(discovery.close);
      final tombstone = cozySourceIdentity(
        source('Old', api: 'https://tomb.example/api'),
      );
      final report = await discovery.discover(
        [Uri.parse(configUrl)],
        blockedIdentities: {tombstone},
      );
      expect(report.accepted.map((s) => s.name), ['Good']);
      expect(report.blocked, 3);
      expect(report.skipped, 0);
      expect(report.messages.join('\n'), isNot(contains('成人')));
      expect(report.messages.join('\n'), isNot(contains('伦理')));
    },
  );
}
