import 'dart:io';

import 'package:material_ui/material_ui.dart';

import '../engine/app_update.dart';

enum CozyUpdateAction { later, ignore, open }

Future<CozyUpdateAction?> showCozyUpdateDialog(
  BuildContext context,
  CozyUpdate update,
) => showDialog<CozyUpdateAction>(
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
      FilledButton(
        onPressed: () => Navigator.pop(context, CozyUpdateAction.open),
        child: const Text('查看发布页'),
      ),
    ],
  ),
);

Future<bool> openCozyReleasePage(Uri uri) async {
  try {
    if (Platform.isMacOS) {
      await Process.start(
        'open',
        [uri.toString()],
        mode: ProcessStartMode.detached,
      );
      return true;
    }
    if (Platform.isWindows) {
      await Process.start(
        'rundll32',
        ['url.dll,FileProtocolHandler', uri.toString()],
        mode: ProcessStartMode.detached,
      );
      return true;
    }
    if (Platform.isLinux) {
      await Process.start(
        'xdg-open',
        [uri.toString()],
        mode: ProcessStartMode.detached,
      );
      return true;
    }
  } catch (_) {
    // Fall through to the copy-link path.
  }
  return false;
}
