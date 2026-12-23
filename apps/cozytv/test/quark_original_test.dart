import 'dart:convert';

import 'package:cozytv/engine/cloud_index.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/quark_share.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _file = (
  id: 'movie',
  token: 'file-token',
  name: 'test.mkv',
  folder: false,
);
const _original = 'https://dl-c-zb-u.drive.quark.cn/movie';
const _preview = 'https://video-play-a.drive.quark.cn/preview.m3u8';

void main() {
  final calls = <String>[];
  setUp(calls.clear);
  CozyQuarkShare fixture({
    int status = 200,
    String? downloadError,
    String address = _original,
    String fid = 'movie',
    http.Response? media,
    bool loggedIn = true,
    String? container,
  }) {
    final drive = CozyQuarkShare(
      parseCozyCloudShare('https://pan.quark.cn/s/share')!,
      session: () => loggedIn ? 'test-login' : null,
      client: MockClient((request) async {
        final action = request.url.pathSegments.last;
        calls.add(action);
        expect(request.followRedirects, isFalse);
        if (request.url.host.startsWith('dl-')) {
          expect(request.headers['cookie'], isNull);
          expect(request.headers['range'], 'bytes=0-4095');
          return media ??
              http.Response.bytes(
                [0x1a, 0x45, 0xdf, 0xa3, ...List.filled(4092, 0)],
                206,
                headers: {'content-range': 'bytes 0-4095/9000000'},
              );
        }
        expect(request.headers['cookie'], loggedIn ? 'test-login' : null);
        switch (action) {
          case 'token':
            return http.Response(
              '{"code":0,"data":{"stoken":"share-token"}}',
              200,
            );
          case 'download':
            expect(request.url.host, 'drive-pc.quark.cn');
            expect(request.url.path, '/1/clouddrive/file/download');
            expect(request.method, 'POST');
            expect(jsonDecode(request.body), {
              'pwd_id': 'share',
              'stoken': 'share-token',
              'fids': ['movie'],
              'fids_token': ['file-token'],
            });
            if (downloadError != null) return http.Response(downloadError, 400);
            final item = {'fid': fid, 'download_url': address, 'size': 9000000};
            return http.Response(
              jsonEncode({
                'code': 0,
                'data': container == null
                    ? [item]
                    : container.isEmpty
                    ? item
                    : {
                        container: [item],
                      },
              }),
              status,
            );
          case 'video_preview':
            return http.Response(
              '{"code":0,"data":{"play_info":{"url":"$_preview"}}}',
              200,
            );
          default:
            fail('Unexpected request to ${request.url.host}');
        }
      }),
    );
    addTearDown(drive.close);
    return drive;
  }

  test('23018 is retained through preview selection and only identifies size limits when explicit', () async {
    for (final explicit in [true, false]) {
      final drive = fixture(
        downloadError: jsonEncode({
          'code': '23018',
          'msg': explicit ? 'download file size limit[52428800]' : 'secret',
        }),
      );
      final media = (await drive.playback(_file)).rendition(null);
      expect(media.kind, CozyPlaybackKind.sharePreview);
      expect(media.originalIssueCode, 23018);
      expect(media.originalIssue!.contains('大小限制'), explicit);
      expect(media.originalIssue!.contains('50 MiB'), explicit);
      expect(media.originalIssue, isNot(contains('secret')));
    }
  });

  test(
    'signed original is checked and refreshed without transfer or CDN cookies',
    () async {
      final drive = fixture();
      for (var i = 0; i < 2; i++) {
        final playback = await drive.playback(_file);
        expect(playback.kind, CozyPlaybackKind.originalFile);
        expect(playback.url.toString(), _original);
        expect(playback.headers['Cookie'], isNull);
      }
      expect(calls, ['token', 'download', 'movie', 'download', 'movie']);
      expect((await drive.preview(_file)).kind, CozyPlaybackKind.sharePreview);
      expect(calls.last, 'video_preview');
    },
  );

  test('recognizes nested and single download responses', () async {
    for (final key in ['files', 'list', '']) {
      expect(
        (await fixture(container: key).playback(_file)).kind,
        CozyPlaybackKind.originalFile,
      );
    }
  });

  test('unavailable or untrusted originals keep preview available', () async {
    for (final drive in [
      fixture(status: 403),
      fixture(media: http.Response('denied', 403)),
      fixture(
        media: http.Response(
          'xxxxftyp',
          206,
          headers: {'content-range': 'bytes 0-4095/9000000'},
        ),
      ),
      fixture(fid: 'wrong'),
      fixture(address: 'https://dl-a.drive.quark.cn.bad.test/movie'),
      fixture(address: 'http://dl-a.drive.quark.cn/movie'),
      fixture(
        media: http.Response(
          '',
          302,
          headers: {'location': 'https://external.example/movie'},
        ),
      ),
      fixture(media: http.Response('file', 200)),
      fixture(
        media: http.Response(
          'not-media',
          206,
          headers: {'content-range': 'bytes 0-8/9000000'},
        ),
      ),
      fixture(
        media: http.Response(
          'xxxxftyp',
          206,
          headers: {'content-range': 'bytes 0-7/9999'},
        ),
      ),
      fixture(
        media: http.Response(
          '#EXTM3U\nmovie.ts',
          206,
          headers: {'content-range': 'bytes 0-15/9000000'},
        ),
      ),
    ]) {
      final playback = await drive.playback(_file);
      expect(playback.kind, CozyPlaybackKind.sharePreview);
      expect(playback.url.toString(), _preview);
      expect(calls.last, 'video_preview');
    }
  });

  test(
    'expired login prompts for login and guest mode skips original request',
    () async {
      await expectLater(
        fixture(status: 401).playback(_file),
        throwsA(isA<QuarkLoginRequired>()),
      );
      expect(calls, ['token', 'download']);
      calls.clear();
      await fixture(loggedIn: false).playback(_file);
      expect(calls, ['token', 'video_preview']);
    },
  );

  test('explicit original retry never returns another preview', () async {
    final drive = fixture(status: 403);
    final fallback = await drive.playback(_file);
    expect(fallback.originalIssue, contains('HTTP 403'));
    calls.clear();
    await expectLater(
      drive.playback(_file, originalOnly: true),
      throwsA(
        isA<QuarkShareError>().having(
          (e) => e.message,
          'detail',
          contains('原文件'),
        ),
      ),
    );
    expect(calls, ['download']);
  });
}
