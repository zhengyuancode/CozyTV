import 'dart:convert';

import 'package:cozytv/engine/cloud_index.dart';
import 'package:cozytv/engine/cloud_media.dart';
import 'package:cozytv/engine/hls_preparer.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/public_share.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  const movie = CozyVideo(id: 'fixture', title: '影片');
  http.Response json(Object value) =>
      http.Response.bytes(utf8.encode(jsonEncode(value)), 200);
  CozyPublicShare drive(
    String url,
    Future<http.Response> Function(http.Request) responder,
  ) {
    final share = CozyPublicShare(
      parseCozyCloudShare(url)!,
      client: MockClient(responder),
    );
    addTearDown(share.close);
    return share;
  }

  for (final sameSize in [true, false]) {
    test('UC checks direct file bytes before transfer ($sameSize)', () async {
      final uc = drive('https://drive.uc.cn/s/abc', (req) async {
        switch (req.url.pathSegments.last) {
          case 'token':
            return json({
              'code': 0,
              'data': {'stoken': 'temporary'},
            });
          case 'detail':
            return json({
              'code': 0,
              'data': {
                'list': [
                  {
                    'fid': 'copy',
                    'file_name': 'movie.mp4',
                    'size': 90000,
                    'download_url': 'https://dl-a.pds.yun.cn/file',
                  },
                ],
              },
            });
          case 'file':
            expect(req.headers['cookie'], isNull);
            expect(req.headers['range'], 'bytes=0-4095');
            return http.Response.bytes(
              [0x1a, 0x45, 0xdf, 0xa3, ...List.filled(4092, 0)],
              206,
              headers: {
                'content-range': 'bytes 0-4095/${sameSize ? 90000 : 12000}',
              },
            );
          default:
            fail('unexpected request');
        }
      });
      final episode = (await uc.detail(movie)).lines.single.episodes.single;
      final media = await uc.checkedOriginal(episode);
      expect(media?.kind, sameSize ? CozyPlaybackKind.originalFile : null);
    });
  }
  test('UC lists nested episodes and distinguishes a two minute preview from the file', () async {
    final result = <String, dynamic>{
      'accessable': true,
      'duration': 10690,
      'play_info': {
        'url': 'https://dl-c-sz-cf.pds.yun.cn/clip',
        'success': true,
        'finish': true,
        'duration': 120,
      },
    };
    final uc = drive('https://drive.uc.cn/s/abc?pwd=cd12', (req) async {
      expect(req.url.host, 'pc-api.uc.cn');
      expect(req.followRedirects, isFalse);
      expect(req.headers['cookie'], isNull);
      final query = req.url.queryParameters;
      if (req.method == 'POST') {
        expect(req.url.pathSegments.last, 'token');
        expect(jsonDecode(req.body), {'pwd_id': 'abc', 'passcode': 'cd12'});
        return json({
          'code': 0,
          'data': {'stoken': 'grant'},
        });
      }
      expect(query['stoken'], 'grant');
      if (req.url.path.endsWith('/detail')) {
        return json({
          'code': 0,
          'data': {
            'list': query['pdir_fid'] == '0'
                ? [
                    {'dir': true, 'file_name': '第1季', 'fid': 'd'},
                  ]
                : [
                    for (final i in [10, 2])
                      {
                        'fid': 'f$i',
                        'file_name': '第$i集.mkv',
                        'share_fid_token': 'key$i',
                      },
                    {'fid': 'ignored', 'file_name': 'readme.txt'},
                  ],
          },
        });
      }
      expect(req.url.pathSegments.last, 'video_preview');
      expect(query['fid'], 'f2');
      expect(query['fid_token'], 'key2');
      return json({'code': 0, 'data': result});
    });
    final eps = (await uc.detail(movie)).lines.single.episodes;
    expect(eps.map((e) => e.name), ['第2集.mkv', '第10集.mkv']);
    final media = await uc.playback(eps.first);
    expect(media.kind, CozyPlaybackKind.sharePreview);
    expect(media.sourceDuration?.inSeconds, 10690);
    expect(media.previewDuration?.inSeconds, 120);
    expect(media.headers, isNot(contains('Cookie')));
    expect(eps.first.url.toString(), isNot(contains('key2')));
    result['accessable'] = false;
    await expectLater(uc.playback(eps.first), throwsFormatException);
    result['accessable'] = true;
    result['play_info']['url'] = 'https://dl.pds.yun.cn.example.org/video';
    await expectLater(uc.playback(eps.first), throwsFormatException);
    result['play_info']['url'] = 'https://dl.pds.yun.cn/clip';
    result['fid'] = 'other';
    await expectLater(uc.playback(eps.first), throwsFormatException);
  });
  test('Baidu keeps the extraction grant private, distinguishes directory entries and direct media', () async {
    final baidu = drive('https://pan.baidu.com/share/init?surl=abc&pwd=AB12', (
      req,
    ) async {
      expect(req.url.host, 'pan.baidu.com');
      expect(req.followRedirects, isFalse);
      if (req.url.path == '/share/verify') {
        expect(req.url.queryParameters['surl'], 'abc');
        expect(req.body, 'pwd=AB12');
        expect(req.headers['Cookie'], isNull);
        return json({'errno': 0, 'randsk': 'valid%2Fgrant'});
      }
      expect(req.headers['Cookie'], 'BDCLND=valid%2Fgrant');
      if (req.url.path == '/s/1abc') {
        return http.Response(
          '<script>locals.mset({"shareid":3,"share_uk":"42","file_list":[{"server_filename":"folder });","isdir":1,"path":"/dir"}]});</script>',
          200,
        );
      }
      expect(req.url.path, '/share/list');
      expect(req.url.queryParameters, containsPair('uk', '42'));
      expect(req.url.queryParameters, containsPair('dir', '/dir'));
      return json({
        'errno': 0,
        'list': [
          {'fs_id': 11, 'server_filename': '01.mp4', 'isdir': 0},
          {
            'fs_id': 12,
            'server_filename': '02.mp4',
            'isdir': 0,
            'dlink': 'https://dl.baidupcs.com/media',
          },
          {
            'fs_id': 13,
            'server_filename': '03.mp4',
            'isdir': 0,
            'dlink': 'https://other.test/media',
          },
        ],
      });
    });
    final eps = (await baidu.detail(movie)).lines.single.episodes;
    expect(eps.map(baidu.playable), [false, true, false]);
    await expectLater(baidu.playback(eps.first), throwsFormatException);
    final media = await baidu.playback(eps[1]);
    expect(media.kind, CozyPlaybackKind.originalFile);
    expect(
      media.headers.keys.map((k) => k.toLowerCase()),
      isNot(contains('cookie')),
    );
    expect(media.url.host, 'dl.baidupcs.com');
  });
  test('Baidu never evaluates scripts, follows login redirects or surfaces credentials', () async {
    for (final response in [
      http.Response(
        '<script>locals.mset(doSomething("secret"));</script>',
        200,
      ),
      http.Response(
        '',
        302,
        headers: {'location': 'https://other.test/secret'},
      ),
      json({'errno': 140, 'errmsg': 'secret'}),
    ]) {
      final bd = drive('https://pan.baidu.com/s/1abc', (r) async => response);
      await expectLater(
        bd.detail(movie),
        throwsA(
          isA<FormatException>().having(
            (e) => e.toString(),
            'redacted',
            isNot(contains('secret')),
          ),
        ),
      );
    }
  });
  test(
    'native player preparation rejects a redirect to another drive',
    () async {
      var hits = 0;
      final probe = CozyHlsPreparer(
        client: MockClient((r) async {
          hits++;
          return http.Response(
            '',
            302,
            headers: {'location': 'https://video.baidupcs.com/media'},
          );
        }),
      );
      addTearDown(probe.close);
      await expectLater(
        probe.prepare(
          CozyPlayback(
            Uri.parse('https://dl.pds.yun.cn/file'),
            kind: CozyPlaybackKind.sharePreview,
          ),
          allowsAddress: (u) => allowsCloudMedia(CozyCloudProvider.uc, u),
        ),
        throwsFormatException,
      );
      expect(hits, 1);
    },
  );
}
