// Read-only catalog check. Never opens share links or accesses account data.
import 'dart:io';

import 'package:cozytv/engine/cloud_catalog.dart';
import 'package:cozytv/engine/title_match.dart';

Future<void> main(List<String> names) async {
  final catalog = CozyCloudCatalog();
  try {
    final sources = CozyCloudCatalog.sources.where(
      (source) => names.isEmpty || names.contains(source.name),
    );
    if (sources.isEmpty) throw ArgumentError('未找到指定目录');
    for (final source in sources) {
      var passed = false;
      for (final title in ['奥本海默', '星际穿越']) {
        try {
          final page = await catalog.browse(source, title, 1);
          final matches = page.videos.where(
            (v) => cozyTitleMatches(title, v.title),
          );
          final providers = <String>{};
          for (final video in matches.take(2)) {
            final shares = await catalog.shares(video);
            providers.addAll(shares.map((s) => s.provider.label));
          }
          if (providers.isNotEmpty) passed = true;
          stdout.writeln(
            '${source.name} · $title · 匹配 ${matches.length} · ${providers.isEmpty ? "未解析到支持的分享" : providers.join("、")}',
          );
        } catch (error) {
          stderr.writeln('${source.name} · $title · ${error.runtimeType}');
        }
      }
      if (!passed) exitCode = 1;
    }
  } finally {
    catalog.close();
  }
}
