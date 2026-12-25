import 'dart:async';
import 'dart:convert';

import 'package:cozytv/engine/ali_share.dart';
import 'package:cozytv/engine/cloud_index.dart';
import 'package:cozytv/engine/cloud_transfer.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/quark_share.dart';
import 'package:cozytv/ui/seek_bar.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class _Store implements TransferStore {
  final data = <String, String>{};
  @override
  Future<String?> read(String key) async => data[key];
  @override
  Future<void> write(String key, String value) async => data[key] = value;
}

class _Drive implements TemporaryDrive {
  _Drive([this.account = 'abc']);
  @override
  final String account;
  @override
  CozyCloudProvider get provider => CozyCloudProvider.quark;
  @override
  String get root => '0';
  final files = <DriveEntry>[
    (id: 'mine', name: 'keep.mkv', size: null, folder: false),
  ];
  final deleted = <String>[];
  bool offline = false;
  @override
  Future<List<DriveEntry>> list(String parent) async => switch (parent) {
    '0' => [(id: 'parent', name: 'CozyTV', size: null, folder: true)],
    'parent' => [(id: 'temp', name: '临时播放', size: null, folder: true)],
    'temp' => files.toList(),
    _ => throw StateError(parent),
  };
  @override
  Future<String> mkdir(String parent, String name) async =>
      throw StateError(name);
  @override
  Future<void> trash(String fileId) async {
    if (offline) throw StateError('offline');
    deleted.add(fileId);
    files.removeWhere((f) => f.id == fileId);
  }
}

http.Response _json(Object body) =>
    http.Response.bytes(utf8.encode(jsonEncode(body)), 200);
http.Response _video(http.Request r) {
  expect(r.headers['cookie'], isNull);
  expect(r.headers['authorization'], isNull);
  return http.Response.bytes(
    [0x1a, 0x45, 0xdf, 0xa3, ...List.filled(4092, 0)],
    206,
    headers: {'content-range': 'bytes 0-4095/9000000'},
  );
}

void main() {
  late _Store store;
  late _Drive drive;
  late CloudTransfers session;
  var prompts = 0;
  var saves = 0;
  var allow = true;
  setUp(() {
    prompts = saves = 0;
    allow = true;
    drive = _Drive();
    store = _Store();
    session = CloudTransfers(store, (p, n) async {
      prompts++;
      return allow;
    });
  });
  tearDown(() => session.close());
  Future<CozyPlayback?> open(String file, {String? returned}) =>
      session.resolve(
        drive: drive,
        share: 'share',
        file: file,
        name: '$file.mkv',
        save: (folder) async {
          saves++;
          expect(folder, 'temp');
          if (returned != null) return returned;
          drive.files.add((
            id: 'copy$file',
            name: '$file.mkv',
            size: null,
            folder: false,
          ));
          return 'copy$file';
        },
        play: (id) async =>
            drivePlayback(Uri.https('example.org', '/$id'), {}, {}),
      );
  test('approval is scoped to the account and denial persists', () async {
    allow = false;
    expect(await open('a'), isNull);
    expect(await open('b'), isNull);
    expect(prompts, 1);
    expect(saves, 0);
    drive = _Drive('different');
    expect(await session.permission(drive), isNull);
    allow = true;
    await open('a');
    expect(prompts, 2);
    expect(saves, 1);
  });
  test(
    'same episode reused, cleanup protects active and unrelated files',
    () async {
      await Future.wait([open('a'), open('a')]);
      expect(saves, 1);
      expect(await session.clean(drive), 1);
      expect(drive.deleted, isEmpty);
      await open('b');
      expect(drive.deleted, ['copya']);
      await session.close();
      expect(drive.deleted, ['copya', 'copyb']);
      expect(drive.files.single.id, 'mine');
      expect(await session.pending(drive), 0);
    },
  );
  test('skip namesakes and reject existing or original IDs', () async {
    expect(await open('keep'), isNull);
    expect(saves, 0);
    for (final id in ['mine', 'a']) {
      await expectLater(open('a', returned: id), throwsStateError);
    }
    expect(await session.pending(drive), 0);
    expect(drive.deleted, isEmpty);
  });
  test('cleanup retries after restart but leaves moved copies alone', () async {
    await open('a');
    drive.offline = true;
    await session.close();
    final retry = CloudTransfers(store, (_, _) async => false);
    drive.offline = false;
    expect(await retry.pending(drive), 1);
    expect(await retry.clean(_Drive('other')), 0);
    expect(await retry.clean(drive), 0);
    expect(drive.deleted, ['copya']);
    session = retry;
    await open('b');
    drive.files.removeWhere((f) => f.id == 'copyb');
    drive.files.add((
      id: 'replacement',
      name: 'b.mkv',
      size: null,
      folder: false,
    ));
    await retry.close();
    expect(drive.deleted, ['copya']);
  });
  test(
    'renamed files are retained and disabling stops future copies',
    () async {
      await open('a');
      drive.files.removeLast();
      drive.files.add((
        id: 'copya',
        name: 'keep-new.mkv',
        size: null,
        folder: false,
      ));
      await session.configure(drive, false);
      expect(await open('b'), isNull);
      expect(drive.deleted, isEmpty);
      expect(saves, 1);
    },
  );

  test('closing during consent never starts a transfer', () async {
    final answer = Completer<bool>();
    final started = Completer<void>();
    session = CloudTransfers(store, (_, _) async {
      started.complete();
      return answer.future;
    });
    final request = open('a');
    await started.future;
    final closed = session.close();
    answer.complete(true);
    await closed;
    expect(await request, isNull);
    expect(saves, 0);
    expect(store.data, isEmpty);
  });

  test(
    'late copy survives an early close for verified cleanup on next use',
    () async {
      final accepted = Completer<void>();
      final saved = Completer<String>();
      final result = session.resolve(
        drive: drive,
        share: 'share',
        file: 'source',
        name: 'episode.mkv',
        size: 9000000,
        verifyCopy: true,
        save: (_) {
          accepted.complete();
          return saved.future;
        },
        play: (_) async => fail('player was already closed'),
      );
      await accepted.future;
      final closing = session.close();
      saved.complete('copy');
      expect(await result, isNull);
      await closing;
      expect(await session.pending(drive), 1);
      expect(drive.deleted, isEmpty);
      drive.files.add((
        id: 'copy',
        name: 'episode.mkv',
        folder: false,
        size: 9000000,
      ));
      final next = CloudTransfers(store, (_, _) async => false);
      expect(await next.clean(drive), 0);
      expect(drive.deleted, ['copy']);
      expect(drive.files.single.id, 'mine');
    },
  );

  const file = (id: 'movie', token: 'token', name: 'movie.mkv', folder: false);
  const media = 'https://video-play-a.drive.quark.cn/test.m3u8';
  var projectReads = 0;
  var copyDownloads = 0;
  CozyQuarkShare quark({
    bool refuse = false,
    bool direct = false,
    bool delayedProject = false,
    bool denyStream = false,
    bool wrongSize = false,
    int hidden = 0,
    int missing = 0,
    bool shortClip = false,
    bool failedTask = false,
    int pendingTask = 0,
    bool rejectProject = false,
    bool nicknameOnly = false,
  }) {
    var playCount = 0;
    return CozyQuarkShare(
      parseCozyCloudShare('https://pan.quark.cn/s/demo')!,
      session: () => 'login',
      client: MockClient((r) async {
        expect(r.followRedirects, isFalse);
        if (r.url.host.startsWith('dl-')) return _video(r);
        final body = r.body.isEmpty ? {} : jsonDecode(r.body);
        http.Response ok(Object data) => _json({'code': 0, 'data': data});
        switch (r.url.pathSegments.last) {
          case 'info':
            if (nicknameOnly) return ok({'nickname': 'user'});
            return ok({'uid': 123});
          case 'token':
            return ok({'stoken': 'st'});
          case 'detail':
            return ok({
              'list': [
                {
                  'fid': file.id,
                  'file_name': file.name,
                  'share_fid_token': file.token,
                  'size': 9000000,
                  'duration': 6535,
                },
              ],
            });
          case 'download':
            if (!direct && body['pwd_id'] != null) {
              return http.Response('{"code":23018}', 400);
            }
            final id = direct ? 'movie' : 'copy';
            if (!direct) {
              copyDownloads++;
              if (copyDownloads <= missing) {
                return http.Response('{"code":21001}', 404);
              }
              if (shortClip) return http.Response('{"code":23018}', 400);
              if (delayedProject || denyStream) return _json({'code': 23018});
              expect(body, {
                'fids': ['copy'],
              });
            }
            return ok([
              {'fid': id, 'download_url': 'https://dl-a.drive.quark.cn/$id'},
            ]);
          case 'sort':
            final rows = await drive.list(r.url.queryParameters['pdir_fid']!);
            return ok({
              'list': [
                for (final f in rows)
                  if (f.id != 'copy' || hidden-- <= 0)
                    {
                      'fid': f.id,
                      'file_name': f.name,
                      'dir': f.folder,
                      'size': wrongSize ? 4 : 9000000,
                    },
              ],
            });
          case 'save':
            expect(body['pdir_fid'], delayedProject ? 'season2' : '0');
            expect(body['to_pdir_fid'], 'temp');
            expect(body['fid_list'], ['movie']);
            expect(body['fid_token_list'], ['token']);
            saves++;
            if (refuse) return _json({'code': 403});
            drive.files.add((
              id: 'copy',
              name: 'movie.mkv',
              size: null,
              folder: false,
            ));
            return ok({'task_id': 'job'});
          case 'task':
            expect(r.url.queryParameters['task_id'], 'job');
            return ok({
              'status': failedTask
                  ? 3
                  : pendingTask-- > 0
                  ? 1
                  : 2,
              'save_as': {
                'to_pdir_fid': 'temp',
                'save_as_top_fids': ['copy'],
              },
            });
          case 'project':
            projectReads++;
            if (rejectProject) return http.Response('{"code":14018}', 400);
            expect(body['fid'], 'copy');
            expect(body['supports'], contains('m3u8'));
            return ok({
              'video_list': [
                if (projectReads > 1)
                  {
                    'video_info': {'url': media, 'height': 1080},
                  },
              ],
            });
          case 'play':
            if (++playCount <= missing) {
              return http.Response('{"code":21001}', 404);
            }
            if (denyStream) return _json({'code': 403});
            if (delayedProject) return ok({'video_list': []});
            expect(body['fid'], 'copy');
            return ok({
              'video_list': [
                {
                  'video_info': {
                    'url': media,
                    'height': 1080,
                    if (shortClip) 'duration': 121,
                  },
                },
                {
                  'accessable': false,
                  'video_info': {'url': '$media?4k', 'height': 2160},
                },
              ],
            });
          case 'video_preview':
            return ok({
              'play_info': {'url': media},
            });
          case 'delete':
            expect(body['filelist'], ['copy']);
            await drive.trash(body['filelist'].single);
            return ok({});
          default:
            throw StateError(r.url.path);
        }
      }),
    );
  }

  test('Quark waits for task, visibility and both media indexes without saving twice', () async {
    projectReads = copyDownloads = 0;
    final api = quark(
      pendingTask: 1,
      hidden: 1,
      missing: 1,
      rejectProject: true,
      nicknameOnly: true,
    );
    addTearDown(api.close);
    final video = (await api.list()).files.single;
    final result = await api.playback(video, transfers: session);
    expect(result.renditions.keys, ['原画', '1080p']);
    expect(copyDownloads, 2);
    expect(projectReads, 0);
    expect(saves, 1);
    expect(drive.deleted, isEmpty);
    await session.close();
    expect(drive.deleted, ['copy']);
  });

  test(
    'repeated 21001 and 14018 fall back to preview with bounded reads',
    () async {
      projectReads = copyDownloads = 0;
      final api = quark(missing: 9, rejectProject: true);
      addTearDown(api.close);
      final result = await api.playback(
        (await api.list()).files.single,
        transfers: session,
      );
      expect(result.kind, CozyPlaybackKind.sharePreview);
      expect(result.previewLabel, contains('14018'));
      expect(
        cloudVideoLabel(result.rendition(null), const Duration(seconds: 121)),
        contains('分享预览仅 02:01，文件时长 1:48:55'),
      );
      expect(copyDownloads, 3);
      expect(projectReads, 1);
      expect(saves, 1);
      expect(drive.deleted, ['copy']);
    },
  );

  for (final wrong in [true, false]) {
    test(
      'never read or delete a ${wrong ? "wrong-sized copy" : "failed transfer"}',
      () async {
        projectReads = copyDownloads = 0;
        final api = quark(wrongSize: wrong, failedTask: !wrong);
        addTearDown(api.close);
        final result = await api.playback(
          (await api.list()).files.single,
          transfers: session,
        );
        expect(result.kind, CozyPlaybackKind.sharePreview);
        expect(copyDownloads, 0);
        expect(drive.deleted, isEmpty);
      },
    );
  }

  test(
    'never present 121 seconds as full video for a 6535 second file',
    () async {
      projectReads = copyDownloads = 0;
      final api = quark(shortClip: true, rejectProject: true);
      addTearDown(api.close);
      final result = await api.playback(
        (await api.list()).files.single,
        transfers: session,
      );
      expect(result.kind, CozyPlaybackKind.sharePreview);
      expect(projectReads, 1);
      expect(saves, 1);
    },
  );

  test('Quark direct success does not ask for any writes', () async {
    final api = quark(direct: true);
    expect(
      (await api.playback(file, transfers: session)).kind,
      CozyPlaybackKind.originalFile,
    );
    expect(prompts, 0);
    expect(saves, 0);
    api.close();
  });
  test('Quark task ID to original and authorized streams, release trashes only returned ID', () async {
    final api = quark();
    final playback = await api.playback(file, transfers: session);
    expect(playback.url.path, '/copy');
    expect(playback.renditions.keys, ['原画', '1080p']);
    expect(playback.rendition('1080p').kind, CozyPlaybackKind.driveTranscode);
    expect(playback.headers['Cookie'], isNull);
    await api.playback(file, transfers: session);
    expect(saves, 1);
    await session.close();
    expect(drive.deleted, ['copy']);
    api.close();
  });
  test('nested Quark file waits for authorized project stream without saving again', () async {
    projectReads = copyDownloads = 0;
    final api = quark(delayedProject: true);
    final season = await api.list(folder: 'season2');
    final playback = await api.playback(
      season.files.single,
      transfers: session,
    );
    expect(playback.kind, CozyPlaybackKind.driveTranscode);
    expect(playback.renditions.keys, ['1080p']);
    expect(saves, 1);
    expect(copyDownloads, 1);
    expect(projectReads, 2);
    expect(drive.deleted, isEmpty);
    await session.close();
    expect(drive.deleted, ['copy']);
    api.close();
  });
  test('no alternate endpoint or retry for a refused transcode', () async {
    projectReads = copyDownloads = 0;
    final api = quark(denyStream: true);
    final playback = await api.playback(file, transfers: session);
    expect(playback.kind, CozyPlaybackKind.sharePreview);
    expect(playback.previewLabel, contains('403'));
    expect(copyDownloads, 1);
    expect(projectReads, 0);
    expect(saves, 1);
    expect(drive.deleted, ['copy']);
    api.close();
  });
  test('preview explains disabled transfer and does not write files', () async {
    allow = false;
    final api = quark();
    final playback = await api.playback(file, transfers: session);
    expect(playback.previewLabel, contains('关闭自动转存'));
    expect(saves, 0);
    api.close();
  });
  test('Quark copy refused falls back to preview', () async {
    final api = quark(refuse: true);
    final playback = await api.playback(file, transfers: session);
    expect(playback.kind, CozyPlaybackKind.sharePreview);
    expect(playback.previewLabel, contains('临时转存失败'));
    expect(saves, 1);
    expect(drive.deleted, isEmpty);
    api.close();
  });
  test('Ali share with url field plays original without any writes', () async {
    final api = CozyAliShareClient(
      client: MockClient((r) async {
        switch (r.url.pathSegments.last) {
          case 'token':
            return _json({'access_token': 'login'});
          case 'get_share_token':
            return _json({'share_token': 'st'});
          case 'get_share_link_download_url':
            return _json({'url': 'https://cdn.alipan.com/video'});
          case 'video':
            return _video(r);
          default:
            fail('unexpected request');
        }
      }),
    );
    addTearDown(api.close);
    await api.signIn('refresh');
    final playback = await api.playback(const AliShare('shared', ''), (
      id: 'movie',
      driveId: 'owner',
      name: 'movie.mkv',
      folder: false,
    ), transfers: session);
    expect(playback.kind, CozyPlaybackKind.originalFile);
    expect(prompts, 0);
  });

  test('Ali copy uses personal drive and isolates share headers from media and trash', () async {
    var reads = 0;
    final api = CozyAliShareClient(
      client: MockClient((r) async {
        if (r.url.host == 'cdn.alipan.com') return _video(r);
        final body = jsonDecode(r.body);
        switch (r.url.pathSegments.last) {
          case 'token':
            return _json({
              'access_token': 'login',
              'resource_drive_id': 'personal',
            });
          case 'get_share_token':
            return _json({'share_token': 'st'});
          case 'get_share_link_download_url':
            return _json({});
          case 'list':
            expect(body['drive_id'], 'personal');
            final parent = body['parent_file_id'];
            final rows = await drive.list(parent == 'root' ? '0' : parent);
            return _json({
              'items': [
                for (final f in rows)
                  {
                    'file_id': f.id,
                    'name': f.name,
                    'type': f.folder ? 'folder' : 'file',
                  },
              ],
            });
          case 'batch':
            final row = body['requests'].single;
            if (row['url'] == '/file/copy') {
              expect(row['body']['to_drive_id'], 'personal');
              expect(row['body']['to_parent_file_id'], 'temp');
              expect(row['body']['file_id'], 'movie');
              expect(r.headers['x-share-token'], 'st');
              drive.files.add((
                id: 'copy',
                name: 'movie.mkv',
                size: null,
                folder: false,
              ));
            } else {
              expect(row['url'], '/recyclebin/trash');
              expect(r.headers['x-share-token'], isNull);
              await drive.trash(row['body']['file_id']);
            }
            return _json({
              'responses': [
                {
                  'status': 200,
                  'body': {'file_id': 'copy'},
                },
              ],
            });
          case 'get_download_url':
            expect(body['file_id'], 'copy');
            if (++reads == 1) return _json({});
            return _json({'url': 'https://cdn.alipan.com/video'});
          case 'get_video_preview_play_info':
            if (reads < 2) return _json({});
            return _json({
              'video_preview_play_info': {
                'live_transcoding_task_list': [
                  {
                    'status': 'finished',
                    'template_height': 720,
                    'url': 'https://cdn.alipan.com/hls',
                  },
                ],
              },
            });
          default:
            throw StateError(r.url.path);
        }
      }),
    );
    await api.signIn('refresh');
    final playback = await api.playback(const AliShare('shared', ''), (
      id: 'movie',
      driveId: 'owner',
      name: 'movie.mkv',
      folder: false,
    ), transfers: session);
    expect(playback.renditions.keys, ['原画', '720p']);
    expect(reads, 2);
    await session.close();
    expect(drive.deleted, ['copy']);
    api.close();
  });
}
