import 'dart:io';

/// 卸载程序随发行目录一起分发，安装规则见 windows/CMakeLists.txt。
const cozyUninstallerFileName = 'uninstall.exe';

/// 发行目录中的可执行文件名，卸载前会逐项校验。
const cozyExecutableName = 'CozyTV.exe';

/// Flutter path_provider 在 Windows 按 VERSIONINFO 的 CompanyName 和
/// ProductName 生成应用支持目录，对应 %APPDATA%\app.cozytv\CozyTV。
const cozyAppDataDirectoryName = 'app.cozytv';
const cozyAppSupportDirectoryName = 'CozyTV';

/// 只有 Windows 提供独立卸载程序，其他平台由系统方式卸载应用与数据。
bool get cozyUninstallAvailable => Platform.isWindows;

/// 当前安装目录，即 CozyTV.exe 所在目录。
String get cozyInstallDirectory =>
    File(Platform.resolvedExecutable).parent.path;

/// 默认数据目录，即 %APPDATA%\app.cozytv\CozyTV；APPDATA 不可用时返回空串。
String cozyDefaultDataDirectory({String? appData}) {
  final root = appData ?? Platform.environment['APPDATA'];
  if (root == null || root.isEmpty) return '';
  return '$root/$cozyAppDataDirectoryName/$cozyAppSupportDirectoryName';
}

/// 卸载程序在安装目录中的路径。
String cozyUninstallerPath([String? installDirectory]) {
  final directory = installDirectory ?? cozyInstallDirectory;
  return '$directory/$cozyUninstallerFileName';
}

/// 传给卸载程序的参数；应用内已经确认过，所以跳过卸载程序自己的确认框。
List<String> cozyUninstallerArguments({String? installDirectory}) => [
  '--install-dir',
  installDirectory ?? cozyInstallDirectory,
  '--silent',
];

String _normalize(String path) => path
    .trim()
    .replaceAll('\\', '/')
    .replaceAll(RegExp(r'/+$'), '')
    .toLowerCase();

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

/// 启动独立卸载程序；卸载程序会先复制到临时目录再等待应用退出。
///
/// 返回 false 表示校验失败、卸载程序缺失或启动失败，此时调用方应提示用户手动删除。
Future<bool> launchCozyUninstaller({String? installDirectory}) async {
  if (cozyUninstallBlockedReason(installDirectory: installDirectory) != null) {
    return false;
  }
  final directory = installDirectory ?? cozyInstallDirectory;
  try {
    await Process.start(
      cozyUninstallerPath(directory),
      cozyUninstallerArguments(installDirectory: directory),
      mode: ProcessStartMode.detached,
    );
    return true;
  } catch (_) {
    return false;
  }
}

/// 退出应用，把磁盘与进程交给卸载程序处理。
Never quitCozyApp() => exit(0);
