import 'dart:convert';

import 'package:cozytv/engine/cloud_index.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/quark_share.dart';
import 'package:cozytv/ui/watch.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  final calls = <String>[];
  setUp(calls.clear);
  CozyQuarkShare fixture({
    bool denied = false,
    bool changed = false,
    bool shortHd = false,
  }) {
    var generation = 0;
    final client = CozyQuarkShare(
      parseCozyCloudShare('https://pan.quark.cn/s/demo')!,
      session: () => 'test-session',
      client: MockClient((request) async {
        final action = request.url.pathSegments.last;
        final query = request.url.queryParameters;
        calls.add(action);
        http.Response ok(Map data) =>
            http.Response(jsonEncode({'code': 0, 'data': data}), 200);
        switch (action) {
          case 'token':
            generation++;
            return ok({'stoken': 's$generation'});
          case 'detail':
            expect(query['stoken'], 's$generation');
            expect(query['pdir_fid'], 'folder');
            expect(query['_page'], '2');
            return ok({
              'list': [
                {
                  'fid': changed && generation > 1 ? 'replacement' : 'movie',
                  'file_name': '4K.mp4',
                  'share_fid_token': 'f$generation',
                  'video_info': {'duration_ms': '7200000'},
                },
              ],
            });
          case 'download':
            final body = jsonDecode(request.body);
            expect(body['stoken'], 's$generation');
            expect(body['fids'], ['movie']);
            expect(body['fids_token'], ['f$generation']);
            return http.Response('{"code":321,"message":"secret"}', 403);
          case 'video_preview':
            expect(query['fid'], 'movie');
            expect(query['fid_token'], 'f$generation');
            expect(query['stoken'], 's$generation');
            if (generation == 1 || denied) {
              return http.Response('{"code":"41020","message":"secret"}', 403);
            }
            return ok({
              'video_list': [
                {
                  'fid': 'other',
                  'video_info': {
                    'height': 4320,
                    'url': 'https://video-play-a.drive.quark.cn/other',
                  },
                },
                {
                  'video_info': {
                    'accessible': 0,
                    'height': 2160,
                    'url': 'https://video-play-a.drive.quark.cn/denied',
                  },
                },
                for (final height in [720, 1080])
                  {
                    'video_info': {
                      'height': height,
                      if (shortHd) 'duration': height == 720 ? 7200 : 121,
                      'url': 'https://video-play-a.drive.quark.cn/$height',
                    },
                  },
              ],
            });
          default:
            fail(action);
        }
      }),
    );
    addTearDown(client.close);
    return client;
  }

  test(
    '41020 renews both tokens on the same page and keeps the original failure',
    () async {
      final drive = fixture();
      final file = (await drive.list(folder: 'folder', page: 2)).files.single;
      final media = await drive.playback(file);
      expect(calls, [
        'token',
        'detail',
        'download',
        'video_preview',
        'token',
        'detail',
        'download',
        'video_preview',
      ]);
      expect(media.kind, CozyPlaybackKind.sharePreview);
      expect(media.url.path, '/1080');
      expect(media.renditions.keys, ['720p', '1080p']);
      final lower = media.rendition('720p');
      expect(lower.originalIssue, contains('321'));
      expect(lower.originalIssue, isNot(contains('secret')));
      expect(lower.sourceDuration, const Duration(hours: 2));
      calls.clear();
      await drive.preview(file);
      expect(calls, ['video_preview']);
    },
  );

  test(
    'a longer permitted rendition wins over a high resolution sample',
    () async {
      final drive = fixture(shortHd: true);
      final file = (await drive.list(folder: 'folder', page: 2)).files.single;
      final media = await drive.playback(file);
      expect(media.url.path, '/720');
      expect(media.rendition('1080p').url.path, '/1080');
    },
  );

  test(
    'persistent refusal stops after one refresh with both statuses',
    () async {
      final drive = fixture(denied: true);
      final file = (await drive.list(folder: 'folder', page: 2)).files.single;
      await expectLater(
        drive.playback(file),
        throwsA(
          isA<QuarkShareError>()
              .having((e) => e.code, 'code', 41020)
              .having(
                (e) => e.message,
                'message',
                allOf(
                  contains('321'),
                  contains('41020'),
                  isNot(contains('secret')),
                ),
              ),
        ),
      );
      expect(calls.where((c) => c == 'video_preview').length, 2);
    },
  );

  test(
    'refresh does not switch to a different file with the same name',
    () async {
      final drive = fixture(changed: true);
      final file = (await drive.list(folder: 'folder', page: 2)).files.single;
      await expectLater(
        drive.playback(file),
        throwsA(
          isA<QuarkShareError>().having(
            (e) => e.message,
            'message',
            contains('目录已变化'),
          ),
        ),
      );
      expect(calls.last, 'detail');
    },
  );

  test('a short duration alone cannot prove that a preview is truncated', () {
    const short = Duration(seconds: 121);
    const long = Duration(hours: 2);
    expect(previewWarning(short, null), contains('可能只是片段'));
    expect(previewWarning(short, long), contains('02:01，文件时长 2:00:00'));
    expect(previewWarning(short, short), isNull);
    expect(previewWarning(Duration.zero, long), isNull);
    expect(previewWarning(long, null), isNull);
  });
}
