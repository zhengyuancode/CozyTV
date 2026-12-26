import 'dart:io';

import 'package:cozytv/engine/uninstall.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('uninstaller only exists on Windows', () {
    expect(cozyUninstallAvailable, Platform.isWindows);
  });

  test('uninstaller is resolved from the install directory', () {
    expect(
      cozyUninstallerPath(r'C:\CozyTV\CozyTV-Windows-x64'),
      r'C:\CozyTV\CozyTV-Windows-x64/uninstall.exe',
    );
  });

  test('default data directory matches Flutter application support path', () {
    expect(
      cozyDefaultDataDirectory(appData: r'C:\Users\me\AppData\Roaming'),
      r'C:\Users\me\AppData\Roaming/app.cozytv/CozyTV',
    );
    expect(cozyDefaultDataDirectory(appData: ''), isEmpty);
  });

  test('arguments pass the install directory to the uninstaller', () {
    expect(
      cozyUninstallerArguments(
        installDirectory: r'D:\CozyTV\CozyTV-Windows-x64',
      ),
      ['--install-dir', r'D:\CozyTV\CozyTV-Windows-x64', '--silent'],
    );
  });

  test('a complete install directory is allowed', () {
    if (!Platform.isWindows) return;
    final root = Directory.systemTemp.createTempSync('cozytv-plan-');
    final install = Directory('${root.path}/CozyTV-Windows-x64')..createSync();
    File('${install.path}/$cozyExecutableName').writeAsStringSync('x');
    Directory('${install.path}/data').createSync();
    File(cozyUninstallerPath(install.path)).writeAsStringSync('MZ');

    expect(cozyUninstallBlockedReason(installDirectory: install.path), isNull);

    root.deleteSync(recursive: true);
  });

  test('incomplete installs are blocked', () {
    if (!Platform.isWindows) return;
    final root = Directory.systemTemp.createTempSync('cozytv-blocked-');
    final install = Directory('${root.path}/CozyTV-Windows-x64')..createSync();

    expect(
      cozyUninstallBlockedReason(installDirectory: install.path),
      contains(cozyExecutableName),
    );

    File('${install.path}/$cozyExecutableName').writeAsStringSync('x');
    expect(
      cozyUninstallBlockedReason(installDirectory: install.path),
      contains('data'),
    );

    Directory('${install.path}/data').createSync();
    expect(
      cozyUninstallBlockedReason(installDirectory: install.path),
      contains(cozyUninstallerFileName),
    );

    File(cozyUninstallerPath(install.path)).writeAsStringSync('MZ');
    expect(cozyUninstallBlockedReason(installDirectory: install.path), isNull);

    root.deleteSync(recursive: true);
  });

  test('disk roots and system locations are refused', () {
    if (!Platform.isWindows) return;
    expect(
      cozyUninstallBlockedReason(installDirectory: r'C:\'),
      contains('磁盘根目录'),
    );
    final windir = Platform.environment['WINDIR'];
    if (windir != null) {
      expect(
        cozyUninstallBlockedReason(installDirectory: windir),
        contains('系统关键位置'),
      );
    }
  });

  test('shipped uninstaller validates before deleting app data', () {
    final source = File('windows/uninstaller/main.cpp');
    expect(source.existsSync(), isTrue);
    final body = source.readAsStringSync();
    expect(body, contains('CozyTV.exe'));
    expect(body, contains('uninstall.exe'));
    expect(body, contains('IsForbiddenLocation'));
    expect(body, contains('ProductName'));
    expect(body, contains('RemoveTree'));
    expect(body, contains('app.cozytv'));
    expect(body, contains('cozytv-'));
    expect(body, contains('cozytv.quark.temp'));
    expect(body, contains('.lock'));
    expect(body, contains('.lnk'));
    expect(body, contains('GetLongPathNameW'));
  });
}
