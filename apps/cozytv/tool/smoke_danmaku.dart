// Public metadata and short comment windows only. Do not print comment text.
import 'dart:io';

import 'package:cozytv/engine/danmaku.dart';

Future<void> main() async {
  final client = CozyDanmakuClient();
  try {
    await Future.wait(
      {'两京十五日': '爱奇艺', '三体': '腾讯视频', '白夜追凶': '优酷'}.entries.map((e) async {
        try {
          final track = await client.match(
            e.key,
            '第01集',
            year: e.key == '三体' ? '2023' : '',
          );
          stdout.writeln(
            '${e.key} · ${track?.source} · ${track?.items.length}',
          );
          if (track == null || track.source != e.value || track.items.isEmpty) {
            exitCode = 1;
            return;
          }
          await track.update(const Duration(minutes: 11));
          final nearby = track.items
              .where(
                (item) =>
                    item.milliseconds >= 600000 && item.milliseconds < 720000,
              )
              .length;
          stdout.writeln('${e.key} · 跳转 11 分钟 · 相邻弹幕 $nearby');
          if (nearby == 0) exitCode = 1;
        } catch (error) {
          stderr.writeln('${e.key} · ${error.runtimeType}');
          exitCode = 1;
        }
      }),
    );
  } finally {
    client.close();
  }
}
