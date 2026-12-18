// Read-only check; does not read/write playback sources or user preferences.
import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/douban_recommendations.dart';

Future<void> main() async {
  final api = CozyDoubanRecommendations();
  try {
    for (var number = 1; number <= 2; number++) {
      final page = await api.load(page: number);
      stdout.writeln(
        jsonEncode({
          'page': page.page,
          'count': page.items.length,
          'hasMore': page.hasMore,
          'titles': page.items.take(3).map((m) => m.title).toList(),
        }),
      );
      if (!page.hasMore) break;
    }
  } catch (error) {
    stderr.writeln('$error');
    exitCode = 1;
  } finally {
    api.close();
  }
}
