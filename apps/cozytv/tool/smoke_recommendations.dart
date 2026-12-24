// Read-only check; does not read/write playback sources or user preferences.
import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/douban_recommendations.dart';

Future<void> main() async {
  final api = CozyDoubanRecommendations();
  try {
    for (final category in DoubanCategory.values) {
      api.category = category;
      final ids = <String>{};
      for (var number = 1; number <= 2; number++) {
        final page = await api.load(page: number);
        if (page.items.isEmpty || page.items.any((item) => !ids.add(item.id))) {
          throw StateError('${category.label}榜单为空或出现重复条目');
        }
        final posters = page.items
            .where((item) => item.poster.isNotEmpty)
            .length;
        if (posters == 0) {
          throw StateError('${category.label}第 $number 页没有解析出封面');
        }
        stdout.writeln(
          jsonEncode({
            'category': category.label,
            'page': page.page,
            'count': page.items.length,
            'posters': posters,
            'hasMore': page.hasMore,
            'titles': page.items
                .take(3)
                .map((m) => [m.title, m.releaseLabel])
                .toList(),
          }),
        );
        if (!page.hasMore) break;
      }
    }
  } catch (error) {
    stderr.writeln('$error');
    exitCode = 1;
  } finally {
    api.close();
  }
}
