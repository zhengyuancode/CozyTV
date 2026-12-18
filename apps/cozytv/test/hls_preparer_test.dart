import 'dart:io';

import 'package:cozytv/engine/hls_preparer.dart';
import 'package:cozytv/engine/models.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'an unavailable high rendition leaves the lower one selectable',
    () async {
      final client = MockClient((request) async {
        switch (request.url.path) {
          case '/master':
            return http.Response(
              '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=800000,RESOLUTION=640x360\nlow.m3u8\n#EXT-X-STREAM-INF:BANDWIDTH=4000000,RESOLUTION=1920x1080\nhigh.m3u8\n',
              200,
            );
          case '/low.m3u8':
            return http.Response('#EXTM3U\n#EXTINF:2,\nclip.ts', 200);
          case '/clip.ts':
            return http.Response.bytes([0x47, ...List.filled(187, 0)], 206);
          default:
            return http.Response('', 404);
        }
      });
      addTearDown(client.close);
      final preparer = CozyHlsPreparer(client: client);
      addTearDown(preparer.close);
      final media = CozyPlayback(Uri.parse('https://cdn.test/master'));
      var low = 0;
      final automatic = await preparer.prepare(media);
      expect(automatic.fallbackBitrate,800000);
      await automatic.close();
      await expectLater(
        preparer.prepare(
          media,
          bitrate:4000000,
          onQualities: (options) {
            low = options.last.bitrate;
          },
        ),
        throwsStateError,
      );
      expect(low, 800000);
      final prepared = await preparer.prepare(media, bitrate: low);
      expect(prepared.qualities.last.height, 360);
      await prepared.close();
    },
  );

  test('dead sibling CDN is repaired only after MPEG-TS confirmation; file is deleted', () async {
    final playlist =
        '#EXTM3U\n#EXTINF:2,\nhttps://dead.publisher.test/path/part.jpeg\n#EXT-X-ENDLIST\n';
    final client = MockClient((request) async {
      if (request.url.host == 'dead.publisher.test') {
        throw const SocketException('Failed host lookup');
      }
      if (request.url.path.endsWith('part.jpeg')) {
        return http.Response.bytes([
          0xff,
          0xd8,
          0xff,
          ...List.generate(188 * 5, (i) => i % 188 == 0 ? 0x47 : 0),
        ], 206);
      }
      return http.Response(playlist, 200);
    });
    addTearDown(client.close);
    final prepared = await CozyHlsPreparer(client: client).prepare(
      CozyPlayback(
        Uri.parse('https://video.publisher.test/path/index.m3u8'),
        kind: CozyPlaybackKind.sharePreview,
        danmaku: Uri.parse('https://video.publisher.test/comments.xml'),
      ),
    );
    expect(prepared.repaired, isTrue);
    expect(prepared.media.kind, CozyPlaybackKind.sharePreview);
    expect(prepared.media.danmaku?.path, '/comments.xml');
    final file = File.fromUri(prepared.media.url);
    expect(
      await file.readAsString(),
      contains('https://video.publisher.test/path/part.jpeg'),
    );
    await prepared.close();
    expect(await file.exists(), isFalse);
  });

  test(
    'different publishers and unverifiable mirrors never get rewritten',
    () async {
      expect(
        canMirrorHlsHost(
          Uri.parse('https://a.publisher.test/x'),
          Uri.parse('https://cdn.other.test/x'),
        ),
        isFalse,
      );
      final client = MockClient((r) async {
        if (r.url.host == 'dead.publisher.test') {
          throw const SocketException('offline');
        }
        if (r.url.path.endsWith('.jpeg')) {
          return http.Response.bytes([0xff, 0xd8, 0xff, 0], 200);
        }
        return http.Response(
          '#EXTM3U\nhttps://dead.publisher.test/x.jpeg\n#EXT-X-ENDLIST',
          200,
        );
      });
      addTearDown(client.close);
      await expectLater(
        CozyHlsPreparer(client: client).prepare(
          CozyPlayback(Uri.parse('https://a.publisher.test/index.m3u8')),
        ),
        throwsA(isA<Exception>()),
      );
    },
  );

  test('relative key and segment URLs become absolute while byte ranges and query stay', () {
    final text = rewriteCozyHls(
      '#EXTM3U\n#EXT-X-KEY:METHOD=AES-128,URI="key.bin?token=x"\n#EXT-X-BYTERANGE:188@0\nhttps://dead.publisher.test/clip.jpeg?t=1\n#EXT-X-ENDLIST',
      Uri.parse('https://video.publisher.test/dir/index.m3u8'),
      'dead.publisher.test',
    );
    expect(
      text,
      contains('URI="https://video.publisher.test/dir/key.bin?token=x"'),
    );
    expect(text, contains('https://video.publisher.test/clip.jpeg?t=1'));
    expect(text, contains('#EXT-X-BYTERANGE:188@0'));
  });
}
