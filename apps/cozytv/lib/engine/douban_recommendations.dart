import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;

class CozyRecommendation {
  const CozyRecommendation({
    required this.id,
    required this.title,
    this.poster = '',
    this.fallbackPoster = '',
    this.rating = '',
    this.year,
    this.releaseDate,
  });
  final String id;
  final String title;
  final String poster;
  final String fallbackPoster;
  final String rating;
  final int? year;
  final DateTime? releaseDate;

  String? get releaseLabel {
    final date = releaseDate;
    if (date == null) return year?.toString();
    return '${date.year}.${date.month.toString().padLeft(2, '0')}.${date.day.toString().padLeft(2, '0')}';
  }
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

enum DoubanFeed {
  recent('近期热门'),
  general('综合推荐');

  const DoubanFeed(this.label);
  final String label;
}

enum DoubanCategory {
  movie('电影', '热门', 'movie_hot_gaia'),
  tv('电视剧', '热门', 'tv_hot'),
  variety('综艺', '综艺', 'tv_variety_show'),
  anime('日漫', '日本动画', 'tv_animation'),
  documentary('纪录片', '纪录片', 'tv_documentary');

  const DoubanCategory(this.label, this.tag, this.collection);
  final String label, tag, collection;
}

// Collection offsets count raw entries. Display pages count unique titles
// after filtering. Keep previous pages stable when fetching another batch.
class _RecentFeed {
  _RecentFeed(this.created);
  final DateTime created;
  final items = <CozyRecommendation>[];
  final ids = <String>{};
  int offset = 0;
  bool hasMore = true;
}

class CozyDoubanRecommendations implements CozyRecommendations {
  CozyDoubanRecommendations({
    http.Client? client,
    this.feed = DoubanFeed.recent,
    DateTime Function()? now,
    this.pageSize = 20,
    this.timeout = const Duration(seconds: 15),
  }) : _client = client ?? http.Client(),
       _now = now ?? DateTime.now;
  final DateTime Function() _now;
  DoubanFeed feed;
  final _recent = <DoubanCategory, _RecentFeed>{};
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
    final deadline = DateTime.now().add(timeout);
    if (feed == DoubanFeed.recent) {
      return _loadRecent(category, page, refresh, deadline);
    }
    final key = (category, page);
    final cached = _cache[key];
    if (!refresh &&
        cached != null &&
        _now().difference(cached.$1) < const Duration(minutes: 15)) {
      return cached.$2;
    }
    final uri = Uri.https('movie.douban.com', '/j/search_subjects', {
      'type': category == DoubanCategory.movie ? 'movie' : 'tv',
      'tag': category.tag,
      'sort': 'recommend',
      'page_limit': '$pageSize',
      'page_start': '${(page - 1) * pageSize}',
    });
    final data = await _read(uri, deadline);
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
      final (poster, fallback) = _posters(item);
      items.add(
        CozyRecommendation(
          id: id,
          title: title,
          rating: '${item['rate'] ?? ''}',
          poster: poster,
          fallbackPoster: fallback,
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
    _cache[key] = (_now(), result);
    return result;
  }

  Future<CozyRecommendationPage> _loadRecent(
    DoubanCategory category,
    int page,
    bool refresh,
    DateTime deadline,
  ) async {
    final now = _now();
    var list = _recent[category];
    if (refresh ||
        list == null ||
        now.difference(list.created) >= const Duration(minutes: 15)) {
      list = _RecentFeed(now);
      _recent[category] = list;
    }
    final start = (page - 1) * pageSize;
    const batchSize = 50;
    while (list.hasMore && list.items.length <= start + pageSize) {
      final offset = list.offset;
      final uri = Uri.https(
        'm.douban.com',
        '/rexxar/api/v2/subject_collection/${category.collection}/items',
        {'start': '$offset', 'count': '$batchSize'},
      );
      final data = await _read(uri, deadline);
      // A concurrent request for this category may already have appended it.
      if (list.offset != offset) continue;
      if (data is! Map ||
          data['subject_collection_items'] is! List ||
          (data['start'] != null && data['start'] != offset)) {
        throw const FormatException('豆瓣近期榜单格式发生变化，请稍后重试');
      }
      final raw = data['subject_collection_items'] as List;
      // Keep the original popularity order within each recency window.
      final today = DateTime.utc(now.year, now.month, now.day);
      final groups = List.generate(4, (_) => <CozyRecommendation>[]);
      var valid = false;
      for (final entry in raw.whereType<Map>()) {
        final id = '${entry['id'] ?? ''}'.trim();
        final title = '${entry['title'] ?? ''}'.trim();
        if (id.isEmpty || title.isEmpty) continue;
        valid = true;
        if (category == DoubanCategory.anime) {
          final parts = '${entry['card_subtitle'] ?? ''}'.split('/');
          if (parts.length < 2 || !parts[1].contains('日本')) continue;
        }
        if (!list.ids.add(id)) continue;
        final (poster, fallback) = _posters(entry);
        final rating = entry['rating'];
        final score = rating is Map ? rating['value'] : null;
        final year = switch (int.tryParse('${entry['year']}')) {
          final int y when y >= 1888 && y < 10000 => y,
          _ => null,
        };
        final date = _releaseDate(year, entry['release_date']);
        groups[_window(today, date, year)].add(
          CozyRecommendation(
            id: id,
            title: title,
            year: year,
            releaseDate: date,
            poster: poster,
            fallbackPoster: fallback,
            rating: score is num && score > 0 ? score.toStringAsFixed(1) : '',
          ),
        );
      }
      if (!valid && raw.isNotEmpty) {
        throw const FormatException('豆瓣近期榜单没有有效影片数据');
      }
      list.items.addAll(groups.expand((group) => group));
      list.offset += raw.length;
      final total = int.tryParse('${data['total']}');
      list.hasMore =
          raw.isNotEmpty &&
          (total != null ? list.offset < total : raw.length >= batchSize);
    }
    return CozyRecommendationPage(
      List.unmodifiable(list.items.skip(start).take(pageSize)),
      page,
      hasMore: list.items.length > start + pageSize,
    );
  }

  // General feeds use a string, recent movies use cover.url and TV
  // collections supply two sizes of the same poster under pic.
  static (String, String) _posters(Map entry) {
    final cover = entry['cover'];
    final pic = entry['pic'];
    final candidates = [
      cover is Map ? cover['url'] : cover,
      if (pic is Map) ...[pic['large'], pic['normal']],
    ];
    var first = '';
    for (final value in candidates.whereType<String>()) {
      final uri = Uri.tryParse(value.trim());
      if (uri == null ||
          uri.scheme != 'https' ||
          uri.host.isEmpty ||
          uri.userInfo.isNotEmpty) {
        continue;
      }
      final url = uri.toString();
      if (first.isEmpty) {
        first = url;
      } else if (url != first) {
        return (first, url);
      }
    }
    return (first, '');
  }

  static int _window(DateTime today, DateTime? date, int? year) {
    // TV collections typically provide a year but no exact premiere date.
    if (date == null) return year == today.year ? 2 : 3;
    final age = today.difference(date).inDays;
    if (age < 0) return 3;
    if (age < 30) return 0;
    if (age < 90) return 1;
    return age < 365 ? 2 : 3;
  }

  static DateTime? _releaseDate(int? year, Object? raw) {
    if (year == null || raw is! String) return null;
    final match = RegExp(r'^(\d{1,2})[.-](\d{1,2})$').firstMatch(raw);
    if (match == null) return null;
    final month = int.parse(match[1]!);
    final day = int.parse(match[2]!);
    final date = DateTime.utc(year, month, day);
    return date.month == month && date.day == day ? date : null;
  }

  Future<Object?> _read(Uri uri, DateTime deadline) async {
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
    return jsonDecode(utf8.decode(bytes).replaceFirst('\uFEFF', ''));
  }

  @override
  void close() {
    _closed = true;
    _cache.clear();
    _recent.clear();
    _client.close();
  }
}
