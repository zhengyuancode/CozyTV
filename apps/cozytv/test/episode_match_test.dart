import 'dart:convert';

import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/engine/episode_match.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test('collection labels, subtitles, cloud files and mixed-width digits', () {
    for (final entry in {
      '第 十二 集 迷局': 12,
      '【更新】第０７話（高清版）': 7,
      '第两百零一回': 201,
      '第二季 第三期': 3,
      'EP.008 追踪': 8,
      'Episode 004 - 夜行': 4,
      'S01E02.1080p.WEB-DL.mkv': 2,
      'Film.S02.E04.2160p.DDP5.1.x265.mkv': 4,
      '1x07 - 归来.mp4': 7,
      '【国语】[09] 迷局 1080P': 9,
      '长安十二时辰 - 03 [720P].mkv': 3,
      '剧名.2024.06.1080p.H264.mkv': 6,
      '剧名.04.1080P.mkv': 4,
      '02.mkv': 2,
      '01.4K.DV.60fps.mkv': 1,
      'ShowS02E07.4K.10bit.mkv': 7,
      '第八号当铺 - 09 [720P].mkv': 9,
      '剧名 EP03-2160P': 3,
      '003.ts': 3,
      '#11': 11,
      '第1001集': 1001,
      '第1080集': 1080,
    }.entries) {
      expect(
        CozyDanmakuClient.episodeNumber(entry.key),
        entry.value,
        reason: entry.key,
      );
    }
    expect(CozyEpisodeMatch.parse('庆余年2.09.mkv', title: '庆余年2').number, 9);
  });
  test('metadata, extras, ambiguous ranges and decimal episodes are not regular episodes', () {
    for (final label in [
      '2025',
      '1080P',
      'HD',
      '蓝光 4K',
      '1920x1080 H.265',
      '剧名 2024 720p',
      'S02',
      '第二季',
      'HDR10',
      '20260102',
      '电影.2160p.DDP5.1.mkv',
    ]) {
      expect(CozyDanmakuClient.episodeNumber(label), isNull, reason: label);
    }
    for (final label in [
      '第1-2集',
      'S01E03E04',
      '03+04.mkv',
      'EP05 预告',
      '第3期（下）',
      '花絮 01',
      'SP01',
      '第01集 第02集',
      '第12.5集',
      '全24集',
      '更新至第9集',
      'S00E03',
      'OVA2',
      '第1集至第3集',
    ]) {
      expect(CozyEpisodeMatch.parse(label).unsafe, isTrue, reason: label);
    }
  });
  test('season and title equality are preserved across source and directory formats', () {
    final key = CozyEpisodeMatch.parse('02.mkv', line: '/第二季/超清');
    expect(key.season, 2);
    expect(CozyEpisodeMatch.parse('ShowS02E07.4K.mkv').season, 2);
    expect(
      key.matchesRow({'title': '正片', 'long_title': '第二话'}, single: false),
      isTrue,
    );
    expect(key.sameEpisode(CozyEpisodeMatch.parse('剧名.S02E02.mkv')), isTrue);
    expect(key.sameEpisode(CozyEpisodeMatch.parse('第一季 第2集')), isFalse);
    expect(key.sameEpisode(CozyEpisodeMatch.parse('第二季 第3集')), isFalse);
    expect(CozyEpisodeMatch.parse('S01E02', title: '剧名 第二季').unsafe, isTrue);
    expect(key.titleRank('剧名', '剧名 第2季'), greaterThan(0));
    expect(key.titleRank('剧名', '剧名'), 0);
    expect(key.titleRank('剧名', '剧名 第一季'), 0);
    expect(key.titleRank('剧名', '剧名续集 第二季'), 0);
    expect(
      key.matchesRow({'title': '第02话', 'long_title': '预告片'}, single: false),
      isFalse,
    );
    expect(key.matchesRow({'title': 'EP02'}, single: false), isTrue);
  });

  test(
    'uses selected season and episode, no path or filename in the search',
    () async {
      http.Response json(Object body) =>
          http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
      final client = CozyDanmakuClient(
        client: MockClient((request) async {
          final url = request.url;
          if (url.path.endsWith('/type')) {
            expect(url.queryParameters['keyword'], '影片');
            return json({
              'code': 0,
              'data': {
                'result': [
                  {'title': '影片', 'season_id': 10},
                  {'title': '影片 第2季', 'season_id': 12},
                ],
              },
            });
          }
          if (url.path.endsWith('/season')) {
            expect(url.queryParameters['season_id'], '12');
            return json({
              'result': {
                'episodes': [
                  {'title': '第二话 预告', 'cid': 20},
                  {'title': '第１集', 'cid': 21},
                  {'title': '第二话', 'cid': 22},
                ],
              },
            });
          }
          expect(url.path, '/22.xml');
          return http.Response('<i><d p="2">ok</d></i>', 200);
        }),
      );
      addTearDown(client.close);
      final result = await client.online(
        '影片',
        '02.mkv',
        line: '/private/第二季/1080p',
      );
      expect(result.single.text, 'ok');
      expect(await client.online('影片', '第2集预告'), isEmpty);
    },
  );

  test(
    'compatible service follows the same rules when it ignores episode filters',
    () async {
      final client = CozyDanmakuClient(
        client: MockClient((request) async {
          if (request.url.path.endsWith('episodes')) {
            expect(request.url.queryParameters['episode'], '12');
            return http.Response(
              '{"animes":[{"animeTitle":"Film","episodes":[{"episodeId":1,"episodeTitle":"EP1"},{"episodeId":12,"episodeTitle":"EP12"}]}]}',
              200,
            );
          }
          expect(request.url.path, endsWith('/comment/12'));
          return http.Response('[{"time":2,"text":"yes"}]', 200);
        }),
      );
      addTearDown(client.close);
      final comments = await client.search(
        Uri.parse('https://service.test'),
        'Film',
        '第十二集',
      );
      expect(comments.single.text, 'yes');
    },
  );
}
