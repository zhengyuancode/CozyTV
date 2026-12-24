import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'models.dart';
import 'source_discovery.dart';

String watchFingerprint(String value) =>
    sha256.convert(utf8.encode(value)).toString();
String watchSource(CozySource source) =>
    watchFingerprint(cozySourceIdentity(source));
String _file(CozyEpisode e) => watchFingerprint(e.playId ?? e.url.toString());
String _display(String text) =>
    text.length > 200 || text.contains('://') ? '' : text.trim();

/// Only catalogue identity, never a playable URL, share URL or headers.
class WatchEntry {
  const WatchEntry(this.data);
  final Map<String, dynamic> data;
  String get source => data['source'];
  String get title => data['title'];
  String get id => data['video'];
  String get key => '$source:$id';
  String get share => data['share'];
  Duration get position => Duration(milliseconds: data['ms']);
  Duration get duration => Duration(milliseconds: data['total']);
  bool get finished => data['done'] == true;
  Map? get comments => data['comments'] as Map?;
  String get label => [
    data['name'],
    data['line'],
    data['episode'],
  ].where((v) => v != '').join(' · ');
  bool get valid {
    for (final field in [
      'source',
      'video',
      'title',
      'name',
      'line',
      'episode',
      'file',
      'share',
      'date',
    ]) {
      if (data[field] is! String || (data[field] as String).length > 200) {
        return false;
      }
    }
    return title.isNotEmpty &&
        source.isNotEmpty &&
        id.isNotEmpty &&
        (data['comments'] == null || data['comments'] is Map) &&
        DateTime.tryParse(data['date']) != null &&
        ['ms', 'total'].every(
          (k) => data[k] is int && data[k] >= 0 && data[k] <= 604800000,
        ) &&
        (data['direct'] == null ||
            data['direct'] is String &&
                _simple.hasMatch(data['direct']) &&
                watchFingerprint(data['direct']) == id);
  }

  static final _simple = RegExp(r'^[0-9]{1,20}$');
  CozyEpisode? resolve(List<CozyLine> lines) {
    final group = lines.where((l) => l.name == data['line']).toList();
    final candidates = group.expand((l) => l.episodes).toList();
    final same = candidates.where((e) => _file(e) == data['file']).toList();
    if (same.length == 1) return same.single;
    // Plain HTTP VOD addresses may rotate. Never guess between duplicate
    // names, and never substitute another drive file with the same name.
    if (share.isNotEmpty || group.length != 1 || data['episode'] == '') {
      return null;
    }
    final named = candidates
        .where((e) => e.name == data['episode'] && e.playId == null)
        .toList();
    return named.length == 1 ? named.single : null;
  }

  static WatchEntry capture({
    required CozySource source,
    required CozyVideo video,
    required String share,
    required CozyLine line,
    required CozyEpisode episode,
    required Duration position,
    required Duration duration,
    required bool done,
    Map? comments,
  }) => WatchEntry({
    'source': watchSource(source),
    'name': _display(source.name),
    'video': watchFingerprint(video.id),
    if (share.isEmpty && _simple.hasMatch(video.id)) 'direct': video.id,
    'title': _display(video.title),
    'line': _display(line.name),
    'episode': _display(episode.name),
    'file': _file(episode),
    'share': share,
    'ms': position.inMilliseconds,
    'total': duration.inMilliseconds,
    'done': done,
    'date': DateTime.now().toIso8601String(),
    'comments': comments,
  });
}

class WatchHistory {
  static const key = 'cozytv.watch.v1';
  static List<WatchEntry> read(SharedPreferences prefs) {
    final raw = prefs.get(key);
    if (raw is! List) return [];
    final entries = <WatchEntry>[];
    for (final row in raw.whereType<String>().take(100)) {
      try {
        final entry = WatchEntry(jsonDecode(row));
        if (entry.valid) entries.add(entry);
      } catch (_) {
        /* Skip only the damaged entry. */
      }
    }
    return entries;
  }

  static Future<bool> change({WatchEntry? add, String? remove}) async {
    final prefs = await SharedPreferences.getInstance();
    if (add == null && remove == null) return prefs.remove(key);
    if (add != null && !add.valid) return false;
    final list = [
      if (add != null) add,
      ...read(prefs).where((e) => e.key != (remove ?? add?.key)),
    ];
    return prefs.setStringList(
      key,
      list.take(100).map((e) => jsonEncode(e.data)).toList(),
    );
  }
}
