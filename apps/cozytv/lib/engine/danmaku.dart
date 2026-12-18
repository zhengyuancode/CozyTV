import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';

import 'package:crypto/crypto.dart';

import 'package:html/parser.dart' show parseFragment;

import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

import 'cloud_index.dart' show readCloudResponse;
import 'title_match.dart';

part 'platform_danmaku.dart';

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

List<CozyComment> parseCozyDanmaku(String data) {
  final clean = data.replaceFirst('\uFEFF', '').trimLeft();
  final comments = <CozyComment>[];
  void add(String time, Object? message) {
    final seconds = double.tryParse(time);
    final text = message is String
        ? message.replaceAll(RegExp(r'\s+'), ' ').trim()
        : '';
    if (seconds == null ||
        !seconds.isFinite ||
        seconds < 0 ||
        seconds > 86400 ||
        text.isEmpty) {
      return;
    }
    comments.add((
      milliseconds: (seconds * 1000).round(),
      text: String.fromCharCodes(text.runes.take(96)),
    ));
  }

  if (clean.startsWith('<')) {
    final xml = XmlDocument.parse(clean);
    for (final node in xml.findAllElements('d').take(12000)) {
      add(node.getAttribute('p')?.split(',').first ?? '', node.innerText);
    }
  } else {
    final json = jsonDecode(clean);
    final rows = json is Map
        ? json['comments'] ?? json['danmaku'] ?? json['data']
        : json;
    if (rows is List) {
      for (final row in rows.take(12000)) {
        if (row is Map) {
          add(
            '${row['p'] ?? row['time'] ?? row['t'] ?? ''}'.split(',').first,
            row['m'] ?? row['text'] ?? row['content'],
          );
        } else if (row is List && row.length >= 5) {
          add(row.first.toString(), row[4]);
        }
      }
    }
  }
  return comments..sort((a, b) => a.milliseconds.compareTo(b.milliseconds));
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

  Future<List<CozyComment>> read(Uri uri) async {
    if (cozyDanmakuUri(uri.toString()) == null) {
      throw const FormatException('弹幕地址无效');
    }
    return parseCozyDanmaku(await _read(uri));
  }

  Future<OnlineComments?> match(
    String title,
    String episode, {
    String year = '',
    Duration position = Duration.zero,
  }) async {
    final term = title.trim();
    if (!_publicTitle(term)) return null;
    try {
      final track = await _Platforms(_client)
          .find(term, episode, year, position)
          .timeout(const Duration(seconds: 14));
      if (track != null) return track;
    } catch (_) {
      // Failure on one platform should never prevent Bilibili matching.
    }
    final items = await online(
      term,
      episode,
      year: year,
    ).timeout(const Duration(seconds: 14));
    return items.isEmpty ? null : OnlineComments.whole('哔哩哔哩', items);
  }

  static bool _publicTitle(String term) =>
      term.isNotEmpty &&
      term.length <= 100 &&
      term != '分享文件' &&
      !term.contains(
        RegExp(
          r'[/\\?=&]|\.(mkv|mp4|avi|ts|mov|m4v|webm)$',
          caseSensitive: false,
        ),
      );

  // Public catalog only. Send a title, never the media URL or private file name.
  Future<List<CozyComment>> online(
    String title,
    String episode, {
    String year = '',
  }) async {
    final term = title.trim();
    if (!_publicTitle(term)) return [];
    final number = episodeNumber(episode);
    for (final type in ['media_ft', 'media_bangumi']) {
      dynamic search;
      try {
        search = jsonDecode(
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
      } on Exception {
        if (type == 'media_ft') continue;
        rethrow;
      } on StateError {
        if (type == 'media_ft') continue;
        rethrow;
      }
      final data = search['data'];
      final rows = data is Map ? data['result'] : null;
      if (rows is! List) continue;
      final ids = <String>{};
      for (final item in rows.whereType<Map>()) {
        final name = parseFragment(item['title']?.toString() ?? '').text ?? '';
        final id = item['season_id']?.toString() ?? '';
        if (cozyTitleMatches(term, name) &&
            RegExp(r'^[1-9][0-9]*$').hasMatch(id)) {
          ids.add(id);
        }
      }
      if (ids.isEmpty) continue;
      if (ids.length != 1) return [];
      final detail = jsonDecode(
        await _read(
          Uri.https('api.bilibili.com', '/pgc/view/web/season', {
            'season_id': ids.single,
          }),
        ),
      );
      final result = detail is Map ? detail['result'] : null;
      final published = result is Map ? result['publish'] : null;
      if (published is Map && RegExp(r'^\d{4}$').hasMatch(year)) {
        final date = '${published["pub_time"] ?? ""}';
        if (RegExp(r'^\d{4}').hasMatch(date) && !date.startsWith(year)) {
          return [];
        }
      }
      final list = result is Map ? result['episodes'] : null;
      if (list is! List) return [];
      final matches = list.whereType<Map>().where((item) {
        if (number == null) return list.length == 1;
        return episodeNumber(item['title'].toString()) == number;
      }).toList();
      if (matches.length != 1) return [];
      final cid = matches.single['cid'].toString();
      if (!RegExp(r'^[1-9][0-9]*$').hasMatch(cid)) return [];
      final response = await readCloudResponse(
        _client,
        'GET',
        Uri.https('comment.bilibili.com', '/$cid.xml'),
        limit: 4 * 1024 * 1024,
        timeout: const Duration(seconds: 8),
      );
      if (response.$1 != 200 || response.$2.isEmpty) return [];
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
      return parseCozyDanmaku(utf8.decode(bytes));
    }
    return [];
  }

  static int? episodeNumber(String label) {
    final name = label.trim().replaceFirst(
      RegExp(r'\.(mkv|mp4|avi|ts|mov|m4v|webm)$', caseSensitive: false),
      '',
    );
    final chinese = RegExp(r'第\s*0*([1-9]\d{0,3})\s*[集话期]')
        .allMatches(name)
        .toList();
    if (chinese.length == 1) return int.tryParse(chinese.single.group(1)!);
    if (chinese.length > 1) return null;
    final numbered = RegExp(
      r'(?:^|[ ._\-])(?:S\d{1,2}E|EP|第)0*([1-9]\d{0,3})(?:集|话)?(?=$|[ ._\-])',
      caseSensitive: false,
    ).allMatches(name).toList();
    if (numbered.length == 1) return int.tryParse(numbered.single.group(1)!);
    final match = RegExp(
      r'^(?:第\s*|(?:S\d+)?EP?\s*)?0*([1-9]\d{0,3})(?:\s*[集话期])?$',
      caseSensitive: false,
    ).firstMatch(name);
    return int.tryParse(match?.group(1) ?? '');
  }

  Future<List<CozyComment>> search(
    Uri service,
    String title,
    String episode,
  ) async {
    final path = service.path
        .replaceFirst(RegExp(r'/+$'), '')
        .replaceFirst(RegExp(r'/api/v2$'), '');
    final number = RegExp(
      r'^(?:第\s*|[Ee][Pp]?\s*)?0*([1-9][0-9]*)(?:\s*[集话期])?$',
    ).firstMatch(episode.trim())?.group(1);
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
    if (shows is List) {
      for (final show in shows.whereType<Map>()) {
        if (!cozyTitleMatches(title, '${show['animeTitle'] ?? ''}')) continue;
        final episodes = show['episodes'];
        if (episodes is! List) continue;
        for (final item in episodes.whereType<Map>()) {
          final episodeId = '${item['episodeId'] ?? ''}';
          if (RegExp(r'^[0-9]+$').hasMatch(episodeId)) ids.add(episodeId);
        }
      }
    }
    if (ids.length != 1) {
      throw StateError(ids.isEmpty ? '没有找到对应影片的弹幕' : '匹配到多条弹幕，请填写本集弹幕文件地址');
    }
    return read(
      service.replace(
        path: '$path/api/v2/comment/${ids.single}',
        queryParameters: {'withRelated': 'true'},
      ),
    );
  }

  void close() => _client.close();
}
