import 'dart:async';

import 'package:cozytv/engine/cloud_index.dart';
import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/room_source.dart';
import 'package:flutter_test/flutter_test.dart';

class _FlakyCatalog extends _Catalog {
  _FlakyCatalog(super.video);
  int browseFailures = 1;
  int detailFailures = 1;

  @override
  Future<CozyPage> browse(
    CozySource source, {
    String query = '',
    int page = 1,
  }) {
    if (browseFailures > 0) {
      browseFailures--;
      return Future.error(TimeoutException('slow source'));
    }
    return super.browse(source, query: query, page: page);
  }

  @override
  Future<CozyVideo> detail(CozySource source, String id) {
    if (detailFailures > 0) {
      detailFailures--;
      return Future.error(const CozyHttpException(503));
    }
    return super.detail(source, id);
  }
}

class _Catalog extends CozyHttpEngine {
  _Catalog(this.video);
  final CozyVideo video;
  final pages = <int>[];
  @override
  Future<CozyPage> browse(
    CozySource source, {
    String query = '',
    int page = 1,
  }) async {
    expect(query, video.title);
    pages.add(page);
    return CozyPage(
      page == 1 ? [CozyVideo(id: 'wrong', title: video.title)] : [video],
      page,
      2,
    );
  }

  @override
  Future<CozyVideo> detail(CozySource source, String id) async {
    expect(id, video.id);
    return video;
  }
}

void main() {
  final source = CozySource(
    id: 'one',
    name: '综合',
    api: Uri.https('example.com', '/api'),
  );
  final stream = Uri.https('cdn.example.com', '/movie.m3u8');
  final episode = CozyEpisode('网盘里的故事', stream, flag: 'ffm3u8');

  test('use only the local enabled source and unambiguous line; never send signed URLs', () async {
    final first = CozyEpisode('01', stream, flag: 'main');
    final second = CozyEpisode(
      '02',
      stream.replace(query: 'secret=mine'),
      flag: 'main',
    );
    final main = CozyLine('main', [first, second]);
    final alt = CozyLine('other', [second]);
    final video = CozyVideo(
      id: 'https://example.com?id=private',
      title: '故事',
      lines: [alt, main],
    );
    final target = roomTarget(source, video, main, second)!;
    expect(target.toString(), isNot(contains('private')));
    expect(target.toString(), isNot(contains('secret')));
    final local = source.withDiscovery(id: 'different-local-id');
    final engine = _Catalog(video);
    addTearDown(engine.close);
    Future<RoomSelection?> lookup(
      List<CozySource> sources, {
      bool active = true,
    }) => findRoomSelection(
      sources: sources,
      engineFor: (_) => engine,
      title: video.title,
      target: target,
      active: () => active,
    );
    expect(await lookup([]), isNull);
    expect(await lookup([local], active: false), isNull);
    expect(
      await lookup([
        CozySource(
          id: source.id,
          name: source.name,
          api: Uri.https('other.example.com', '/api'),
        ),
      ]),
      isNull,
    );
    expect(engine.pages, isEmpty);
    final result = await lookup([local]);
    expect(result!.episode, same(second));
    expect(engine.pages, [1, 2]);
    expect(
      roomEpisode(
        local,
        video,
        CozyVideo(id: video.id, title: video.title, lines: [alt]),
        target,
      ),
      isNull,
    );
    expect(
      roomEpisode(
        local,
        video,
        CozyVideo(id: video.id, title: video.title, lines: [main, main]),
        target,
      ),
      isNull,
    );
    expect(
      roomTarget(local, video, CozyLine('夸克网盘', [second]), second),
      isNull,
    );
  });

  test('room lookup retries a transient network failure once', () async {
    final line = CozyLine('main', [episode]);
    final video = CozyVideo(id: 'v1', title: '故事', lines: [line]);
    final target = roomTarget(source, video, line, episode)!;
    final engine = _FlakyCatalog(video);
    addTearDown(engine.close);
    final result = await findRoomSelection(
      sources: [source],
      engineFor: (_) => engine,
      title: video.title,
      target: target,
      active: () => true,
    );
    expect(result?.episode, same(episode));
    expect(engine.browseFailures, 0);
    expect(engine.detailFailures, 0);
  });

  test('only supported ordinary enabled sources join the shared set', () {
    expect(roomSourceKey(source), matches(RegExp(r'^[a-f0-9]{64}$')));
    expect(roomSourceKey(source.withDiscovery(id: 'other')), roomSourceKey(source));
    expect(roomSourceKey(source), isNot(roomSourceKey(CozySource(id: 'two', name: 'two', api: Uri.https('example.com', '/api2')))));
    expect(allowsRoomSource(source), isTrue);
    expect(allowsRoomSource(null), isFalse);
    expect(
      allowsRoomSource(
        CozySource(
          id: 'cloud',
          name: '网盘目录',
          api: Uri.https('example.com', '/cloud'),
          type: 3,
          ext: 'cozytv:catalog',
        ),
      ),
      isFalse,
    );
    expect(
      allowsRoomSource(
        CozySource(
          id: 'cloud-url',
          name: '云地址',
          api: Uri.parse('cozycloud://episode/1'),
        ),
      ),
      isFalse,
    );
    expect(
      allowsRoomSource(
        CozySource(
          id: 'unsupported',
          name: '未适配',
          api: Uri.https('example.com', '/plugin.py'),
          type: 3,
          ext: 'plugin.py',
        ),
      ),
      isFalse,
    );
  });

  test('ordinary line remains eligible independently of movie title', () {
    expect(allowsRoomEpisode(source, episode), isTrue);
    expect(allowsRoomMedia(CozyPlayback(stream)), isTrue);
    expect(
      allowsRoomMedia(CozyPlayback(Uri.https('notbaidupcs.com', '/'))),
      isTrue,
    );
  });

  test(
    'private resolvers and every drive catalog stay private on plain streams',
    () {
      expect(allowsRoomEpisode(null, episode), isFalse);
      for (final suffix in ['', ':wogg', ':pomo']) {
        final catalog = CozySource(
          id: source.id,
          name: source.name,
          api: source.api,
          type: 3,
          ext: 'cozytv:catalog$suffix',
        );
        expect(allowsRoomEpisode(catalog, episode), isFalse);
      }
      for (final kind in [
        CozyPlaybackKind.sharePreview,
        CozyPlaybackKind.originalFile,
        CozyPlaybackKind.temporaryFile,
      ]) {
        expect(
          allowsRoomMedia(
            CozyPlayback(Uri.parse('http://127.0.0.1:8888/file'), kind: kind),
          ),
          isFalse,
        );
      }
    },
  );

  test(
    'mixed sources block drive flags, shares and resolved drive renditions',
    () {
      for (final flag in [
        '夸克4K',
        'UC 网盘',
        '百度网盘',
        '阿里云盘',
        'quark-2',
        'alipan',
      ]) {
        expect(
          allowsRoomEpisode(source, CozyEpisode('1', stream, flag: flag)),
          isFalse,
          reason: flag,
        );
      }
      final urls = [
        Uri.parse('cozycloud://episode/1'),
        for (final provider in CozyCloudProvider.values)
          for (final host in provider.shareHosts) Uri.https(host, '/s/id'),
        for (final host in [
          'dl-a.drive.quark.cn',
          'dl-b.drive.uc.cn',
          'x.pds.yun.cn',
          'x.baidupcs.com',
          'x.alicloudccp.com',
        ])
          Uri.https(host, '/file'),
      ];
      for (final url in urls) {
        expect(
          allowsRoomEpisode(source, CozyEpisode('1', url)),
          isFalse,
          reason: '$url',
        );
        final media = CozyPlayback(stream, renditions: {'4K': url});
        expect(allowsRoomMedia(media.rendition('4K')), isFalse, reason: '$url');
      }
    },
  );
}
