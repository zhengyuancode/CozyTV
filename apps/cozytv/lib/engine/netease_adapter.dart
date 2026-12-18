import 'dart:convert';

import 'models.dart';

/// Native port of the public catalogue protocol used by the Netease JS rule.
class CozyNeteaseAdapter {
  CozyNeteaseAdapter(this.get);
  final Future<String> Function(Uri uri) get;
  final Map<String, Map<String, dynamic>> _items = {};

  Map<String, dynamic> _decode(String body) {
    final text = body.trim();
    final json = text.startsWith('{')
        ? text
        : text.substring(text.indexOf('(') + 1, text.lastIndexOf(')'));
    return jsonDecode(json) as Map<String, dynamic>;
  }

  Future<CozyPage> browse({String query = '', int page = 1}) async {
    final searching = query.trim().isNotEmpty;
    final uri = Uri.https(
      'active.163.com',
      '/service/form/v1/9347/view/${searching ? '1619' : '1618'}.jsonp',
      {
        if (searching) 'param_title': query.trim(),
        if (!searching) 'param_entry_kinds': 'his',
        'page': '$page',
        'pageSize': '20',
        '_charset': 'UTF-8',
        '_decode': 'UTF-8',
      },
    );
    final data = _decode(await get(uri));
    if (data['list'] is! List) throw const FormatException('网易公版列表格式异常');
    final videos = <CozyVideo>[];
    for (final entry
        in (data['list'] as List).whereType<Map<String, dynamic>>()) {
      final id = '${entry['vid'] ?? ''}';
      if (id.isEmpty) continue;
      _items[id] = entry;
      videos.add(_video(id, entry));
    }
    final paging = data['paging'];
    final totalPages = paging is Map
        ? int.tryParse('${paging['totalPage'] ?? paging['pageCount']}')
        : null;
    return CozyPage(
      videos,
      page,
      totalPages ?? (videos.length == 20 ? page + 1 : page),
    );
  }

  CozyVideo _video(
    String id,
    Map<String, dynamic> item, {
    List<CozyLine> lines = const [],
  }) => CozyVideo(
    id: id,
    title: '${item['title'] ?? item['media_name'] ?? id}',
    poster: '${item['cover_pic'] ?? ''}',
    description: '${item['desc'] ?? ''}'.replaceAll(RegExp('<[^>]*>'), ''),
    lines: lines,
  );

  Future<CozyVideo> detail(String id) async {
    if (!RegExp(r'^[A-Za-z0-9]+$').hasMatch(id)) {
      throw const FormatException('视频 ID 无效');
    }
    final data = _decode(
      await get(
        Uri.https('so.v.163.com', '/mobile/getBatchOnlineVideo.do', {
          'vidstr': id,
        }),
      ),
    );
    final payload = data['data'];
    final list = payload is Map ? payload['video_list'] : null;
    if (list is! List || list.isEmpty || list.first is! Map) {
      throw const FormatException('网易公版未返回播放信息');
    }
    final item = list.first as Map;
    final lines = <CozyLine>[];
    for (final key in ['mp4HdUrl', 'mp4SdUrl', 'm3u8SdUrl']) {
      final uri = Uri.tryParse('${item[key] ?? ''}');
      if (uri == null ||
          !{'http', 'https'}.contains(uri.scheme) ||
          uri.host.isEmpty) {
        continue;
      }
      lines.add(CozyLine(key, [CozyEpisode('播放', uri)]));
    }
    if (lines.isEmpty) throw const FormatException('网易公版没有返回可播放直链');
    return _video(
      id,
      _items[id] ?? {'title': item['title'] ?? id},
      lines: lines,
    );
  }
}
