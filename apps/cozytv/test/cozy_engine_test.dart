import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/models.dart';

void main() {
  test(
    'imports supported and unsupported sources without executing plugins',
    () async {
      final engine = CozyHttpEngine(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'sites': [
                {
                  'key': 'json',
                  'name': 'JSON',
                  'type': 1,
                  'api': 'https://example.com/api',
                },
                {'key': 'spider', 'type': 3, 'api': 'csp_plugin'},
              ],
            }),
            200,
          ),
        ),
      );
      addTearDown(engine.close);
      final sources = await engine.importSources(
        Uri.parse('https://example.com/config.json'),
      );
      expect(sources.first.supported, isTrue);
      expect(sources.last.supported, isFalse);
      await expectLater(engine.browse(sources.last), throwsUnsupportedError);
    },
  );
  test(
    'preserves API authentication query and encodes search and paging',
    () async {
      final engine = CozyHttpEngine(
        client: MockClient((request) async {
          expect(request.url.queryParameters, {
            'token': 'test',
            'ac': 'detail',
            'pg': '2',
            'wd': '中文 & movie',
          });
          return http.Response(
            jsonEncode({
              'list': [
                {'vod_id': 7, 'vod_name': 'Movie'},
              ],
              'pagecount': '3',
            }),
            200,
          );
        }),
      );
      addTearDown(engine.close);
      final result = await engine.browse(
        CozySource(
          id: 'a',
          name: 'A',
          api: Uri.parse('https://example.com/api?token=test'),
        ),
        query: '中文 & movie',
        page: 2,
      );
      expect(result.videos.single.id, '7');
      expect(result.pages, 3);
    },
  );
  test('parses grouped episodes and keeps dollar signs in media URLs', () {
    final video = CozyVideo.fromJson({
      'vod_id': 1,
      'vod_name': 'Movie',
      'vod_content': '<p>Intro</p>',
      'vod_play_from': r'HLS$$$MP4',
      'vod_play_url': r'E1$https://example.com/a.m3u8?token=a$b#bad$javascript:alert(1)$$$E2$https://example.com/b.mp4',
    });
    expect(video.lines.length, 2);
    expect(video.lines.first.episodes.single.url.query, r'token=a$b');
    expect(video.description, 'Intro');
    expect(CozyVideo.fromJson({'vod_play_url': ''}).lines, isEmpty);
  });
  test(
    'rejects webpage routes rather than pretending a parse result is playable',
    () {
      final engine = CozyHttpEngine();
      addTearDown(engine.close);
      expect(
        () => engine.resolve(
          CozyEpisode('web', Uri.parse('https://example.com/watch/123')),
        ),
        throwsUnsupportedError,
      );
      expect(
        engine
            .resolve(
              CozyEpisode('HLS', Uri.parse('https://example.com/a.m3u8?t=1')),
            )
            .url
            .host,
        'example.com',
      );
    },
  );
  test('surfaces HTTP and malformed JSON errors', () async {
    final failure = CozyHttpEngine(
      client: MockClient((_) async => http.Response('unavailable', 503)),
    );
    final malformed = CozyHttpEngine(
      client: MockClient((_) async => http.Response('[]', 200)),
    );
    addTearDown(failure.close);
    addTearDown(malformed.close);
    final uri = Uri.parse('https://example.com/config');
    await expectLater(failure.importSources(uri), throwsException);
    await expectLater(malformed.importSources(uri), throwsFormatException);
  });
  test('source serialization retains compatibility type', () {
    final source = CozySource(
      id: 'a',
      name: 'A',
      api: Uri.parse('https://example.com/api'),
    );
    final restored = CozySource.fromJson(source.toJson());
    expect(restored.api, source.api);
    expect(restored.supported, isTrue);
  });
  test(
    'type 0 XML uses videolist for search and detail and parses CDATA episodes',
    () async {
      var calls = 0;
      final engine = CozyHttpEngine(
        client: MockClient((request) async {
          expect(request.url.queryParameters['ac'], 'videolist');
          if (calls++ == 0) {
            expect(request.url.queryParameters['wd'], '电影');
            expect(request.url.queryParameters['pg'], '2');
          } else {
            expect(request.url.queryParameters['ids'], '42');
          }
          return http.Response(
            r"""
        <rss><list pagecount="3"><video><id>42</id><name><![CDATA[电影]]></name>
        <des><![CDATA[<p>简介</p>]]></des><dl>
        <dd flag="HLS"><![CDATA[第1集$https://cdn.example/a.m3u8#第2集$https://cdn.example/b.m3u8]]></dd>
        </dl></video></list></rss>
      """,
            200,
            headers: {'content-type': 'application/xml; charset=utf-8'},
          );
        }),
      );
      addTearDown(engine.close);
      final source = CozySource(
        id: 'xml',
        name: 'XML',
        api: Uri.parse('https://example.com/api'),
        type: 0,
      );
      final page = await engine.browse(source, query: '电影', page: 2);
      expect(page.pages, 3);
      final detail = await engine.detail(source, page.videos.single.id);
      expect(detail.description, '简介');
      expect(detail.lines.single.episodes, hasLength(2));
      expect(
        engine.resolve(detail.lines.single.episodes.first).url.path,
        '/a.m3u8',
      );
    },
  );
}
