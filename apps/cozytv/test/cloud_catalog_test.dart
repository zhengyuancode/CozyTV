import 'dart:convert';

import 'package:cozytv/engine/cloud_catalog.dart';
import 'package:cozytv/engine/cloud_index.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const woggList = '''
<div class="module-search-item">
  <a class="video-serial" href="/index.php/voddetail/1.html" title="奥本海默"></a>
</div>
<a href="https://external.example/voddetail/2.html" title="站外条目"></a>
''';
const detail = r'''
<main>
 <p><a href="https://pan.quark.cn/s/item">夸克线路</a> 提取码：Ab12</p>
 <p><a href="https://pan.quark.cn/s/item">重复线路</a></p>
 <script>const link = "https:\/\/www.alipan.com\/s\/aliyun";</script>
 <p><a data-url="https://drive.uc.cn/s/uc12">UC</a></p>
 <p><a href="https://pan.baidu.com/s/1baidu?pwd=DB12">百度</a></p>
</main>
''';

void main() {
  test('new catalogs join search and matching imported URLs are deduplicated', () async {
    final catalog = CozyCloudCatalog(
      client: MockClient((request) async {
        expect(request.headers['cookie'], isNull);
        expect(request.headers['authorization'], isNull);
        if (request.url.path.contains('search')) {
          expect(request.url.pathSegments.last, '奥本海默.html');
          return http.Response.bytes(
            utf8.encode(
              '<a href="/index.php/vod/detail/id/99.html" title="奥本海默">影片</a>',
            ),
            200,
          );
        }
        expect(request.url.path, '/index.php/vod/detail/id/99.html');
        return http.Response.bytes(utf8.encode(detail), 200);
      }),
    );
    addTearDown(catalog.close);
    for (final (name, adapter) in [
      ('八零', 'csp_PanWebShare'),
      ('花卷', 'csp_PanWebShareHJ'),
    ]) {
      final source = CozyCloudCatalog.sources.singleWhere(
        (source) => source.name == name,
      );
      expect(source.supported, isTrue);
      final imported = CozyCloudCatalog.fromTvbox({
        'type': 3,
        'api': adapter,
        'name': name,
        'ext': {
          'site': [source.api.toString()],
        },
      }, Uri.parse(cozyCatalogRepository)).single;
      expect(catalog.isBundledMirror(imported), isTrue);
      expect(await catalog.probe(imported), isTrue);
      final page = await catalog.browse(source, '奥本海默', 1);
      expect((await catalog.shares(page.videos.single)).length, 4);
    }
  });

  test('catalog update uses GitHub API on CDN failure and saves only proven mirrors', () async {
    final visited = <String>[];
    final catalog = CozyCloudCatalog(
      client: MockClient((request) async {
        final uri = request.url;
        visited.add(uri.host);
        if (uri.host == 'raw.githubusercontent.com') {
          throw http.ClientException('offline');
        }
        if (uri.host == 'api.github.com') {
          expect(request.headers['accept'], 'application/vnd.github.raw+json');
          expect(uri.queryParameters['ref'], 'master');
          return http.Response.bytes(
            utf8.encode(
              jsonEncode({
                'sites': [
                  {
                    'key': '花卷',
                    'type': 3,
                    'api': 'csp_PanWebShareHJ',
                    'ext': {
                      'site': ['https://bad.example', 'https://new.example'],
                    },
                  },
                  {
                    'key': '八零',
                    'type': 3,
                    'api': 'csp_PanWebShare',
                    'ext': {
                      'site': [
                        'https://denied.example',
                        'https://ogkk.nxog.eu.org',
                      ],
                    },
                  },
                ],
              }),
            ),
            200,
          );
        }
        final result = uri.path.endsWith('/1.html')
            ? (uri.host == 'bad.example' ? '没有分享' : detail)
            : woggList;
        return http.Response.bytes(utf8.encode(result), 200);
      }),
    );
    addTearDown(catalog.close);
    await catalog.update();
    expect(visited, contains('bad.example'));
    expect(visited, isNot(contains('denied.example')));
    expect(catalog.snapshot, contains('new.example'));
    expect(catalog.snapshot, isNot(contains('bad.example')));
    final huajuan = CozyCloudCatalog.sources.singleWhere(
      (source) => source.name == '花卷',
    );
    expect(catalog.addressFor(huajuan).host, 'new.example');
  });
  test(
    'WoGG aliases, string extensions and mixed mirror formats are normalized',
    () {
      final manifest = Uri.https('config.example', '/test');
      for (final ext in [
        {'site': 'https://one.example'},
        {
          'siteUrl': ['https://one.example/', 'https://one.example'],
        },
        '{"siteUrl":"https://one.example"}',
        r'./lib/token.json$$$https://one.example/$$$proxy',
        'https://one.example/',
      ]) {
        final source = CozyCloudCatalog.fromTvbox({
          'type': '3',
          'api': 'csp_WoGG',
          'ext': ext,
        }, manifest).single;
        expect(source.api.host, 'one.example');
        expect(source.ext, 'cozytv:catalog:wogg');
      }
      expect(
        CozyCloudCatalog.fromTvbox({
          'type': 3,
          'api': 'csp_PanWebShare',
          'ext': {
            'site': [
              'https://one.example',
              'https://127.0.0.1',
              'http://bad.example',
            ],
            'siteUrl': 'https://two.example',
          },
        }, manifest).map((s) => s.api.host),
        ['one.example', 'two.example'],
      );
    },
  );

  test(
    'copy controls preserve embedded links and their individual passcodes',
    () async {
      final catalog = CozyCloudCatalog(
        client: MockClient(
          (request) async => http.Response.bytes(
            utf8.encode(
              request.url.path.endsWith('/1.html')
                  ? '<a href="#" data-clipboard-text="链接 https://pan.quark.cn/s/a 提取码：Ab12">复制</a>'
                        '<button data-link="https://www.alipan.com/s/b?pwd=Cd34">另一条</button>'
                  : woggList,
            ),
            200,
          ),
        ),
      );
      addTearDown(catalog.close);
      final page = await catalog.browse(
        CozyCloudCatalog.sources.first,
        '奥本海默',
        1,
      );
      final shares = await catalog.shares(page.videos.single);
      expect(shares.map((share) => share.code), ['Ab12', 'Cd34']);
    },
  );
  test(
    'catalog search opens same-site detail and parses supported shares',
    () async {
      final catalog = CozyCloudCatalog(
        client: MockClient((request) async {
          expect(request.followRedirects, isFalse);
          return http.Response(
            request.url.path.endsWith('/1.html') ? detail : woggList,
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }),
      );
      addTearDown(catalog.close);
      final result = await catalog.browse(
        CozyCloudCatalog.sources.first,
        '奥本海默',
        1,
      );
      expect(result.videos.map((video) => video.title), ['奥本海默']);
      final shares = await catalog.shares(result.videos.single);
      expect(shares.map((share) => share.provider), [
        CozyCloudProvider.quark,
        CozyCloudProvider.uc,
        CozyCloudProvider.baidu,
        CozyCloudProvider.alipan,
      ]);
      expect(shares.first.code, 'Ab12');
      expect(shares[2].code, 'DB12');
    },
  );

  test(
    'an update persists only a mirror with search and cloud shares',
    () async {
      var mirror = 'https://verified.example';
      var healthy = true;
      final visited = <String>[];
      final catalog = CozyCloudCatalog(
        client: MockClient((request) async {
          final url = request.url;
          visited.add(url.host);
          final String body;
          if (url.host == 'raw.githubusercontent.com') {
            body = jsonEncode({
              'sites': [
                {
                  'type': 3,
                  'api': 'csp_Wogg',
                  'key': '玩偶',
                  'ext': {
                    'site': [
                      'http://ignored.example',
                      'https://127.0.0.1',
                      mirror,
                    ],
                  },
                },
              ],
            });
          } else if (url.path.endsWith('/1.html')) {
            body = healthy ? detail : '<main>登录后查看详情</main>';
          } else {
            body = woggList;
          }
          return http.Response(
            body,
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }),
      );
      addTearDown(catalog.close);
      final reports = await catalog.update();
      expect(reports.first.status, contains('已更新目录地址'));
      expect(catalog.due, isFalse);
      expect(catalog.snapshot, contains('verified.example'));
      expect(visited, isNot(contains('ignored.example')));
      expect(visited, isNot(contains('127.0.0.1')));

      mirror = 'https://broken.example';
      healthy = false;
      await catalog.update();
      expect(catalog.snapshot, contains('verified.example'));
      expect(catalog.snapshot, isNot(contains('broken.example')));

      final reopened = CozyCloudCatalog(
        client: MockClient((request) async {
          expect(request.url.host, 'verified.example');
          return http.Response(
            woggList,
            200,
            headers: {'content-type': 'text/html; charset=utf-8'},
          );
        }),
      )..restore(catalog.snapshot);
      addTearDown(reopened.close);
      expect(reopened.due, isFalse);
      expect(
        (await reopened.browse(
          CozyCloudCatalog.sources.first,
          '奥本海默',
          1,
        )).videos,
        hasLength(1),
      );
    },
  );
}
