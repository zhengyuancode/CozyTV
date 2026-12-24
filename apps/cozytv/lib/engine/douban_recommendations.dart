import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

class CozyRecommendation {
  const CozyRecommendation({
    required this.id,
    required this.title,
    this.poster = '',
    this.rating = '',
  });
  final String id;
  final String title;
  final String poster;
  final String rating;
}

class CozyRecommendationPage {
  const CozyRecommendationPage(this.items, this.page, {required this.hasMore});
  final List<CozyRecommendation> items;
  final int page;
  final bool hasMore;
}

abstract interface class CozyRecommendations {
  Future<CozyRecommendationPage> load({int page = 1, bool refresh = false});
  void close();
}

/// Douban's public movie recommendations, independent of playback sources.
/// There is no documented total: pagination exposes next/previous, not a made-up
/// page count. Access restrictions remain visible; no third-party proxy is used.
enum DoubanCategory {
  movie('电影', '热门'),
  tv('电视剧', '热门'),
  variety('综艺', '综艺'),
  anime('日漫', '日本动画'),
  documentary('纪录片', '纪录片');

  const DoubanCategory(this.label, this.tag);
  final String label, tag;
}

class CozyDoubanRecommendations implements CozyRecommendations {
  CozyDoubanRecommendations({
    http.Client? client,
    this.pageSize = 20,
    this.timeout = const Duration(seconds: 15),
  }) : _client = client ?? http.Client();
  final http.Client _client;
  final int pageSize;
  final Duration timeout;
  DoubanCategory category = DoubanCategory.movie;
  final _cache = <(DoubanCategory, int), (DateTime, CozyRecommendationPage)>{};
  bool _closed = false;
  static const headers = {
    'User-Agent': 'Mozilla/5.0',
    'Referer': 'https://movie.douban.com/explore',
    'Accept': 'application/json',
  };
  // The image CDN rejects Dart's default UA even with a valid Referer.
  // Keep this separate from JSON headers: posters must not request JSON.
  static const posterHeaders = {
    'User-Agent': 'Mozilla/5.0',
    'Referer': 'https://movie.douban.com/',
    'Accept': 'image/jpeg,image/png,image/webp,*/*;q=0.8',
  };

  @override
  Future<CozyRecommendationPage> load({
    int page = 1,
    bool refresh = false,
  }) async {
    if (_closed) throw StateError('推荐数据连接已关闭');
    if (page < 1 || pageSize < 1 || pageSize > 100) {
      throw ArgumentError('分页参数无效');
    }
    final key = (category, page);
    final cached = _cache[key];
    if (!refresh &&
        cached != null &&
        DateTime.now().difference(cached.$1) < const Duration(minutes: 15)) {
      return cached.$2;
    }
    final uri = Uri.https('movie.douban.com', '/j/search_subjects', {
      'type': category == DoubanCategory.movie ? 'movie' : 'tv',
      'tag': category.tag,
      'sort': 'recommend',
      'page_limit': '$pageSize',
      'page_start': '${(page - 1) * pageSize}',
    });
    final deadline = DateTime.now().add(timeout);
    Duration remaining() {
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) throw TimeoutException('豆瓣推荐加载超时');
      return left;
    }

    final request = http.Request('GET', uri)..followRedirects = false;
    request.headers.addAll(headers);
    final response = await _client.send(request).timeout(remaining());
    final stream = StreamIterator(response.stream);
    final bytes = <int>[];
    try {
      if (response.statusCode == 403 || response.statusCode == 429) {
        throw StateError('豆瓣暂时限制访问，请稍后重试（HTTP ${response.statusCode}）');
      }
      if (response.statusCode != 200) {
        throw StateError('豆瓣推荐暂不可用（HTTP ${response.statusCode}）');
      }
      while (await stream.moveNext().timeout(remaining())) {
        if (bytes.length + stream.current.length > 2 * 1024 * 1024) {
          throw const FormatException('豆瓣推荐响应超过大小上限');
        }
        bytes.addAll(stream.current);
      }
    } finally {
      unawaited(stream.cancel().catchError((Object _) {}));
    }
    if (_closed) throw StateError('推荐数据连接已关闭');
    final data = jsonDecode(utf8.decode(bytes).replaceFirst('\uFEFF', ''));
    if (data is! Map || data['subjects'] is! List) {
      throw const FormatException('豆瓣推荐返回格式发生变化，请稍后重试');
    }
    final subjects = data['subjects'] as List;
    final seen = <String>{};
    final items = <CozyRecommendation>[];
    for (final item in subjects.whereType<Map>()) {
      final id = '${item['id'] ?? ''}'.trim();
      final title = '${item['title'] ?? ''}'.trim();
      if (id.isEmpty || title.isEmpty || !seen.add(id)) continue;
      final poster = Uri.tryParse('${item['cover'] ?? ''}');
      items.add(
        CozyRecommendation(
          id: id,
          title: title,
          rating: '${item['rate'] ?? ''}',
          poster: poster?.scheme == 'https' && poster!.host.isNotEmpty
              ? poster.toString()
              : '',
        ),
      );
    }
    if (subjects.isNotEmpty && items.isEmpty) {
      throw const FormatException('豆瓣推荐没有有效影片数据');
    }
    final result = CozyRecommendationPage(
      List.unmodifiable(items),
      page,
      hasMore: subjects.length >= pageSize,
    );
    if (_cache.length >= 8) _cache.remove(_cache.keys.first);
    _cache[key] = (DateTime.now(), result);
    return result;
  }

  @override
  void close() {
    _closed = true;
    _cache.clear();
    _client.close();
  }
}
