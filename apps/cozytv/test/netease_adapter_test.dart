import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/cozy_engine.dart';

void main() {
  test('Netease rule preserves ext and resolves catalogue, search and playback locally', () async {
    final source = CozySource.fromJson({
      'key': 'netease',
      'name': '网易公版',
      'type': 3,
      'api': 'https://example.com/lib/drpy2.min.js',
      'ext': './js/网易公版影像.js',
    });
    expect(source.supported, isTrue);
    expect(CozySource.fromJson(source.toJson()).isNetease, isTrue);
    final engine = CozyHttpEngine(
      client: MockClient((request) async {
        if (request.url.host == 'active.163.com') {
          if (request.url.path.contains('1619')) {
            expect(request.url.queryParameters['param_title'], '电影');
          }
          return http.Response(
            '_callback(${jsonEncode({
              'list': [
                {'vid': 'V123', 'title': '影片', 'desc': '简介'},
              ],
              'paging': {},
            })})',
            200,
            headers: {'content-type': 'application/javascript; charset=utf-8'},
          );
        }
        expect(request.url.queryParameters['vidstr'], 'V123');
        return http.Response(
          jsonEncode({
            'data': {
              'video_list': [
                {'mp4SdUrl': 'https://cdn.example/movie.mp4'},
              ],
            },
          }),
          200,
        );
      }),
    );
    addTearDown(engine.close);
    expect((await engine.browse(source)).videos.single.title, '影片');
    expect((await engine.browse(source, query: '电影')).videos, hasLength(1));
    final detail = await engine.detail(source, 'V123');
    expect(detail.description, '简介');
    expect(
      engine.resolve(detail.lines.single.episodes.single).url.path,
      '/movie.mp4',
    );
    expect(source.withDiscovery(origins: ['repo']).ext, source.ext);
  });
  test('other drpy2 rules use the shared JS adapter', () {
    final source = CozySource.fromJson({
      'type': 3,
      'api': 'https://example.com/drpy2.min.js',
      'ext': './js/other.js',
    });
    expect(source.supported, isTrue);
    expect(source.isNetease, isFalse);
    expect(source.isDrpy, isTrue);
  });
}
