import 'dart:convert';

import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/ali_share.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

class MemoryAliSession implements AliSessionStore {
  String? token;

  @override
  Future<String?> read() async => token;

  @override
  Future<void> write(String? value) async => token = value;
}

void main() {
  test(
    'QR login and direct playback only request the share read endpoints',
    () async {
      final calls = <String>[];
      final store = MemoryAliSession();
      final drive = CozyAliShareClient(
        sessionStore: store,
        client: MockClient((r) async {
          final path = r.url.path;
          calls.add(path);
          expect(r.followRedirects, isFalse);
          if (path.endsWith('get_share_link_download_url')) {
            expect(r.headers['authorization'], 'Bearer test-access');
            expect(r.headers['x-share-token'], 'share-session');
            expect(jsonDecode(r.body)['file_id'], 'video');
          }
          final data = switch (path) {
            '/newlogin/qrcode/generate.do' => {
              'content': {
                'data': {'codeContent': 'qr', 'ck': 'qr-key', 't': 42},
              },
            },
            '/newlogin/qrcode/query.do' => {
              'content': {
                'data': {
                  'qrCodeStatus': 'CONFIRMED',
                  'bizExt': base64Encode(
                    utf8.encode('{"refreshToken":"test-refresh"}'),
                  ),
                },
              },
            },
            '/v2/share_link/get_share_token' => {
              'share_token': 'share-session',
            },
            '/adrive/v3/file/list' => {
              'items': [
                {
                  'file_id': 'video',
                  'name': 'Episode.mkv',
                  'drive_id': 'drive',
                  'category': 'video',
                },
              ],
              'next_marker': 'page-2',
            },
            '/v2/account/token' => {
              'access_token': 'test-access',
              'expires_in': 7200,
              'refresh_token': 'rotated',
            },
            '/v2/file/get_share_link_download_url' => {
              'download_url': 'https://media.test/a.mkv?signature=example',
            },
            _ => throw StateError('Unexpected endpoint $path'),
          };
          return http.Response(jsonEncode(data), 200);
        }),
      );
      addTearDown(drive.close);
      const share = AliShare('shared', 'pass');
      final page = await drive.list(share);
      expect(page.next, 'page-2');
      await expectLater(
        drive.playback(share, page.files.single),
        throwsA(isA<AliLoginRequired>()),
      );
      await drive.signIn((await drive.pollLogin(await drive.startLogin()))!);
      expect(store.token, 'test-refresh');
      final playback = await drive.playback(share, page.files.single);
      expect(playback.url.host, 'media.test');
      expect(playback.kind, CozyPlaybackKind.originalFile);
      expect(playback.headers.keys, ['Referer']);
      expect(calls, [
        '/v2/share_link/get_share_token',
        '/adrive/v3/file/list',
        '/newlogin/qrcode/generate.do',
        '/newlogin/qrcode/query.do',
        '/v2/account/token',
        '/v2/share_link/get_share_token',
        '/v2/file/get_share_link_download_url',
      ]);
      expect(store.token, 'rotated');
      final reopened = CozyAliShareClient(sessionStore: store);
      addTearDown(reopened.close);
      await reopened.restoreSession();
      expect(reopened.signedIn, isTrue);
      await reopened.signIn('another-account');
      expect(store.token, 'another-account');
      await reopened.signOut();
      expect(store.token, isNull);
      await expectLater(
        reopened.playback(share, page.files.single),
        throwsA(isA<AliLoginRequired>()),
      );
    },
  );
}
