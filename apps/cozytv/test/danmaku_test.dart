import 'dart:convert';

import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/engine/media_probe.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('only real HLS video resolutions appear as switchable options', () {
    final qualities = parseCozyHlsQualities('''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=128000
sound.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=1800000,RESOLUTION=1280x720
720.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=3600000,RESOLUTION=1920x1080
1080.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080
1080-b.m3u8
''');
    expect(qualities, [
      (height: 1080, bitrate: 4000000),
      (height: 720, bitrate: 1800000),
    ]);
  });

  test(
    'loads the exact episode via a compatible provider and normalizes comments',
    () async {
      final client = CozyDanmakuClient(
        client: MockClient((request) async {
          if (request.url.path.endsWith('/episodes')) {
            expect(request.url.path, '/my/api/v2/search/episodes');
            expect(request.url.queryParameters, {
              'anime': '测试影片',
              'episode': '4',
            });
            return http.Response.bytes(
              utf8.encode(
                jsonEncode({
                  'animes': [
                    {
                      'animeTitle': '测试影片',
                      'episodes': [
                        {'episodeId': 123},
                      ],
                    },
                    {
                      'animeTitle': '测试影片续集',
                      'episodes': [
                        {'episodeId': 456},
                      ],
                    },
                  ],
                }),
              ),
              200,
            );
          }
          expect(request.url.path, '/my/api/v2/comment/123');
          return http.Response.bytes(
            utf8.encode(
              '{"comments":[{"p":"12.5,1,123","m":"你好"},{"p":"1,1,123","m":" 开始 "},{"p":"NaN","m":"忽略"}]}',
            ),
            200,
          );
        }),
      );
      addTearDown(client.close);
      final comments = await client.search(
        Uri.parse('https://service.test/my/api/v2'),
        '测试影片',
        '第04集',
      );
      expect(comments, [
        (milliseconds: 1000, text: '开始'),
        (milliseconds: 12500, text: '你好'),
      ]);
      expect(parseCozyDanmaku('<i><d p="2.3,1,25">XML</d></i>').single, (
        milliseconds: 2300,
        text: 'XML',
      ));
    },
  );
}
