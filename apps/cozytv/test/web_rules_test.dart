import 'dart:io';
import 'dart:convert';

import 'package:cozytv/engine/cloud_catalog.dart';
import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/source_checker.dart';
import 'package:cozytv/engine/source_discovery.dart';
import 'package:cozytv/engine/web_rules.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

http.Response page(String text) => http.Response.bytes(utf8.encode(text), 200);
final config = Uri.parse(
  'https://raw.githubusercontent.com/test/repo/main/config.json',
);
const rule = {
  '搜索url': 'https://web.test/find?q={wd}&p={pg}',
  '搜索数组': '<item>&&</item>',
  '搜索标题': 'title="&&"',
  '搜索链接': 'href="&&"',
  '搜索图片': 'poster="&&"',
  '线路数组': '<label>&&</label>',
  '线路标题': '<label>&&</label>',
  '播放数组': '<group>&&</group>',
  '播放列表': '<a &&</a>',
  '播放标题': '>&&</a>',
  '播放链接': 'href="&&"',
  '倒序': '1',
  '简介': '<article>&&</article>',
  'cookie': 'ignored',
  'js': 'ignored',
};
const entry = {
  'type': 3,
  'api': 'csp_XBPQ',
  'key': 'sample',
  'ext': rule,
  'jar': 'https://never.test/a.jar',
};
const html =
    '<item><a title="Film &amp; TV" href="/story" poster="/art.jpg"></a></item>'
    '<item><a title="other host" href="https://other.test/story"></a></item>下一页';
const detail =
    '<article>剧情</article><label>HD</label><group>'
    '<a href="/e2">第二集</a><a href="https://cdn.test/ep1.mp4">第一集</a></group>';
void main() {
  test(
    'catalog direct socket begins TLS before sending any HTTP data',
    () async {
      final server = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(server.close);
      final hello = server.first.then((peer) async {
        try {
          return await peer.first;
        } finally {
          peer.destroy();
        }
      });
      final task = await connectCatalogTls(
        InternetAddress.loopbackIPv4,
        server.port,
        'catalog.test',
      );
      // The test endpoint closes after ClientHello and never supplies a certificate.
      final failed = expectLater(task.socket, throwsA(isA<IOException>()));
      expect((await hello).take(2), [0x16, 0x03]);
      await failed;
    },
  );

  test(
    'inline XBPQ survives manual import, storage, search and playback',
    () async {
      final client = MockClient((r) async {
        expect(r.followRedirects, r.url == config);
        expect(r.headers.containsKey('cookie'), isFalse);
        if (r.url == config) {
          return page(
            jsonEncode({
              'sites': [entry],
            }),
          );
        }
        if (r.url.path == '/find') {
          expect(r.url.queryParameters, {'q': '影片 & A+', 'p': '2'});
          return page(html);
        }
        expect(r.url.toString(), 'https://web.test/story');
        return page(detail);
      });
      final engine = CozyHttpEngine(client: client);
      addTearDown(engine.close);
      final raw = (await engine.importSources(config)).single;
      expect(raw.ext, isNot(contains('ignored')));
      final source = CozySource.fromJson(jsonDecode(jsonEncode(raw.toJson())));
      expect(source.supported, isTrue);
      final results = await engine.browse(source, query: '影片 & A+', page: 2);
      expect(results.pages > results.page, isTrue);
      expect(results.videos.single.poster, 'https://web.test/art.jpg');
      expect(results.videos.single.title, 'Film & TV');
      final film = await engine.detail(source, results.videos.single.id);
      expect(film.description, '剧情');
      expect(film.lines.single.name, 'HD');
      expect(film.lines.single.episodes.map((e) => e.name), ['第一集', '第二集']);
      expect(
        (await engine.play(source, film.lines.single.episodes.first)).url.host,
        'cdn.test',
      );
      await expectLater(
        engine.detail(source, 'https://other.test/story'),
        throwsFormatException,
      );
    },
  );

  test(
    'XYQ remote relative rules, GitHub fallback, CSS descendants and groups',
    () async {
      var reads = 0;
      final engine = CozyHttpEngine(
        client: MockClient((r) async {
          expect(r.followRedirects, isFalse);
          if (r.url.host == config.host) throw http.ClientException('offline');
          if (r.url.host == 'api.github.com') {
            reads++;
            expect(r.url.path, '/repos/test/repo/contents/rules/test.json');
            return page(
              jsonEncode({
                '搜索链接': 'https://web.test/find?wd={wd}',
                '搜索列表数组规则': '.grid&&.card',
                '搜索片单标题': 'h2&&Text',
                '搜索片单链接': 'a&&href',
                '搜索片单图片': 'img&&src',
                '线路列表数组规则': '.channel',
                '线路标题': 'h3&&Text',
                '选集列表数组规则': '.items&&a',
                '选集标题': 'a&&Text',
                '选集链接': 'a&&href',
                '简介详情': '.desc&&Text',
              }),
            );
          }
          if (r.url.path == '/find') {
            return page(
              '<div class="grid"><div class="card"><h2>Film</h2><a href="/abc"><img src="/x.jpg"></a></div></div>',
            );
          }
          return page(
            '<p class="desc">description</p><section class="channel"><h3>UHD</h3><div class="items"><a href="/ep">E1</a></div></section>',
          );
        }),
      );
      addTearDown(engine.close);
      final source = cozyWebSource({
        'api': 'csp_XYQHiker',
        'type': 3,
        'ext': './rules/test.json',
      }, config)!;
      final film = (await engine.browse(source, query: 'Film')).videos.single;
      expect(film.title, 'Film');
      expect(film.poster, 'https://web.test/x.jpg');
      final result = await engine.detail(source, film.id);
      expect(result.description, 'description');
      expect(result.lines.single.name, 'UHD');
      expect(result.lines.single.episodes.single.name, 'E1');
      expect(reads, 1);
    },
  );

  test('site adapter discovers GET search and groups playlists without running Java', () async {
    final source = cozyWebSource({
      'api': 'csp_HDmoli',
      'type': 3,
      'ext': {
        'site': ['https://web.test'],
      },
    }, config)!;
    final engine = CozyHttpEngine(
      client: MockClient((r) async {
        if (r.url.path == '/') {
          return page(
            '<form action="/search" method="get"><input name="wd"></form>',
          );
        }
        if (r.url.path == '/search') {
          expect(r.url.queryParameters['wd'], 'Movie');
          return page(
            '<a href="/movie/index1.html" title="Movie" data-original="/poster"></a>',
          );
        }
        return page(
          '<a href="#playlist1">线路1</a><ul class="myui-content__list"><li><a href="/play/1.html">1080P</a></li></ul>',
        );
      }),
    );
    addTearDown(engine.close);
    final movie = (await engine.browse(source, query: 'Movie')).videos.single;
    final film = await engine.detail(source, movie.id);
    expect(film.lines.single.episodes.single.name, '1080P');
    expect(film.lines.single.name, '线路1');
  });

  test(
    'discovery and maintenance verify media and retain web rules after restart',
    () async {
      final client = MockClient((r) async {
        if (r.url.host == config.host) {
          return page(
            jsonEncode({
              'sites': [entry],
            }),
          );
        }
        if (r.url.path == '/find') return page(html);
        if (r.url.path == '/story') return page(detail);
        if (r.url.host == 'cdn.test') return http.Response('0000ftypisom', 206);
        return http.Response('offline', 404);
      });
      final engine = CozyHttpEngine(client: client);
      final discovery = CozySourceDiscovery(
        client: client,
        engine: engine,
        checker: CozySourceChecker(engine: engine, client: client),
      );
      addTearDown(discovery.close);
      addTearDown(engine.close);
      final report = await discovery.discover([config]);
      expect(report.accepted.single.isWebRule, isTrue);
      final catalog = CozyCloudCatalog(client: client);
      addTearDown(catalog.close);
      await catalog.update();
      final saved = CozyCloudCatalog(client: client)..restore(catalog.snapshot);
      addTearDown(saved.close);
      expect(saved.searchSources([]).where((s) => s.isWebRule).length, 1);
      expect(
        saved.searchSources(report.accepted).where((s) => s.isWebRule).length,
        1,
      );
    },
  );

  test(
    'unknown JARs, local addresses and cross-site forms are rejected',
    () async {
      for (final bad in [
        'file:///tmp/test.json',
        'https://127.0.0.1/rule.json',
        'https://user:pass@web.test/rule.json',
        'https://web.test/bad.jar',
      ]) {
        expect(cozyWebSource({...entry, 'ext': bad}, config), isNull);
      }
      expect(cozyWebSource({...entry, 'api': 'csp_unknown'}, config), isNull);
      final src = cozyWebSource({
        ...entry,
        'ext': {'主页url': 'https://web.test/'},
      }, config)!;
      final engine = CozyHttpEngine(
        client: MockClient((r) async {
          expect(r.url.host, 'web.test');
          return page(
            '<form action="https://other.test/search"><input name="wd"></form>',
          );
        }),
      );
      addTearDown(engine.close);
      await expectLater(
        engine.browse(src, query: 'Movie'),
        throwsFormatException,
      );
    },
  );

  test('Pomo imports as a cloud catalog, filters promotions and deduplicates share links', () async {
    final source = CozyCloudCatalog.fromTvbox({
      'api': 'csp_Pomo',
      'type': 3,
      'ext': {
        'site': ['https://pomo.test'],
      },
    }, config).single;
    final catalog = CozyCloudCatalog(
      client: MockClient((r) async {
        expect(r.url.host, 'pomo.test');
        if (r.url.path == '/') {
          expect(r.url.queryParameters['keyword'], '奥本海默');
          return page(
            '<a href="/1">推广</a><a href="https://other.test/2"><h3>错误</h3></a><a href="/218"><img src="https://img.test/a"><h3>奥本海默</h3></a>',
          );
        }
        expect(r.url.path, '/218');
        return page(
          '<body><script>const url="https://pan.quark.cn/s/sample";</script><a data-url="https://pan.quark.cn/s/sample">分享</a></body>',
        );
      }),
    );
    addTearDown(catalog.close);
    expect(source.isCloudCatalog, isTrue);
    expect(await catalog.probe(source), isTrue);
    final film = (await catalog.browse(source, '奥本海默', 1)).videos.single;
    expect(film.poster, 'https://img.test/a');
    expect(await catalog.shares(film), hasLength(1));
  });
}
