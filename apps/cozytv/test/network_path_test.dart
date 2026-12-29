import 'dart:async';
import 'dart:io';

import 'package:cozytv/engine/global_search.dart';
import 'package:cozytv/engine/hls_preparer.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/network_path.dart';
import 'package:cozytv/ui/source_manager.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart' show MaterialApp;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

import 'global_search_test.dart' show SearchEngine, page, source;

class _LoopbackHttp extends HttpOverrides {}

void main() {
  testWidgets('source manager exposes the bounded diagnostic report', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    for (var i = 0; i < 130; i++) {
      NetworkStats.add('sample-$i');
    }
    expect(NetworkStats.report(), isNot(contains('sample-0')));
    await tester.pumpWidget(const MaterialApp(home: CozySourceManager()));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('网络诊断'));
    await tester.pumpAndSettle();
    expect(find.textContaining('sample-129'), findsOneWidget);
    expect(find.text('复制记录'), findsOneWidget);
    await tester.tap(find.text('关闭'));
    await tester.pumpAndSettle();
    expect(find.text('源管理'), findsOneWidget);
  });

  test(
    'concurrent refresh shares work and temporary errors retain the last route',
    () async {
      var count = 0;
      final path = NetworkPath();
      path.readProxy = () async {
        count++;
        return const ProxySettings('localhost:7890');
      };
      path.interfaces = () async => 'vpn';
      await Future.wait([path.refresh(force: true), path.refresh(force: true)]);
      expect(count, 1);
      path.readProxy = () async => throw StateError('unavailable');
      path.interfaces = () async => throw const SocketException('unavailable');
      await path.refresh(force: true);
      expect(path.generation, 1);
      expect(path.settings.https, 'PROXY localhost:7890');
    },
  );

  test('manual Windows and Apple proxies respect bypass and environment', () {
    const settings = ProxySettings(
      'http=one:123;https=two:443;socks=three:456',
      '*.local.test;<local>;direct.test:443',
    );
    String route(String host) =>
        settings.route(Uri.https(host), environment: const {});
    expect(route('site.test'), 'PROXY two:443');
    expect(
      settings.route(Uri.http('site.test'), environment: const {}),
      'PROXY one:123',
    );
    for (final host in [
      'direct.test',
      'one.local.test',
      'printer',
      '127.0.0.1',
      '[::1]',
    ]) {
      expect(route(host), 'DIRECT');
    }
    expect(
      settings.route(
        Uri.https('site.test'),
        environment: const {'HTTPS_PROXY': 'http://manual:7890'},
      ),
      'PROXY manual:7890',
    );
    expect(
      settings.route(
        Uri.https('site.test'),
        environment: const {'NO_PROXY': 'site.test'},
      ),
      'DIRECT',
    );
    expect(const ProxySettings('http=one:123').https, isNull);
    expect(const ProxySettings('127.0.0.1:7890').https, 'PROXY 127.0.0.1:7890');
    expect(const ProxySettings('https=user:pass@host:1').https, isNull);
    expect(const ProxySettings('invalid:99999').https, isNull);
  });

  test(
    'interface change rotates pools without interrupting an active response',
    () => HttpOverrides.runWithHttpOverrides(() async {
      var name = 'one';
      var proxy = const ProxySettings();
      final path = NetworkPath();
      path.readProxy = () async => proxy;
      path.interfaces = () async => name;
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final ports = <int>[];
      final started = Completer<void>();
      final resume = Completer<void>();
      server.listen((req) async {
        ports.add(req.connectionInfo!.remotePort);
        if (req.uri.path == '/slow') {
          req.response.write('start');
          await req.response.flush();
          started.complete();
          await resume.future;
        }
        req.response.write('end');
        await req.response.close();
      });
      final client = PathClient(path: path);
      addTearDown(client.close);
      final uri = Uri.http('127.0.0.1:${server.port}', '/private-token');
      await client.get(uri);
      await client.get(uri);
      expect(ports.last, ports.first);
      final active = client.get(uri.replace(path: '/slow'));
      await started.future;
      name = 'vpn';
      await path.refresh(force: true);
      await client.get(uri);
      expect(ports.last, isNot(ports.first));
      resume.complete();
      expect((await active).body, 'startend');
      proxy = const ProxySettings('localhost:7890');
      await path.refresh(force: true);
      expect(path.generation, 3);
      final report = NetworkStats.report();
      expect(report, isNot(contains('private-token')));
      expect(report, isNot(contains('127.0.0.1')));
      expect(report, isNot(contains('localhost')));
    }, _LoopbackHttp()),
  );

  test(
    'search dispatch favors fast sources only on the same network',
    () async {
      final calls = <String>[];
      final engine = SearchEngine((s, q, n) async {
        calls.add(s.id);
        if (s.id == 'slow') {
          await Future<void>.delayed(const Duration(milliseconds: 40));
        }
        return page(q);
      });
      addTearDown(engine.close);
      final search = CozyGlobalSearch(engine, concurrency: 1);
      Future<void> run() async {
        calls.clear();
        final run = search.create('private-query', [
          source('slow'),
          source('fast'),
        ]);
        await run.start();
        expect(run.sources.map((s) => s.source.id), ['slow', 'fast']);
        expect(run.hits.length, 2);
      }

      await run();
      expect(calls, ['slow', 'fast']);
      await run();
      expect(calls, ['fast', 'slow']);
      NetworkPath.shared.generation++;
      await run();
      expect(calls, ['slow', 'fast']);
      expect(NetworkStats.report(), isNot(contains('private-query')));
    },
  );

  for (final scenario in [
    'slow',
    'invalid',
    'fast',
    'audio',
    'credentials',
    'different',
  ]) {
    test('publisher HLS alternatives $scenario', () async {
      final calls = <String>[];
      final slow = Completer<void>();
      const attrs = 'BANDWIDTH=1500000,RESOLUTION=1280x720';
      final client = MockClient((r) async {
        final host = r.url.host;
        calls.add(host);
        if (host == 'master.test') {
          final other = scenario == 'different'
              ? 'BANDWIDTH=1400000,RESOLUTION=1280x720'
              : attrs;
          return http.Response(
            '#EXTM3U\n${scenario == "audio" ? "#EXT-X-MEDIA:TYPE=AUDIO\n" : ""}#EXT-X-STREAM-INF:$attrs\nhttps://one.test/a.m3u8\n#EXT-X-STREAM-INF:$other\nhttps://two.test/a.m3u8\n',
            200,
          );
        }
        if (r.url.path.endsWith('m3u8')) {
          return http.Response(
            '#EXTM3U\n#EXTINF:3,\nclip.ts\n#EXT-X-ENDLIST',
            200,
          );
        }
        if (host == 'one.test') {
          if (scenario == 'slow') await slow.future;
          if (scenario == 'invalid') {
            return http.Response('<html>error</html>', 200);
          }
        }
        return http.Response.bytes(
          List.generate(940, (i) => i % 188 == 0 ? 71 : 0),
          206,
        );
      });
      addTearDown(client.close);
      final preparer = CozyHlsPreparer(client: client);
      addTearDown(preparer.close);
      final media = CozyPlayback(
        Uri.https('master.test', '/master.m3u8'),
        headers: scenario == 'credentials' ? {'Authorization': 'private'} : {},
      );
      try {
        final prepared = await preparer.prepare(
          media,
          bitrate: 1500000,
          timeout: const Duration(seconds: 2),
        );
        addTearDown(prepared.close);
        expect(prepared.qualities.first.bitrate, 1500000);
        if (scenario == 'invalid' || scenario == 'slow') {
          expect(prepared.media.url.host, 'two.test');
        } else {
          expect(calls, isNot(contains('two.test')));
          expect(
            prepared.media.url.host,
            scenario == 'fast' ? 'one.test' : 'master.test',
          );
        }
      } finally {
        slow.complete();
      }
    });
  }
}
