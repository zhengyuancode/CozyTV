import 'dart:io';

import 'package:cozytv/engine/uninstall.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('uninstaller only exists on Windows', () {
    expect(cozyUninstallAvailable, Platform.isWindows);
  });

  test('script is resolved from the install directory', () {
    expect(
      cozyUninstallerPath(r'C:\CozyTV\CozyTV-Windows-x64'),
      r'C:\CozyTV\CozyTV-Windows-x64/uninstall-cozytv.ps1',
    );
  });

  test('temporary copy is unique per process and outside the install dir', () {
    final script = cozyUninstallerTempPath(
      tempDirectory: r'C:\Temp',
      processId: 4321,
    );
    expect(script, r'C:\Temp/cozytv-uninstall-4321.ps1');
    expect(
      script.startsWith(cozyInstallDirectory),
      isFalse,
      reason: 'the install directory is deleted by the uninstaller',
    );
  });

  test('arguments run the copied script against the install directory', () {
    expect(
      cozyUninstallerArguments(
        r'C:\Temp/cozytv-uninstall-1.ps1',
        installDirectory: r'D:\CozyTV\CozyTV-Windows-x64',
      ),
      [
        '-NoProfile',
        '-ExecutionPolicy',
        'Bypass',
        '-File',
        r'C:\Temp/cozytv-uninstall-1.ps1',
        '-InstallDir',
        r'D:\CozyTV\CozyTV-Windows-x64',
      ],
    );
  });

  test('a complete install directory yields a plan', () {
    if (!Platform.isWindows) return;
    final root = Directory.systemTemp.createTempSync('cozytv-plan-');
    final install = Directory('${root.path}/CozyTV-Windows-x64')
      ..createSync();
    File('${install.path}/$cozyExecutableName').writeAsStringSync('x');
    Directory('${install.path}/data').createSync();
    File(cozyUninstallerPath(install.path)).writeAsStringSync('# script');
    final data = Directory('${root.path}/app.cozytv')..createSync();

    final plan = cozyUninstallPlan(
      installDirectory: install.path,
      dataDirectory: data.path,
      tempDirectory: root.path,
    );
    expect(plan, isNotNull);
    expect(plan!.installDirectory, install.path);
    expect(plan.dataDirectory, data.path);
    expect(plan.script, startsWith(root.path));
    expect(plan.arguments().last, install.path);

    root.deleteSync(recursive: true);
  });

  test('blocked installs never produce a plan', () {
    if (!Platform.isWindows) return;
    final root = Directory.systemTemp.createTempSync('cozytv-blocked-');
    final install = Directory('${root.path}/CozyTV-Windows-x64')
      ..createSync();
    final data = Directory('${root.path}/app.cozytv')..createSync();

    expect(
      cozyUninstallBlockedReason(installDirectory: install.path),
      contains(cozyExecutableName),
    );
    expect(
      cozyUninstallPlan(
        installDirectory: install.path,
        dataDirectory: data.path,
        tempDirectory: root.path,
      ),
      isNull,
    );

    File('${install.path}/$cozyExecutableName').writeAsStringSync('x');
    expect(
      cozyUninstallBlockedReason(installDirectory: install.path),
      contains('data'),
    );

    Directory('${install.path}/data').createSync();
    File(cozyUninstallerPath(install.path)).writeAsStringSync('# script');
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

  test('shipped script validates before deleting anything', () {
    final script = File('windows/runner/uninstall-cozytv.ps1');
    expect(script.existsSync(), isTrue);
    final body = script.readAsStringSync();
    expect(body, contains('CozyTV.exe'));
    expect(body, contains('Test-ForbiddenLocation'));
    expect(body, contains('ProductName'));
    expect(body, contains('Remove-Tree'));
    expect(body, contains(r'$InstallDir'));
    expect(body, contains(r'$DataDir'));
    expect(body, contains('app.cozytv'));
    expect(body, contains('shared_preferences.json'));
    expect(body, contains('cozytv-*'));
    expect(body, contains('*.lnk'));
  });
}