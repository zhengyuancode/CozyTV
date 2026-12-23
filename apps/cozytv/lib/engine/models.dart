import 'dart:convert';

import 'package:html/parser.dart' show parseFragment;

class CozySource {
  const CozySource({
    required this.id,
    required this.name,
    required this.api,
    this.type = 1,
    this.headers = const {},
    this.origins = const [],
    this.checkedAt,
    this.ext = '',
  });
  final String id;
  final String name;
  final Uri api;
  final int type;
  final String ext;
  final Map<String, String> headers;
  final List<String> origins;
  final String? checkedAt;
  CozySource withDiscovery({
    String? id,
    List<String>? origins,
    String? checkedAt,
  }) => CozySource(
    id: id ?? this.id,
    name: name,
    api: api,
    type: type,
    headers: headers,
    origins: origins ?? this.origins,
    checkedAt: checkedAt ?? this.checkedAt,
    ext: ext,
  );
  bool get isNetease =>
      type == 3 &&
      Uri.tryParse(ext)?.pathSegments.lastOrNull == '网易公版影像.js' &&
      api.pathSegments.lastOrNull == 'drpy2.min.js';
  bool get isDrpy =>
      type == 3 &&
      RegExp(r'^drpy2?(\.min)?\.js$')
          .hasMatch(api.pathSegments.lastOrNull ?? '') &&
      (Uri.tryParse(ext)?.path.toLowerCase().endsWith('.js') ?? false);
  bool get isJsModule =>
      type == 3 && !isDrpy && api.path.toLowerCase().endsWith('.js');
  bool get isScript => isDrpy || isJsModule;
  String get unsupportedReason {
    if (type == 3) {
      if (api.toString().startsWith('csp_')) return '尚未接入此爬虫插件的本地适配器';
      if (ext.endsWith('.js') || api.path.endsWith('.js')) {
        return '尚未接入此 JavaScript 规则的本地适配器';
      }
      if (api.path.endsWith('.py')) return '尚未接入 Python 爬虫适配器';
      return '尚未接入此脚本或插件入口的适配器';
    }
    return '尚未接入此源格式（type $type）';
  }

  bool get isWebRule => type == 3 && ext.startsWith('cozytv:xbpq:');
  bool get isCloudCatalog =>
      type == 3 &&
      (ext == 'cozytv:catalog' ||
          ext == 'cozytv:catalog:wogg' ||
          ext == 'cozytv:catalog:pomo');
  bool get supportedType =>
      type == 0 ||
      type == 1 ||
      type == 4 ||
      isScript ||
      isCloudCatalog ||
      isWebRule;
  bool get supported =>
      supportedType && (api.scheme == 'http' || api.scheme == 'https');
  factory CozySource.fromJson(Map<String, dynamic> json) => CozySource(
    id: '${json['key'] ?? json['api']}',
    name: '${json['name'] ?? '未命名源'}',
    api: Uri.parse('${json['api'] ?? ''}'),
    type: int.tryParse('${json['type']}') ?? -1,
    headers: json['header'] is Map
        ? (json['header'] as Map).map(
            (k, v) => MapEntry(k.toString(), v.toString()),
          )
        : const {},
    origins: json['origins'] is List
        ? (json['origins'] as List).whereType<String>().toList()
        : const [],
    checkedAt: json['checkedAt'] as String?,
    ext: json['ext'] is String ? json['ext'] as String : '',
  );
  Map<String, dynamic> toJson() => {
    'key': id,
    'name': name,
    'api': api.toString(),
    'type': type,
    if (ext.isNotEmpty) 'ext': ext,
    if (headers.isNotEmpty) 'header': headers,
    if (origins.isNotEmpty) 'origins': origins,
    if (checkedAt != null) 'checkedAt': checkedAt,
  };
}

Uri? sourceDanmaku(Map<String, dynamic> data) {
  for (final key in ['danmaku', 'danmu', 'vod_danmaku', 'vod_danmu']) {
    final raw = data[key];
    final value = raw is Map ? raw['url'] : raw;
    if (value is! String) continue;
    final uri = Uri.tryParse(value.trim());
    if (uri != null &&
        {'http', 'https'}.contains(uri.scheme) &&
        uri.host.isNotEmpty &&
        uri.userInfo.isEmpty) {
      return uri;
    }
  }
  return null;
}

// A play response may carry the comments themselves instead of a URL.
String? sourceInlineDanmaku(Object? value) {
  if (value is Map) {
    final rows = value['comments'] ?? value['data'] ?? value['danmaku'];
    const keys = ['offsetMs', 'durationMs', 'introEndMs', 'outroStartMs'];
    if (rows is List && rows.isNotEmpty && keys.any(value.containsKey)) {
      value = jsonEncode({
        'comments': rows.take(12000).toList(),
        for (final key in keys)
          if (value.containsKey(key)) key: value[key],
      });
    } else {
      value = rows;
    }
  }
  if (value is List &&
      value.isNotEmpty &&
      (value.first is Map || value.first is List)) {
    value = jsonEncode(value.take(12000).toList());
  }
  if (value is! String || value.length > 4 * 1024 * 1024) return null;
  final text = value.trimLeft();
  return text.startsWith('<') || text.startsWith('[') || text.startsWith('{')
      ? text
      : null;
}

class CozyEpisode {
  const CozyEpisode(
    this.name,
    this.url, {
    this.flag = '',
    this.script = false,
    this.playId,
    this.danmaku,
    this.inlineDanmaku,
  });
  final String name;
  final Uri url;
  final String flag;
  final bool script;
  final String? playId;
  final Uri? danmaku;
  final String? inlineDanmaku;
}

class CozyLine {
  const CozyLine(this.name, this.episodes, {this.folder});
  final String? folder;
  String get episodeContext => folder ?? name;
  final String name;
  final List<CozyEpisode> episodes;
}

class CozyVideo {
  const CozyVideo({
    required this.id,
    required this.title,
    this.poster = '',
    this.year = '',
    this.description = '',
    this.lines = const [],
  });
  final String id;
  final String title;
  final String poster;
  final String year;
  final String description;
  final List<CozyLine> lines;
  factory CozyVideo.fromJson(Map<String, dynamic> json, {bool script = false}) {
    final names = '${json['vod_play_from'] ?? ''}'.split(r'$$$');
    final groups = '${json['vod_play_url'] ?? ''}'.split(r'$$$');
    final lines = <CozyLine>[];
    final dm =
        json['vod_danmaku'] ??
        json['vod_danmu'] ??
        json['danmaku'] ??
        json['danmu'];
    final dmGroups = dm is String ? dm.split(r'$$$') : <String>[];
    for (var i = 0; i < groups.length; i++) {
      final episodes = <CozyEpisode>[];
      final entries = groups[i]
          .split('#')
          .where((v) => v.trim().isNotEmpty)
          .toList();
      final dmList = dm is List
          ? dm
          : i < dmGroups.length
          ? dmGroups[i].split('#')
          : const [];
      for (final (index, entry) in entries.indexed) {
        if (entry.trim().isEmpty) continue;
        final separator = entry.indexOf(r'$');
        final address = separator < 0 ? entry : entry.substring(separator + 1);
        final uri = Uri.tryParse(address.trim());
        if (uri == null ||
            (!script &&
                (!{'http', 'https'}.contains(uri.scheme) ||
                    uri.host.isEmpty))) {
          continue;
        }
        episodes.add(
          CozyEpisode(
            separator < 0 ? '播放' : entry.substring(0, separator),
            uri,
            flag: i < names.length ? names[i] : '',
            script: script,
            danmaku: dmList.length == entries.length
                ? sourceDanmaku({'danmaku': dmList[index]})
                : entries.length == 1
                ? sourceDanmaku(json)
                : null,
            inlineDanmaku: entries.length == 1 && groups.length == 1
                ? sourceInlineDanmaku(dm)
                : dmList.length == entries.length
                ? sourceInlineDanmaku(dmList[index])
                : null,
            playId: script ? address.trim() : null,
          ),
        );
      }
      if (episodes.isNotEmpty) {
        lines.add(
          CozyLine(
            i < names.length && names[i].isNotEmpty ? names[i] : '线路 ${i + 1}',
            episodes,
          ),
        );
      }
    }
    // Prefer a published direct stream over the matching HTML player.
    final direct = lines.indexWhere(
      (line) => line.name.toLowerCase() == 'ffm3u8',
    );
    final page = lines.indexWhere(
      (line) => line.name.toLowerCase() == 'feifan',
    );
    if (page >= 0 && direct > page) lines.insert(page, lines.removeAt(direct));
    return CozyVideo(
      id: '${json['vod_id'] ?? ''}',
      title: '${json['vod_name'] ?? '未命名影片'}',
      poster: '${json['vod_pic'] ?? ''}',
      year: '${json['vod_year'] ?? ''}'.trim(),
      description: (parseFragment('${json['vod_content'] ?? ''}').text ?? '')
          .replaceAll('\u00a0', ' ')
          .trim(),
      lines: lines,
    );
  }
}

class CozyPage {
  const CozyPage(this.videos, this.page, this.pages);
  final List<CozyVideo> videos;
  final int page;
  final int pages;
}

enum CozyPlaybackKind { stream, sharePreview, originalFile, temporaryFile }

class CozyPlayback {
  final Uri? danmaku;
  final String? inlineDanmaku;
  const CozyPlayback(
    this.url, {
    this.headers = const {},
    this.danmaku,
    this.inlineDanmaku,
    this.kind = CozyPlaybackKind.stream,
    this.renditions = const {},
    this.sourceDuration,
    this.previewDuration,
    this.originalIssue,
    this.originalIssueCode,
  });
  final Duration? sourceDuration;
  final Duration? previewDuration;
  final String? originalIssue;
  final int? originalIssueCode;
  final Map<String, Uri> renditions;
  CozyPlayback rendition(String? label) => CozyPlayback(
    renditions[label] ?? url,
    headers: headers,
    kind: kind,
    danmaku: danmaku,
    inlineDanmaku: inlineDanmaku,
    renditions: renditions,
    sourceDuration: sourceDuration,
    previewDuration: renditions[label] == null || renditions[label] == url
        ? previewDuration
        : null,
    originalIssue: originalIssue,
    originalIssueCode: originalIssueCode,
  );
  final CozyPlaybackKind kind;
  final Uri url;
  final Map<String, String> headers;
}
