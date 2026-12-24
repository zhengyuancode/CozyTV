import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/cloud_index.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/quark_share.dart';
import 'package:cozytv/ui/quark_account.dart';
import 'package:cozytv/ui/watch.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

// Flutter's widget binding normally returns 400 for all requests. This test
// exercises a real loopback socket with a MockClient for every upstream call.
class _LocalHttp extends HttpOverrides {
  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..findProxy = (url) {
          if (url.host != '127.0.0.1') {
            throw StateError('Only loopback allowed');
          }
          return 'DIRECT';
        };
}

// Only the movie bytes are live. Account, copy and cleanup stay local.
class _PublicSample extends http.BaseClient {
  _PublicSample(this.mock, this.mirror);
  final http.Client mock;
  final Uri mirror;
  final _network = http.Client();
  final offsets = <int>[];

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request.url.host != 'dl-a.drive.quark.cn') return mock.send(request);
    final range = request.headers['range'];
    if (range == null || !range.startsWith('bytes=')) {
      throw StateError('range required');
    }
    offsets.add(int.parse(range.substring(6).split('-').first));
    final upstream = http.AbortableRequest(
      'GET',
      mirror,
      abortTrigger: request is http.AbortableRequest
          ? request.abortTrigger
          : null,
    )..followRedirects = false;
    upstream.headers['Range'] = range;
    return _network.send(upstream);
  }

  @override
  void close() {
    mock.close();
    _network.close();
  }
}

class _RangeClient extends http.BaseClient {
  _RangeClient(this.mock, this.readPart);
  final http.Client mock;
  final Future<http.StreamedResponse> Function(http.AbortableRequest, int, int)
  readPart;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) {
    if (request is! http.AbortableRequest) return mock.send(request);
    final range = request.headers['range']!.substring(6).split('-');
    return readPart(request, int.parse(range.first), int.parse(range.last));
  }

  @override
  void close() => mock.close();
}

class _OnlineHttp extends HttpOverrides {}

class _Provider {
  int? sampleSize;
  bool interruptChunk = false;
  bool wrongChunk = false;
  http.Client? mediaClient;
  String uid = 'one';
  Map<String, dynamic>? profile;
  String accountCode = 'OK';
  String cookie = 'private-session';
  int accountStatus = 200;
  final store = <String, String>{};
  final calls = <String>[];
  final folders = <String, List<Map>>{
    '0': [],
    'app': [],
    'tmp': [
      {'fid': 'personal', 'dir': false, 'file_name': 'private.mp4'},
    ],
  };
  bool original = true;
  bool directLimit = false;
  bool nativeDownload = false;
  Map<String, dynamic>? nativeItem;
  bool nativeBlocked = false;
  bool directoryGrant = false;
  bool rejectSave = false;
  bool missingTask = false;
  bool storageBroken = false;
  bool failedTask = false;
  int pendingPolls = 0;
  bool excerpt = false;
  bool emptyPlay = false;
  bool projectEmpty = false;
  bool lowOnly = false;
  bool allowUhd = false;
  int invisible = 0;
  int folderLag = 0;
  int missing = 0;
  bool projectInvalid = false;
  String? downloadGrant;
  String? transcodeGrant;
  String? availableResolution;
  int hlsHeight = 1080;
  http.Response Function(http.Request)? hls;
  DateTime now = DateTime.utc(2026, 12, 19);
  bool expiredGrant = false;
  List<int>? movie;
  final offsets = <int>[];
  bool requireGrant = false;
  bool redirect = false;
  String mountDestination = 'https://dl-a.drive.quark.cn/media';
  int? mountLength;
  bool uhdCopy = false;
  bool deniedTiers = false;
  bool combinedOnly = false;
  String? tierUrl;
  String? savedLink;
  bool largeDirectory = false;
  bool nestedUhd = false;
  bool hlsOnlyHd = false;
  Completer<void>? saveWait;
  final saveStarted = Completer<void>();
  bool rejectDelete = false;
  bool delayedDelete = false;
  bool taskOffline = false;
  String savedId = 'copy';
  final batches = <String>[];
  final removed = <String>[];
  List<Map> get contents => folders[batches.last]!;
  final alternatives = <CozyCloudShare>[];
  bool differentSize = false;
  bool fullAlternative = false;
  bool mixedQuality = false;
  final readKeys = <String>[];
  void useDownloadGrant() {
    requireGrant = true;
    downloadGrant = '__puus=range-grant; Path=/; Domain=.quark.cn; Secure';
  }

  late final share = CozyQuarkShare(
    parseCozyCloudShare('https://pan.quark.cn/s/demo')!,
    alternatives: alternatives,
    alternativeClient: () {
      var uhd = false;
      return MockClient((r) async {
        if (mixedQuality && r.url.pathSegments.last == 'token') {
          uhd = r.body.contains('second');
          if (uhd) await Future<void>.delayed(const Duration(milliseconds: 50));
        }
        final op = r.url.pathSegments.last;
        calls.add('alternate-$op');
        if (nestedUhd && op == 'token' && !r.body.contains('third')) {
          return http.Response('{"code":41006}', 404);
        }
        if (nestedUhd && op == 'detail') {
          final folder = r.url.queryParameters['pdir_fid'];
          if (folder == '0' || folder == 'parent') {
            return http.Response(
              jsonEncode({
                'code': 0,
                'data': {
                  'list': [
                    {
                      'fid': folder == '0' ? 'parent' : 'sub',
                      'file_name': 'season',
                      'dir': true,
                    },
                  ],
                },
              }),
              200,
            );
          }
        }
        if (op == 'download') return http.Response('{"code":23018}', 400);
        final data = switch (op) {
          'token' => {'stoken': 'other'},
          'detail' => {
            'list': [
              {
                'fid': 'other',
                'file_name': 'a.mp4',
                'duration': 6535,
                'size': differentSize ? 1 : 9000000,
                'share_fid_token': 'other',
              },
            ],
          },
          'video_preview' => {
            'play_info': {
              if (nestedUhd || uhd) 'resolution': 'FOUR_K' else 'height': 1080,
              'duration': fullAlternative ? 6535 : 121,
              'url': 'https://video-play-a.drive.quark.cn/alternate',
            },
          },
          _ => throw StateError('unexpected $op'),
        };
        return http.Response(jsonEncode({'code': 0, 'data': data}), 200);
      });
    },
    session: () => cookie,
    client: MockClient(handle),
  );
  Future<QuarkShareFile> select() async =>
      (await share.list(folder: 'season')).files.first;
  QuarkTemporaryDrive drive() {
    final drive = QuarkTemporaryDrive(
      cookie,
      client: mediaClient ?? MockClient(handle),
      now: () => now,
      read: (key) async {
        readKeys.add(key);
        return store[key];
      },
      write: (key, value) async {
        if (storageBroken) throw StateError('storage unavailable');
        if (value == null) {
          store.remove(key);
        } else {
          store[key] = value;
        }
      },
    );
    addTearDown(drive.close);
    return drive;
  }

  Future<http.Response> handle(http.Request r) async {
    final op = r.url.pathSegments.last;
    final folderDelete =
        op == 'delete' &&
        batches.contains(jsonDecode(r.body)['filelist'].single);
    final native = (r.headers['user-agent'] ?? '').startsWith('CozyTV/');
    final full = op == 'download' && native;
    if (full || op == 'project' || (nativeDownload && op == 'media')) {
      expect(native, isTrue);
      expect(r.headers['user-agent'], contains('quark-cloud-drive/'));
    }
    calls.add(
      full
          ? 'nativeDownload'
          : folderDelete
          ? 'deleteFolder'
          : op,
    );
    http.Response ok(Object data) => http.Response.bytes(
      utf8.encode(jsonEncode({'code': 0, 'data': data})),
      200,
    );
    expect(r.followRedirects, isFalse);
    if (r.url.host == 'mount.example') {
      expect(r.url.pathSegments, [
        'dav',
        '夸克',
        'CozyTV',
        '临时播放',
        batches.single,
        'a.mp4',
      ]);
      expect(r.headers['cookie'], isNull);
      expect(
        r.headers['authorization'],
        'Basic ${base64.encode(utf8.encode("user:pass"))}',
      );
      if (mountLength case final length?) {
        return http.Response.bytes(
          [0x1a, 0x45, 0xdf, 0xa3, ...List.filled(4092, 0)],
          206,
          headers: {'content-range': 'bytes 0-4095/$length'},
        );
      }
      return http.Response('', 302, headers: {'location': mountDestination});
    }
    expect(r.headers['authorization'], isNull);
    if (hls != null && r.url.host == 'video-play-a.drive.quark.cn') {
      expect(r.headers['cookie'], '__puus=transcode-grant');
      return hls!(r);
    }
    if (op == '1080' && movie == null) {
      expect(r.url.host, 'video-play-a.drive.quark.cn');
      expect(r.headers['cookie'], '__puus=transcode-grant');
      expect(r.headers['range'], 'bytes=12-15');
      expect(r.headers['referer'], 'https://pan.quark.cn/');
      if (expiredGrant) return http.Response('', 412);
      return http.Response.bytes(
        [1, 2, 3, 4],
        206,
        headers: {'content-range': 'bytes 12-15/100000'},
      );
    }
    if (op == 'media' || op == '1080') {
      expect(r.headers['cookie'], requireGrant ? '__puus=range-grant' : isNull);
      expect(
        r.url.host,
        op == 'media' ? 'dl-a.drive.quark.cn' : 'video-play-a.drive.quark.cn',
      );
      if (nativeBlocked) return http.Response('', 412);
      if (movie case final bytes?) {
        final range = RegExp(r'^bytes=(\d+)-(\d*)$')
            .firstMatch(r.headers['range'] ?? '');
        if (range == null) return http.Response.bytes(bytes, 200);
        final start = int.parse(range[1]!);
        offsets.add(start);
        if (start >= bytes.length) return http.Response('', 416);
        final end = int.tryParse(range[2]!) ?? bytes.length - 1;
        return http.Response.bytes(
          bytes.sublist(start, end + 1),
          206,
          headers: {'content-range': 'bytes $start-$end/${bytes.length}'},
        );
      }
      if (redirect) {
        return http.Response(
          '',
          302,
          headers: {'location': 'https://external.example/leak'},
        );
      }
      if (r.headers['range'] == 'bytes=8999996-8999999') {
        if (interruptChunk) throw http.ClientException('interrupted');
        return http.Response.bytes(
          [1, 2, 3, 4],
          206,
          headers: {
            'content-range': wrongChunk
                ? 'bytes 0-3/9000000'
                : 'bytes 8999996-8999999/9000000',
          },
        );
      }
      if (r.headers['range'] == 'bytes=1234-1237') {
        return http.Response.bytes(
          [4, 5, 6, 7],
          206,
          headers: {
            'content-range': 'bytes 1234-1237/9000000',
            'set-cookie': 'ignored=test',
          },
        );
      }
      expect(r.headers['range'], 'bytes=0-4095');
      return http.Response.bytes(
        [0x1a, 0x45, 0xdf, 0xa3, ...List.filled(4092, 0)],
        206,
        headers: {'content-range': 'bytes 0-4095/9000000'},
      );
    }
    expect(r.url.host, switch (op) {
      'info' => 'pan.quark.cn',
      'project' => 'drive.quark.cn',
      'video_preview' => 'drive-h.quark.cn',
      _ => 'drive-pc.quark.cn',
    });
    expect(
      r.headers['cookie'],
      ['download', 'play', 'project'].contains(op) && transcodeGrant != null
          ? 'private-session'
          : cookie,
    );
    final body = r.bodyBytes.isEmpty
        ? {}
        : jsonDecode(utf8.decode(r.bodyBytes)) as Map;
    switch (op) {
      case 'info':
        expect(r.headers['origin'], 'https://pan.quark.cn');
        expect(r.headers['cache-control'], 'no-store');
        return http.Response.bytes(
          utf8.encode(
            jsonEncode({
              'code': accountCode,
              'data': profile ?? {'uid': uid},
            }),
          ),
          accountStatus,
        );
      case 'token':
        return ok({'stoken': 'share-secret'});
      case 'detail':
        return ok({
          'list': [
            for (final n in ['a', 'b'])
              {
                'fid': n,
                'file_name': '$n.mp4',
                if (directLimit) 'duration': 6535,
                'size': sampleSize ?? movie?.length ?? 9000000,
                'dir': false,
                'share_fid_token': 'file-$n',
              },
          ],
        });
      case 'sort':
        if (!saveStarted.isCompleted &&
            batches.contains(r.url.queryParameters['pdir_fid']) &&
            folderLag-- > 0) {
          return http.Response('{"code":21001}', 404);
        }
        if (saveStarted.isCompleted &&
            batches.contains(r.url.queryParameters['pdir_fid']) &&
            invisible-- > 0) {
          return ok({'list': []});
        }
        final listing = {'list': folders[r.url.queryParameters['pdir_fid']]!};
        if (directoryGrant &&
            batches.contains(r.url.queryParameters['pdir_fid'])) {
          return http.Response(
            jsonEncode({'code': 0, 'data': listing}),
            200,
            headers: {
              'set-cookie':
                  '__puus=range-grant; Path=/; Domain=.quark.cn; Secure',
            },
          );
        }
        return ok(listing);
      case 'file':
        if (body['pdir_fid'] == 'tmp') {
          final id = body['file_name'] as String;
          expect(id, matches(RegExp(r'^play_[0-9a-f]{24}$')));
          expect(batches, isNot(contains(id)));
          batches.add(id);
          folders['tmp']!.add({'fid': id, 'dir': true, 'file_name': id});
          folders[id] = [];
          return ok({'fid': id});
        }
        final root = body['pdir_fid'] == '0';
        final id = root ? 'app' : 'tmp';
        expect(body['file_name'], root ? 'CozyTV' : '临时播放');
        folders[body['pdir_fid']]!.add({
          'fid': id,
          'file_name': body['file_name'],
          'dir': true,
        });
        return ok({'fid': id});
      case 'save':
        if (rejectSave) return http.Response('{"code":403}', 403);
        if (!saveStarted.isCompleted) saveStarted.complete();
        await saveWait?.future;
        expect(body['fid_list'], ['a']);
        expect(body['fid_token_list'], ['file-a']);
        expect(body['to_pdir_fid'], batches.last);
        expect(body['pwd_id'], 'demo');
        expect(body['stoken'], 'share-secret');
        expect(body['pdir_fid'], 'season');
        contents.add({
          'fid': 'copy',
          'file_name': 'a.mp4',
          if (savedLink != null) 'dlink': savedLink,
          if (largeDirectory) 'metadata': 'x' * 550000,
          if (uhdCopy) 'video_width': 3840,
          if (uhdCopy) 'video_height': 2160,
          'dir': false,
          'size': sampleSize ?? movie?.length ?? 9000000,
        });
        if (missingTask) return ok({});
        return ok({'task_id': 'job'});
      case 'task':
        expect(r.url.queryParameters['task_id'], 'job');
        if (taskOffline) return http.Response('offline', 503);
        return ok({
          'status': failedTask
              ? 3
              : pendingPolls-- > 0
              ? 1
              : 2,
          'save_as': {
            'save_as_top_fids': [savedId],
          },
        });
      case 'video_preview':
        return ok({
          'play_info': {
            'height': 810,
            'duration': 121,
            'url': 'https://video-play-a.drive.quark.cn/preview',
          },
        });
      case 'download':
        if (missing > 0) return http.Response('{"code":21001}', 404);
        if (downloadGrant != null) {
          return http.Response(
            jsonEncode({
              'code': 0,
              'data': [
                {
                  'fid': (body['fids'] as List).single,
                  'download_url': 'https://dl-a.drive.quark.cn/media',
                },
              ],
            }),
            200,
            headers: {'set-cookie': downloadGrant!},
          );
        }
        if (full) {
          expect(body, {
            'fids': ['copy'],
          });
          expect(r.headers['cookie'], cookie);
          if (nativeItem != null) {
            return http.Response(
              jsonEncode({
                'code': 0,
                'data': [nativeItem],
              }),
              200,
              headers: {
                'set-cookie':
                    '__puus=range-grant; Domain=.quark.cn; Path=/; Secure',
              },
            );
          }
        }
        if (directLimit && !(full && nativeDownload)) {
          expect(body['fids'], [body.containsKey('pwd_id') ? 'a' : 'copy']);
          return http.Response(
            '{"code":23018,"msg":"download file size limit"}',
            400,
          );
        }
        expect(body, {
          'fids': ['copy'],
        });
        if (!original) return http.Response('denied', 403);
        return ok([
          {
            'fid': 'copy',
            'download_url': 'https://dl-a.drive.quark.cn/media',
            'size': sampleSize ?? movie?.length ?? 9000000,
          },
        ]);
      case 'project':
        if (projectInvalid) {
          return http.Response(
            '{"code":14018,"message":"data invalid: [plf_invalid]"}',
            400,
          );
        }
        expect(r.url.path, '/1/clouddrive/file/v2/play/project');
        expect(body['fid'], 'copy');
        expect(body['supports'], 'fmp4_av,m3u8,dolby_vision');
        return ok({
          'video_list': [
            if (!projectEmpty)
              for (final quality in ['HIGH', 'SUPER', 'FOUR_K'])
                {
                  'video_info': {
                    'resoultion': quality,
                    'accessable': quality != 'FOUR_K' || allowUhd,
                    'duration': 6535,
                    'url': 'https://video-play-a.drive.quark.cn/$quality',
                  },
                },
          ],
        });
      case 'play':
        if (missing-- > 0) return http.Response('{"code":21001}', 404);
        expect(body['fid'], 'copy');
        if (body['supports'] == 'm3u8' && hlsOnlyHd) {
          return ok({
            'video_list': [
              {
                'height': 2160,
                'duration': 121,
                'url': 'https://video-play-a.drive.quark.cn/short.m3u8',
              },
              {
                'height': 1080,
                'duration': 6535,
                'url': 'https://video-play-a.drive.quark.cn/full.m3u8',
              },
            ],
          });
        }
        if (combinedOnly && body['supports'] == 'fmp4,m3u8') {
          return ok({
            'video_list': [
              {
                'height': 2160,
                'available': true,
                'url': 'https://video-play-a.drive.quark.cn/full.m3u8',
                'duration': 6535,
              },
              {
                'height': 4320,
                'available': false,
                'url': 'https://video-play-a.drive.quark.cn/restricted',
              },
            ],
          });
        }
        if (emptyPlay) return ok({'video_list': []});
        if (transcodeGrant != null) {
          return http.Response(
            jsonEncode({
              'code': 0,
              'data': {
                'video_list': [
                  {
                    'video_info': {
                      'height': hlsHeight,
                      'url': hls == null
                          ? 'https://video-play-a.drive.quark.cn/1080'
                          : 'https://video-play-a.drive.quark.cn/a/master.m3u8?sig=private',
                    },
                  },
                  {
                    'video_info': {
                      'height': 720,
                      'url': 'https://other.pds.quark.cn/720',
                    },
                  },
                ],
              },
            }),
            200,
            headers: {'set-cookie': transcodeGrant!},
          );
        }
        return ok({
          'video_list': [
            if (tierUrl != null)
              {
                'video_info': {'height': 2160, 'url': '', 'play_url': tierUrl},
              },
            if (deniedTiers)
              for (final tier in ['4K', 'SUPER', 'HIGH'])
                {
                  'resoultion': tier,
                  'accessable': false,
                  'video_info': <String, dynamic>{},
                },
            if (availableResolution != null)
              {
                'resolution': availableResolution,
                'accessable': true,
                'video_info': {
                  'url': 'https://video-play-a.drive.quark.cn/uhd',
                },
              },
            for (final h in lowOnly ? [270] : [720, 1080, 2160])
              {
                'accessable': h != 2160,
                'video_info': {
                  'height': h,
                  if (excerpt) 'duration': 121,
                  'url': 'https://video-play-a.drive.quark.cn/$h',
                },
              },
            {'url': 'https://external.example/leak', 'height': 4320},
            {
              'fid': 'other',
              'url': 'https://video-play-a.drive.quark.cn/wrong',
              'height': 1440,
            },
          ],
        });
      case 'delete':
        final id = body['filelist'].single as String;
        removed.add(id);
        if (folderDelete) {
          expect(folders[id], isEmpty);
          folders.remove(id);
          folders['tmp']!.removeWhere((row) => row['fid'] == id);
          return ok({});
        }
        expect(body['filelist'], ['copy']);
        if (rejectDelete) return http.Response('denied', 403);
        if (delayedDelete) return ok({'task_id': 'later'});
        contents.removeWhere((row) => row['fid'] == 'copy');
        return ok({});
      default:
        fail('Unexpected request $op');
    }
  }
}

// Keep account verification pending until the widget test completes it.
class _WaitingDrive extends QuarkTemporaryDrive {
  _WaitingDrive()
    : super('test', read: (_) async => null, write: (_, _) async {});
  final lookup = Completer<bool?>();
  bool requested = false;
  bool granted = false;
  @override
  Future<bool?> enabled() {
    requested = true;
    return lookup.future;
  }

  @override
  Future<void> setEnabled(bool value) async {
    granted = value;
  }
}

void main() {
  late _Provider server;
  setUp(() {
    server = _Provider();
    addTearDown(server.share.close);
  });
  test('no cloud writes without affirmative per-account consent', () async {
    final drive = server.drive();
    final video = await server.select();
    expect(await drive.enabled(), isNull);
    await expectLater(
      drive.playback(server.share, video),
      throwsA(isA<QuarkShareError>()),
    );
    await drive.setEnabled(false);
    await expectLater(
      drive.playback(server.share, video),
      throwsA(isA<QuarkShareError>()),
    );
    expect(server.calls, isNot(contains('file')));
    expect(server.calls, isNot(contains('save')));
    await drive.setEnabled(true);
    server.uid = 'two';
    expect(await server.drive().enabled(), isNull);
  });
  test(
    'exit releases just the verified copy for the next automatic sweep',
    () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      await drive.playback(server.share, await server.select());
      await drive.close(cleanAfterPlayback: true);
      await server.drive().cleanPending(expiredOnly: true);
      expect(server.calls.where((op) => op == 'delete'), hasLength(1));
      expect(server.folders['tmp']!.single['fid'], 'personal');
      expect(await server.drive().pending(), isFalse);
    },
  );
  test('only selected episode is saved, quality change reuses it, manual cleanup only deletes verified copy', () async {
    final drive = server.drive();
    final file = await server.select();
    await drive.setEnabled(true);
    final media = await drive.playback(server.share, file);
    expect(media.kind, CozyPlaybackKind.temporaryFile);
    expect(media.url.path, '/media');
    expect(media.renditions.keys, ['原画', '1080p', '720p']);
    expect(media.rendition('1080p').url.path, '/1080');
    expect(media.headers.containsKey('Cookie'), false);
    expect(server.store.values.join(), isNot(contains('private-session')));
    expect(server.store.values.join(), isNot(contains('share-secret')));
    await drive.playback(server.share, file);
    expect(server.calls.where((op) => op == 'save').length, 1);
    expect(await drive.pending(), true);
    await expectLater(
      server.drive().cleanPending(),
      throwsA(isA<QuarkShareError>()),
    );
    expect(server.calls, isNot(contains('delete')));
    final requests = server.calls.length;
    await drive.close();
    await drive.close();
    expect(server.calls, hasLength(requests));
    await server.drive().cleanPending();
    expect(server.calls.where((op) => op == 'delete').length, 1);
    expect(server.folders['tmp']!.single['fid'], 'personal');
    expect(await server.drive().pending(), false);
  });
  test(
    'replay extends expiry and deferred cleanup respects active playback',
    () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      final file = await server.select();
      await drive.playback(server.share, file);
      await drive.close();
      server.now = server.now.add(const Duration(hours: 23));
      final reopen = server.drive();
      await reopen.playback(server.share, file);
      expect(server.calls.where((op) => op == 'save'), hasLength(1));
      server.now = server.now.add(const Duration(hours: 2));
      await expectLater(
        server.drive().cleanPending(expiredOnly: true),
        throwsA(isA<QuarkShareError>()),
      );
      await reopen.close();
      server.now = server.now.add(const Duration(hours: 23));
      await server.drive().cleanPending(expiredOnly: true);
      expect(server.removed, isEmpty);
      server.now = server.now.add(const Duration(hours: 1));
      await server.drive().cleanPending(expiredOnly: true);
      expect(server.removed, ['copy', server.batches.single]);
      expect(await server.drive().pending(), false);
    },
  );
  test(
    'renamed copy remains protected on replay, cleanup skips user content',
    () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      final file = await server.select();
      await drive.playback(server.share, file);
      await drive.close();
      final kept = server.contents;
      kept.single['file_name'] = 'mine.mp4';
      final retry = server.drive();
      await retry.playback(server.share, file);
      await retry.close();
      expect(server.batches, hasLength(2));
      expect(server.removed, isEmpty);
      server.now = server.now.add(const Duration(days: 2));
      await server.drive().cleanPending(expiredOnly: true);
      expect(kept.single['file_name'], 'mine.mp4');
      expect(server.removed, ['copy', server.batches.last]);
      expect(await server.drive().pending(), isTrue);
    },
  );
  test('a failed resolution is retried without a second transfer', () async {
    final drive = server.drive();
    await drive.setEnabled(true);
    final file = await server.select();
    server.original = false;
    server.emptyPlay = server.projectInvalid = true;
    await expectLater(
      drive.playback(server.share, file),
      throwsA(isA<QuarkShareError>()),
    );
    await drive.close();
    server.emptyPlay = false;
    final next = await server.drive().playback(server.share, file);
    expect(next.url.path, '/1080');
    expect(server.calls.where((op) => op == 'save'), hasLength(1));
    expect(server.removed, isEmpty);
  });
  test(
    'only two most recent entries are retained by automatic cleanup',
    () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      await drive.playback(server.share, await server.select());
      await drive.close();
      final key = server.store.keys.singleWhere((k) => !k.endsWith('.enabled'));
      final original = (jsonDecode(server.store[key]!) as List).single as Map;
      server.store[key] = jsonEncode([
        for (final name in ['newest', 'middle'])
          {...original, 'identity': name, 'fid': name, 'folder': name},
        original,
      ]);
      await server.drive().cleanPending(expiredOnly: true);
      expect(server.removed, ['copy', server.batches.single]);
      expect((jsonDecode(server.store[key]!) as List).map((r) => r['fid']), [
        'newest',
        'middle',
      ]);
    },
  );
  test('saved transcode uses only the scoped response grant, exposes 412 and refreshes without saving again', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      server.original = false;
      server.cookie = 'private-session; __puus=stale';
      server.transcodeGrant =
          '__puus=transcode-grant; Domain=.quark.cn; Path=/; Secure; HttpOnly';
      final drive = server.drive();
      await drive.setEnabled(true);
      final file = await server.select();
      final first = await drive.playback(server.share, file);
      expect(first.url.host, '127.0.0.1');
      expect(first.renditions['720p']!.host, 'other.pds.quark.cn');
      expect(first.headers.containsKey('Cookie'), isFalse);
      expect(server.store.toString(), isNot(contains('transcode-grant')));
      const headers = {'Range': 'bytes=12-15'};
      server.expiredGrant = true;
      expect((await http.get(first.url, headers: headers)).statusCode, 412);
      server.expiredGrant = false;
      final next = await drive.playback(server.share, file);
      expect(next.url, isNot(first.url));
      expect((await http.get(next.url, headers: headers)).bodyBytes, [
        1,
        2,
        3,
        4,
      ]);
      expect(server.calls.where((op) => op == 'save'), hasLength(1));
      await drive.close();
    }, _LocalHttp());
  });
  Future<CozyPlayback> openHls(
    http.Response Function(http.Request) handler,
  ) async {
    server.original = false;
    server.transcodeGrant =
        '__puus=transcode-grant; Domain=.quark.cn; Path=/; Secure; HttpOnly';
    server.hls = handler;
    final drive = server.drive();
    await drive.setEnabled(true);
    return drive.playback(server.share, await server.select());
  }

  test(
    'authorized HLS rewrites master, map and signed segments, preserving seeks',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final requests = <http.Request>[];
        final media = await openHls((r) {
          requests.add(r);
          if (r.url.path.endsWith('master.m3u8')) {
            return http.Response(
              '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=320000\nsub/list?sig=private\n',
              200,
            );
          }
          if (r.url.path.endsWith('list')) {
            return http.Response(
              '#EXTM3U\n#EXT-X-MAP:URI="../init.mp4?sig=private"\n'
              '#EXTINF:5,\nhttps://video-play-a.drive.quark.cn/media/first.m4s?sig=private\n'
              '#EXTINF:5,\nlast.m4s?sig=private\n#EXT-X-ENDLIST\n',
              200,
            );
          }
          return http.Response(
            'data',
            206,
            headers: {
              'content-range': 'bytes 20-23/100',
              'set-cookie': 'secret=hidden',
            },
          );
        });
        expect(media.url.host, '127.0.0.1');
        expect(media.headers.containsKey('Cookie'), isFalse);
        final master = await http.get(
          media.url,
          headers: {'Range': 'bytes=0-4095'},
        );
        expect(master.statusCode, 200);
        expect(master.body, isNot(contains('private')));
        expect(requests.single.headers['range'], isNull);
        final child = media.url.resolve(master.body.trim().split('\n').last);
        final vod = await http.get(child);
        expect(vod.body, isNot(contains('private')));
        expect(vod.body, isNot(contains('quark.cn')));
        final head = await http.head(child);
        expect(head.headers['content-length'], vod.bodyBytes.length.toString());
        expect(head.bodyBytes, isEmpty);
        expect(requests.length, 2);
        final refs = [
          RegExp(r'URI="([^"]+)"').firstMatch(vod.body)![1]!,
          ...vod.body.split('\n').where((line) => line.startsWith('/')),
        ];
        for (final ref in refs) {
          final response = await http.get(
            child.resolve(ref),
            headers: {'Range': 'bytes=20-23'},
          );
          expect(response.statusCode, 206);
          expect(response.headers['content-range'], 'bytes 20-23/100');
          expect(response.headers['set-cookie'], isNull);
          expect(requests.last.headers['range'], 'bytes=20-23');
        }
        expect(requests.map((r) => r.url.path), [
          '/a/master.m3u8',
          '/a/sub/list',
          '/a/init.mp4',
          '/media/first.m4s',
          '/a/sub/last.m4s',
        ]);
        expect(requests.every((r) => r.url.query == 'sig=private'), isTrue);
        expect((await http.get(child.replace(query: 'x=1'))).statusCode, 404);
      }, _LocalHttp());
    },
  );

  test('HLS rejects unsafe references and redirects and reports 412', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      var upstream = http.Response('', 412);
      final media = await openHls((r) => upstream);
      expect((await http.get(media.url)).statusCode, 412);
      upstream = http.Response(
        '',
        302,
        headers: {'location': 'https://example.org/redirect'},
      );
      expect((await http.get(media.url)).statusCode, 502);
      for (final line in [
        '//example.org/a.ts',
        'http://127.0.0.1/',
        'file:///tmp/a.ts',
        '#EXT-X-MAP:URI="https://example.org/test.mp4"',
        '#EXT-X-KEY:METHOD=AES-128,URI="https://attacker@video-play-a.drive.quark.cn/key"',
      ]) {
        upstream = http.Response('#EXTM3U\n$line\n', 200);
        expect((await http.get(media.url)).statusCode, 502);
      }
    }, _LocalHttp());
  });
  test(
    'authorized original on a share gets scoped ranges without saving',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        server.useDownloadGrant();
        final media = await server.share.playback(await server.select());
        expect(media.kind, CozyPlaybackKind.originalFile);
        expect(media.url.host, '127.0.0.1');
        expect(media.headers.containsKey('Cookie'), isFalse);
        final result = await http.get(
          media.url,
          headers: {'Range': 'bytes=1234-1237'},
        );
        expect(result.bodyBytes, [4, 5, 6, 7]);
        expect(result.headers.containsKey('set-cookie'), isFalse);
        expect(server.calls, isNot(contains('save')));
        server.share.close();
        await expectLater(
          http.get(media.url),
          throwsA(isA<http.ClientException>()),
        );
      }, _LocalHttp());
    },
  );
  for (final resolution in ['FOUR_K', '3840x1600', '2160p', '4K']) {
    test(
      'prefers allowed $resolution after the original is size-limited',
      () async {
        server.directLimit = true;
        server.availableResolution = resolution;
        final drive = server.drive();
        await drive.setEnabled(true);
        final media = await drive.playback(server.share, await server.select());
        expect(media.url.path, '/uhd');
        expect(media.originalIssueCode, 23018);
        expect(
          media.renditions.values.any((u) => u.path.endsWith('/2160')),
          false,
        );
      },
    );
  }
  for (final (link, valid) in [
    (' //video-play-a.drive.quark.cn/play?token=x ', true),
    ('http://video-play-a.drive.quark.cn/play?token=x', true),
    ('http://video-play-a.drive.quark.cn.invalid/play', false),
    ('https://video-preview-a.drive.quark.cn/play', false),
    ('http://user@video-play-a.drive.quark.cn/play', false),
    ('http://video-play-a.drive.quark.cn:8080/play', false),
  ]) {
    test(
      'saved stream keeps HTTPS and validates alternative URL $link',
      () async {
        server.original = false;
        server.tierUrl = link;
        final drive = server.drive();
        await drive.setEnabled(true);
        final media = await drive.playback(server.share, await server.select());
        expect(media.url.scheme, 'https');
        expect(media.url.path, valid ? '/play' : '/1080');
        if (valid) expect(media.url.query, 'token=x');
        await drive.close();
      },
    );
  }
  test('unavailable original selects highest authorized transcode', () async {
    server.original = false;
    final drive = server.drive();
    await drive.setEnabled(true);
    final media = await drive.playback(server.share, await server.select());
    expect(media.url.path, '/1080');
    expect(media.renditions.keys, ['1080p', '720p']);
  });
  test(
    'new folder lookup retries 21001 without creating another folder',
    () async {
      server.folderLag = 1;
      final drive = server.drive();
      await drive.setEnabled(true);
      await drive.playback(server.share, await server.select());
      await drive.close();
      await server.drive().cleanPending();
      expect(server.calls.where((op) => op == 'save'), hasLength(1));
      expect(server.removed, ['copy', server.batches.single]);
    },
  );
  test(
    'an existing same-name file is isolated from playback and deletion',
    () async {
      server.folders['tmp']!.first['file_name'] = 'a.mp4';
      final drive = server.drive();
      await drive.setEnabled(true);
      await drive.playback(server.share, await server.select());
      await drive.close();
      await server.drive().cleanPending();
      expect(server.removed, ['copy', server.batches.single]);
      expect(server.folders['tmp']!.single['fid'], 'personal');
    },
  );
  test(
    'legacy missing copy stays protected and does not block new saves',
    () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      final key = server.store.keys.single.replaceFirst('.enabled', '');
      server.folders['0']!.add({
        'fid': 'app',
        'dir': true,
        'file_name': 'CozyTV',
      });
      server.folders['app']!.add({
        'fid': 'tmp',
        'dir': true,
        'file_name': '临时播放',
      });
      server.folders['tmp']!.first['file_name'] = 'a.mp4';
      final previous = jsonEncode({
        'account': key,
        'folder': 'tmp',
        'source': 'a',
        'name': 'a.mp4',
        'before': ['personal'],
        'fid': 'missing',
        'size': 9000000,
      });
      server.store[key] = previous;
      // Launch cleanup cannot discard a stale record by itself.
      await expectLater(drive.cleanPending(), throwsA(isA<QuarkShareError>()));
      final playback = await drive.playback(
        server.share,
        await server.select(),
      );
      expect(playback.kind, CozyPlaybackKind.temporaryFile);
      await drive.close();
      expect(server.calls.where((s) => s == 'save'), hasLength(1));
      await expectLater(
        server.drive().cleanPending(),
        throwsA(isA<QuarkShareError>()),
      );
      expect(server.removed, ['copy', server.batches.single]);
      expect((jsonDecode(server.store[key]!) as List).single['fid'], 'missing');
      expect(server.folders['tmp']!.single['fid'], 'personal');
    },
  );
  test(
    'a new file in the per-playback folder prevents folder removal',
    () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      await drive.playback(server.share, await server.select());
      server.contents.add({
        'fid': 'keep',
        'dir': false,
        'file_name': 'keep.mp4',
      });
      await drive.close();
      await server.drive().cleanPending();
      expect(server.removed, ['copy']);
      expect(server.contents.single['fid'], 'keep');
      expect(await server.drive().pending(), false);
    },
  );
  test('changed batch name protects its entire contents', () async {
    final drive = server.drive();
    await drive.setEnabled(true);
    await drive.playback(server.share, await server.select());
    server.folders['tmp']!.last['file_name'] = 'kept';
    await drive.close();
    await expectLater(
      server.drive().cleanPending(),
      throwsA(isA<QuarkShareError>()),
    );
    expect(server.removed, isEmpty);
    expect(await server.drive().pending(), true);
  });
  for (final change in ['rename', 'size', 'move', 'account', 'folder', 'dir']) {
    test('cleanup protects changed $change', () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      await drive.playback(server.share, await server.select());
      final row = server.contents.last;
      switch (change) {
        case 'rename':
          row['file_name'] = 'keep.mp4';
        case 'size':
          row['size'] = 101;
        case 'move':
          server.contents.removeLast();
        case 'account':
          server.uid = 'two';
        case 'folder':
          server.folders['app']!.first['fid'] = 'replacement';
        case 'dir':
          row['dir'] = true;
      }
      await drive.close();
      if (change == 'account') {
        await server.drive().cleanPending();
      } else {
        await expectLater(
          server.drive().cleanPending(),
          throwsA(isA<QuarkShareError>()),
        );
      }
      expect(server.calls, isNot(contains('delete')));
      server.uid = 'one';
      final recovery = server.drive();
      expect(await recovery.pending(), true);
      await recovery.forgetPending();
      expect(await recovery.pending(), false);
      expect(server.calls, isNot(contains('delete')));
    });
  }
  test('failed cleanup is retried only for the same account', () async {
    final drive = server.drive();
    await drive.setEnabled(true);
    await drive.playback(server.share, await server.select());
    server.rejectDelete = true;
    await drive.close();
    await expectLater(
      server.drive().cleanPending(),
      throwsA(isA<QuarkShareError>()),
    );
    server.rejectDelete = false;
    server.uid = 'two';
    await server.drive().cleanPending();
    expect(server.folders['tmp']!.length, 2);
    server.uid = 'one';
    final next = server.drive();
    expect(await next.pending(), true);
    await next.cleanPending();
    expect(await next.pending(), false);
    expect(server.folders['tmp']!.single['fid'], 'personal');
  });
  test(
    'a pending save task survives restart and resolves to one new ID',
    () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      server.taskOffline = true;
      await expectLater(
        drive.playback(server.share, await server.select()),
        throwsA(isA<QuarkShareError>()),
      );
      await drive.close();
      server.taskOffline = false;
      final next = server.drive();
      expect(await next.pending(), true);
      await next.cleanPending();
      expect(server.folders['tmp']!.single['fid'], 'personal');
    },
  );
  test('pre-existing IDs cannot be claimed by a task', () async {
    final drive = server.drive();
    await drive.setEnabled(true);
    server.savedId = 'personal';
    await expectLater(
      drive.playback(server.share, await server.select()),
      throwsA(isA<QuarkShareError>()),
    );
    await drive.close();
    await expectLater(
      server.drive().cleanPending(),
      throwsA(isA<QuarkShareError>()),
    );
    expect(server.calls, isNot(contains('delete')));
  });
  test(
    'an accepted deletion remains pending until the copy disappears',
    () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      await drive.playback(server.share, await server.select());
      server.delayedDelete = true;
      await drive.close();
      await expectLater(
        server.drive().cleanPending(),
        throwsA(isA<QuarkShareError>()),
      );
      final recovery = server.drive();
      expect(await recovery.pending(), true);
      server.contents.removeLast();
      await recovery.cleanPending();
      expect(await recovery.pending(), false);
      expect(server.calls.where((c) => c == 'delete').length, 1);
    },
  );

  test('never submits a save without a durable cleanup record', () async {
    final drive = server.drive();
    await drive.setEnabled(true);
    server.storageBroken = true;
    await expectLater(
      drive.playback(server.share, await server.select()),
      throwsStateError,
    );
    expect(server.calls, isNot(contains('save')));
  });
  test(
    'a lost task response is visible to recovery without deleting by name',
    () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      server.missingTask = true;
      await expectLater(
        drive.playback(server.share, await server.select()),
        throwsA(isA<QuarkShareError>()),
      );
      await drive.close();
      final next = server.drive();
      expect(await next.pending(), true);
      await expectLater(next.cleanPending(), throwsA(isA<QuarkShareError>()));
      expect(server.calls, isNot(contains('delete')));
    },
  );
  test('a definite save rejection does not lock the next playback', () async {
    final drive = server.drive();
    await drive.setEnabled(true);
    server.rejectSave = true;
    await expectLater(
      drive.playback(server.share, await server.select()),
      throwsA(isA<QuarkShareError>()),
    );
    await drive.close();
    expect(await server.drive().pending(), false);
    expect(server.calls, isNot(contains('delete')));
  });
  test(
    'a failed task containing an ID is never treated as a completed save',
    () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      server.failedTask = true;
      await expectLater(
        drive.playback(server.share, await server.select()),
        throwsA(isA<QuarkShareError>()),
      );
      await drive.close();
      expect(server.calls, isNot(contains('download')));
      expect(server.calls, isNot(contains('delete')));
    },
  );
  test(
    'switch during save keeps one copy and resumes without a second save',
    () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      server.saveWait = Completer<void>();
      final file = await server.select();
      final playing = expectLater(
        drive.playback(server.share, file),
        throwsA(isA<QuarkShareError>()),
      );
      await server.saveStarted.future;
      expect(await drive.pending(), true);
      final closing = drive.close();
      expect(identical(closing, drive.close()), true);
      server.saveWait!.complete();
      await playing;
      await closing;
      expect(server.calls, isNot(contains('delete')));
      expect(server.calls, isNot(contains('download')));
      final next = server.drive();
      expect(await next.pending(), true);
      final media = await next.playback(server.share, file);
      expect(server.calls.where((op) => op == 'save'), hasLength(1));
      expect(media.kind, CozyPlaybackKind.temporaryFile);
    },
  );

  test('verified nickname-only login supports transfer, transcode and cleanup without sharing consent', () async {
    server.profile = {'nickname': '相同昵称'};
    server.original = false;
    final drive = server.drive();
    expect(await drive.enabled(), isNull);
    expect(drive.sessionOnly, isTrue);
    await drive.setEnabled(true);
    final media = await drive.playback(server.share, await server.select());
    expect(media.url.path, '/1080');
    expect(await server.drive().enabled(), true);
    expect(server.store.toString(), isNot(contains(server.cookie)));
    expect(server.store.toString(), isNot(contains('相同昵称')));
    final first = server.cookie;
    server.cookie = 'different-session';
    final other = server.drive();
    expect(await other.enabled(), isNull);
    expect(await other.pending(), isFalse);
    await other.cleanPending();
    expect(server.calls, isNot(contains('delete')));
    server.cookie = first;
    await drive.close();
    await server.drive().cleanPending();
    expect(server.folders['tmp']!.single['fid'], 'personal');
  });

  test('existing ID permissions are retained when another UID spelling is returned', () async {
    final drive = server.drive();
    server.profile = {'uid': 123};
    await drive.setEnabled(true);
    for (final key in ['uid', 'user_id', 'userId']) {
      server.profile = {key: '123', 'nickname': '新昵称'};
      final current = server.drive();
      expect(await current.enabled(), true);
      expect(current.sessionOnly, false);
    }
  });

  test(
    'HTTP or provider errors, empty profiles and guest IDs fail closed',
    () async {
      final file = await server.select();
      for (final (status, code, data) in <(int, String, Map<String, dynamic>)>[
        (403, 'OK', {'nickname': 'existing'}),
        (401, 'OK', {'uid': 'one'}),
        (200, 'DENIED', {'uid': 'one'}),
        (200, 'OK', {}),
        (200, 'OK', {'nickname': '  '}),
        (200, 'OK', {'nickname': 'guest', 'uid': 0}),
        (200, 'OK', {'nickname': 'guest', 'is_login': false}),
      ]) {
        server.accountStatus = status;
        server.accountCode = code;
        server.profile = data;
        final drive = server.drive();
        await expectLater(
          drive.playback(server.share, file),
          throwsA(anyOf(isA<QuarkShareError>(), isA<QuarkLoginRequired>())),
        );
      }
      expect(server.store, isEmpty);
      expect(server.calls, isNot(contains('save')));
      expect(server.calls, isNot(contains('delete')));
    },
  );

  test('session-only pending record cannot be deleted by another login with the same nickname', () async {
    server.profile = {'nickname': 'same display name'};
    final drive = server.drive();
    await drive.setEnabled(true);
    await drive.playback(server.share, await server.select());
    server.rejectDelete = true;
    await drive.close();
    await expectLater(
      server.drive().cleanPending(),
      throwsA(isA<QuarkShareError>()),
    );
    server.rejectDelete = false;
    final first = server.cookie;
    server.cookie = 'other-authenticated-session';
    await server.drive().cleanPending();
    expect(server.folders['tmp']!.length, 2);
    server.cookie = first;
    await server.drive().cleanPending();
    expect(server.folders['tmp']!.single['fid'], 'personal');
  });

  test('23018 and 121s preview can use a permitted transcode after session consent', () async {
    server.directLimit = true;
    server.profile = {'nickname': 'test'};
    final video = await server.select();
    final preview = await server.share.playback(video);
    expect(preview.originalIssueCode, 23018);
    expect(
      isQuarkExcerpt(preview.previewDuration, preview.sourceDuration),
      isTrue,
    );
    expect(preview.kind, CozyPlaybackKind.sharePreview);
    expect(
      preview.sourceDuration,
      const Duration(hours: 1, minutes: 48, seconds: 55),
    );
    expect(
      previewWarning(const Duration(seconds: 121), preview.sourceDuration),
      contains('02:01'),
    );
    final drive = server.drive();
    expect(await drive.enabled(), isNull);
    expect(server.calls, isNot(contains('save')));
    await drive.setEnabled(true);
    final result = await drive.playback(server.share, video);
    expect(result.kind, CozyPlaybackKind.temporaryFile);
    expect(result.url.path, '/1080');
    expect(result.renditions.keys, ['1080p', '720p']);
    expect(server.calls.where((op) => op == 'save').length, 1);
    await drive.close();
    await server.drive().cleanPending();
    expect(await server.drive().pending(), false);
    expect(server.folders['tmp']!.single['fid'], 'personal');
  });

  test('pending task with a preassigned ID waits for completion', () async {
    server.pendingPolls = 2;
    final drive = server.drive();
    await drive.setEnabled(true);
    final stages = <String>[];
    await drive.playback(
      server.share,
      await server.select(),
      onProgress: stages.add,
    );
    expect(server.calls.where((op) => op == 'task').length, 3);
    expect(
      server.calls.lastIndexOf('task'),
      lessThan(server.calls.indexOf('download')),
    );
    expect(stages, contains(contains('正在转存当前视频')));
    expect(stages, contains(contains('正在等待夸克转存完成')));
  });

  for (final excerpt in [true, false]) {
    test(
      'project uses the saved file when normal stream is ${excerpt ? 'short' : 'missing'}',
      () async {
        server.directLimit = true;
        server.excerpt = excerpt;
        server.emptyPlay = !excerpt;
        final drive = server.drive();
        await drive.setEnabled(true);
        final result = await drive.playback(
          server.share,
          await server.select(),
        );
        expect(result.renditions.keys, ['超清', '高清']);
        expect(result.url, result.renditions['超清']);
        expect(result.url.host, '127.0.0.1');
        expect(result.sourceDuration?.inSeconds, 6535);
        expect(drive.canTryProject, false);
        expect(server.calls.where((op) => op == 'save'), hasLength(1));
        await drive.close();
        await server.drive().cleanPending();
        expect(server.calls.where((op) => op == 'delete'), hasLength(1));
      },
    );
  }
  for (final available in [true, false]) {
    test(
      'low tier supplemented only when authorized UHD is available ($available)',
      () async {
        server.lowOnly = true;
        server.directLimit = true;
        server.projectInvalid = !available;
        server.allowUhd = available;
        final drive = server.drive();
        await drive.setEnabled(true);
        final file = await server.select();
        final media = await drive.playback(server.share, file);
        expect(media.url, media.renditions[available ? '4K' : '270p']);
        if (available) expect(media.url.host, '127.0.0.1');
        expect(media.renditions.keys, contains('270p'));
        expect(server.calls.where((c) => c == 'save'), hasLength(1));
        expect(server.calls.where((c) => c == 'project'), hasLength(1));
        await drive.close();
      },
    );
  }
  test('alternate decoding attempt reuses exactly one copy', () async {
    final drive = server.drive();
    await drive.setEnabled(true);
    final file = await server.select();
    await drive.playback(server.share, file);
    expect(drive.canTryProject, true);
    final alternate = await drive.playback(
      server.share,
      file,
      projectOnly: true,
    );
    expect(alternate.url, alternate.renditions['超清']);
    final reconnected = await drive.playback(server.share, file);
    expect(reconnected.url, reconnected.renditions['超清']);
    expect(server.calls.where((c) => c == 'save'), hasLength(1));
    expect(server.calls.where((c) => c == 'download'), hasLength(1));
  });
  test(
    'no playable version after transfer still cleans only the copy',
    () async {
      server.directLimit = server.emptyPlay = server.projectEmpty = true;
      final drive = server.drive();
      await drive.setEnabled(true);
      await expectLater(
        drive.playback(server.share, await server.select()),
        throwsA(isA<QuarkShareError>()),
      );
      await drive.close();
      await server.drive().cleanPending();
      expect(server.folders['tmp']!.single['fid'], 'personal');
    },
  );

  test(
    '21001 after save waits for directory and retries reads, never saves twice',
    () async {
      server.invisible = 1;
      server.missing = 1;
      server.projectInvalid = true;
      final drive = server.drive();
      await drive.setEnabled(true);
      final playback = await drive.playback(
        server.share,
        await server.select(),
      );
      expect(playback.url.path, '/media');
      expect(server.calls.where((s) => s == 'save'), hasLength(1));
      expect(server.calls.where((s) => s == 'download'), hasLength(2));
      expect(server.calls, isNot(contains('project')));
      await drive.close();
      await server.drive().cleanPending();
      expect(server.calls.where((s) => s == 'delete'), hasLength(1));
    },
  );

  test('persistent 21001 stops before projection and only cleans one verified copy', () async {
    server.missing = 10;
    final drive = server.drive();
    await drive.setEnabled(true);
    await expectLater(
      drive.playback(server.share, await server.select()),
      throwsA(isA<QuarkShareError>().having((e) => e.code, 'code', 21001)),
    );
    expect(server.calls.where((s) => s == 'play'), hasLength(4));
    expect(server.calls, isNot(contains('project')));
    expect(server.calls.where((s) => s == 'save'), hasLength(1));
    await drive.close();
    await server.drive().cleanPending();
    expect(server.calls.where((s) => s == 'delete'), hasLength(1));
  });
  test('14018 does not pin failed project on subsequent refresh', () async {
    server.projectInvalid = true;
    final drive = server.drive();
    await drive.setEnabled(true);
    final file = await server.select();
    await drive.playback(server.share, file);
    await expectLater(
      drive.playback(server.share, file, projectOnly: true),
      throwsA(
        isA<QuarkShareError>().having(
          (e) => e.message,
          'cause',
          contains('14018'),
        ),
      ),
    );
    expect(drive.canTryProject, isFalse);
    final retry = await drive.playback(server.share, file);
    expect(retry.url.path, '/media');
    expect(server.calls.where((s) => s == 'project'), hasLength(1));
    expect(server.calls.where((s) => s == 'save'), hasLength(1));
  });

  QuarkMount mount() => QuarkMount(
    'https://mount.example/dav/夸克/',
    user: 'user',
    password: 'pass',
  );
  test(
    'distinguishes a 4K saved file from an authorized 270p stream',
    () async {
      server.uhdCopy = server.directLimit = server.lowOnly =
          server.projectInvalid = server.deniedTiers = true;
      final drive = server.drive();
      await drive.setEnabled(true);
      final media = await drive.playback(server.share, await server.select());
      expect(drive.sourcePixels, '3840 × 2160');
      expect(media.renditions.keys, ['270p']);
      expect(drive.deniedTiers, '4K、超清、高清');
      expect(media.originalIssueCode, 23018);
    },
  );

  test('23018 checks HLS, rejects the 4K excerpt and skips repeated blocked downloads on reconnect', () async {
    server.directLimit = server.lowOnly = server.hlsOnlyHd = true;
    final drive = server.drive();
    await drive.setEnabled(true);
    final file = await server.select();
    for (var i = 0; i < 2; i++) {
      final media = await drive.playback(server.share, file);
      expect(media.renditions.keys, ['1080p', '270p']);
      expect(media.url.path, '/full.m3u8');
    }
    expect(server.calls.where((op) => op == 'save'), hasLength(1));
    expect(server.calls.where((op) => op == 'download'), hasLength(1));
    expect(server.calls.where((op) => op == 'nativeDownload'), hasLength(1));
    expect(server.calls, isNot(contains('project')));
  });
  test(
    'native reads stay bound to the verified copy and client across seeks',
    () => HttpOverrides.runWithHttpOverrides(() async {
      server.directLimit = server.lowOnly = server.nativeDownload = true;
      final drive = server.drive();
      await drive.setEnabled(true);
      final media = await drive.playback(server.share, await server.select());
      expect(media.renditions.keys.first, '原画');
      expect(media.originalIssueCode, isNull);
      expect(server.calls.where((op) => op == 'save'), hasLength(1));
      expect(
        server.calls,
        containsAllInOrder(['download', 'nativeDownload', 'media']),
      );
      expect(media.headers.containsKey('Cookie'), isFalse);
      expect(server.store.toString(), isNot(contains('dl-a.drive')));
      expect(media.url.host, '127.0.0.1');
      final seek = await http.get(
        media.url,
        headers: {'Range': 'bytes=8999996-'},
      );
      expect(seek.statusCode, 206);
      expect(seek.bodyBytes, [1, 2, 3, 4]);
      await drive.close();
    }, _LocalHttp()),
  );
  for (final invalid in ['denied', 'id', 'size', 'host', '412', 'ok']) {
    test(
      'native drive response $invalid checks file, grant and fallback',
      () => HttpOverrides.runWithHttpOverrides(() async {
        server.directLimit = server.lowOnly = server.projectInvalid = true;
        server.requireGrant = server.nativeDownload = true;
        server.nativeBlocked = invalid == '412';
        server.nativeItem = {
          'fid': invalid == 'id' ? 'another' : 'copy',
          'size': invalid == 'size' ? 10 : 9000000,
          'accessible': invalid != 'denied',
          'download_url': invalid == 'host'
              ? 'https://dl-a.drive.quark.cn.example.org/media'
              : 'https://dl-a.drive.quark.cn/media',
        };
        final drive = server.drive();
        await drive.setEnabled(true);
        final media = await drive.playback(server.share, await server.select());
        expect(media.renditions.keys.first, invalid == 'ok' ? '原画' : '270p');
        expect(server.calls.contains('media'), ['412', 'ok'].contains(invalid));
        expect(server.calls.where((op) => op == 'save'), hasLength(1));
        expect(server.store.toString(), isNot(contains('range-grant')));
        expect(media.headers.containsKey('Cookie'), isFalse);
        await drive.close();
        if (invalid == '412') {
          final report = await server.drive().checkSavedQuality();
          expect(report, contains('HTTP 412'));
          expect(report, isNot(contains('range-grant')));
          expect(report, isNot(contains('https')));
        }
      }, _LocalHttp()),
    );
  }

  test('combined negotiation finds full UHD and ignores unavailable URLs without a second save', () async {
    server.directLimit = server.lowOnly = server.combinedOnly = server.uhdCopy =
        true;
    final drive = server.drive();
    await drive.setEnabled(true);
    final media = await drive.playback(server.share, await server.select());
    expect(media.renditions.keys, ['2160p', '270p']);
    expect(media.url.path, '/full.m3u8');
    expect(server.calls.where((op) => op == 'save'), hasLength(1));
    expect(server.calls, isNot(contains('project')));
    await drive.close();
    final check = server.drive();
    final report = await check.checkSavedQuality(
      decode: (chosen) async {
        expect(chosen.url, media.url);
        return '已检查';
      },
    );
    expect(report, contains('未开放 4320p'));
    expect(report, endsWith('已检查'));
    expect(report, isNot(contains('https')));
    await check.close();
  });

  test('installed diagnostics check both formats without modifying saved copies or logging URLs', () async {
    server.directLimit = server.lowOnly = server.projectInvalid = true;
    final first = server.drive();
    await first.setEnabled(true);
    await first.playback(server.share, await server.select());
    await first.close();
    server.calls.clear();
    final previous = Map.of(server.store);
    final check = server.drive();
    final report = await check.checkSavedQuality();
    await check.close();
    expect(
      report,
      '副本 1 · 原文件 23018 · 原生通道 23018 · fmp4,m3u8 270p，4320p 地址未通过校验，文件标识不符 · fmp4 270p，4320p 地址未通过校验，文件标识不符 · m3u8 270p，4320p 地址未通过校验，文件标识不符 · 原生转码 14018',
    );
    expect(server.calls, [
      'info',
      'sort',
      'download',
      'nativeDownload',
      'play',
      'play',
      'play',
      'project',
    ]);
    expect(server.store, previous);
    server.contents.single['file_name'] = 'changed';
    server.calls.clear();
    expect(await server.drive().checkSavedQuality(), '暂无可核对的转存副本');
    expect(server.calls, ['info', 'sort']);
  });

  for (final limited in [false, true]) {
    test(
      'use ordinary account only, single save (size limit $limited)',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          server.directLimit = limited;
          server.lowOnly = server.projectInvalid = true;
          if (!limited) server.useDownloadGrant();
          final drive = server.drive();
          await drive.setEnabled(true);
          final media = await drive.playback(
            server.share,
            await server.select(),
          );
          expect(media.renditions.keys.first, limited ? '270p' : '原画');
          expect(server.readKeys.where((key) => key.contains('.tv.')), isEmpty);
          expect(server.calls, contains('download'));
          expect(server.calls.where((c) => c == 'save'), hasLength(1));
          if (!limited) {
            final answer = await http.get(
              media.url,
              headers: {'Range': 'bytes=1234-1237'},
            );
            expect(answer.bodyBytes, [4, 5, 6, 7]);
          }
        }, _LocalHttp());
      },
    );
  }

  test('a verified saved link avoids the size-limited download API even with a large directory', () async {
    server.directLimit = server.largeDirectory = true;
    server.savedLink = 'https://dl-a.drive.quark.cn/media';
    final drive = server.drive();
    await drive.setEnabled(true);
    final media = await drive.playback(server.share, await server.select());
    expect(media.renditions.keys.first, '原画');
    expect(media.originalIssueCode, isNull);
    expect(server.calls, isNot(contains('download')));
    expect(server.store.toString(), isNot(contains('dl-a.drive')));
    expect(server.calls.where((op) => op == 'save'), hasLength(1));
  });

  test(
    'directory media grant stays scoped to the verified saved file',
    () async {
      await HttpOverrides.runZoned(() async {
        server.directLimit = server.directoryGrant = server.requireGrant = true;
        server.savedLink = 'https://dl-a.drive.quark.cn/media';
        final drive = server.drive();
        await drive.setEnabled(true);
        final media = await drive.playback(server.share, await server.select());
        expect(media.renditions.keys.first, '原画');
        expect(media.url.host, '127.0.0.1');
        expect(server.calls, isNot(contains('download')));
        expect(server.store.toString(), isNot(contains('range-grant')));
        await drive.close();
      }, createHttpClient: (_) => _LocalHttp().createHttpClient(null));
    },
  );

  test('a foreign saved link is not used when download is limited', () async {
    server.directLimit = true;
    server.savedLink = 'https://invalid.example/media';
    final drive = server.drive();
    await drive.setEnabled(true);
    final media = await drive.playback(server.share, await server.select());
    expect(media.renditions.keys.first, '1080p');
    expect(media.originalIssueCode, 23018);
    expect(server.calls, isNot(contains('media')));
  });

  for (final low in [true, false]) {
    test(
      'UHD copy selects later full 4K over fast HD and saved low=$low',
      () async {
        server.directLimit = server.uhdCopy = server.fullAlternative =
            server.mixedQuality = true;
        server.lowOnly = low;
        server.projectInvalid = true;
        for (final id in ['first', 'second']) {
          server.alternatives.add(
            parseCozyCloudShare('https://pan.quark.cn/s/$id')!,
          );
        }
        final drive = server.drive();
        await drive.setEnabled(true);
        final media = await drive.playback(server.share, await server.select());
        expect(media.renditions.keys.first, '其他线路 4K');
        expect(media.renditions.keys, contains(low ? '270p' : '1080p'));
        expect(server.calls.where((op) => op == 'save'), hasLength(1));
      },
    );
  }

  test(
    'after two dead lines a nested full length 4K tier beats limited 270p',
    () async {
      server.directLimit = server.lowOnly = server.projectInvalid = true;
      server.nestedUhd = server.fullAlternative = true;
      for (final id in ['one', 'two', 'third']) {
        server.alternatives.add(
          parseCozyCloudShare('https://pan.quark.cn/s/$id')!,
        );
      }
      final drive = server.drive();
      await drive.setEnabled(true);
      final media = await drive.playback(server.share, await server.select());
      expect(media.renditions.keys, ['其他线路 4K', '270p']);
      expect(media.originalIssueCode, isNull);
      expect(server.calls.where((op) => op == 'save'), hasLength(1));
    },
  );

  for (final variant in ['full', 'excerpt', 'different']) {
    test(
      'look for matching HD alternative, keep 270p if unsafe ($variant)',
      () async {
        server.directLimit = server.lowOnly = server.projectInvalid = true;
        server.differentSize = variant == 'different';
        server.fullAlternative = variant != 'excerpt';
        server.alternatives.add(
          parseCozyCloudShare('https://pan.quark.cn/s/alternate')!,
        );
        final drive = server.drive();
        await drive.setEnabled(true);
        final media = await drive.playback(server.share, await server.select());
        expect(
          media.renditions.keys.first,
          variant == 'full' ? '其他线路 1080p' : '270p',
        );
        expect(media.renditions.keys, contains('270p'));
        expect(
          server.calls.contains('alternate-download'),
          variant != 'different',
        );
        expect(server.calls.where((c) => c == 'save'), hasLength(1));
      },
    );
  }
  test(
    'UC mount validates its own path and never forwards credentials',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        final batch = 'CozyTV_play_${'a' * 24}';
        final client = MockClient((request) async {
          if (request.url.host == 'mount.example') {
            expect(request.url.pathSegments, ['dav', 'UC', batch, 'a.mkv']);
            expect(request.headers['authorization'], startsWith('Basic '));
            return http.Response(
              '',
              302,
              headers: {'location': 'https://dl-a.pds.yun.cn/file'},
            );
          }
          expect(request.url.host, 'dl-a.pds.yun.cn');
          expect(request.headers['authorization'], isNull);
          expect(request.headers['cookie'], isNull);
          return http.Response.bytes(
            [0x1a, 0x45, 0xdf, 0xa3, ...List.filled(4092, 0)],
            206,
            headers: {'content-range': 'bytes 0-4095/90000'},
          );
        });
        final config = QuarkMount(
          'https://mount.example/dav/UC/',
          user: 'test',
          password: 'fixture',
        ).encodeForStorage();
        final stream = await DriveOriginalStream.openUc(
          config,
          batch,
          'a.mkv',
          90000,
          upstream: client,
        );
        expect(stream.address.host, '127.0.0.1');
        await stream.close();
        await expectLater(
          DriveOriginalStream.openUc(
            config,
            batch,
            '../a.mkv',
            90000,
            upstream: client,
          ),
          throwsFormatException,
        );
      }, _LocalHttp());
    },
  );
  test('mount stays account scoped and can be removed', () async {
    final first = server.drive();
    await first.setMount(mount());
    expect(await first.hasMount(), isTrue);
    server.uid = 'another';
    expect(await server.drive().hasMount(), isFalse);
    server.uid = 'one';
    await first.setMount(null);
    expect(await first.hasMount(), isFalse);
    for (final root in [
      'http://other.example',
      'https://u:p@host.example',
      'https://host.example/?x=secret',
    ]) {
      expect(() => QuarkMount(root), throwsFormatException);
    }
  });
  test('verified mounted original is range checked and private', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      server.directLimit = true;
      final drive = server.drive();
      await drive.setMount(mount());
      await drive.setEnabled(true);
      final media = await drive.playback(server.share, await server.select());
      expect(drive.viaMount, isTrue);
      expect(media.originalIssue, isNull);
      expect(media.renditions.keys.first, '原画');
      expect(media.url.host, '127.0.0.1');
      final response = await http.get(
        media.url,
        headers: {'Range': 'bytes=1234-1237'},
      );
      expect(response.statusCode, 206);
      expect(response.bodyBytes, [4, 5, 6, 7]);
      expect(response.headers['set-cookie'], isNull);
      expect(server.calls.where((op) => op == 'save'), hasLength(1));
    }, _LocalHttp());
  });
  test(
    'untrusted redirect never receives a request and preserves playback',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        server.directLimit = true;
        server.mountDestination = 'https://untrusted.example/leak';
        final drive = server.drive();
        await drive.setMount(mount());
        await drive.setEnabled(true);
        final media = await drive.playback(server.share, await server.select());
        expect(drive.mountFailed, isTrue);
        expect(media.renditions.keys.first, '1080p');
        expect(server.calls, isNot(contains('leak')));
      }, _LocalHttp());
    },
  );
  for (final sameSize in [false, true]) {
    test('direct mount must match verified file length ($sameSize)', () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        server.directLimit = true;
        server.mountLength = sameSize ? 9000000 : 9000001;
        final drive = server.drive();
        await drive.setMount(mount());
        await drive.setEnabled(true);
        final media = await drive.playback(server.share, await server.select());
        expect(drive.viaMount, sameSize);
        expect(drive.mountFailed, !sameSize);
        expect(media.renditions.keys.first, sameSize ? '原画' : '1080p');
      }, _LocalHttp());
    });
  }
  // Opt in to a real seek/decode with a generated local movie and a fake
  // Quark file service. No external provider request or account is involved.
  const ffmpeg = String.fromEnvironment('COZYTV_FFMPEG');
  if (ffmpeg.isNotEmpty) {
    if (const bool.fromEnvironment('COZYTV_PUBLIC_UHD')) {
      for (final (mirror, size, dimensions) in [
        (
          'https://mirror.math.princeton.edu/pub/xbmc/demo-files/BBB/bbb_sunflower_2160p_30fps_normal.mp4',
          633016449,
          '3840x2160',
        ),
        (
          'https://mirrors.mit.edu/kodi/demo-files/BBB/bbb_sunflower_2160p_30fps_normal.mp4',
          633016449,
          '3840x2160',
        ),
        (
          'https://mirror.clarkson.edu/blender/demo/movies/ToS/tears_of_steel_720p.mov',
          372178639,
          '1280x534',
        ),
      ]) {
        test(
          'online video bytes via simulated account ${Uri.parse(mirror).host}',
          () async {
            await HttpOverrides.runWithHttpOverrides(() async {
              final remote = _PublicSample(
                MockClient(server.handle),
                Uri.parse(mirror),
              );
              server.uid = 'sample-$pid-$mirror';
              server.sampleSize = size;
              server.mediaClient = remote;
              // Simulate only the provider's response to 23018. Exercise the
              // new native range reader against real bytes. _PublicSample
              // forwards Range alone, never a cookie or drive headers.
              server.directLimit = server.nativeDownload = true;
              server.nativeItem = {
                'fid': 'copy',
                'size': size,
                'download_url': 'https://dl-a.drive.quark.cn/media',
              };
              final drive = server.drive();
              await drive.setEnabled(true);
              final media = await drive.playback(
                server.share,
                await server.select(),
              );
              expect(media.url.host, '127.0.0.1');
              expect(media.renditions.keys.first, '原画');
              expect(
                server.calls,
                containsAllInOrder(['download', 'nativeDownload']),
              );
              final decoded = await Process.run(ffmpeg, [
                '-nostdin',
                '-v',
                'error',
                '-rw_timeout',
                '45000000',
                '-probesize',
                '128k',
                '-analyzeduration',
                '250000',
                '-threads',
                '1',
                '-ss',
                '150',
                '-i',
                media.url.toString(),
                '-map',
                '0:v:0',
                '-frames:v',
                '3',
                '-f',
                'framemd5',
                '-',
              ]);
              expect(decoded.exitCode, 0, reason: decoded.stderr.toString());
              expect(decoded.stdout, contains(dimensions));
              expect(
                RegExp(
                  r'^0,',
                  multiLine: true,
                ).allMatches(decoded.stdout as String),
                hasLength(3),
              );
              expect(remote.offsets.any((n) => n > 10000000), isTrue);
              if (const bool.fromEnvironment('COZYTV_COMPARE_READS')) {
                await drive.close();
                server.mediaClient = _PublicSample(
                  MockClient(server.handle),
                  Uri.parse(mirror),
                );
                final check = server.drive();
                final report = await check.checkSavedQuality(
                  compareReads: true,
                  decode: (_) async => '分段测速结束',
                );
                final speeds = report
                    .split(' · ')
                    .where((s) => s.startsWith('单路 '));
                expect(speeds, hasLength(1), reason: report);
                expect(speeds.single, matches(r'单路 \d+ KB/s.+三路 \d+ KB/s'));
                stdout.writeln('${Uri.parse(mirror).host} ${speeds.single}');
                await check.close();
              }
            }, _OnlineHttp());
          },
          timeout: const Timeout(Duration(seconds: 160)),
        );
      }
    }
    test(
      'FFmpeg decodes a 3840x2160 HLS rendition through the media grant proxy',
      () async {
        await HttpOverrides.runWithHttpOverrides(() async {
          final dir = await Directory.systemTemp.createTemp('cozy-uhd-');
          addTearDown(() => dir.delete(recursive: true));
          final clip = File('${dir.path}/source.ts');
          final generated = await Process.run(ffmpeg, [
            '-nostdin',
            '-v',
            'error',
            '-f',
            'lavfi',
            '-i',
            'color=blue:size=3840x2160:rate=2',
            '-t',
            '2',
            '-c:v',
            'libx264',
            '-threads',
            '2',
            '-preset',
            'ultrafast',
            '-g',
            '2',
            '-f',
            'mpegts',
            clip.path,
          ]);
          expect(generated.exitCode, 0, reason: generated.stderr.toString());
          final bytes = await clip.readAsBytes();
          server.hlsHeight = 2160;
          final media = await openHls((r) {
            if (r.url.path.endsWith('.m3u8')) {
              return http.Response(
                '#EXTM3U\n#EXT-X-TARGETDURATION:2\n#EXT-X-MEDIA-SEQUENCE:0\n'
                '#EXTINF:2,\nsegment.ts?sig=private\n#EXT-X-ENDLIST\n',
                200,
              );
            }
            expect(r.url.path, '/a/segment.ts');
            return http.Response.bytes(bytes, 200);
          });
          expect(media.renditions.keys.first, '2160p');
          final result = await Process.run(ffmpeg, [
            '-nostdin',
            '-v',
            'error',
            '-i',
            media.url.toString(),
            '-frames:v',
            '1',
            '-f',
            'framemd5',
            '-',
          ]);
          expect(result.exitCode, 0, reason: result.stderr.toString());
          expect(result.stdout, contains('3840x2160'));
          expect(result.stdout, matches(RegExp(r'^0,\s+0,', multiLine: true)));
        }, _LocalHttp());
      },
    );
    for (final mounted in [false, true]) {
      test(
        'FFmpeg decodes a UHD original (mount $mounted) after a 150 second seek',
        () async {
          await HttpOverrides.runWithHttpOverrides(() async {
            final dir = await Directory.systemTemp.createTemp('cozy-mounted-');
            addTearDown(() => dir.delete(recursive: true));
            final clip = File('${dir.path}/movie.mp4');
            final generated = await Process.run(ffmpeg, [
              '-nostdin',
              '-v',
              'error',
              '-f',
              'lavfi',
              '-i',
              'color=size=3840x2160:rate=1/5:color=red',
              '-t',
              '180',
              '-c:v',
              'mpeg4',
              '-g',
              '1',
              '-movflags',
              '+faststart',
              clip.path,
            ]);
            expect(generated.exitCode, 0, reason: generated.stderr.toString());
            server.movie = await clip.readAsBytes();
            server.directLimit = server.uhdCopy = true;
            final drive = server.drive();
            await drive.setEnabled(true);
            if (mounted) {
              await drive.setMount(mount());
            } else {
              server.directLimit = false;
              server.useDownloadGrant();
            }
            final media = await drive.playback(
              server.share,
              await server.select(),
            );
            expect(drive.viaMount, mounted);
            expect(media.renditions.keys.first, '原画');
            final decoded = await Process.run(ffmpeg, [
              '-nostdin',
              '-v',
              'error',
              '-ss',
              '150',
              '-i',
              media.url.toString(),
              '-frames:v',
              '1',
              '-f',
              'framemd5',
              '-',
            ]);
            expect(decoded.exitCode, 0, reason: decoded.stderr.toString());
            expect(decoded.stdout, contains('3840x2160'));
            expect(
              decoded.stdout,
              matches(RegExp(r'^0,\s+0,', multiLine: true)),
            );
            expect(
              server.offsets.any((n) => n > server.movie!.length ~/ 2),
              isTrue,
            );
          }, _LocalHttp());
        },
      );
    }
    for (final transcode in [false, true]) {
      test(
        'FFmpeg can seek past two minutes through saved playback (transcode $transcode)',
        () async {
          await HttpOverrides.runWithHttpOverrides(() async {
            final dir = await Directory.systemTemp.createTemp('cozy-seek-');
            addTearDown(() => dir.delete(recursive: true));
            final clip = File('${dir.path}/video.mp4');
            final generated = await Process.run(ffmpeg, [
              '-nostdin',
              '-v',
              'error',
              '-f',
              'lavfi',
              '-i',
              'testsrc2=size=160x90:rate=5',
              '-t',
              '180',
              '-c:v',
              'mpeg4',
              '-g',
              '5',
              '-movflags',
              '+faststart',
              clip.path,
            ]);
            expect(generated.exitCode, 0, reason: generated.stderr.toString());
            server.movie = await clip.readAsBytes();
            server.requireGrant = true;
            const grant =
                '__puus=range-grant; Path=/; Domain=.quark.cn; Secure; HttpOnly';
            if (transcode) {
              server.directLimit = true;
              server.transcodeGrant = grant;
            } else {
              server.downloadGrant = grant;
            }
            final drive = server.drive();
            await drive.setEnabled(true);
            final media = await drive.playback(
              server.share,
              await server.select(),
            );
            expect(media.url.host, '127.0.0.1');
            final decoded = await Process.run(ffmpeg, [
              '-nostdin',
              '-v',
              'error',
              '-ss',
              '150',
              '-i',
              media.url.toString(),
              '-frames:v',
              '1',
              '-f',
              'framemd5',
              '-',
            ]);
            expect(decoded.exitCode, 0, reason: decoded.stderr.toString());
            expect(
              decoded.stdout.toString(),
              matches(RegExp(r'^0,\s+0,', multiLine: true)),
            );
            expect(
              server.offsets.any((n) => n > server.movie!.length ~/ 2),
              isTrue,
            );
            await drive.close();
          }, _LocalHttp());
        },
      );
    }
  }
  test(
    'overlapping original reads stay ordered and resume a short chunk exactly',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        server.useDownloadGrant();
        final parts = <int>[];
        final third = Completer<void>();
        final nearEnd = 9000000 - 3 * 524288 - 10;
        server.mediaClient = _RangeClient(MockClient(server.handle), (
          req,
          start,
          end,
        ) async {
          final base = start - nearEnd;
          parts.add(base);
          if (base == 524288) {
            await third.future.timeout(const Duration(seconds: 2));
          }
          if (base == 1048576) third.complete();
          final count = end - start + 1;
          final bytes = List<int>.generate(
            base == 524288 ? 7 : count,
            (i) => (base + i) % 251,
          );
          return http.StreamedResponse(
            Stream.value(bytes),
            206,
            headers: {'content-range': 'bytes $start-$end/9000000'},
          );
        });
        final drive = server.drive();
        await drive.setEnabled(true);
        final media = await drive.playback(server.share, await server.select());
        final response = await http.get(
          media.url,
          headers: {'Range': 'bytes=$nearEnd-'},
        );
        expect(response.statusCode, 206);
        expect(parts, containsAll([0, 524288, 524295, 1048576, 1572864]));
        final bytes = response.bodyBytes;
        expect(bytes.length, 9000000 - nearEnd);
        expect(
          List.generate(
            bytes.length,
            (i) => bytes[i] == i % 251,
          ).every((v) => v),
          isTrue,
        );
        expect(server.calls.where((v) => v == 'save'), hasLength(1));
      }, _LocalHttp());
    },
  );

  test(
    'seek aborts old pending reads but a bounded probe leaves them alone',
    () async {
      await HttpOverrides.runWithHttpOverrides(() async {
        server.useDownloadGrant();
        final stalled = Completer<void>();
        final cancelled = Completer<void>();
        server.mediaClient = _RangeClient(MockClient(server.handle), (
          req,
          start,
          end,
        ) async {
          if (start == 8999996) {
            return http.StreamedResponse(
              Stream.value([4, 3, 2, 1]),
              206,
              headers: {'content-range': 'bytes 8999996-8999999/9000000'},
            );
          }
          if (start == 0) {
            return http.StreamedResponse(
              Stream.value(List.filled(end + 1, 1)),
              206,
              headers: {'content-range': 'bytes 0-$end/9000000'},
            );
          }
          if (!stalled.isCompleted) stalled.complete();
          await req.abortTrigger!;
          if (!cancelled.isCompleted) cancelled.complete();
          throw http.RequestAbortedException();
        });
        final drive = server.drive();
        await drive.setEnabled(true);
        final media = await drive.playback(server.share, await server.select());
        final old = http
            .get(media.url, headers: {'Range': 'bytes=0-'})
            .then((r) => r.bodyBytes.length, onError: (_) => -1);
        await stalled.future.timeout(const Duration(seconds: 2));
        final probe = await http.get(
          media.url,
          headers: {'Range': 'bytes=1234-1237'},
        );
        expect(probe.statusCode, 206);
        expect(cancelled.isCompleted, isFalse);
        final after = await http.get(
          media.url,
          headers: {'Range': 'bytes=8999996-'},
        );
        expect(after.bodyBytes, [4, 3, 2, 1]);
        await cancelled.future.timeout(const Duration(seconds: 2));
        expect(
          await old.timeout(const Duration(seconds: 2)),
          lessThan(9000000),
        );
      }, _LocalHttp());
    },
  );
  test('open-ended original seek retries network loss and rejects a mismatched range', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      server.useDownloadGrant();
      final drive = server.drive();
      await drive.setEnabled(true);
      final playback = await drive.playback(
        server.share,
        await server.select(),
      );
      const headers = {'Range': 'bytes=8999996-'};
      server.interruptChunk = true;
      final cut = await http.get(playback.url, headers: headers);
      expect(cut.statusCode, 502);
      server.interruptChunk = false;
      server.wrongChunk = true;
      expect((await http.get(playback.url, headers: headers)).statusCode, 502);
      server.wrongChunk = false;
      final result = await http.get(playback.url, headers: headers);
      expect(result.statusCode, 206);
      expect(result.bodyBytes, [1, 2, 3, 4]);
      expect(server.calls.where((c) => c == 'save'), hasLength(1));
      await drive.close();
    }, _LocalHttp());
  });
  test('verified temporary original uses only response grant on loopback and supports seeking', () async {
    await HttpOverrides.runWithHttpOverrides(() async {
      server.requireGrant = true;
      server.downloadGrant =
          '__puus=range-grant; Path=/; Domain=.quark.cn; Secure; HttpOnly';
      final drive = server.drive();
      await drive.setEnabled(true);
      final playback = await drive.playback(
        server.share,
        await server.select(),
      );
      expect(playback.url.host, '127.0.0.1');
      expect(playback.headers.containsKey('Cookie'), isFalse);
      expect(server.store.toString(), isNot(contains('range-grant')));
      final invalid = await http.get(playback.url.replace(path: '/other'));
      expect(invalid.statusCode, 404);
      final result = await http.get(
        playback.url,
        headers: {'Range': 'bytes=1234-1237'},
      );
      expect(result.statusCode, 206);
      expect(result.bodyBytes, [4, 5, 6, 7]);
      expect(result.headers['content-range'], 'bytes 1234-1237/9000000');
      expect(result.headers['set-cookie'], isNull);
      server.redirect = true;
      final rejected = await http.get(playback.url);
      expect(rejected.statusCode, 502);
      expect(rejected.headers['location'], isNull);
      await drive.close();
      await expectLater(
        http.get(playback.url),
        throwsA(isA<http.ClientException>()),
      );
    }, _LocalHttp());
  });
  test(
    'host-only or foreign cookies cannot be used on the media host',
    () async {
      final drive = server.drive();
      await drive.setEnabled(true);
      final file = await server.select();
      for (final attr in [
        '',
        '; Domain=external.example',
        '; Domain=.quark.cn; Max-Age=0',
      ]) {
        server.downloadGrant = '__puus=range-grant; Path=/$attr';
        final media = await drive.playback(server.share, file);
        expect(media.url.host, 'dl-a.drive.quark.cn');
      }
    },
  );
  test('player retains useful error without signed URL', () {
    expect(
      quarkPlaybackIssue('原画', 'HTTP 403 https://example.com/?secret'),
      '原画请求失败（HTTP 403）',
    );
    expect(quarkPlaybackIssue('备用转码', '无法播放 14018'), contains('14018'));
  });
  testWidgets(
    'manual transfer checks existing consent before asking and respects cancellation',
    (tester) async {
      final drive = _WaitingDrive();
      addTearDown(drive.close);
      bool? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () async {
                  result = await authorizeQuarkTransfer(
                    context,
                    drive,
                    manual: true,
                    active: () => true,
                  );
                },
                child: const Text('临时转存播放'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('临时转存播放'));
      await tester.pumpAndSettle();
      expect(drive.requested, isTrue);
      expect(find.text('启用夸克临时转存？'), findsNothing);
      drive.lookup.complete(null);
      await tester.pumpAndSettle();
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      expect(result, isFalse);
      expect(drive.granted, isFalse);
      await tester.tap(find.text('临时转存播放'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('同意并开启'));
      await tester.pumpAndSettle();
      expect(result, isTrue);
      expect(drive.granted, isTrue);
    },
  );

  testWidgets(
    'automatic playback respects the account choice and never prompts again',
    (tester) async {
      for (final enabled in [false, true]) {
        final drive = _WaitingDrive();
        addTearDown(drive.close);
        bool? result;
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(
              body: Builder(
                builder: (context) => TextButton(
                  onPressed: () async {
                    result = await authorizeQuarkTransfer(
                      context,
                      drive,
                      manual: false,
                      active: () => true,
                    );
                  },
                  child: const Text('短预览'),
                ),
              ),
            ),
          ),
        );
        await tester.tap(find.text('短预览'));
        drive.lookup.complete(enabled);
        await tester.pumpAndSettle();
        expect(result, enabled);
        expect(find.text('启用夸克临时转存？'), findsNothing);
        expect(drive.granted, isFalse);
      }
    },
  );

  testWidgets('first-use dialog requires positive consent', (tester) async {
    bool? choice;
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (context) => TextButton(
              onPressed: () async =>
                  choice = await confirmTemporaryPlayback(context),
              child: const Text('播放'),
            ),
          ),
        ),
      ),
    );
    for (final enabled in [false, true]) {
      await tester.tap(find.text('播放'));
      await tester.pumpAndSettle();
      expect(find.textContaining('CozyTV/临时播放'), findsOneWidget);
      await tester.tap(find.text(enabled ? '同意并开启' : '仅直连'));
      await tester.pumpAndSettle();
      expect(choice, enabled);
    }
  });
}
