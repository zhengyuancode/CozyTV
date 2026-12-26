import 'dart:convert';

import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/engine/danmaku_style.dart';
import 'package:cozytv/engine/danmaku_sync.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

http.Response _json(Object value, [int status = 200]) =>
    http.Response.bytes(utf8.encode(jsonEncode(value)), status);

void main() {
  test('extended platform room bits and style packet mask', () {
    expect(DanmakuPlatform.values, hasLength(12));
    final bits = DanmakuPlatform.values.map((p) => p.roomBit).toList();
    expect(bits.toSet(), hasLength(bits.length));
    expect(bits.every((b) => b > 0 && (b & (b - 1)) == 0), isTrue);
    expect(bits.fold<int>(0, (mask, bit) => mask | bit), 4095);
    expect(
      DanmakuStylePacket.parse({
        'platforms': 4095,
        'visible': true,
        'automatic': true,
        'manual': false,
        'density': 100,
        'fontSize': 18,
        'opacity': 100,
        'area': 45,
      })?.platforms,
      4095,
    );
    expect(
      DanmakuStylePacket.parse({
        'platforms': 4096,
        'visible': true,
        'automatic': true,
        'manual': false,
        'density': 100,
        'fontSize': 18,
        'opacity': 100,
        'area': 45,
      }),
      isNull,
    );
  });

  test('bahamut search, episodes and comments use verified paths', () async {
    final client = CozyDanmakuClient(
      client: MockClient((r) async {
        if (r.url.host != 'api.gamer.com.tw') return http.Response('', 503);
        if (r.url.path.endsWith('/search.php')) {
          return _json({
            'data': {
              'anime': [
                {
                  'video_sn': '45572',
                  'title': '葬送的芙莉莲',
                  'info': '年份：2023/10 共 28 集',
                },
              ],
            },
          });
        }
        if (r.url.path.endsWith('/video.php')) {
          return _json({
            'data': {
              'anime': {
                'episodes': {
                  '0': [
                    {'videoSn': '45572', 'episode': '1'},
                    {'videoSn': '45573', 'episode': 2},
                  ],
                },
              },
            },
          });
        }
        if (r.url.path.endsWith('/danmu.php')) {
          return _json({
            'data': {
              'danmu': [
                {'time': 12, 'text': '后半'},
                {'time': 5, 'text': '前半'},
              ],
            },
          });
        }
        return http.Response('', 503);
      }),
    );
    addTearDown(client.close);
    final shows = await client.catalog('葬送的芙莉莲', {DanmakuPlatform.bahamut});
    expect(shows.single.id, 'bahamut:45572');
    expect(shows.single.title, '葬送的芙莉莲');
    expect(shows.single.description, '2023 · 28 集');
    final episodes = await client.episodes(shows.single.id);
    expect(episodes.map((e) => e.cid), ['45572', '45573']);
    final track = await client.track(episodes.first, 0);
    expect(track.comments, [
      (milliseconds: 500, text: '前半'),
      (milliseconds: 1200, text: '后半'),
    ]);
  });

  test('sohu search signature, gbk playlist and segmented comments', () async {
    final pages = <String>[];
    final client = CozyDanmakuClient(
      client: MockClient((r) async {
        if (r.url.host == 'm.so.tv.sohu.com') {
          expect(r.url.queryParameters['fpc'], isNotEmpty);
          expect(r.url.queryParameters['code'], hasLength(32));
          expect(r.url.queryParameters['timeStamp'], isNotEmpty);
          return _json({
            'status': 200,
            'data': {
              'items': [
                {
                  'aid': '1001',
                  'album_name': '<<<剧名>>>',
                  'is_trailer': 0,
                  'meta': ['2024'],
                },
                {
                  'aid': '1002',
                  'album_name': '预告',
                  'is_trailer': 1,
                  'corner_mark': {'text': '预告'},
                },
              ],
            },
          });
        }
        if (r.url.host == 'pl.hd.sohu.com') {
          return http.Response.bytes(
            utf8.encode(
              'jsonp({"videos":[{"vid":"v1","name":"1","playLength":"40:00"}]})',
            ),
            200,
          );
        }
        if (r.url.host == 'api.danmu.tv.sohu.com') {
          final start = r.url.queryParameters['time_begin']!;
          pages.add(start);
          final second = start == '0' ? 10 : 310;
          return _json({
            'info': {
              'comments': [
                {'c': start == '0' ? '第一段' : '第二段', 'v': second, 'fcount': 2},
              ],
            },
          });
        }
        return http.Response('', 503);
      }),
    );
    addTearDown(client.close);
    final shows = await client.catalog('剧名', {DanmakuPlatform.sohu});
    expect(shows.single.id, 'sohu:1001');
    expect(shows.single.title, '剧名');
    expect(shows.single.description, '2024');
    final episodes = await client.episodes(shows.single.id);
    expect(episodes.single.cid, 'v1');
    expect(episodes.single.timeline.durationMs, 2400000);
    final track = await client.track(episodes.single, 0);
    expect(pages, containsAll(['0', '300']));
    expect(track.comments.map((e) => e.milliseconds), [10000, 310000]);
  });

  test('aiyifan config signing, search, episodes and comments', () async {
    var sawSigned = false;
    final client = CozyDanmakuClient(
      client: MockClient((r) async {
        if (r.url.host != 'api.tripdata.app') return http.Response('', 503);
        if (r.url.path == '/api/home/config') {
          expect(r.headers['x-pub'], '');
          return _json({
            'ret': 200,
            'data': {
              'list': {
                'pConfig': {
                  'publicKey': 'pub-key',
                  'privateKey': ['priv-key'],
                },
              },
            },
          });
        }
        expect(r.headers['x-pub'], 'pub-key');
        expect(r.headers['x-sign'], hasLength(32));
        sawSigned = true;
        if (r.url.path == '/api/List/GetTitleGetData') {
          expect(r.method, 'POST');
          expect(jsonDecode(r.body), {'SearchCriteria': '间谍过家家'});
          return _json({
            'ret': 200,
            'data': {
              'list': [
                {
                  'mediaKey': 'media1',
                  'title': '间谍过家家',
                  'year': '2022',
                  'episodes': 12,
                },
              ],
            },
          });
        }
        if (r.url.path == '/api/Video/VideoChooseGather') {
          return _json({
            'ret': 200,
            'data': {
              'list': [
                {
                  'uniqueID': 'video1',
                  'episodeId': 'ep1',
                  'videoType': 1,
                  'episodeTitle': '第1集',
                },
              ],
            },
          });
        }
        if (r.url.path == '/api/Video/GetBarrages') {
          expect(r.url.queryParameters['mediaKey'], 'media1');
          expect(r.url.queryParameters['videoId'], 'video1');
          expect(r.url.queryParameters['videoType'], '1');
          return _json({
            'ret': 200,
            'data': {
              'list': [
                {'second': 2, 'contxt': '来了', 'good': 10},
              ],
            },
          });
        }
        return http.Response('', 503);
      }),
    );
    addTearDown(client.close);
    final shows = await client.catalog('间谍过家家', {DanmakuPlatform.aiyifan});
    expect(shows.single.id, 'aiyifan:media1');
    final episodes = await client.episodes(shows.single.id);
    expect(episodes.single.cid, 'video1');
    final track = await client.track(episodes.single, 0);
    expect(track.comments.single, (milliseconds: 2000, text: '来了'));
    expect(sawSigned, isTrue);
  });

  test('dandanplay mirror search, bangumi and comment parsing', () async {
    final client = CozyDanmakuClient(
      client: MockClient((r) async {
        if (r.url.host != 'api.danmaku.weeblify.app') {
          return http.Response('', 503);
        }
        final path = r.url.queryParameters['path'] ?? '';
        expect(r.headers['User-Agent'], startsWith('LogVar Danmu API/'));
        if (path.startsWith('/v2/search/anime')) {
          return _json({
            'animes': [
              {
                'animeId': 16947,
                'animeTitle': '间谍过家家',
                'typeDescription': 'TV动画',
                'startDate': '2022-04-09',
              },
            ],
          });
        }
        if (path == '/v2/bangumi/16947') {
          return _json({
            'bangumi': {
              'episodes': [
                {'episodeId': 101, 'episodeTitle': '第1集'},
              ],
            },
          });
        }
        if (path.startsWith('/v2/comment/101')) {
          return _json({
            'comments': [
              {'p': '3.5,1,25,16777215', 'm': '弹幕'},
            ],
          });
        }
        return http.Response('', 503);
      }),
    );
    addTearDown(client.close);
    final shows = await client.catalog('间谍过家家', {DanmakuPlatform.dandan});
    expect(shows.single.id, 'dandan:16947');
    expect(shows.single.description, '2022 · TV动画');
    final episodes = await client.episodes(shows.single.id);
    expect(episodes.single.cid, '101');
    final track = await client.track(episodes.single, 0);
    expect(track.comments.single, (milliseconds: 3500, text: '弹幕'));
  });

  test('hanju tv search, episodes and bulletchat parsing', () async {
    final client = CozyDanmakuClient(
      client: MockClient((r) async {
        if (r.url.host != 'api.xiawen.tv') return http.Response('', 503);
        expect(r.headers['app-type'], 'ztv');
        expect(r.headers['rp'], isNotEmpty);
        if (r.url.path.endsWith('/aggregate/search')) {
          return _json({
            'seriesData': {
              'series': [
                {
                  'sid': 'K6UYJONQojFrNGH_vks2',
                  'name': '眼泪女王',
                  'totalEpisode': 16,
                },
              ],
            },
          });
        }
        if (r.url.path.endsWith('/series/detail/query')) {
          return _json({
            'episodes': [
              {'pid': '12hVVHPlwHYei31byykzH', 'serialNo': 1, 'title': '第一集'},
            ],
          });
        }
        if (r.url.path.endsWith('/bulletchat/episode/get')) {
          expect(r.url.queryParameters['eid'], '12hVVHPlwHYei31byykzH');
          return _json({
            'bulletchats': [
              {'t': 1500, 'con': '韩剧弹幕', 'lc': 8},
            ],
          });
        }
        return http.Response('', 503);
      }),
    );
    addTearDown(client.close);
    final shows = await client.catalog('眼泪女王', {DanmakuPlatform.hanju});
    expect(shows.single.id, 'hanju:K6UYJONQojFrNGH_vks2');
    expect(shows.single.description, contains('16 集'));
    final episodes = await client.episodes(shows.single.id);
    expect(episodes.single.cid, '12hVVHPlwHYei31byykzH');
    expect(episodes.single.label, '第1集 · 第一集');
    final track = await client.track(episodes.single, 0);
    expect(track.comments.single, (milliseconds: 1500, text: '韩剧弹幕'));
  });

  test('renren tv search, detail and episode comment parsing', () async {
    final client = CozyDanmakuClient(
      client: MockClient((r) async {
        if (r.url.host == 'api.gorafie.com') {
          expect(r.headers['sign'], hasLength(32));
          expect(r.headers['clienttype'], 'android_qwtv_RRSP');
          if (r.url.path == '/qwtv/search') {
            return _json({
              'code': '0000',
              'data': [
                {'id': 'series1', 'title': '眼泪女王', 'year': '2024'},
              ],
            });
          }
          if (r.url.path == '/qwtv/drama/details') {
            return _json({
              'code': '0000',
              'data': {
                'dramaInfo': {'year': '2024'},
                'episodeList': [
                  {'sid': 'series1-ep1', 'title': '第1集', 'episodeNo': '1'},
                ],
              },
            });
          }
        }
        if (r.url.host == 'static-dm.qwdjapp.com') {
          expect(r.url.path, '/v1/produce/danmu/EPISODE/ep1');
          expect(r.headers['sign'], hasLength(32));
          return _json([
            {'d': '人人弹幕', 'p': '2.5,1,25,16777215,0'},
          ]);
        }
        return http.Response('', 503);
      }),
    );
    addTearDown(client.close);
    final shows = await client.catalog('眼泪女王', {DanmakuPlatform.renren});
    expect(shows.single.id, 'renren:series1');
    expect(shows.single.description, '2024');
    final episodes = await client.episodes(shows.single.id);
    expect(episodes.single.cid, 'series1-ep1');
    final track = await client.track(episodes.single, 0);
    expect(track.comments.single, (milliseconds: 2500, text: '人人弹幕'));
  });

  test('acfun video search and paged comment list', () async {
    final cursors = <String>[];
    final client = CozyDanmakuClient(
      client: MockClient((r) async {
        if (r.url.host != 'www.acfun.cn') return http.Response('', 503);
        if (r.url.path == '/rest/pc-direct/search/video') {
          return _json({
            'videoList': [
              {
                'videoId': 19294520,
                'title': '<em>摇曳露营</em>',
                'playDuration': 1200,
              },
            ],
          });
        }
        if (r.url.path == '/rest/pc-direct/new-danmaku/list') {
          final form = Uri.splitQueryString(r.body);
          cursors.add(form['pcursor']!);
          if (form['pcursor'] == '1') {
            return _json({
              'danmakus': [
                {'body': '第一条', 'position': 2500, 'likeCount': 3},
              ],
              'pcursor': '2',
              'totalCount': 2,
            });
          }
          return _json({
            'danmakus': [
              {'body': '第二条', 'position': 1200, 'likeCount': 1},
            ],
            'pcursor': '2',
            'totalCount': 2,
          });
        }
        return http.Response('', 503);
      }),
    );
    addTearDown(client.close);
    final shows = await client.catalog('摇曳露营', {DanmakuPlatform.acfun});
    expect(shows.single.id, 'acfun:19294520');
    expect(shows.single.title, '摇曳露营');
    final episodes = await client.episodes(shows.single.id);
    expect(episodes.single.cid, '19294520');
    final track = await client.track(episodes.single, 0);
    expect(cursors, ['1', '2']);
    expect(track.comments, [
      (milliseconds: 1200, text: '第二条'),
      (milliseconds: 2500, text: '第一条'),
    ]);
  });

  test('new platforms fail silently as no comments', () async {
    final client = CozyDanmakuClient(
      client: MockClient((r) async => http.Response('', 503)),
    );
    addTearDown(client.close);
    final tracks = await client.matchTracks(
      '测试剧名',
      '第1集',
      platforms: DanmakuPlatform.values.toSet(),
      video: const CozyTimeline(),
      positionMs: 0,
    );
    expect(tracks, isEmpty);
    for (final platform in DanmakuPlatform.values.skip(5)) {
      final track = await client.track(
        DanmakuEpisode.platform(platform, 'test123', '1', album: 'album|1'),
        0,
      );
      expect(track.comments, isEmpty, reason: platform.name);
    }
  });
}
