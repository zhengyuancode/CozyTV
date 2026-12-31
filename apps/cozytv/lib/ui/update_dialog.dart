import 'dart:io';

import 'package:flutter/services.dart';
import 'package:material_ui/material_ui.dart';

import '../engine/app_update.dart';

/// 更新弹窗里的平台操作提示，说明去发布页后如何完成安装或覆盖更新。
String cozyUpdateHint({bool canInstallInApp = false, String? platform}) {
  if (canInstallInApp) {
    return 'Windows 版可直接在应用内下载并自动重启完成更新，不会删除设置和历史记录。';
  }
  final os = (platform ?? Platform.operatingSystem).toLowerCase();
  if (os == 'windows') {
    return '点「查看发布页」下载新版 ZIP，完整解压到新目录后运行 CozyTV.exe，保留同目录的 DLL、data 子目录、uninstall.exe 和 updater.exe。';
  }
  if (os == 'android') {
    return '点「查看发布页」下载与设备兼容、签名相同的新版 APK，直接覆盖安装。请勿先卸载，否则会丢失本机设置、观看历史和登录状态。';
  }
  if (os == 'ios') {
    return '点「查看发布页」下载新版 CozyTV.ipa，在 SideInstaller 的「安装 → 自定义 .ipa → 导入 .ipa」选择新版，沿用原 Apple ID、签名团队和默认应用标识点「按原样安装」。不要先卸载旧版，设置、观看历史和登录状态会保留。';
  }
  if (os == 'macos') {
    return '点「查看发布页」下载新版 CozyTV.dmg，退出 CozyTV 后打开镜像，把 CozyTV 拖到「应用程序」并选择替换。设置、观看历史和登录状态会保留。';
  }
  return '点「查看发布页」下载对应安装包，按页面说明覆盖更新；本机设置、观看历史和登录状态会保留。';
}

enum CozyUpdateAction { later, ignore, open, update }

Future<CozyUpdateAction?> showCozyUpdateDialog(
  BuildContext context,
  CozyUpdate update, {
  bool canInstallInApp = false,
  String? platform,
}) => showDialog<CozyUpdateAction>(
  context: context,
  builder: (context) => AlertDialog(
    title: Text('发现新版本 ${update.release.label}'),
    content: SizedBox(
      width: 420,
      child: ConstrainedBox(
        constraints: const BoxConstraints(maxHeight: 360),
        child: SingleChildScrollView(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            mainAxisSize: MainAxisSize.min,
            children: [
              Text('当前版本：${update.currentLabel}'),
              const SizedBox(height: 12),
              Container(
                width: double.infinity,
                padding: const EdgeInsets.all(10),
                decoration: BoxDecoration(
                  color: Theme.of(context).colorScheme.surfaceContainerHighest,
                  borderRadius: BorderRadius.circular(8),
                ),
                child: Text(
                  cozyUpdateHint(
                    canInstallInApp: canInstallInApp,
                    platform: platform,
                  ),
                  style: const TextStyle(fontSize: 12, height: 1.4),
                ),
              ),
              const SizedBox(height: 12),
              if (update.release.notes.isNotEmpty)
                SelectableText(
                  update.release.notes,
                  style: const TextStyle(fontSize: 13, height: 1.45),
                )
              else
                const Text('GitHub 已发布新版本，可前往发布页查看更新说明和安装包。'),
            ],
          ),
        ),
      ),
    ),
    actions: [
      TextButton(
        onPressed: () => Navigator.pop(context, CozyUpdateAction.later),
        child: const Text('稍后'),
      ),
      TextButton(
        onPressed: () => Navigator.pop(context, CozyUpdateAction.ignore),
        child: const Text('忽略此版本'),
      ),
      if (canInstallInApp)
        TextButton(
          onPressed: () => Navigator.pop(context, CozyUpdateAction.open),
          child: const Text('查看发布页'),
        ),
      if (canInstallInApp)
        FilledButton(
          onPressed: () => Navigator.pop(context, CozyUpdateAction.update),
          child: const Text('立即更新'),
        )
      else
        FilledButton(
          onPressed: () => Navigator.pop(context, CozyUpdateAction.open),
          child: const Text('查看发布页'),
        ),
    ],
  ),
);

Future<bool> openCozyReleasePage(Uri uri) async {
  try {
    if (Platform.isAndroid) {
      return await const MethodChannel('cozytv/network')
              .invokeMethod<bool>('openRelease', uri.toString()) ??
          false;
    }
    if (Platform.isMacOS) {
      await Process.start('open', [
        uri.toString(),
      ], mode: ProcessStartMode.detached);
      return true;
    }
    if (Platform.isWindows) {
      await Process.start('rundll32', [
        'url.dll,FileProtocolHandler',
        uri.toString(),
      ], mode: ProcessStartMode.detached);
      return true;
    }
    if (Platform.isLinux) {
      await Process.start('xdg-open', [
        uri.toString(),
      ], mode: ProcessStartMode.detached);
      return true;
    }
  } catch (_) {
    // Fall through to the copy-link path.
  }
  return false;
}
