import 'dart:convert';

import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/engine/media_probe.dart';
import 'package:cozytv/engine/source_checker.dart';
import 'package:cozytv/engine/source_discovery.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('MoonTV resolves a search-only source and samples another line before another episode', () async {
    final paths = <String>[];
    final engine = CozyHttpEngine(
      client: MockClient((r) async {
        final params = r.url.queryParameters;
        if (!params.containsKey('wd') && !params.containsKey('ids')) {
          return http.Response('{"list":[]}', 200);
        }
        return http.Response(
          jsonEncode({
            'list': [
              {
                'vod_id': '99',
                'vod_name': 'Test',
                'vod_play_url': r'1$https://test.invalid/bad#2$https://test.invalid/bad2#3$https://test.invalid/bad3$$$1$https://test.invalid/good',
              },
            ],
          }),
          200,
        );
      }),
    );
    addTearDown(engine.close);
    final service = CozySourceDiscovery(
      engine: engine,
      client: MockClient(
        (_) async => http.Response(
          jsonEncode({
            'api_site': {
              'a': {
                'name': 'Test',
                'api': 'https://example.org/api.php/provide/vod',
              },
              'bad': {'api': 'file:///bad'},
              'duplicate': {'api': 'https://example.org/'},
            },
          }),
          200,
        ),
      ),
      checker: CozySourceChecker(
        engine: engine,
        client: MockClient((r) async {
          paths.add(r.url.path);
          return r.url.path == '/good'
              ? http.Response.bytes([0, 0, 0, 32, 102, 116, 121, 112], 206)
              : http.Response('', 404);
        }),
      ),
    );
    addTearDown(service.close);
    final report = await service.discover([Uri.parse(cozyApiRepository)]);
    expect(paths, ['/bad', '/good']);
    expect(report.accepted.single.api.path, '/api.php/provide/vod/');
    expect(report.duplicates, 1);
  });
  test(
    'detail comments reach direct playback and mixed JSON formats are decoded',
    () async {
      final engine = CozyHttpEngine();
      addTearDown(engine.close);
      final video = CozyVideo.fromJson({
        'vod_play_url': r'HD$https://test.invalid/movie',
        'danmu': {'url': 'https://test.invalid/comments'},
      });
      final result = await engine.play(
        CozySource(id: 'x', name: 'X', api: Uri.parse('https://example.org')),
        video.lines.single.episodes.single,
      );
      expect(result.danmaku?.path, '/comments');
      expect(sourceDanmaku({'danmu': 'file:///secret'}), isNull);
      expect(
        parseCozyDanmaku(
          '{"data":[[2,1,0,"user","hi"],{"time":1,"text":"first"}]}',
        ).map((c) => c.text),
        ['first', 'hi'],
      );
    },
  );
  test('video bitrate variants without resolution exclude audio', () {
    expect(
      parseCozyHlsQualities('''#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=90000,CODECS="mp4a.40.2"
sound.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2000000,CODECS="avc1.4d001f,mp4a.40.2"
video.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1000000,CODECS="avc1.4d001f"
low.m3u8
''').map((q) => q.bitrate),
      [2000000, 1000000],
    );
  });
}
