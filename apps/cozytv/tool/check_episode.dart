// Read-only, no playback URLs, credentials or full response bodies in logs.
import 'dart:io';

import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/hls_preparer.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/title_match.dart';

Future<void> main(List<String> args) async {
  if (args.length != 2) {
    exitCode = 64;
    return;
  }
  final engine = CozyHttpEngine();
  final probe = CozyHlsPreparer();
  final source = CozySource(
    id: 'sample',
    name: 'sample',
    api: Uri.parse(args.first),
  );
  try {
    final page = await engine.browse(source, query: args.last);
    final video = page.videos
        .where((v) => cozyTitleMatches(args.last, v.title))
        .firstOrNull;
    if (video == null) {
      stdout.writeln('未找到同名影片');
      return;
    }
    final detail = await engine.detail(source, video.id);
    for (final line in detail.lines.take(3)) {
      final episode = line.episodes.first;
      stdout.writeln('${line.name} ${episode.name} ${episode.url.host}');
      try {
        final playback = await engine.play(source, episode);
        final prepared = await probe.prepare(playback);
        stdout.writeln(
          '抽样通过，HLS 画质数 ${prepared.qualities.length}，片源弹幕 ${playback.danmaku != null}',
        );
        await prepared.close();
      } on FormatException catch (e) {
        stdout.writeln(e.message);
      } catch (e) {
        stdout.writeln(e.runtimeType);
      }
    }
  } catch (e) {
    stdout.writeln(e.runtimeType);
  } finally {
    probe.close();
    engine.close();
  }
}
