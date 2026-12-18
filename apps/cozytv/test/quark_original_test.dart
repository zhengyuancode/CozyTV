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

  test('empty link response tries the other query, then checks the next trusted address', () async {
    final drive = CozyQuarkShare(
      parseCozyCloudShare('https://pan.quark.cn/s/share')!,
      session: () => 'test-login',
      client: MockClient((request) async {
        final action = request.url.pathSegments.last;
        calls.add(action);
        if (action == 'token') {
          return http.Response(
            '{"code":0,"data":{"stoken":"share-token"}}',
            200,
          );
        }
        if (action == 'download') {
          expect(request.headers['cookie'], 'test-login');
          if (request.url.queryParameters.containsKey('entry')) {
            return http.Response('{"code":0,"data":[]}', 200);
          }
          expect(
            request.url.queryParameters.containsKey('uc_param_str'),
            isTrue,
          );
          return http.Response(
            jsonEncode({
              'code': 0,
              'data': [
                {'fid': 'other', 'download_url': '$_original/unrelated'},
                {'fid': 'movie', 'download_url': '$_original/stale'},
                {'fid': 'movie', 'download_url': '$_original/current'},
              ],
            }),
            200,
          );
        }
        expect(request.headers['cookie'], isNull);
        if (action == 'stale') return http.Response('expired', 403);
        return http.Response.bytes(
          [0x1a, 0x45, 0xdf, 0xa3, 0, 0, 0, 0],
          206,
          headers: {'content-range': 'bytes 0-7/9000000'},
        );
      }),
    );
    addTearDown(drive.close);
    final original = await drive.playback(_file);
    expect(original.kind, CozyPlaybackKind.originalFile);
    expect(original.url.path, '/movie/current');
    expect(calls, ['token', 'download', 'download', 'stale', 'current']);
  });

  test('permission denial avoids repeated downloads and picks highest permitted preview', () async {
    final drive = CozyQuarkShare(
      parseCozyCloudShare('https://pan.quark.cn/s/share')!,
      session: () => 'test-login',
      client: MockClient((r) async {
        calls.add(r.url.pathSegments.last);
        switch (calls.last) {
          case 'token':
            return http.Response(
              '{"code":0,"data":{"stoken":"share-token"}}',
              200,
            );
          case 'download':
            return http.Response('denied', 403);
          case 'video_preview':
            return http.Response(
              jsonEncode({
                'code': 0,
                'data': {
                  'video_list': [
                    {'url': '$_preview?sd', 'height': 480},
                    {
                      'video_info': {
                        'url': '$_preview?uhd',
                        'height': 2160,
                        'accessible': false,
                      },
                    },
                    {
                      'resolution': '1920x1080',
                      'video_info': {'url': '$_preview?hd'},
                    },
                    {'fid': 'wrong', 'url': '$_preview?other', 'height': 2160},
                  ],
                },
              }),
              200,
            );
          default:
            fail('Unexpected request');
        }
      }),
    );
    addTearDown(drive.close);
    final media = await drive.playback(_file);
    expect(media.kind, CozyPlaybackKind.sharePreview);
    expect(media.renditions.keys, ['1080p', '480p']);
    expect(media.url.query, 'hd');
    expect(media.rendition('480p').previewLabel, contains('未授权'));
    expect(calls, ['token', 'download', 'video_preview']);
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
}
