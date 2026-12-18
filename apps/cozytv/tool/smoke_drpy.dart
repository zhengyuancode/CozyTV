// Read-only real-network diagnostic. No user sources or preferences are written.
import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/drpy_runtime.dart';
import 'package:cozytv/engine/models.dart';

Future<void> main(List<String> args) async {
  if (args.isEmpty) {
    stderr.writeln(
      'Usage: dart run tool/smoke_drpy.dart <absolute-rule-url> [search] [--module]',
    );
    exitCode = 64;
    return;
  }
  final runtime = CozyDrpyRuntime();
  final directModule = args.length > 2 && args[2] == '--module';
  final source = CozySource(
    id: 'smoke',
    name: 'drpy diagnostic',
    type: 3,
    api: Uri.parse(
      directModule ? args.first : 'https://raw.githubusercontent.com/qist/tvbox/master/lib/drpy2.min.js',
    ),
    ext: directModule ? '' : args.first,
  );
  try {
    final query = args.length > 1 ? args[1] : '';
    final data = await runtime.call(
      source,
      query.isEmpty ? 'homeVod' : 'search',
      query.isEmpty ? [''] : [query, false, 1],
    );
    final page = CozyPage(
      (data['list'] as List? ?? [])
          .whereType<Map>()
          .map(
            (v) =>
                CozyVideo.fromJson(Map<String, dynamic>.from(v), script: true),
          )
          .toList(),
      1,
      1,
    );
    stdout.writeln(
      jsonEncode({
        'stage': 'browse',
        'count': page.videos.length,
        'pages': page.pages,
        'titles': page.videos.take(3).map((v) => v.title).toList(),
        'posters': page.videos.take(3).map((v) => v.poster).toList(),
      }),
    );
    if (page.videos.isEmpty) return;
    final details = await runtime.call(source, 'detail', [
      page.videos.first.id,
    ]);
    final detail = CozyVideo.fromJson(
      Map<String, dynamic>.from((details['list'] as List).first),
      script: true,
    );
    stdout.writeln(
      jsonEncode({'stage': 'detail', 'lines': detail.lines.length}),
    );
    final episodes = detail.lines.expand((line) => line.episodes);
    if (episodes.isNotEmpty) {
      final episode = episodes.first;
      final play = await runtime.call(source, 'play', [
        episode.flag,
        episode.playId ?? episode.url.toString(),
        <String>[],
      ]);
      stdout.writeln(
        jsonEncode({
          'stage': 'play',
          'host': Uri.tryParse('${play['url']}')?.host,
          'parse': play['parse'],
          'note': 'Resolved URL only; not a decode test',
        }),
      );
    }
  } catch (error) {
    stderr.writeln('$error');
    exitCode = 1;
  } finally {
    runtime.close();
  }
}
