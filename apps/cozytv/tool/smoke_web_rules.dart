// Read-only diagnostic. Use local copies of TVBox JSON manifests. No jars,
// JS, user accounts or saved preferences are loaded.
import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/cloud_catalog.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/source_discovery.dart';
import 'package:cozytv/engine/web_rules.dart';
import 'package:cozytv/engine/media_probe.dart';

Future<void> main(List<String> files) async {
  final engine = CozyHttpEngine();
  final catalog = CozyCloudCatalog();
  final probe = CozyMediaProbe();
  final sources = <String, CozySource>{};
  try {
    for (final file in files) {
      final config = jsonDecode(await File(file).readAsString());
      for (final entry in cozyConfigSites(config).whereType<Map>()) {
        if ('${entry['searchable']}' == '0') continue;
        if (entry['api'] == 'csp_Pomo') {
          final catalogSource = CozyCloudCatalog.fromTvbox(
            entry,
            File(file).absolute.uri,
          ).firstOrNull;
          if (catalogSource != null) {
            sources[cozySourceIdentity(catalogSource)] = catalogSource;
          }
        }
        final source = cozyWebSource(entry, File(file).absolute.uri);
        if (source != null) sources[cozySourceIdentity(source)] = source;
      }
    }
    stdout.writeln('Web candidates: ${sources.length}');
    final queue = sources.values.iterator;
    Future<void> worker() async {
      while (queue.moveNext()) {
        final source = queue.current;
        var progress = 'search';
        try {
          if (source.isCloudCatalog) {
            final page = await catalog.browse(source, '奥本海默', 1);
            final shares = page.videos.isEmpty
                ? 0
                : (await catalog.shares(page.videos.first)).length;
            stdout.writeln(
              '${source.name}: hits=${page.videos.length} shares=$shares',
            );
            continue;
          }
          final page = await engine.browse(source, query: '奥本海默');
          progress = 'hits=${page.videos.length}';
          if (page.videos.isNotEmpty) {
            final detail = await engine.detail(source, page.videos.first.id);
            progress += ' lines=${detail.lines.length}';
            for (final line in detail.lines.take(3)) {
              try {
                final play = await engine.play(source, line.episodes.first);
                await probe.check(
                  play,
                  timeout: const Duration(seconds: 6),
                  onResolved: (_) {},
                );
                progress += ' media=ok';
                break;
              } catch (_) {
                continue;
              }
            }
          }
        } catch (error) {
          progress += ' ${error.runtimeType}';
        }
        stdout.writeln('${source.name}: $progress');
      }
    }

    await Future.wait(List.generate(4, (_) => worker()));
  } finally {
    catalog.close();
    probe.close();
    engine.close();
  }
}
