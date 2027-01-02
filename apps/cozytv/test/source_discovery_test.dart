import 'dart:async';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/source_checker.dart';
import 'package:cozytv/engine/source_discovery.dart';

const file = 'https://raw.githubusercontent.com/qist/tvbox/master/jsm.json';
CozyHttpEngine workingEngine() => CozyHttpEngine(
  client: MockClient((request) async {
    if (request.url.host == 'dead.example') return http.Response('', 404);
    return http.Response(
      jsonEncode({
        'list': [
          {
            'vod_id': '1',
            'vod_name': 'Test',
            'vod_play_url': r'E1$https://media.example/a.m3u8',
          },
        ],
      }),
      200,
    );
  }),
);
CozySourceDiscovery discovery(
  http.Client client, {
  int maxCandidates = 300,
  Map<String, List<Map<String, dynamic>>> offlineSites = const {},
}) {
  final engine = workingEngine();
  addTearDown(engine.close);
  return CozySourceDiscovery(
    client: client,
    engine: engine,
    maxCandidates: maxCandidates,
    offlineSites: offlineSites,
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

void main() {
  test(
    'offline candidates require probing and do not count as remote reads',
    () async {
      final service = discovery(
        MockClient((r) async => throw http.ClientException('offline')),
        offlineSites: const {
          file: [
            {'name': 'Test', 'type': 1, 'api': 'https://source.example/ok'},
            {'name': 'Broken', 'type': 1, 'api': 'https://dead.example/no'},
          ],
        },
      );
      addTearDown(service.close);
      final report = await service.discover([Uri.parse(file)]);
      expect(report.repositoriesRead, 0);
      expect(report.offlineCandidates, 2);
      expect(report.accepted.single.name, 'Test');
    },
  );

  test(
    'built-in repository retries over CDN, custom paths stay on GitHub',
    () async {
      final urls = <Uri>[];
      final service = discovery(
        MockClient((r) async {
          urls.add(r.url);
          if (r.url.host == 'cdn.jsdelivr.net') {
            return http.Response('{"sites":[]}', 200);
          }
          throw http.ClientException('offline');
        }),
      );
      addTearDown(service.close);
      final report = await service.discover([
        Uri.parse(file),
        Uri.parse('https://github.com/example/private/blob/main/config.json'),
      ]);
      expect(report.repositoriesRead, 1);
      expect(
        urls.where((url) => url.host == 'cdn.jsdelivr.net').single.path,
        '/gh/qist/tvbox@master/jsm.json',
      );
      expect(report.messages.join(), contains('jsDelivr'));
    },
  );

  test(
    'network failures identify GitHub without exposing config paths',
    () async {
      final service = discovery(
        MockClient((r) async => throw http.ClientException('offline', r.url)),
      );
      addTearDown(service.close);
      final report = await service.discover([Uri.parse(file)]);
      expect(report.networkIssues.single, contains('网络不可达'));
      expect(report.networkIssues.single, contains('api.github.com'));
      expect(
        report.networkIssues.single,
        contains('raw.githubusercontent.com'),
      );
      expect(report.networkIssues.single, isNot(contains('jsm.json')));
    },
  );
  test(
    'GitHub API fallback retrieves a manifest after raw HTTP failures',
    () async {
      final service = discovery(
        MockClient((r) async {
          if (r.url.host == 'raw.githubusercontent.com') {
            return http.Response('', 503);
          }
          expect(r.url.host, 'api.github.com');
          expect(r.headers['Accept'], 'application/vnd.github.raw+json');
          return http.Response('{"sites":[]}', 200);
        }),
      );
      addTearDown(service.close);
      final report = await service.discover([Uri.parse(file)]);
      expect(report.repositorySites, {'qist/tvbox/master/jsm.json': 0});
      expect(report.accepted, isEmpty);
    },
  );
  test('all repositories get a turn under a tight candidate budget', () async {
    final urls = cozyRepositories(
      List.generate(
        10,
        (i) => 'https://raw.githubusercontent.com/example/repo/main/$i.json',
      ),
    );
    var count = 0;
    final service = discovery(
      MockClient((req) async {
        final n = ++count;
        return http.Response(
          jsonEncode({
            'sites': [
              for (var i = 0; i < 25; i++)
                {
                  'key': '$n-$i',
                  'name': 'Repo $n',
                  'type': 1,
                  'api': 'https://source.example/$n/$i',
                },
            ],
          }),
          200,
        );
      }),
      maxCandidates: urls.length,
    );
    addTearDown(service.close);
    final report = await service.discover(urls.map(Uri.parse).toList());
    expect(count, 15);
    expect(report.repositoriesRead, 15);
    expect(report.accepted.map((s) => s.origins.single), urls);
  });
  test('normalizes GitHub file links and rejects unrelated hosts', () {
    expect(
      cozyRepositoryUri('https://github.com/qist/tvbox/blob/master/jsm.json')
          .toString(),
      file,
    );
    expect(
      () => cozyRepositoryUri('https://example.com/file'),
      throwsFormatException,
    );
    expect(
      () => cozyRepositoryUri('http://github.com/o/r/blob/main/a.json'),
      throwsFormatException,
    );
  });
  test(
    'imports only reachable candidates, deduplicates and retains provenance',
    () async {
      final service = discovery(
        MockClient(
          (request) async => http.Response(
            jsonEncode({
              'sites': [
                {
                  'key': 'good',
                  'name': 'Good',
                  'type': 1,
                  'api': 'https://source.example/api?b=2&a=1',
                },
                {
                  'key': 'duplicate',
                  'name': 'Other',
                  'type': 1,
                  'api': 'https://source.example/api?a=1&b=2#ignored',
                },
                {'key': 'dead', 'type': 1, 'api': 'https://dead.example/api'},
                {'key': 'plugin', 'type': 3, 'api': 'csp_plugin'},
              ],
            }),
            200,
          ),
        ),
      );
      addTearDown(service.close);
      final report = await service.discover([Uri.parse(file)]);
      expect(report.candidates, 4);
      expect(report.duplicates, 1);
      expect(report.skipped, 2);
      expect(report.notAdapted, 1);
      expect(report.messages.any((m) => m.contains('待适配')), isTrue);
      expect(report.accepted.single.name, 'Good');
      expect(report.accepted.single.origins, [file]);
      expect(report.accepted.single.checkedAt, isNotNull);
      expect(report.messages.any((m) => m.contains('404')), isTrue);
    },
  );
  test('relative paths resolve against config file and malformed entries are isolated', () async {
    final service = discovery(
      MockClient(
        (_) async => http.Response(
          jsonEncode({
            'sites': [
              42,
              {'key': 'broken', 'type': 1, 'api': 'https://['},
              {
                'key': 'relative',
                'type': 1,
                'api': './api.json',
                'header': {'User-Agent': 'CozyTV-test'},
              },
            ],
          }),
          200,
        ),
      ),
    );
    addTearDown(service.close);
    final report = await service.discover([Uri.parse(file)]);
    expect(
      report.accepted.single.api.toString(),
      'https://raw.githubusercontent.com/qist/tvbox/master/api.json',
    );
    expect(report.accepted.single.headers['User-Agent'], 'CozyTV-test');
    expect(report.skipped, 2);
  });
  test(
    'configuration failure does not prevent another repository succeeding',
    () async {
      final service = discovery(
        MockClient(
          (r) async => r.url.path.endsWith('bad.json')
              ? http.Response('', 429)
              : http.Response(
                  '{"sites":[{"type":1,"api":"https://source.example/api"}]}',
                  200,
                ),
        ),
      );
      addTearDown(service.close);
      final report = await service.discover([
        Uri.parse(file.replaceAll('jsm.json', 'bad.json')),
        Uri.parse(file),
      ]);
      expect(report.accepted, hasLength(1));
      expect(report.messages.any((m) => m.contains('429')), isTrue);
    },
  );
  test('oversized or non-JSON configuration is skipped', () async {
    for (final body in ['x' * (1024 * 1024 + 1), '<html>not a config</html>']) {
      final service = discovery(
        MockClient((_) async => http.Response(body, 200)),
      );
      addTearDown(service.close);
      final report = await service.discover([Uri.parse(file)]);
      expect(report.accepted, isEmpty);
      expect(report.messages.single, contains('获取失败'));
    }
  });
  test('candidate limit bounds requests', () async {
    final service = discovery(
      MockClient(
        (_) async => http.Response(
          jsonEncode({
            'sites': List.generate(
              10,
              (i) => {'type': 1, 'api': 'https://source.example/$i'},
            ),
          }),
          200,
        ),
      ),
      maxCandidates: 2,
    );
    addTearDown(service.close);
    final report = await service.discover([Uri.parse(file)]);
    expect(report.candidates, 2);
    expect(report.accepted, hasLength(2));
    expect(report.messages.any((m) => m.contains('上限')), isTrue);
  });
  test('cancelling an in-flight configuration imports nothing', () async {
    final pending = Completer<http.Response>();
    final service = discovery(MockClient((_) => pending.future));
    final result = service.discover([Uri.parse(file)]);
    service.close();
    pending.complete(
      http.Response(
        '{"sites":[{"type":1,"api":"https://source.example/api"}]}',
        200,
      ),
    );
    final report = await result;
    expect(report.cancelled, isTrue);
    expect(report.accepted, isEmpty);
  });
  test('merge preserves user names and ids, deduplicates by endpoint and roundtrips metadata', () {
    final local = CozySource(
      id: 'local',
      name: 'My name',
      api: Uri.parse('https://source.example/api?a=1&b=2'),
    );
    final found = CozySource(
      id: 'remote',
      name: 'Remote name',
      api: Uri.parse('https://source.example/api?b=2&a=1'),
      origins: [file],
      checkedAt: '2026-12-08T00:00:00Z',
    );
    final merged = mergeDiscoveredSources([local], [found]);
    expect(merged, hasLength(1));
    expect(merged.single.name, 'My name');
    expect(merged.single.id, 'local');
    expect(merged.single.origins, [file]);
    expect(
      CozySource.fromJson(merged.single.toJson()).checkedAt,
      found.checkedAt,
    );
    expect(mergeDiscoveredSources([local], []).single, same(local));
  });
  test(
    'network failure on Raw falls back to GitHub official contents API',
    () async {
      final service = discovery(
        MockClient((request) async {
          if (request.url.host == 'raw.githubusercontent.com') {
            throw http.ClientException('reset');
          }
          expect(request.url.host, 'api.github.com');
          expect(request.url.path, '/repos/qist/tvbox/contents/jsm.json');
          expect(request.url.queryParameters['ref'], 'master');
          expect(request.headers['Accept'], 'application/vnd.github.raw+json');
          return http.Response(
            '{"sites":[{"type":1,"api":"https://source.example/api"}]}',
            200,
          );
        }),
      );
      addTearDown(service.close);
      final report = await service.discover([Uri.parse(file)]);
      expect(report.accepted, hasLength(1));
    },
  );
  test(
    'source API headers survive local storage and are sent when browsing',
    () async {
      final source = CozySource.fromJson({
        'key': 'a',
        'type': 1,
        'api': 'https://source.example/api',
        'header': {'User-Agent': 'CozyTV-test'},
      });
      final restored = CozySource.fromJson(source.toJson());
      final engine = CozyHttpEngine(
        client: MockClient((request) async {
          expect(request.headers['User-Agent'], 'CozyTV-test');
          return http.Response('{"list":[]}', 200);
        }),
      );
      addTearDown(engine.close);
      await engine.browse(restored);
    },
  );
  test(
    'type 0 entries advance to the same discovery checks as JSON entries',
    () async {
      final service = discovery(
        MockClient(
          (_) async => http.Response(
            '{"sites":[{"type":0,"api":"https://source.example/xml"}]}',
            200,
          ),
        ),
      );
      addTearDown(service.close);
      final report = await service.discover([Uri.parse(file)]);
      expect(report.accepted.single.type, 0);
    },
  );
}
