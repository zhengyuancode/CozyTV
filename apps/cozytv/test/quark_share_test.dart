import 'dart:convert';

import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/cloud_index.dart';
import 'package:cozytv/engine/quark_share.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'share preview uses authorized video-preview CDN, never the PNG thumbnail',
    () async {
      final client = CozyQuarkShare(
        parseCozyCloudShare('https://pan.quark.cn/s/share')!,
        client: MockClient((r) async {
          final data = switch (r.url.pathSegments.last) {
            'token' => {'stoken': 'temporary'},
            'video_preview' => {
              'preview_url': 'https://dl-c-zb-u.drive.quark.cn/poster.png',
              'play_info': {
                'duration': 120,
                'success': true,
                'url': 'https://video-preview-c-zb.drive.quark.cn/video',
                'height': 654,
              },
              'video_list': [
                {
                  'height': 2160,
                  'url':
                      'https://video-preview-c-zb.drive.quark.cn.invalid/movie',
                },
                {
                  'height': 2160,
                  'url': 'https://video-preview-c-zb.drive.quark.cn/denied',
                  'success': false,
                },
              ],
            },
            _ => fail('Unexpected media request'),
          };
          return http.Response(jsonEncode({'code': 0, 'data': data}), 200);
        }),
      );
      addTearDown(client.close);
      final playback = await client.preview((
        id: 'one',
        token: 'token',
        name: 'film',
        folder: false,
      ));
      expect(playback.url.host, 'video-preview-c-zb.drive.quark.cn');
      expect(playback.previewDuration, const Duration(seconds: 120));
      expect(playback.renditions.keys, ['654p']);
      expect(playback.kind, CozyPlaybackKind.sharePreview);
      expect(playback.headers.containsKey('Cookie'), isFalse);
    },
  );

  test(
    'uses a readable authorized stream before requesting the public preview',
    () async {
      final requests = <String>[];
      final share = parseCozyCloudShare('https://pan.quark.cn/s/public')!;
      final client = CozyQuarkShare(
        share,
        client: MockClient((request) async {
          requests.add(request.url.pathSegments.last);
          expect(request.headers['cookie'], isNull);
          if (request.url.path.endsWith('/token')) {
            return http.Response(
              '{"code":0,"data":{"stoken":"share-token"}}',
              200,
            );
          }
          expect(request.url.host, 'video-play-test.drive.quark.cn');
          return http.Response.bytes([
            0,
            0,
            0,
            16,
            ...ascii.encode('ftyp'),
          ], 206);
        }),
      );
      addTearDown(client.close);
      final result = await client.preview(
        (id: 'selected', token: 'file-token', name: '影片', folder: false),
        authorizedPreview: (target) async {
          expect(target.host, 'drive-h.quark.cn');
          expect(target.queryParameters['fid'], 'selected');
          expect(target.queryParameters['fid_token'], 'file-token');
          return Uri.parse('https://video-play-test.drive.quark.cn/movie.mp4');
        },
      );
      expect(result.url.path, '/movie.mp4');
      expect(requests, ['token', 'movie.mp4']);
    },
  );

  test(
    'Quark reads share directories and returns native video without transfer',
    () async {
      final calls = <String>[];
      final share = parseCozyCloudShare(
        'https://pan.quark.cn/s/public?pwd=Test',
      )!;
      final drive = CozyQuarkShare(
        share,
        client: MockClient((request) async {
          expect(request.headers['cookie'], isNull);
          final action = request.url.pathSegments.last;
          calls.add(action);
          Map<String, Object?> response;
          if (action == 'token') {
            expect(request.method, 'POST');
            expect(jsonDecode(request.body)['passcode'], 'Test');
            response = {'stoken': 'share-token'};
          } else {
            expect(request.method, 'GET');
            expect(request.url.queryParameters['stoken'], 'share-token');
            if (action == 'detail') {
              expect(request.url.queryParameters['pdir_fid'], 'folder');
              response = {
                'list': [
                  {
                    'fid': 'movie',
                    'file_name': '电影.mkv',
                    'share_fid_token': 'file-token',
                    'obj_category': 'video',
                  },
                  {
                    'fid': 'other',
                    'file_name': 'readme.md',
                    'share_fid_token': 'other',
                  },
                ],
              };
            } else {
              expect(action, 'video_preview');
              expect(request.url.queryParameters['fid_token'], 'file-token');
              response = {
                'play_info': {
                  'url': 'https://video-play-h-share-preview-zb.drive.quark.cn/movie.m3u8',
                },
              };
            }
          }
          return http.Response.bytes(
            utf8.encode(jsonEncode({'code': 0, 'data': response})),
            200,
          );
        }),
      );
      addTearDown(drive.close);
      final page = await drive.list(folder: 'folder');
      expect(page.files.single.name, '电影.mkv');
      final playback = await drive.preview(page.files.single);
      expect(playback.kind, CozyPlaybackKind.sharePreview);
      expect(playback.headers['Referer'], 'https://pan.quark.cn/');
      expect(playback.url.path, '/movie.m3u8');
      expect(calls, ['token', 'detail', 'video_preview']);
    },
  );

  test(
    'reports a provider-declared invalid share before loading a directory',
    () async {
      final drive = CozyQuarkShare(
        parseCozyCloudShare('https://pan.quark.cn/s/removed')!,
        client: MockClient((request) async {
          expect(request.url.pathSegments.last, 'token');
          return http.Response('{"code":41011}', 404);
        }),
      );
      addTearDown(drive.close);
      await expectLater(drive.list(), throwsA(isA<QuarkShareUnavailable>()));
    },
  );

  test(
    'only uses the alternate preview after probing playable bytes',
    () async {
      var returnedImage = false;
      final drive = CozyQuarkShare(
        parseCozyCloudShare('https://pan.quark.cn/s/fallback')!,
        session: () => 'sample-login-cookie',
        client: MockClient((request) async {
          switch (request.url.pathSegments.last) {
            case 'token':
              return http.Response(
                '{"code":0,"data":{"stoken":"share-token"}}',
                200,
              );
            case 'video_preview':
              return http.Response(
                '{"code":0,"data":{"preview_url":"https://dl-c-zb-u.drive.quark.cn/file"}}',
                200,
              );
            default:
              expect(request.headers['cookie'], isNull);
              expect(request.headers['range'], 'bytes=0-4095');
              return http.Response.bytes(
                returnedImage
                    ? [137, ...ascii.encode('PNG')]
                    : [0, 0, 0, 16, ...ascii.encode('ftyp')],
                206,
              );
          }
        }),
      );
      addTearDown(drive.close);
      const file = (id: 'id', token: 'file-token', name: '影片', folder: false);
      expect((await drive.preview(file)).url.host, 'dl-c-zb-u.drive.quark.cn');
      returnedImage = true;
      await expectLater(drive.preview(file), throwsA(isA<QuarkShareError>()));
    },
  );
}
