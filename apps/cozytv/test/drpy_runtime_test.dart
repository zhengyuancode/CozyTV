import 'dart:convert';
import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/drpy_runtime.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/source_discovery.dart';

const framework = r'''
import {value} from './peer.js';
let rule;
export default {
  init(ext) { rule = new Function(req(ext).content + ';return rule')(); },
  getRule() { return {title: rule.title}; },
  home() { return JSON.stringify({class: [{type_id:'movie', type_name:'电影'}]}); },
  homeVod() { return rule.list(); },
  category(tid, page) { return rule.list(page); },
  search(query, quick, page) { return rule.list(page, query); },
  detail(id) { return rule.detail(id); },
  play(flag, id) { return rule.play(flag, id, value); }
};
''';
const rule = r'''
var rule = {
  title: 'Fixture',
  list(page=1, query='') {
    const html = req('https://site.test/list', {headers:{'X-Rule':'yes'}}).content;
    const title = pdfh(html, '.movie&&Text');
    local.set('test', 'query', query);
    return JSON.stringify({pagecount:3, list:[{vod_id:'id', vod_name:title + query}]});
  },
  detail(id) {
    return JSON.stringify({list:[{vod_id:id, vod_name:'Movie',
      vod_play_from:'fixture', vod_play_url:'第一集$opaque-video-id'}]});
  },
  play(flag, id, value) {
    return {parse:0, url:'https://media.test/stream?id=' + id,
      header:{Referer:'https://site.test/', 'X-Peer':value, 'X-Query':local.get('test','query')}};
  }
};
''';

CozySource source(String ext) => CozySource(
  id: ext,
  name: 'Fixture',
  type: 3,
  api: Uri.parse('https://rules.test/lib/drpy2.min.js'),
  ext: 'https://rules.test/$ext.js',
);

void main() {
  test(
    'direct async module imports dependencies and plays through the engine',
    () async {
      final runtime = CozyDrpyRuntime(
        request: (_, url, _) async {
          final content = switch (Uri.parse(url).path) {
            '/js/site.js' =>
              r'''
          import * as builtin from 'catvod';
          import {title} from './helper.js';
          export default class {
            async init() { this.prefix = await Promise.resolve(title); }
            async searchContent(query) {
              return {list:[{vod_id:'1', vod_name:this.prefix + req('https://site.test/text', {}).content + query}]};
            }
            async detailContent(ids) {
              return {list:[{vod_id:ids[0], vod_name:title, vod_play_from:'test', vod_play_url:'EP$opaque'}]};
            }
            async playerContent(flag, id) {
              return {parse:0, url:'https://video.test/' + flag + '/' + id + '.m3u8'};
            }
          }
        ''',
            '/js/helper.js' => 'export const title = "新版";',
            '/text' => '模块',
            _ => throw StateError('Unexpected URL $url'),
          };
          return {'code': 200, 'content': content, 'headers': {}};
        },
      );
      final engine = CozyHttpEngine(
        drpy: runtime,
        client: MockClient(
          (_) async => http.Response(
            '{"sites":[{"key":"direct","name":"Direct","type":3,"api":"./js/site.js"}]}',
            200,
          ),
        ),
      );
      addTearDown(engine.close);
      final site = (await engine.importSources(
        Uri.parse('https://rules.test/config.json'),
      )).single;
      expect(site.supported, isTrue);
      expect(
        (await engine.browse(site, query: '电影')).videos.single.title,
        '新版模块电影',
      );
      final details = await engine.detail(site, '1');
      expect(details.id, '1');
      final result = await engine.play(
        site,
        details.lines.single.episodes.single,
      );
      expect(result.url.toString(), 'https://video.test/test/opaque.m3u8');
    },
  );
  test('shared JS host loads modules, sync HTTP, HTML, opaque IDs and play headers', () async {
    final requests = <String>[];
    final runtime = CozyDrpyRuntime(
      request: (scope, url, options) async {
        requests.add(url);
        final content = switch (Uri.parse(url).path) {
          '/lib/drpy2.min.js' => framework,
          '/lib/peer.js' => 'export const value = "peer-ok";',
          '/a.js' || '/b.js' => rule,
          '/list' => '<html><div class="movie">跨平台影片</div></html>',
          _ => throw StateError('unexpected: $url'),
        };
        return {'code': 200, 'content': content, 'headers': {}};
      },
    );
    final engine = CozyHttpEngine(drpy: runtime);
    addTearDown(engine.close);
    final a = source('a');
    expect(
      (await engine.browse(a, query: '测试')).videos.single.title,
      '跨平台影片测试',
    );
    final detail = await engine.detail(a, 'id');
    final episode = detail.lines.single.episodes.single;
    expect(episode.url.toString(), 'opaque-video-id');
    final playback = await engine.play(a, episode);
    expect(
      playback.url.toString(),
      'https://media.test/stream?id=opaque-video-id',
    );
    expect(playback.headers['Referer'], 'https://site.test/');
    expect(playback.headers['X-Peer'], 'peer-ok');
    expect(playback.headers['X-Query'], '测试');
    // Switching rules must not leak local storage; cached modules remain usable.
    await engine.browse(source('b'));
    final fresh = await engine.play(source('b'), episode);
    expect(fresh.headers['X-Query'], '');
    final restored = await engine.play(a, episode);
    expect(restored.headers['X-Query'], '测试');
    expect(requests.where((u) => u.endsWith('peer.js')).length, 1);
  });

  test('shared framework does not deduplicate distinct rules', () {
    expect(
      cozySourceIdentity(source('a')),
      isNot(cozySourceIdentity(source('b'))),
    );
    expect(source('a').supported, isTrue);
    expect(source('a').isDrpy, isTrue);
  });

  test(
    'closing while sync HTTP waits wakes the worker without blocking UI',
    () async {
      final started = Completer<void>();
      final network = Completer<Map<String, dynamic>>();
      final runtime = CozyDrpyRuntime(
        request: (_, _, _) {
          started.complete();
          return network.future;
        },
      );
      final pending = runtime.call(source('a'), 'home', [false]);
      final failure = expectLater(pending, throwsStateError);
      await started.future;
      runtime.close();
      await failure;
      network.complete({'code': 0, 'content': '', 'headers': {}});
    },
  );

  test('JS CPU limit interrupts a looping rule', () async {
    final runtime = CozyDrpyRuntime(
      cpuLimit: const Duration(milliseconds: 100),
      request: (_, _, _) async => {
        'code': 200,
        'content': 'export default {init(){}, getRule(){return {title:"loop"}}, home(){while(true){}}};',
        'headers': {},
      },
    );
    addTearDown(runtime.close);
    await expectLater(
      runtime.call(source('a'), 'home', [false]),
      throwsStateError,
    );
  });

  test(
    'manual config imports resolve framework and rule against config URL',
    () async {
      final engine = CozyHttpEngine(
        client: MockClient(
          (_) async => http.Response(
            jsonEncode({
              'sites': [
                {
                  'key': 'a',
                  'type': 3,
                  'api': './lib/drpy2.min.js',
                  'ext': './js/a.js',
                },
                {'key': 'b', 'type': 3, 'api': 'csp_Test'},
              ],
            }),
            200,
          ),
        ),
      );
      addTearDown(engine.close);
      final sources = await engine.importSources(
        Uri.parse('https://rules.test/config.json'),
      );
      expect(
        sources.first.api.toString(),
        'https://rules.test/lib/drpy2.min.js',
      );
      expect(sources.first.ext, 'https://rules.test/js/a.js');
      expect(sources.last.api.toString(), 'csp_Test');
    },
  );
}
