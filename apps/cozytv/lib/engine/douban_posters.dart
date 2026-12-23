import 'dart:convert';

import 'package:http/http.dart' as http;

import 'cloud_index.dart' show readCloudResponse;
import 'douban_recommendations.dart';
import 'title_match.dart';

/// Looks up missing artwork independently of the playable search results.
class CozyDoubanPosters {
  CozyDoubanPosters({http.Client? client}) : _client = client ?? http.Client();
  final http.Client _client;
  final _cache = <(String, String), ({String poster, DateTime expires})>{};
  final _pending = <(String, String), Future<String>>{};
  final _lanes = List.generate(3, (_) => Future<void>.value());
  int _nextLane = 0;
  bool _closed = false;

  Future<String> find(String title, {String year = ''}) {
    final name = title.trim();
    if (_closed || name.isEmpty) return Future.value('');
    final key = (name, year);
    final cached = _cache[key];
    if (cached != null && cached.expires.isAfter(DateTime.now())) {
      return Future.value(cached.poster);
    }
    return _pending.putIfAbsent(key, () {
      final lane = _nextLane++ % _lanes.length;
      final result = _lanes[lane].then((_) => _lookup(name, year));
      _lanes[lane] = result.then<void>((_) {});
      return result.then((poster) {
        _pending.remove(key);
        if (!_closed) {
          if (_cache.length >= 256) _cache.remove(_cache.keys.first);
          final lifetime = poster.isEmpty
              ? const Duration(minutes: 15)
              : const Duration(hours: 12);
          _cache[key] = (poster: poster, expires: DateTime.now().add(lifetime));
        }
        return poster;
      });
    });
  }

  final _suggestions = <String, List<String>>{};

  Future<List<Map>> _subjects(String title) async {
    final response = await readCloudResponse(
      _client,
      'GET',
      Uri.https('movie.douban.com', '/j/subject_suggest', {'q': title}),
      headers: CozyDoubanRecommendations.headers,
      timeout: const Duration(seconds: 4),
    );
    if (response.$1 != 200) return [];
    final rows = jsonDecode(utf8.decode(response.$2));
    return rows is List
        ? rows
              .whereType<Map>()
              .where((row) => const {'movie', 'tv'}.contains(row['type']))
              .toList()
        : [];
  }

  // Only committed title text is eligible. Never submit history or a pasted link.
  Future<List<String>> suggest(String input) async {
    final query = input.trim();
    if (_closed ||
        query.isEmpty ||
        query.length > 64 ||
        RegExp(r'[\\/=?@&%:\n]|\.[a-zA-Z]{2,}(?:\s|$)').hasMatch(query)) {
      return [];
    }
    final cached = _suggestions[query];
    if (cached != null) return cached;
    try {
      final titles = (await _subjects(query))
          .map((row) => row['title'])
          .whereType<String>()
          .map((t) => t.trim())
          .where((t) => t.isNotEmpty && t.length <= 100)
          .toSet()
          .take(12)
          .toList();
      if (!_closed && titles.isNotEmpty) {
        if (_suggestions.length >= 48) {
          _suggestions.remove(_suggestions.keys.first);
        }
        _suggestions[query] = titles;
      }
      return titles;
    } catch (_) {
      return [];
    }
  }

  Future<String> _lookup(String title, String year) async {
    if (_closed) return '';
    try {
      final rows = await _subjects(title);
      final matches = <String, String>{};
      for (final row in rows) {
        final id = '${row['id'] ?? ''}';
        if (id.isEmpty ||
            !cozyTitleMatches(title, '${row['title'] ?? ''}') ||
            (year.isNotEmpty && year != '${row['year'] ?? ''}')) {
          continue;
        }
        final poster = Uri.tryParse('${row['img'] ?? ''}');
        matches[id] =
            poster != null &&
                poster.scheme == 'https' &&
                poster.userInfo.isEmpty &&
                !poster.hasPort &&
                poster.host.endsWith('.doubanio.com') &&
                poster.path.startsWith('/view/photo/')
            ? poster.toString()
            : '';
      }
      return matches.length == 1 ? matches.values.single : '';
    } catch (_) {
      return '';
    }
  }

  void close() {
    _closed = true;
    _cache.clear();
    _suggestions.clear();
    _client.close();
  }
}
