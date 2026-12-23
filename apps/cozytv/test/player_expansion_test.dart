import 'dart:convert';

import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/engine/media_probe.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/ui/buffering_indicator.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('average original rate scales with playback speed and ignores unknown durations', () {
    expect(cozyOriginalRate(6000000, const Duration(seconds: 10), 1.5), 900000);
    expect(cozyOriginalRate(6000000, Duration.zero, 1), isNull);
    expect(cozyOriginalRate(null, const Duration(seconds: 10), 1), isNull);
  });

  testWidgets('speed updates only while the spinner is mounted', (
    tester,
  ) async {
    var samples = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: Center(
          child: CozyBufferingIndicator(
            sample: () async => ++samples == 1 ? null : 1572864,
          ),
        ),
      ),
    );
    expect(find.text('↓ — KB/s'), findsOneWidget);
    await tester.pump(const Duration(milliseconds: 801));
    await tester.pump();
    expect(find.text('↓ 1.50 MB/s'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
    await tester.pump(const Duration(seconds: 2));
    expect(samples, 2);
    expect(cozyRateLabel(0), '0 B/s');
    expect(cozyRateLabel(double.nan), '— KB/s');
    expect(cozyRateLabel(2048), '2.0 KB/s');
  });

  test(
    'unlabelled HLS variants expose bitrate without inventing a resolution',
    () {
      expect(
        parseCozyHlsQualities('''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=500000,CODECS="mp4a.40.2"
audio.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=800000
low.m3u8
#EXT-X-STREAM-INF:BANDWIDTH=2400000
high.m3u8
'''),
        [(height: 0, bitrate: 2400000), (height: 0, bitrate: 800000)],
      );
    },
  );

  test(
    'structured versions preserve embedded comments after a quality change',
    () async {
      final engine = CozyHttpEngine(
        client: MockClient(
          (r) async => http.Response(
            jsonEncode({
              'url': [
                {'quality': 'HD', 'url': 'https://a.test/1'},
                {'label': 'SD', 'url': 'https://a.test/2'},
                {'label': 'invalid', 'url': 'file:///secret'},
                {'label': 'external', 'url': 'https://b.test/3'},
              ],
              'header': {'Referer': 'https://a.test/'},
              'danmu': {
                'comments': [
                  {'time': 1.2, 'content': 'Hello'},
                ],
              },
            }),
            200,
          ),
        ),
      );
      addTearDown(engine.close);
      final result = await engine.play(
        CozySource(
          id: 't4',
          name: 't4',
          type: 4,
          api: Uri.parse('https://a.test/t4'),
        ),
        CozyEpisode('1', Uri.parse('key:123'), script: true),
      );
      expect(result.renditions.keys, ['HD', 'SD']);
      final sd = result.rendition('SD');
      expect(sd.url.path, '/2');
      expect(parseCozyDanmaku(sd.inlineDanmaku!).single, (
        milliseconds: 1200,
        text: 'Hello',
      ));
    },
  );

  test('search the second Bili catalog after failure without uploading episode names', () async {
    final client = CozyDanmakuClient(
      client: MockClient((r) async {
        expect(r.url.toString(), isNot(contains('mkv')));
        if (r.url.queryParameters['search_type'] == 'media_ft') {
          return http.Response('offline', 503);
        }
        if (r.url.path.endsWith('/season')) {
          return http.Response(
            '{"result":{"episodes":[{"title":"2","cid":23}]}}',
            200,
          );
        }
        if (r.url.host == 'comment.bilibili.com') {
          return http.Response('<i><d p="0">ok</d></i>', 200);
        }
        return http.Response(
          '{"code":0,"data":{"result":[{"title":"Film","season_id":1}]}}',
          200,
        );
      }),
    );
    addTearDown(client.close);
    expect(
      (await client.online('Film', 'Film.S01E02.1080p.mkv')).single.text,
      'ok',
    );
  });
}
