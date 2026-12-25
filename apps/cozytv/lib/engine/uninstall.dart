import 'dart:io';

/// 卸载脚本随发行目录一起分发，安装规则见 windows/runner/CMakeLists.txt。
const cozyUninstallerFileName = 'uninstall-cozytv.ps1';

/// 发行目录中的可执行文件名与数据目录名，卸载前会逐项校验。
const cozyExecutableName = 'CozyTV.exe';
const cozyAppDataDirectoryName = 'app.cozytv';

/// 只有 Windows 提供独立卸载程序，其他平台由系统方式卸载应用与数据。
bool get cozyUninstallAvailable => Platform.isWindows;

/// 当前安装目录，即 CozyTV.exe 所在目录。
String get cozyInstallDirectory => File(Platform.resolvedExecutable).parent.path;

/// 默认数据目录，即 %APPDATA%\app.cozytv；APPDATA 不可用时返回空串。
String cozyDefaultDataDirectory() {
  final appData = Platform.environment['APPDATA'];
  if (appData == null || appData.isEmpty) return '';
  return '$appData/$cozyAppDataDirectoryName';
}

/// 卸载脚本在安装目录中的路径。
String cozyUninstallerPath([String? installDirectory]) {
  final directory = installDirectory ?? cozyInstallDirectory;
  return '$directory/$cozyUninstallerFileName';
}

/// 脚本复制到临时目录后的路径；安装目录随后会被整个删除。
String cozyUninstallerTempPath({String? tempDirectory, int? processId}) {
  final directory = tempDirectory ?? Directory.systemTemp.path;
  return '$directory/cozytv-uninstall-${processId ?? pid}.ps1';
}

/// 可执行的卸载计划。
class CozyUninstallPlan {
  const CozyUninstallPlan({
    required this.script,
    required this.installDirectory,
    required this.dataDirectory,
  });

  /// 临时目录中的脚本副本。
  final String script;

  /// 待删除的安装目录。
  final String installDirectory;

  /// 待删除的数据目录，可能不存在。
  final String dataDirectory;

  List<String> arguments() => cozyUninstallerArguments(
    script,
    installDirectory: installDirectory,
  );
}

/// 传给卸载程序的参数。
List<String> cozyUninstallerArguments(
  String script, {
  String? installDirectory,
}) => [
  '-NoProfile',
  '-ExecutionPolicy',
  'Bypass',
  '-File',
  script,
  '-InstallDir',
  installDirectory ?? cozyInstallDirectory,
];

String _normalize(String path) =>
    path.trim().replaceAll('\\', '/').replaceAll(RegExp(r'/+$'), '').toLowerCase();

/// 系统关键位置，绝不作为安装目录删除。
Iterable<String> _protectedDirectories() sync* {
  yield* [
    Platform.environment['WINDIR'],
    Platform.environment['ProgramFiles'],
    Platform.environment['ProgramFiles(x86)'],
    Platform.environment['ProgramData'],
    Platform.environment['APPDATA'],
    Platform.environment['LOCALAPPDATA'],
    Platform.environment['USERPROFILE'],
  ].whereType<String>();
  yield cozyDefaultDataDirectory();
}

/// 校验当前环境是否允许卸载；返回 null 表示允许，否则返回阻止原因。
String? cozyUninstallBlockedReason({String? installDirectory}) {
  if (!cozyUninstallAvailable) return '当前平台不支持应用内卸载';
  final directory = (installDirectory ?? cozyInstallDirectory).trim();
  if (directory.isEmpty) return '无法定位安装目录';
  if (RegExp(r'^[A-Za-z]:[\\/]?$').hasMatch(directory)) {
    return '安装目录是磁盘根目录，已阻止卸载';
  }
  final normalized = _normalize(directory);
  for (final protectedPath in _protectedDirectories()) {
    if (_normalize(protectedPath) == normalized) {
      return '安装目录位于系统关键位置，已阻止卸载';
    }
  }
  if (!File('$directory/$cozyExecutableName').existsSync()) {
    return '安装目录中找不到 $cozyExecutableName';
  }
  if (!Directory('$directory/data').existsSync()) {
    return '安装目录缺少 data 子目录，不像完整的 CozyTV 安装';
  }
  if (!File(cozyUninstallerPath(directory)).existsSync()) {
    return '安装目录中找不到 $cozyUninstallerFileName';
  }
  return null;
}

/// 生成卸载计划；校验不通过时返回 null，原因见 [cozyUninstallBlockedReason]。
CozyUninstallPlan? cozyUninstallPlan({
  String? installDirectory,
  String? dataDirectory,
  String? tempDirectory,
}) {
  if (cozyUninstallBlockedReason(installDirectory: installDirectory) != null) {
    return null;
  }
  final directory = installDirectory ?? cozyInstallDirectory;
  final data = dataDirectory ?? cozyDefaultDataDirectory();
  if (data.isEmpty) return null;
  return CozyUninstallPlan(
    script: cozyUninstallerTempPath(tempDirectory: tempDirectory),
    installDirectory: directory,
    dataDirectory: data,
  );
}

/// 把卸载脚本复制到临时目录并以独立进程启动。
///
/// 返回 false 表示校验失败、脚本缺失或启动失败，此时调用方应提示用户手动删除。
Future<bool> launchCozyUninstaller({
  String? installDirectory,
  String? dataDirectory,
  String? tempDirectory,
}) async {
  final plan = cozyUninstallPlan(
    installDirectory: installDirectory,
    dataDirectory: dataDirectory,
    tempDirectory: tempDirectory,
  );
  if (plan == null) return false;
  final source = File(cozyUninstallerPath(plan.installDirectory));
  if (!source.existsSync()) return false;
  try {
    await source.copy(plan.script);
    await Process.start(
      'powershell.exe',
      plan.arguments(),
      mode: ProcessStartMode.detached,
    );
    return true;
  } catch (_) {
    return false;
  }
}

/// 退出应用，把磁盘与进程交给卸载程序处理。
Never quitCozyApp() => exit(0);