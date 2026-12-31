import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:archive/archive.dart';
import 'package:cozytv/engine/app_update.dart';
import 'package:cozytv/engine/uninstall.dart'
    show cozyExecutableName, cozyUninstallerFileName;
import 'package:cozytv/engine/windows_update.dart';
import 'package:cozytv/ui/update_dialog.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';

const _testTag = 'v9.8.7';

CozyRelease _release() => CozyRelease(
  tag: _testTag,
  title: 'CozyTV v9.8.7',
  notes: '测试更新',
  page: Uri.parse(
    'https://github.com/zhengyuancode/CozyTV/releases/tag/v9.8.7',
  ),
  version: const CozyVersion(9, 8, 7),
  build: 900,
);

Uint8List _zipBytes({Map<String, String> extra = const {}}) {
  final entries = <String, String>{
    'CozyTV.exe': 'MZ',
    'uninstall.exe': 'MZ',
    'updater.exe': 'MZ',
    'irohdart_ffi.dll': 'MZ',
    'data/app.so': 'app',
    'data/icudtl.dat': 'icu',
    'data/flutter_assets/FontManifest.json': '{}',
    ...extra,
  };
  final archive = Archive();
  entries.forEach((name, content) {
    archive.add(ArchiveFile.bytes(name, utf8.encode(content)));
  });
  return ZipEncoder().encodeBytes(archive);
}

String _sha256Hex(List<int> bytes) => crypto.sha256.convert(bytes).toString();

http.Client _updateClient(Uint8List zip, {String? checksum}) {
  final digest = checksum ?? _sha256Hex(zip);
  return MockClient((request) async {
    if (request.url.path.endsWith('.sha256')) {
      return http.Response('$digest  $cozyWindowsUpdateAssetName\n', 200);
    }
    return http.Response.bytes(zip, 200);
  });
}

Directory _tempRoot() {
  final root = Directory.systemTemp.createTempSync('cozytv-update-test-');
  addTearDown(() {
    if (root.existsSync()) root.deleteSync(recursive: true);
  });
  return root;
}

void main() {
  test('release asset URLs and checksum parsing stay aligned with release files', () {
    expect(
      cozyWindowsUpdateZipUri('v0.1.12').toString(),
      'https://github.com/zhengyuancode/CozyTV/releases/download/v0.1.12/$cozyWindowsUpdateAssetName',
    );
    expect(
      cozyWindowsUpdateChecksumUri('v0.1.12').toString(),
      'https://github.com/zhengyuancode/CozyTV/releases/download/v0.1.12/$cozyWindowsUpdateAssetName.sha256',
    );
    expect(() => cozyWindowsUpdateZipUri('../bad'), throwsArgumentError);

    final hash = List.filled(32, 0xab).map((v) => v.toRadixString(16)).join();
    expect(parseCozySha256('$hash  $cozyWindowsUpdateAssetName\n'), hash);
    expect(parseCozySha256('$hash *CozyTV-Windows-x64.zip'), hash);
    expect(parseCozySha256('${hash.toUpperCase()}\n'), hash);
    expect(parseCozySha256('not-a-checksum  file.zip'), isNull);
    expect(parseCozySha256(''), isNull);
  });

  test('updater arguments carry install, staging, pid and version', () {
    expect(
      cozyWindowsUpdaterArguments(
        installDirectory: r'C:\Apps\CozyTV',
        stagingDirectory: Directory(r'C:\TEMP\cozytv-update-v1.2.3-9\staging'),
        pid: 1234,
        version: '1.2.3',
      ),
      [
        '--apply-update',
        '--install-dir',
        r'C:\Apps\CozyTV',
        '--staging',
        r'C:\TEMP\cozytv-update-v1.2.3-9\staging',
        '--pid',
        '1234',
        '--version',
        '1.2.3',
      ],
    );
  });

  test('staging validation requires all core runtime files', () {
    final root = _tempRoot();
    final staging = Directory('${root.path}/staging')..createSync();
    void write(String relative) {
      final file = File('${staging.path}/$relative');
      file.parent.createSync(recursive: true);
      file.writeAsStringSync('x');
    }

    write('CozyTV.exe');
    write('uninstall.exe');
    write('updater.exe');
    write('irohdart_ffi.dll');
    write('data/app.so');
    write('data/icudtl.dat');
    write('data/flutter_assets/FontManifest.json');
    expect(validateCozyWindowsUpdateStaging(staging), isNull);

    File('${staging.path}/data/app.so').deleteSync();
    expect(validateCozyWindowsUpdateStaging(staging), contains('app.so'));
    File('${staging.path}/data/app.so').writeAsStringSync('x');
    File('${staging.path}/irohdart_ffi.dll').deleteSync();
    expect(
      validateCozyWindowsUpdateStaging(staging),
      contains(cozyIrohLibraryFileName),
    );
    File('${staging.path}/irohdart_ffi.dll').writeAsStringSync('x');
    File('${staging.path}/updater.exe').deleteSync();
    expect(
      validateCozyWindowsUpdateStaging(staging),
      contains(cozyWindowsUpdaterFileName),
    );
  });

  test(
    'in-app update is blocked outside Windows or on incomplete installs',
    () {
      expect(cozyWindowsUpdateBlockedReason(windows: false), contains('当前平台'));
      expect(
        cozyWindowsUpdateBlockedReason(installDirectory: r'C:\', windows: true),
        contains('磁盘根目录'),
      );
      final root = _tempRoot();
      final install = Directory('${root.path}/install')..createSync();
      expect(
        cozyWindowsUpdateBlockedReason(
          installDirectory: install.path,
          windows: true,
        ),
        contains(cozyExecutableName),
      );
      File('${install.path}/$cozyExecutableName').writeAsStringSync('MZ');
      expect(
        cozyWindowsUpdateBlockedReason(
          installDirectory: install.path,
          windows: true,
        ),
        contains('data'),
      );
      Directory('${install.path}/data').createSync();
      expect(
        cozyWindowsUpdateBlockedReason(
          installDirectory: install.path,
          windows: true,
        ),
        contains(cozyUninstallerFileName),
      );
      File('${install.path}/$cozyUninstallerFileName').writeAsStringSync('MZ');
      expect(
        cozyWindowsUpdateBlockedReason(
          installDirectory: install.path,
          windows: true,
        ),
        isNull,
      );
    },
  );

  test('prepare downloads, verifies and extracts a complete release', () async {
    final root = _tempRoot();
    final zip = _zipBytes(extra: {'data/new-marker.txt': 'new'});
    final stages = <CozyWindowsUpdateStage>[];
    final received = <int>[];
    final prepared = await prepareCozyWindowsUpdate(
      release: _release(),
      client: _updateClient(zip),
      tempRoot: root,
      onProgress: (progress) {
        stages.add(progress.stage);
        if (progress.stage == CozyWindowsUpdateStage.downloading) {
          received.add(progress.receivedBytes);
        }
      },
    );
    addTearDown(prepared.discard);

    expect(prepared.tag, _testTag);
    expect(prepared.version, '9.8.7');
    expect(prepared.jobDirectory.parent.path, root.path);
    expect(prepared.jobDirectory.path, contains('cozytv-update-'));
    expect(validateCozyWindowsUpdateStaging(prepared.stagingDirectory), isNull);
    expect(
      File('${prepared.stagingDirectory.path}/data/new-marker.txt')
          .readAsStringSync(),
      'new',
    );
    expect(received, contains(zip.length));
    expect(
      stages,
      containsAllInOrder([
        CozyWindowsUpdateStage.preparing,
        CozyWindowsUpdateStage.downloading,
        CozyWindowsUpdateStage.verifying,
        CozyWindowsUpdateStage.extracting,
        CozyWindowsUpdateStage.validating,
      ]),
    );

    await prepared.discard();
    expect(prepared.jobDirectory.existsSync(), isFalse);
  });

  test('checksum mismatch removes the temporary download', () async {
    final root = _tempRoot();
    final zip = _zipBytes();
    final wrong = List.filled(32, 0).map((v) => v.toRadixString(16)).join();
    await expectLater(
      prepareCozyWindowsUpdate(
        release: _release(),
        client: _updateClient(zip, checksum: wrong.padLeft(64, '0')),
        tempRoot: root,
        onProgress: (_) {},
      ),
      throwsA(
        isA<CozyWindowsUpdateException>().having(
          (e) => e.message,
          'message',
          contains('校验失败'),
        ),
      ),
    );
    expect(root.listSync(), isEmpty);
  });

  test('cancelling a download cleans up all temporary files', () async {
    final root = _tempRoot();
    final zip = _zipBytes();
    final token = CozyWindowsUpdateCancelToken();
    final client = MockClient.streaming((request, body) async {
      if (request.url.path.endsWith('.sha256')) {
        return http.StreamedResponse(
          Stream.value(utf8.encode('${_sha256Hex(zip)}  asset\n')),
          200,
          contentLength: 71,
        );
      }
      final chunks = [zip.sublist(0, 16), zip.sublist(16)];
      return http.StreamedResponse(
        Stream.fromIterable(chunks),
        200,
        contentLength: zip.length,
      );
    });
    await expectLater(
      prepareCozyWindowsUpdate(
        release: _release(),
        client: client,
        tempRoot: root,
        cancelToken: token,
        onProgress: (progress) {
          if (progress.stage == CozyWindowsUpdateStage.downloading &&
              progress.receivedBytes > 0) {
            token.cancel();
          }
        },
      ),
      throwsA(isA<CozyWindowsUpdateCancelled>()),
    );
    expect(root.listSync(), isEmpty);
  });

  test('archive path traversal is refused during extraction', () async {
    final root = _tempRoot();
    final zip = _zipBytes(extra: {'../escape.txt': 'bad'});
    final prepared = await prepareCozyWindowsUpdate(
      release: _release(),
      client: _updateClient(zip),
      tempRoot: root,
      onProgress: (_) {},
    );
    addTearDown(prepared.discard);
    final escaped = root
        .listSync(recursive: true)
        .where((entry) => entry.path.endsWith('escape.txt'))
        .toList();
    expect(escaped, isEmpty);
  });

  test('HTTP errors surface a friendly message and clean up', () async {
    final root = _tempRoot();
    await expectLater(
      prepareCozyWindowsUpdate(
        release: _release(),
        client: MockClient((_) async => http.Response('', 404)),
        tempRoot: root,
        onProgress: (_) {},
      ),
      throwsA(
        isA<CozyWindowsUpdateException>().having(
          (e) => e.message,
          'message',
          contains('暂未提供'),
        ),
      ),
    );
    expect(root.listSync(), isEmpty);
  });

  test('shipped updater validates staging and cleans up before relaunch', () {
    final source = File('windows/updater/main.cpp');
    expect(source.existsSync(), isTrue);
    final body = source.readAsStringSync();
    expect(body, contains('CozyTV.exe'));
    expect(body, contains('updater.exe'));
    expect(body, contains('--apply-update'));
    expect(body, contains('--worker'));
    expect(body, contains('--no-relaunch'));
    expect(body, contains('ProductName'));
    expect(body, contains('MatchesProductVersion'));
    expect(body, contains('IsForbiddenLocation'));
    expect(body, contains('CopyTree'));
    expect(body, contains('SyncTree'));
    expect(body, contains('RemoveExtraneous'));
    expect(body, contains('RemoveTree'));
    expect(body, contains('cozytv-update-'));
    expect(body, contains('cozytv-update-worker-'));
    expect(body, contains('GetLongPathNameW'));
  });

  test(
    'update hint tells each platform how to update after opening GitHub',
    () {
      final android = cozyUpdateHint(platform: 'android');
      expect(android, contains('APK'));
      expect(android, contains('签名相同'));
      final ios = cozyUpdateHint(canInstallInApp: false, platform: 'ios');
      expect(ios, contains('SideInstaller'));
      expect(ios, contains('自定义 .ipa'));
      expect(ios, contains('按原样安装'));
      expect(ios, contains('不要先卸载旧版'));

      final macos = cozyUpdateHint(canInstallInApp: false, platform: 'macos');
      expect(macos, contains('CozyTV.dmg'));
      expect(macos, contains('应用程序'));

      final windows = cozyUpdateHint(
        canInstallInApp: true,
        platform: 'windows',
      );
      expect(windows, contains('应用内'));
      final manualWindows = cozyUpdateHint(
        canInstallInApp: false,
        platform: 'windows',
      );
      expect(manualWindows, contains('完整解压'));
      expect(manualWindows, contains('updater.exe'));
    },
  );

  testWidgets(
    'Windows update dialog offers immediate update only when available',
    (tester) async {
      final update = CozyUpdate(
        release: _release(),
        currentVersion: '0.1.11',
        currentBuild: 67,
      );
      CozyUpdateAction? result;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                result = await showCozyUpdateDialog(
                  context,
                  update,
                  canInstallInApp: true,
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(find.text('立即更新'), findsOneWidget);
      await tester.tap(find.text('立即更新'));
      await tester.pumpAndSettle();
      expect(result, CozyUpdateAction.update);

      result = null;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => ElevatedButton(
              onPressed: () async {
                result = await showCozyUpdateDialog(
                  context,
                  update,
                  canInstallInApp: false,
                  platform: 'macos',
                );
              },
              child: const Text('打开'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('打开'));
      await tester.pumpAndSettle();
      expect(find.text('立即更新'), findsNothing);
      expect(find.textContaining('CozyTV.dmg'), findsOneWidget);
      await tester.tap(find.text('查看发布页'));
      await tester.pumpAndSettle();
      expect(result, CozyUpdateAction.open);
    },
  );
}
