import 'dart:io';

import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/engine/danmaku_sync.dart';

Future<void> main(List<String> args) async {
  for (final (platform, term) in [
    (DanmakuPlatform.iqiyi, '两京十五日'),
    (DanmakuPlatform.qq, '庆余年'),
    (DanmakuPlatform.youku, '白夜追凶'),
    (DanmakuPlatform.mango, '国色芳华'),
    (DanmakuPlatform.bili, '三体'),
  ]) {
    if (args.any((a) => a != 'auto') && !args.contains(platform.name)) continue;
    final client = CozyDanmakuClient();
    try {
      if (args.contains('auto')) {
        final tracks = await client.matchTracks(
          term,
          '第01集',
          platforms: DanmakuPlatform.values.toSet(),
          video: const CozyTimeline(),
          positionMs: 0,
        );
        stdout.writeln(
          '$term matched ${tracks.map((t) => t.episode.platform.label)}',
        );
        if (!tracks.any((t) => t.episode.platform == platform)) exitCode = 1;
        continue;
      }
      final shows = await client.catalog(term, {platform});
      stdout.writeln('${platform.label} $term shows=${shows.length}');
      if (shows.isEmpty) throw StateError('未找到作品');
      final show = shows.firstWhere(
        (s) => s.title == term,
        orElse: () => shows.first,
      );
      final eps = await client.episodes(show.id);
      stdout.writeln('${show.title} episodes=${eps.length}');
      if (eps.isEmpty) throw StateError('缺少分集');
      if (!show.title.contains(term)) throw StateError('片名不匹配');
      final track = await client.track(eps.first, 0);
      void report(String stage) {
        final list = track.comments;
        if (list.isEmpty || track.incomplete) exitCode = 1;
        stdout.writeln(
          '$stage ${list.length} ${list.firstOrNull?.milliseconds}..${list.lastOrNull?.milliseconds} ms incomplete=${track.incomplete}',
        );
      }

      report('start');
      if (await track.at(720000)) report('12m');
    } catch (e) {
      exitCode = 1;
      stdout.writeln('${platform.label}: ${e.runtimeType}');
    } finally {
      client.close();
    }
  }
}
