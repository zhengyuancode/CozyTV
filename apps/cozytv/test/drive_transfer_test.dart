import 'dart:convert';

import 'package:cozytv/engine/cloud_index.dart';
import 'package:cozytv/engine/drive_session.dart';
import 'package:cozytv/engine/drive_transfer.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/public_share.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _Server implements DriveSession {
  _Server(this.provider);
  @override
  final CozyCloudProvider provider;
  @override
  String get scope => 'fixture.${provider.name}';
  bool get uc => provider == CozyCloudProvider.uc;
  int saves = 0;
  int hidden = 0;
  int creates = 0;
  bool lost = false;
  bool denied = false;
  bool copied = false;
  bool extra = false;
  bool replaced = false;
  bool closed = false;
  final removed = <String>[];
  String batch = '';
  @override
  Future<void> close() async {
    closed = true;
  }

  DriveSelection get selection => (
    share: parseCozyCloudShare(
      uc
          ? 'https://drive.uc.cn/s/test?pwd=Test'
          : 'https://pan.baidu.com/s/1test?pwd=Test',
    )!,
    id: '12',
    name: '第一集.mkv',
    size: 90000,
    folder: '0',
    page: 1,
    owner: '456',
    shareId: '123',
  );
  @override
  Future<Map> call(
    String op, {
    Map<String, String> query = const {},
    Map<String, Object>? body,
  }) async {
    expect(closed, isFalse);
    switch (op) {
      case 'token':
        return {'stoken': 'privateGrant'};
      case 'detail':
        return {
          'list': [
            {
              'fid': '12',
              'dir': false,
              'file_name': selection.name,
              'size': 90000,
              'share_fid_token': 'fileGrant',
            },
          ],
        };
      case 'verify':
        expect(body?['pwd'], 'Test');
        return {'randsk': 'privateGrant%2F'};
      case 'create':
        creates++;
        batch = uc
            ? body!['file_name'] as String
            : (body!['path'] as String).substring(1);
        expect(batch, startsWith('CozyTV_play_'));
        return uc ? {'fid': '99'} : {'fs_id': 99, 'path': '/$batch'};
      case 'save':
        saves++;
        if (uc) {
          expect(body?['fid_list'], ['12']);
          expect(body?['fid_token_list'], ['fileGrant']);
          expect(body?['to_pdir_fid'], '99');
        } else {
          expect(body?['fsidlist'], '[12]');
          expect(body?['path'], '/$batch');
          expect(body?['sekey'], 'privateGrant/');
          expect(query['shareid'], '123');
          expect(query['from'], '456');
        }
        copied = true;
        if (lost) throw const DriveProblem('timeout');
        return uc
            ? {'task_id': 'task'}
            : {
                'extra': {
                  'list': [
                    {
                      'from_fs_id': 12,
                      'to_fs_id': 78,
                      'to': '/$batch/${selection.name}',
                    },
                  ],
                },
              };
      case 'task':
        return {
          'status': 2,
          'save_as': {
            'save_as_top_fids': ['78'],
          },
        };
      case 'list':
        final root = uc ? query['pdir_fid'] == '0' : query['dir'] == '/';
        final id = replaced ? '79' : '78';
        if (root && hidden-- > 0) return {'list': []};
        if (root) {
          return {
            'list': [
              uc
                  ? {'fid': '99', 'file_name': batch, 'dir': true}
                  : {
                      'fs_id': 99,
                      'server_filename': batch,
                      'isdir': 1,
                      'path': '/$batch',
                    },
            ],
          };
        }
        return {
          'list': [
            if (copied)
              uc
                  ? {
                      'fid': id,
                      'pdir_fid': '99',
                      'file_name': selection.name,
                      'dir': false,
                      'size': 90000,
                    }
                  : {
                      'fs_id': id,
                      'server_filename': selection.name,
                      'isdir': 0,
                      'size': 90000,
                      'path': '/$batch/${selection.name}',
                    },
            if (extra) {'fid': 'personal'},
          ],
        };
      case 'original':
        if (denied) throw const DriveProblem('denied');
        if (uc) {
          expect(body?['fids'], ['78']);
        } else {
          expect(query['fsids'], '[78]');
        }
        return {
          'list': [
            uc
                ? {'fid': '78', 'download_url': 'https://dl-a.pds.yun.cn/ok'}
                : {'fs_id': 78, 'dlink': 'https://dl.baidupcs.com/ok'},
          ],
        };
      case 'play':
        return {
          'video_list': [
            {
              'height': 2160,
              'success': false,
              'url': 'https://dl-a.pds.yun.cn/not-allowed',
            },
            {
              'height': 1080,
              'url': 'https://dl-a.pds.yun.cn/ok',
              'duration': 3500,
            },
            {
              'height': 2160,
              'url': 'https://dl-a.pds.yun.cn/trailer',
              'duration': 120,
            },
          ],
        };
      case 'delete':
        final list = uc
            ? body!['filelist']
            : jsonDecode(body!['filelist'] as String);
        final target = copied
            ? (uc ? '78' : '/$batch/${selection.name}')
            : (uc ? '99' : '/$batch');
        expect(list, [target]);
        removed.add(target);
        copied = false;
        return {};
    }
    throw StateError('unexpected op $op');
  }
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  late SharedPreferences prefs;
  late DateTime time;
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    prefs = await SharedPreferences.getInstance();
    time = DateTime.utc(2026, 12, 19);
  });
  for (final p in [CozyCloudProvider.uc, CozyCloudProvider.baidu]) {
    late _Server server;
    late DriveTransfer drive;
    group(p.name, () {
      setUp(() {
        server = _Server(p);
        drive = DriveTransfer(
          server,
          prefs,
          now: () => time,
          probeClient: MockClient((r) async {
            expect(r.headers['cookie'], isNull);
            expect(r.headers['range'], 'bytes=0-4095');
            return http.Response.bytes(
              [0x1a, 0x45, 0xdf, 0xa3, ...List.filled(4092, 0)],
              206,
              headers: {'content-range': 'bytes 0-4095/90000'},
            );
          }),
        );
        addTearDown(drive.close);
      });
      test(
        'opt in, verified copy, reuse, active protection and expiry',
        () async {
          await expectLater(
            drive.play(server.selection),
            throwsA(isA<DriveProblem>()),
          );
          expect(server.saves, 0);
          await drive.enable(true);
          final media = await drive.play(server.selection);
          expect(media.kind, CozyPlaybackKind.originalFile);
          expect(media.url.path, '/ok');
          await drive.play(server.selection);
          expect(server.saves, 1);
          await drive.clean(expiredOnly: false);
          expect(server.removed, isEmpty);
          drive.release();
          await drive.clean();
          expect(server.removed, isEmpty);
          for (final k in prefs.getKeys()) {
            expect(prefs.get(k).toString(), isNot(contains('Grant')));
            expect(prefs.get(k).toString(), isNot(contains('第一集')));
          }
          time = time.add(const Duration(hours: 25));
          await drive.clean();
          expect(server.removed, hasLength(2));
        },
      );
      test('exit sweep keeps active files and cleans released playback immediately', () async {
        await drive.enable(true);
        await drive.play(server.selection);
        await drive.clean(released: drive.played);
        expect(server.removed, isEmpty);
        drive.release();
        await drive.clean(released: drive.played);
        expect(server.removed, hasLength(2));
      });
      test('retry a delayed directory without creating another one', () async {
        await drive.enable(true);
        server.hidden = 3;
        await expectLater(
          drive.play(server.selection),
          throwsA(isA<DriveProblem>()),
        );
        expect(server.saves, 0);
        await drive.play(server.selection);
        expect(server.creates, 1);
        expect(server.saves, 1);
      });
      test(
        'a response lost after save cannot trigger another save or deletion',
        () async {
          await drive.enable(true);
          server.lost = true;
          for (int i = 0; i < 2; i++) {
            await expectLater(
              drive.play(server.selection),
              throwsA(isA<DriveProblem>()),
            );
          }
          expect(server.saves, 1);
          await expectLater(
            drive.clean(expiredOnly: false),
            throwsA(isA<DriveProblem>()),
          );
          expect(server.removed, isEmpty);
        },
      );
      test('foreign or replaced content is never removed', () async {
        await drive.enable(true);
        await drive.play(server.selection);
        drive.release();
        server.extra = true;
        await expectLater(
          drive.clean(expiredOnly: false),
          throwsA(isA<DriveProblem>()),
        );
        server.extra = false;
        server.replaced = true;
        await expectLater(
          drive.clean(expiredOnly: false),
          throwsA(isA<DriveProblem>()),
        );
        expect(server.removed, isEmpty);
      });
      test(
        'only authorized, full-length versions may replace original',
        () async {
          server.denied = true;
          await drive.enable(true);
          if (server.uc) {
            final media = await drive.play(server.selection);
            expect(media.renditions.keys, ['1080p']);
          } else {
            await expectLater(
              drive.play(server.selection),
              throwsA(isA<DriveProblem>()),
            );
          }
        },
      );
      test('authorization does not cross account changes', () async {
        const channel = MethodChannel('cozytv/drive');
        final messenger =
            TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
        var uid = 45;
        messenger.setMockMethodCallHandler(channel, (call) async {
          if (call.method == 'connect') return 'reference';
          if (call.method == 'close') return true;
          final result = call.arguments['op'] == 'member'
              ? {
                  'code': 0,
                  'data': {'uid': uid},
                }
              : server.uc
              ? {
                  'code': 'OK',
                  'data': {'uid': uid},
                }
              : {
                  'errno': 0,
                  'result': {'uk': uid, 'bdstoken': 'csrf'},
                };
          return {
            'status': 200,
            'data': Uint8List.fromList(utf8.encode(jsonEncode(result))),
          };
        });
        addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
        final a = (await NativeDriveSession.connect(p))!;
        await DriveTransfer(a, prefs).enable(true);
        uid++;
        final b = (await NativeDriveSession.connect(p))!;
        expect(DriveTransfer(b, prefs).enabled, isNull);
        expect(a.scope, isNot(b.scope));
        await a.close();
        await b.close();
      });
    });
  }
}
