import 'dart:io';

import 'package:cozytv/engine/media_probe.dart';
import 'package:cozytv/engine/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('range probe recognizes AVI and QuickTime but rejects WAV', () async {
    for (final header in [
      'RIFF1234AVI ',
      '1234moov',
      '1234mdat',
      'RIFF1234WAVE',
    ]) {
      final client = MockClient(
        (_) async => http.Response(
          header,
          206,
          headers: {'content-range': 'bytes 0-${header.length - 1}/99999'},
        ),
      );
      addTearDown(client.close);
      final probe = CozyMediaProbe(client: client);
      final check = probe.check(
        CozyPlayback(Uri.https('cdn.test', '/file')),
        requireFileRange: true,
      );
      if (header.endsWith('WAVE')) {
        await expectLater(check, throwsFormatException);
      } else {
        expect(await check, isEmpty);
      }
    }
  });

  test(
    'probe follows highest bitrate or selected variant even when listed last',
    () async {
      final urls = <String>[];
      final client = MockClient((r) async {
        urls.add(r.url.path);
        if (r.url.path == '/master') {
          return http.Response('''
#EXTM3U
#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360
360.m3u8
#EXT-X-STREAM-INF:AVERAGE-BANDWIDTH=3100000, BANDWIDTH=4000000, RESOLUTION=1920X1080
1080.m3u8
''', 200);
        }
        if (r.url.path.endsWith('.m3u8')) {
          return http.Response('#EXTM3U\n#EXTINF:2,\nclip.ts', 200);
        }
        return http.Response.bytes([0x47, ...List.filled(187, 0)], 206);
      });
      addTearDown(client.close);
      final probe = CozyMediaProbe(client: client);
      final playback = CozyPlayback(Uri.parse('https://cdn.test/master'));
      expect(await probe.check(playback), [
        (height: 1080, bitrate: 4000000),
        (height: 360, bitrate: 800000),
      ]);
      expect(urls[1], '/1080.m3u8');
      urls.clear();
      await probe.check(playback, bitrate: 800000);
      expect(urls[1], '/360.m3u8');
    },
  );
  test(
    'HLS disguised as jpeg follows relative segment and keeps playback headers',
    () async {
      final urls = <String>[];
      final client = MockClient((request) async {
        urls.add(request.url.toString());
        expect(request.headers['Referer'], 'https://site.test/');
        return request.url.path.endsWith('index.jpeg')
            ? http.Response('#EXTM3U\n#EXTINF:2,\nsegment.jpeg', 200)
            : http.Response.bytes([0x47, ...List.filled(187, 0)], 206);
      });
      final probe = CozyMediaProbe(client: client);
      addTearDown(client.close);
      await probe.check(
        CozyPlayback(
          Uri.parse('https://cdn.test/movie/index.jpeg'),
          headers: {'Referer': 'https://site.test/'},
        ),
      );
      expect(urls, [
        'https://cdn.test/movie/index.jpeg',
        'https://cdn.test/movie/segment.jpeg',
      ]);
    },
  );

  test(
    'reachable manifest with unavailable segment fails with fragment host',
    () async {
      final client = MockClient((request) async {
        if (request.url.host == 'manifest.test') {
          return http.Response(
            '#EXTM3U\n#EXTINF:2,\nhttps://dead.test/segment.jpeg',
            200,
          );
        }
        throw const SocketException('Failed host lookup');
      });
      final probe = CozyMediaProbe(client: client);
      addTearDown(client.close);
      await expectLater(
        probe.check(
          CozyPlayback(Uri.parse('https://manifest.test/index.m3u8')),
        ),
        throwsA(
          predicate(
            (e) =>
                e.toString().contains('视频分片') &&
                e.toString().contains('dead.test'),
          ),
        ),
      );
    },
  );

  test(
    'empty playlist, actual picture and HTML error are not playable',
    () async {
      for (final body in [
        <int>[0xff, 0xd8, 0xff, 0x00],
        '#EXTM3U\n'.codeUnits,
        '<html>blocked</html>'.codeUnits,
      ]) {
        final client = MockClient((_) async => http.Response.bytes(body, 200));
        final probe = CozyMediaProbe(client: client);
        addTearDown(client.close);
        await expectLater(
          probe.check(CozyPlayback(Uri.parse('https://cdn.test/a.jpeg'))),
          throwsFormatException,
        );
      }
    },
  );

  test(
    'master playlists and redirects resolve against final manifest URL',
    () async {
      final urls = <String>[];
      final client = MockClient((r) async {
        urls.add(r.url.toString());
        if (r.url.path == '/start') {
          return http.Response(
            '',
            302,
            headers: {'location': 'https://other.test/dir/master'},
          );
        }
        if (r.url.host == 'other.test') {
          expect(r.headers['Authorization'], isNull);
        }
        if (r.url.path.endsWith('/master')) {
          return http.Response(
            '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=100\nchild.m3u8',
            200,
          );
        }
        if (r.url.path.endsWith('child.m3u8')) {
          return http.Response('#EXTM3U\n#EXTINF:2,\nclip.ts', 200);
        }
        return http.Response.bytes([0x47, ...List.filled(187, 0)], 200);
      });
      addTearDown(client.close);
      await CozyMediaProbe(client: client).check(
        CozyPlayback(
          Uri.parse('https://origin.test/start'),
          headers: {'Authorization': 'secret'},
        ),
      );
      expect(urls.last, 'https://other.test/dir/clip.ts');
    },
  );
}
