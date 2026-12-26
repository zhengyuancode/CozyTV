import 'dart:collection';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:html/parser.dart' show parseFragment;
import 'package:http/http.dart' as http;
import 'package:pointycastle/export.dart'
    show
        AESEngine,
        CBCBlockCipher,
        KeyParameter,
        PKCS7Padding,
        PaddedBlockCipherImpl,
        PaddedBlockCipherParameters,
        ParametersWithIV;
import 'package:xml/xml.dart';

import 'cloud_index.dart' show readCloudResponse;
import 'episode_match.dart';
import 'text_encoding.dart';
import 'title_match.dart';
import 'danmaku_sync.dart';

part 'danmaku_platforms.dart';

typedef CozyComment = ({int milliseconds, String text});

Uri? cozyDanmakuUri(String raw) {
  final uri = Uri.tryParse(raw.trim());
  return uri != null &&
          {'http', 'https'}.contains(uri.scheme) &&
          uri.host.isNotEmpty &&
          uri.userInfo.isEmpty
      ? uri
      : null;
}

int? _secondsToMilliseconds(String? raw) {
  final seconds = double.tryParse(raw ?? '');
  if (seconds == null || !seconds.isFinite || seconds < 0 || seconds > 86400) {
    return null;
  }
  return (seconds * 1000).round();
}

// Public comment records stay lightweight. Rank only simultaneous messages,
// before applying the lane budget, with original order as the last tie-break.
class _ScoredList extends UnmodifiableListView<CozyComment> {
  _ScoredList(super.source, this.scores);
  final List<int> scores;
}

class _RankedComments {
  void append(List<CozyComment> comments, {int offset = 0}) {
    for (final (i, c) in comments.indexed) {
      final ms = c.milliseconds + offset;
      if (ms < 0) continue;
      final score = comments is _ScoredList ? comments.scores[i] : 0;
      rows.add((
        offset == 0 ? c : (milliseconds: ms, text: c.text),
        score,
        rows.length,
      ));
    }
  }

  final rows = <(CozyComment, int, int)>[];
  static final _noise = RegExp(r'^(.)\1{4,}$|^[+！!？?。…]+$');
  void add(CozyComment comment, [Map? data]) {
    int score = 0;
    for (final key in const [
      'likes',
      'like',
      'like_count',
      'likeCount',
      'upCount',
      'up_count',
      'upCnt',
      'voteUpCount',
      'praiseCount',
      'fcount',
      'lc',
      'good',
      'weight',
    ]) {
      final value = data?[key];
      if (value == null) continue;
      final n = int.tryParse('$value');
      if (n != null && n > score) score = n;
    }
    rows.add((
      comment,
      _noise.hasMatch(comment.text) ? -1 : score,
      rows.length,
    ));
  }

  List<CozyComment> result() {
    rows.sort((a, b) {
      final time = a.$1.milliseconds.compareTo(b.$1.milliseconds);
      if (time != 0) return time;
      final score = b.$2.compareTo(a.$2);
      return score != 0 ? score : a.$3.compareTo(b.$3);
    });
    return _ScoredList(
      [for (final row in rows) row.$1],
      [for (final row in rows) row.$2],
    );
  }
}

List<CozyComment> parseCozyDanmaku(
  String data, {
  void Function(CozyTimeline)? onTimeline,
  String? expectedCid,
}) {
  final clean = data.replaceFirst('\uFEFF', '').trimLeft();
  final comments = _RankedComments();
  void add(String time, Object? message, [Map? metadata]) {
    final ms = _secondsToMilliseconds(time);
    final text = message is String
        ? message.replaceAll(RegExp(r'\s+'), ' ').trim()
        : '';
    if (ms == null || text.isEmpty) {
      return;
    }
    comments.add((
      milliseconds: ms,
      text: String.fromCharCodes(text.runes.take(96)),
    ), metadata);
  }

  if (clean.startsWith('<')) {
    final xml = XmlDocument.parse(clean);
    final cid = xml.findAllElements('chatid').firstOrNull?.innerText.trim();
    if (expectedCid != null &&
        cid != null &&
        cid.isNotEmpty &&
        cid != expectedCid) {
      throw const FormatException('弹幕文件与所选剧集不匹配');
    }
    for (final node in xml.findAllElements('d').take(12000)) {
      add(node.getAttribute('p')?.split(',').first ?? '', node.innerText, {
        for (final a in node.attributes) a.name.local: a.value,
      });
    }
  } else {
    final json = jsonDecode(clean);
    if (json is Map) onTimeline?.call(CozyTimeline.fromMetadata(json));
    final rows = json is Map
        ? json['comments'] ?? json['danmaku'] ?? json['data']
        : json;
    if (rows is List) {
      for (final row in rows.take(12000)) {
        if (row is Map) {
          add(
            '${row['p'] ?? row['time'] ?? row['t'] ?? ''}'.split(',').first,
            row['m'] ?? row['text'] ?? row['content'],
            row,
          );
        } else if (row is List && row.length >= 5) {
          add(row.first.toString(), row[4]);
        }
      }
    }
  }
  return comments.result();
}

typedef DanmakuShow = ({String id, String title, String description});

class DanmakuEpisode {
  DanmakuEpisode._(Map row)
    : platform = DanmakuPlatform.bili,
      isVariety = false,
      album = '',
      cid = '${row['cid']}',
      title = '${row['title'] ?? ''}'.trim(),
      subtitle = '${row['long_title'] ?? ''}'.trim(),
      timeline = CozyTimeline.bilibili(row);

  DanmakuEpisode.platform(
    this.platform,
    this.cid,
    this.title, {
    this.subtitle = '',
    this.album = '',
    this.isVariety = false,
    int seconds = 0,
  }) : timeline = CozyTimeline(durationMs: seconds > 0 ? seconds * 1000 : null);
  final DanmakuPlatform platform;
  final bool isVariety;
  final String album;
  final String cid, title, subtitle;
  final CozyTimeline timeline;

  int? get number => isVariety
      ? _issue(title)?.number
      : CozyEpisodeMatch.parse(title).number ??
            int.tryParse(title) ??
            CozyEpisodeMatch.parse(subtitle).number;

  bool canMergeWith(DanmakuEpisode other) {
    if (isVariety || other.isVariety) {
      final a = _issue(title), b = _issue(other.title);
      return a != null && a == b;
    }
    return number == null || other.number == null || number == other.number;
  }

  bool get conflictingNumber {
    final n = CozyEpisodeMatch.parse(title).number ?? int.tryParse(title);
    final explicit = RegExp(r'^第[一二三四五六七八九十百0-9]+[集话期]').hasMatch(subtitle)
        ? CozyEpisodeMatch.parse(subtitle).number
        : null;
    return n != null && explicit != null && n != explicit;
  }

  String get label {
    final index = RegExp(r'^\d+$').hasMatch(title) ? '第$title集' : title;
    final text = {index, subtitle}.where((s) => s.isNotEmpty).join(' · ');
    return text.isEmpty ? '正片' : text;
  }

  // Manual selection can include specials and named episodes. Numeric
  // requests must not turn "1" into a substring match for "10".
  bool matches(String filter) {
    final raw = cozyHalfWidth(filter).trim();
    if (raw.isEmpty) return true;
    if (isVariety) {
      final date = _issueDate(raw);
      if (date != null) return label.contains(date);
      final issue = _issue(raw);
      if (issue != null && _issueMark.firstMatch(raw)![0] == raw) {
        return issue.number == number &&
            (issue.part.isEmpty || issue.part == _issue(title)?.part);
      }
    }
    final numberOnly = RegExp(
      r'^(?:第|ep?|episode|#)?\s*[零〇一二两兩三四五六七八九十百千0-9]+\s*[集话話回期]?$',
      caseSensitive: false,
    ).hasMatch(raw);
    if (numberOnly) {
      final number =
          CozyEpisodeMatch.parse(raw).number ??
          int.tryParse(raw) ??
          CozyEpisodeMatch.parse('第$raw集').number;
      if (number == null) return raw == title;
      return this.number == number;
    }
    final text = cozyTitleKey(raw);
    return text.isNotEmpty && cozyTitleKey(label).contains(text);
  }
}

class CozyDanmakuClient {
  CozyDanmakuClient({http.Client? client}) : _client = client ?? http.Client();
  final http.Client _client;

  Future<String> _read(Uri uri) async {
    final response = await readCloudResponse(
      _client,
      'GET',
      uri,
      limit: 4 * 1024 * 1024,
      timeout: const Duration(seconds: 8),
    );
    if (response.$1 != 200) throw StateError('弹幕源暂不可用（HTTP ${response.$1}）');
    return utf8.decode(response.$2);
  }

  Future<List<CozyComment>> read(
    Uri uri, {
    void Function(CozyTimeline)? onTimeline,
  }) async {
    if (cozyDanmakuUri(uri.toString()) == null) {
      throw const FormatException('弹幕地址无效');
    }
    return parseCozyDanmaku(await _read(uri), onTimeline: onTimeline);
  }

  static bool validTitle(String input) {
    final term = input.trim();
    return term.isNotEmpty &&
        term.length <= 100 &&
        !term.contains(RegExp(r'[/\\?=&\x00-\x1f]'));
  }

  static final _id = RegExp(r'^[1-9][0-9]*$');

  static String? _year(Map item) {
    final seconds = int.tryParse('${item['pubtime']}');
    if (seconds != null && seconds.abs() < 10000000000 && seconds != 0) {
      if (seconds >= 1880 && seconds <= 2100) return '$seconds';
      final date = DateTime.fromMillisecondsSinceEpoch(
        seconds * 1000,
        isUtc: true,
      ).add(const Duration(hours: 8));
      if (date.year >= 1880 && date.year <= 2100) return '${date.year}';
    }
    return RegExp(r'^(?:18|19|20)\d{2}')
        .stringMatch('${item['fix_pubtime_str'] ?? ''}');
  }

  // Reuse the last positive catalog response per category when correcting
  // the same title after an automatic miss. Never cache a failed request.
  final _recent =
      <String, ({String term, DateTime until, List<DanmakuShow> shows})>{};
  ({String id, DateTime until, List<Map> rows})? _season;
  static const _reuse = Duration(minutes: 5);

  Future<List<DanmakuShow>> _catalog(String term, String type) async {
    final recent = _recent[type];
    if (recent != null &&
        recent.term == term &&
        DateTime.now().isBefore(recent.until)) {
      return recent.shows;
    }
    final search = jsonDecode(
      await _read(
        Uri.https('api.bilibili.com', '/x/web-interface/search/type', {
          'search_type': type,
          'keyword': term,
        }),
      ),
    );
    if (search is! Map || search['code'] != 0) {
      throw StateError('在线弹幕暂时不可用');
    }
    final data = search['data'];
    final rows = data is Map ? data['result'] : null;
    if (rows is! List) return [];

    return _parseShows(rows, term, type);
  }

  List<DanmakuShow> _parseShows(List rows, String term, String type) {
    final shows = <DanmakuShow>[];
    for (final item in rows.whereType<Map>()) {
      final name = parseFragment(item['title']?.toString() ?? '').text ?? '';
      final id = item['season_id']?.toString() ?? '';

      if (!_id.hasMatch(id) || name.trim().isEmpty) continue;
      final count = int.tryParse('${item['ep_size']}') ?? 0;
      shows.add((
        id: id,
        title: name.trim(),
        description: [
          ?_year(item),
          for (final key in ['season_type_name', 'areas'])
            if (item[key] is String && item[key].trim().isNotEmpty)
              '${item[key]}',
          if (count > 1) '$count 集',
        ].join(' · '),
      ));
    }
    if (shows.isNotEmpty) {
      _recent[type] = (
        term: term,
        until: DateTime.now().add(_reuse),
        shows: shows,
      );
    }
    return shows;
  }

  // Explicit selection is allowed even when automatic title ranking would
  // reject a near match. Neither the episode filter nor line is sent.
  Future<List<DanmakuShow>> searchShows(String title) async {
    if (!validTitle(title)) return [];
    final lists = await Future.wait([
      for (final type in ['media_ft', 'media_bangumi'])
        _catalog(
          title.trim(),
          type,
        ).then<List<DanmakuShow>?>((rows) => rows, onError: (_) => null),
    ]);
    final unique = <String, DanmakuShow>{};
    for (final rows in lists) {
      for (final show in rows ?? const <DanmakuShow>[]) {
        unique.putIfAbsent(show.id, () => show);
      }
    }
    final match = CozyEpisodeMatch.parse('', title: title);
    if (lists.contains(null) &&
        !unique.values.any((s) => match.titleRank(title, s.title) > 0)) {
      // The typed web catalog may be unavailable even when combined search works.
      try {
        final response = jsonDecode(
          await _read(
            Uri.https('api.bilibili.com', '/x/web-interface/search/all/v2', {
              'keyword': title.trim(),
            }),
          ),
        );
        final groups = response['data']?['result'];
        if (response['code'] != 0 || groups is! List) {
          throw StateError('搜索暂不可用');
        }
        for (final group in _maps(groups)) {
          final type = group['result_type'];
          if ((type == 'media_ft' || type == 'media_bangumi') &&
              group['data'] is List) {
            for (final show in _parseShows(group['data'], title.trim(), type)) {
              unique[show.id] = show;
            }
          }
        }
      } catch (_) {
        if (unique.isEmpty) throw StateError('搜索暂不可用');
      }
    }
    return unique.values.toList();
  }

  Future<List<Map>> _rows(String id) async {
    if (!_id.hasMatch(id)) return [];
    final previous = _season;
    if (previous != null &&
        previous.id == id &&
        DateTime.now().isBefore(previous.until)) {
      return previous.rows;
    }
    final detail = jsonDecode(
      await _read(
        Uri.https('api.bilibili.com', '/pgc/view/web/season', {
          'season_id': id,
        }),
      ),
    );
    final result = detail is Map ? detail['result'] : null;
    if (detail is Map && detail['code'] != null && detail['code'] != 0) {
      throw StateError('剧集暂时不可用');
    }
    final list = result is Map ? result['episodes'] : null;

    final rows = list is List ? list.whereType<Map>().toList() : <Map>[];
    if (rows.isNotEmpty) {
      _season = (id: id, until: DateTime.now().add(_reuse), rows: rows);
    }
    return rows;
  }

  Future<List<DanmakuEpisode>> episodes(String showId) async {
    if (DanmakuPlatform.forShow(showId) != DanmakuPlatform.bili) {
      return _platforms.episodes(showId);
    }
    return [
      for (final row in await _rows(showId))
        if (_id.hasMatch('${row['cid']}')) DanmakuEpisode._(row),
    ];
  }

  Future<List<CozyComment>> commentsFor(DanmakuEpisode episode) async {
    final cid = episode.cid;
    final response = await readCloudResponse(
      _client,
      'GET',
      Uri.https('comment.bilibili.com', '/$cid.xml'),
      limit: 4 * 1024 * 1024,
      timeout: const Duration(seconds: 8),
    );
    if (response.$1 != 200) throw StateError('弹幕暂时不可用');
    if (response.$2.isEmpty) return [];
    var bytes = response.$2;
    if (!utf8
        .decode(bytes.take(32).toList(), allowMalformed: true)
        .trimLeft()
        .startsWith('<')) {
      final decoded = <int>[];
      await for (final chunk in Stream.value(
        bytes,
      ).transform(ZLibDecoder(raw: true))) {
        if (decoded.length + chunk.length > 4 * 1024 * 1024) {
          throw const FormatException('弹幕文件过大');
        }
        decoded.addAll(chunk);
      }
      bytes = decoded;
    }

    return parseCozyDanmaku(utf8.decode(bytes), expectedCid: cid);
  }

  // Public catalog only. Send a title, never the media URL or private file name.
  Future<List<CozyComment>> online(
    String title,
    String episode, {
    String line = '',
    void Function(CozyTimeline)? onTimeline,
  }) async {
    final term = title.trim();
    if (!validTitle(term)) return [];
    final key = CozyEpisodeMatch.parse(episode, title: term, line: line);
    if (key.unsafe) return [];
    for (final type in ['media_ft', 'media_bangumi']) {
      List<DanmakuShow> rows;
      try {
        rows = await _catalog(term, type);
      } on Exception {
        if (type == 'media_ft') continue;
        rethrow;
      } on StateError {
        if (type == 'media_ft') continue;
        rethrow;
      }
      final ids = <String>{};
      var best = 0;
      for (final show in rows) {
        final name = show.title;
        final id = show.id;
        final rank = key.titleRank(term, name);
        if (rank == 0 || rank < best) {
          continue;
        }
        if (rank > best) ids.clear();
        best = rank;
        ids.add(id);
      }
      if (ids.isEmpty) continue;
      if (ids.length != 1) return [];
      final list = await _rows(ids.single);
      final matches = list
          .where((item) => key.matchesRow(item, single: list.length == 1))
          .toList();
      if (matches.length != 1) continue;

      final episode = DanmakuEpisode._(matches.single);
      if (!_id.hasMatch(episode.cid) || episode.conflictingNumber) return [];
      final comments = await commentsFor(episode);
      if (comments.isNotEmpty) {
        onTimeline?.call(episode.timeline);
      }
      return comments;
    }
    return [];
  }

  static int? episodeNumber(String label) =>
      CozyEpisodeMatch.parse(label).number;

  Future<List<CozyComment>> search(
    Uri service,
    String title,
    String episode,
  ) async {
    final path = service.path
        .replaceFirst(RegExp(r'/+$'), '')
        .replaceFirst(RegExp(r'/api/v2$'), '');
    final key = CozyEpisodeMatch.parse(episode, title: title);
    if (key.unsafe) throw StateError('无法确定本集对应的弹幕');
    final number = key.number?.toString();
    final result = jsonDecode(
      await _read(
        service.replace(
          path: '$path/api/v2/search/episodes',
          queryParameters: {
            'anime': title,
            if (number != null) 'episode': number,
          },
        ),
      ),
    );
    final shows = result is Map ? result['animes'] : null;
    final ids = <String>{};
    var best = 0;
    if (shows is List) {
      for (final show in shows.whereType<Map>()) {
        final rank = key.titleRank(title, '${show['animeTitle'] ?? ''}');
        if (rank == 0 || rank < best) continue;
        if (rank > best) ids.clear();
        best = rank;
        final episodes = show['episodes'];
        if (episodes is! List) continue;
        for (final item in episodes.whereType<Map>()) {
          if (!key.matchesRow(
            item,
            single: episodes.length == 1,
            filtered: true,
          )) {
            continue;
          }
          final episodeId = '${item['episodeId'] ?? ''}';
          if (RegExp(r'^[0-9]+$').hasMatch(episodeId)) ids.add(episodeId);
        }
      }
    }
    if (ids.length != 1) {
      throw StateError(ids.isEmpty ? '没有找到对应影片的弹幕' : '匹配到多条弹幕，无法确定对应剧集');
    }
    return read(
      service.replace(
        path: '$path/api/v2/comment/${ids.single}',
        queryParameters: {'withRelated': 'true'},
      ),
    );
  }

  late final _platforms = _Platforms(_client);

  Future<List<DanmakuShow>> catalog(
    String title,
    Set<DanmakuPlatform> enabled,
  ) async {
    if (!validTitle(title)) return [];
    final term = title.trim();
    final tasks = [
      if (enabled.contains(DanmakuPlatform.bili)) searchShows(term),
      if (enabled.contains(DanmakuPlatform.iqiyi)) _platforms.searchIqiyi(term),
      if (enabled.any(
        (p) =>
            p == DanmakuPlatform.qq ||
            p == DanmakuPlatform.mango ||
            p == DanmakuPlatform.youku,
      ))
        _platforms.searchCatalog(term, enabled),
      if (enabled.contains(DanmakuPlatform.bahamut))
        _platforms.searchBahamut(term),
      if (enabled.contains(DanmakuPlatform.sohu)) _platforms.searchSohu(term),
      if (enabled.contains(DanmakuPlatform.aiyifan))
        _platforms.searchAiyifan(term),
      if (enabled.contains(DanmakuPlatform.dandan))
        _platforms.searchDandan(term),
      if (enabled.contains(DanmakuPlatform.hanju)) _platforms.searchHanju(term),
      if (enabled.contains(DanmakuPlatform.renren))
        _platforms.searchRenren(term),
      if (enabled.contains(DanmakuPlatform.acfun)) _platforms.searchAcfun(term),
    ];
    final results = await Future.wait(
      tasks.map(
        (t) => t
            .timeout(const Duration(seconds: 10))
            .then<List<DanmakuShow>?>((v) => v, onError: (_) => null),
      ),
    );
    final unique = <String, DanmakuShow>{};
    for (final list in results) {
      for (final show in list ?? const <DanmakuShow>[]) {
        unique[show.id] = show;
      }
    }
    if (unique.isEmpty && results.contains(null)) throw StateError('搜索暂不可用');
    final list = unique.values.toList();
    final key = CozyEpisodeMatch.parse('', title: term);
    int relevance(DanmakuShow s) => key.titleRank(term, s.title);
    // Preserve the provider's relevance order for equally ranked hits.
    final groups = [<DanmakuShow>[], <DanmakuShow>[], <DanmakuShow>[]];
    final query = cozyTitleKey(term);
    for (final show in list) {
      final rank = relevance(show);
      if (rank == 0) {
        final name = cozyTitleKey(show.title);
        if (query.isEmpty ||
            (!name.contains(query) && !cozyFuzzySearch(term, show.title)) ||
            RegExp(r'解说|片段|预告|花絮|剪辑|混剪|精华|解读|盘点|reaction')
                .hasMatch(name.replaceFirst(query, '')) ||
            name.length > query.length + 16) {
          continue;
        }
      }
      groups[rank].add(show);
    }
    return groups.reversed.expand((g) => g).toList();
  }

  Future<DanmakuTrack> track(DanmakuEpisode episode, int positionMs) async {
    if (episode.conflictingNumber) throw const FormatException('平台剧集编号不一致');
    if (episode.platform == DanmakuPlatform.bili) {
      return DanmakuTrack(episode, await commentsFor(episode));
    }
    return _platforms.open(episode, positionMs);
  }

  // Older builds saved iQiyi list positions as titles, including for
  // reverse-ordered variety albums. Only repair a proven album by video ID.
  Future<DanmakuEpisode?> recheckIqiyi(
    DanmakuEpisode saved,
    String title,
    String episode,
  ) async {
    if (saved.platform != DanmakuPlatform.iqiyi ||
        saved.subtitle.isNotEmpty ||
        int.tryParse(saved.title) == null ||
        !validTitle(title) ||
        RegExp(
          r'\.(mkv|mp4|avi|m3u8|mov|ts)$',
          caseSensitive: false,
        ).hasMatch(title.trim())) {
      return saved;
    }
    for (final show in await _platforms.searchIqiyi(title.trim())) {
      final rows = _platforms._fallback[show.id];
      if (rows == null || !rows.any((e) => e.isVariety && e.cid == saved.cid)) {
        continue;
      }
      // Do not reinterpret a manually chosen different show or guess which
      // half an old numeric video name referred to.
      if (!cozyTitleMatches(title, show.title)) return null;
      final raw = cozyHalfWidth(episode).trim();
      final issue = _issueMark.firstMatch(raw)?[0] == raw ? _issue(raw) : null;
      final date = _issueDate(raw);
      if (issue == null && date == null) return null;
      final match = rows.where(
        (e) =>
            issue != null ? _issue(e.title) == issue : e.label.contains(date!),
      );
      return match.length == 1 ? match.single : null;
    }
    return saved;
  }

  Future<List<DanmakuTrack>> matchTracks(
    String title,
    String episode, {
    required Set<DanmakuPlatform> platforms,
    required CozyTimeline video,
    required int positionMs,
    String year = '',
    String line = '',
  }) async {
    final term = title.trim();
    final raw = cozyHalfWidth(episode).trim();
    final issue = _issueMark.firstMatch(raw)?[0] == raw ? _issue(raw) : null;
    final date = RegExp(r'^\d{4}[-./]?\d{2}[-./]?\d{2}$').hasMatch(raw)
        ? _issueDate(raw)
        : null;
    final key = CozyEpisodeMatch.parse(
      date != null
          ? ''
          : issue == null
          ? episode
          : '第${issue.number}期',
      title: term,
      line: line,
    );
    if (!validTitle(term) || key.unsafe) return [];
    final List<DanmakuShow> shows;
    try {
      shows = await catalog(term, platforms);
    } catch (_) {
      return [];
    }
    final result = await Future.wait(
      platforms.map((platform) async {
        final candidates = <DanmakuShow>[];
        var best = 0;
        for (final show in shows) {
          if (DanmakuPlatform.forShow(show.id) != platform) continue;
          var score = key.titleRank(term, show.title);
          if (score == 0) continue;
          final known = RegExp(r'^(?:19|20)\d\d').stringMatch(show.description);
          if (year.length == 4 && known != null) {
            if (known != year) continue;
            score += 2;
          }
          if (score < best) continue;
          if (score > best) candidates.clear();
          best = score;
          candidates.add(show);
        }
        if (candidates.length != 1) return null;
        try {
          final eps = await episodes(candidates.single.id)
              .timeout(const Duration(seconds: 10));
          final matches = eps.where((e) {
            if (e.isVariety) {
              if (date != null) return e.label.contains(date);
              final actual = _issue(e.title);
              if (actual == null) return false;
              if (issue != null) return issue == actual;
              return actual.part.isEmpty && actual.number == key.number;
            }
            if (issue?.part.isNotEmpty == true || date != null) return false;
            return key.matchesRow({
              'title': e.title,
              'long_title': e.subtitle,
            }, single: eps.length == 1);
          });
          if (matches.length != 1) return null;
          final ep = matches.single;
          final expected = ep.timeline.durationMs;
          final actual = video.durationMs;
          if (expected != null && actual != null && actual > 0) {
            final delta = (expected - actual).abs();
            if (delta > 180000 || delta > expected * .15) return null;
          }
          final item = await track(
            ep,
            positionMs,
          ).timeout(const Duration(seconds: 12));
          return item.comments.isEmpty ? null : item;
        } catch (_) {
          return null;
        }
      }),
    );
    final tracks = result.whereType<DanmakuTrack>().toList();
    int distance(DanmakuTrack t) {
      final ref = t.episode.timeline.durationMs;
      if (ref == null || video.durationMs == null) return 999999;
      return (ref - video.durationMs!).abs();
    }

    tracks.sort((a, b) => distance(a).compareTo(distance(b)));
    return tracks;
  }

  void close() => _client.close();
}
