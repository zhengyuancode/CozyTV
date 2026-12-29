import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/cloud_index.dart';
import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/engine/hls_preparer.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/quark_share.dart';
import 'package:cozytv/ui/cozy_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('only explicit collection paths are converted', () {
    final sites = cozyConfigSites({
      'sites': [
        {
          'type': 3,
          'api': 'csp_Test',
          'ext': {'api': 'https://test.example/api.php/provide/vod'},
        },
        {'type': 3, 'api': 'csp_Test', 'ext': 'https://test.example/'},
      ],
    });
    expect(sites.first['type'], 1);
    expect(sites.last['type'], 3);
  });
  test('per episode comment data and HTML text', () {
    final detail = CozyVideo.fromJson({
      'vod_content': '&nbsp;A &amp; B',
      'vod_play_url': r'1$https://a.test/1#2$https://a.test/2',
      'vod_danmu': ['https://a.test/first.xml', 'https://a.test/second.xml'],
    });
    expect(detail.description, 'A & B');
    expect(detail.lines.single.episodes.last.danmaku?.path, '/second.xml');
  });
  test(
    'T4 resolves opaque play ID, named versions and episode comments',
    () async {
      final engine = CozyHttpEngine(
        client: MockClient((r) async {
          final q = r.url.queryParameters;
          if (q['play'] != null) {
            expect(q['play'], 'key:123');
            expect(q['flag'], 'line');
            return http.Response(
              '{"url":["HD","https://a.test/1","SD","https://a.test/2"],"danmaku":"https://a.test/dm"}',
              200,
            );
          }
          return http.Response(
            r'{"list":[{"vod_id":"v","vod_name":"test","vod_play_from":"line","vod_play_url":"E1$key:123"}]}',
            200,
          );
        }),
      );
      addTearDown(engine.close);
      final src = CozySource(
        id: 't',
        name: 't',
        type: 4,
        api: Uri.parse('https://a.test/t4'),
      );
      final detail = await engine.detail(src, 'v');
      final playback = await engine.play(
        src,
        detail.lines.single.episodes.single,
      );
      expect(playback.rendition('SD').url.path, '/2');
      expect(playback.danmaku?.path, '/dm');
    },
  );
  test(
    'player pages return the actual verified manifest to the native player',
    () async {
      for (final body in [
        '<video><source src="https://cdn.test/movie.m3u8"></video>',
        r'<script>var player_aaaa={"url":"https:\/\/cdn.test\/movie.m3u8"}</script>',
        '{"data":{"url":"https://cdn.test/movie.m3u8"}}',
      ]) {
        final probe = CozyHlsPreparer(
          client: MockClient((r) async {
            if (r.url.host == 'source.test') return http.Response(body, 200);
            expect(r.headers['Cookie'], isNull);
            if (r.url.path == '/movie.m3u8') {
              return http.Response('#EXTM3U\n#EXTINF:1,\nfirst.ts', 200);
            }
            return http.Response.bytes([0x47, ...List.filled(187, 0)], 206);
          }),
        );
        addTearDown(probe.close);
        final result = await probe.prepare(
          CozyPlayback(
            Uri.parse('https://source.test/watch'),
            headers: {'Cookie': 'test'},
          ),
        );
        expect(result.media.url.toString(), 'https://cdn.test/movie.m3u8');
        expect(result.media.headers.containsKey('Cookie'), isFalse);
      }
    },
  );
  test('Quark only shows permitted preview versions', () async {
    final client = CozyQuarkShare(
      parseCozyCloudShare('https://pan.quark.cn/s/test')!,
      client: MockClient(
        (r) async => http.Response(
          jsonEncode({
            'code': 0,
            'data': {
              'stoken': 'a',
              'video_list': [
                for (final h in [720, 1080, 2160])
                  {
                    'accessable': h != 2160,
                    'video_info': {
                      'height': h,
                      'url': 'https://video-play-a.drive.quark.cn/$h',
                    },
                  },
              ],
            },
          }),
          200,
        ),
      ),
    );
    addTearDown(client.close);
    final result = await client.preview((
      id: 'a',
      token: 'b',
      name: '1.mkv',
      folder: false,
    ));
    expect(result.renditions.keys, ['720p', '1080p']);
    expect(result.url.path, '/1080');
  });
  test(
    'online comments match a single exact title and local episode number',
    () async {
      final client = CozyDanmakuClient(
        client: MockClient((r) async {
          expect(r.url.toString(), isNot(contains('mkv')));
          if (r.url.host == 'comment.bilibili.com') {
            expect(r.url.path, '/23.xml');
            return http.Response.bytes(
              ZLibEncoder(raw: true)
                  .convert(utf8.encode('<i><d p="1,1">Hello</d></i>')),
              200,
            );
          }
          if (r.url.path.endsWith('/season')) {
            return http.Response(
              '{"result":{"episodes":[{"title":"1","cid":22},{"title":"2","cid":23}]}}',
              200,
            );
          }
          return http.Response(
            '{"code":0,"data":{"result":[{"title":"Film II","season_id":1},{"title":"<em>Film</em>","season_id":2}]}}',
            200,
          );
        }),
      );
      addTearDown(client.close);
      expect((await client.online('Film', '02.mkv')).single.text, 'Hello');
    },
  );
  test('direct Feifan stream is sorted ahead of its web player', () {
    final video = CozyVideo.fromJson({
      'vod_play_from': r'feifan$$$ffm3u8',
      'vod_play_url':
          r'1$https://example.test/watch$$$1$https://example.test/index.m3u8',
    });
    expect(video.lines.first.name, 'ffm3u8');
    expect(video.lines.last.name, 'feifan');
  });
  test('Darwin network read timeout classification', () {
    expect(
      cozyNetworkReadFailure('tcp: ffurl_read returned 0xffffffc4'),
      isTrue,
    );
    expect(
      cozyNetworkReadFailure('tcp: ffurl_read returned 0xdfb9b0bb'),
      isTrue,
    );
    expect(cozyNetworkReadFailure('ffurl_read returned -60'), isTrue);
    expect(cozyNetworkReadFailure('HTTP 403'), isFalse);
  });
  test('proxy or VPN rejection is told apart from other failures', () {
    expect(
      cozyProxyBlocked('Bad state: 播放地址暂不可用（play.dyttzyv.com，HTTP 403）'),
      isTrue,
    );
    expect(
      cozyProxyBlocked(
        'HandshakeException: Connection terminated during handshake',
      ),
      isTrue,
    );
    expect(cozyProxyBlocked('HTTP error 403 while opening'), isTrue);
    expect(cozyProxyBlocked('ffurl_read returned 0xffffffc4'), isFalse);
    expect(cozyProxyBlocked('HTTP 412 Precondition Failed'), isFalse);
    expect(cozyProxyBlocked('接口代码 1403'), isFalse);
  });
  test('bare Bad state renders a readable reason', () {
    expect(cozyPlaybackReason('Bad state:'), '片源没有返回可用的播放地址');
    expect(
      cozyPlaybackReason('Bad state: 播放地址暂不可用（x，HTTP 403）'),
      'Bad state: 播放地址暂不可用（x，HTTP 403）',
    );
  });
}
