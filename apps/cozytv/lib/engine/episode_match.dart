import 'title_match.dart';

const _digits = r'[0-9零〇一二两兩三四五六七八九十百千]{1,8}';
final _seasonMark = RegExp(
  '第\\s*($_digits)\\s*季|(?:(?<![a-z])(?:season|s)|s(?=\\d{1,2}[._ -]*e\\d))[ ._-]*(\\d{1,2})(?![a-df-z0-9])',
);
final _shortSeason = RegExp(r'(?<![a-z0-9])(\d{1,2})x(?=\d{1,3}(?!\d))');
final _episodeMark = RegExp(
  '(?:第\\s*|(?<![a-z])(?:episode|ep|e|#)[ ._:#-]*)($_digits)(?!\\d)'
  r'(?=\s*(?:集|话|話|回|期)|[^\u4e00-\u9fff]|$)'
  '|($_digits)\\s*(?:集|话|話|回|期)',
);
final _extra = RegExp(
  r'预告|預告|花絮|彩蛋|番外|特别篇|特別篇|特典|先导|幕后|解说|合集|合辑|片段|精华|抢先看|'
  r'(?<![a-z])(?:sp|ova|oad|pv|trailer|teaser|special|extra|sample)(?![a-z])|'
  r'(?:集|话|話|期|\d)\s*[\[【(]?\s*(?:上|中|下)(?:篇|部|集|半|[\]】)]|$)|'
  r'全\s*\d+\s*集|\d+\s*集全|更新至|第\s*\d+\s*部',
);
final _extension = RegExp(
  r'\.(?:mkv|mp4|avi|ts|mov|m4v|webm|flv|rmvb|m2ts|wmv|m3u8)$',
);
final _technical = RegExp(
  r'(?<!\d)(?:\d{3,4}\s*[x×]\s*\d{3,4}|(?:360|480|540|576|720|1080|1440|2160|4320)[pi]|'
  r'[248]k|[hx]\.?26[45]|hevc|av1|hdr10\+?|\d+(?:bit|fps|mbps|gb|mb)|'
  r'(?:ddp?|aac|dts|ac3|eac3|atmos)[ ._-]*[257]\.[01])(?!\d)',
);
final _bareMetadata = RegExp(
  r'(?<!\d)(?:360|480|540|576|720|1080|1440|2160|4320|(?:19|20)\d\d)(?!\d)',
);

int? _value(String raw) {
  final digits = raw.replaceAll('〇', '零').replaceAll(RegExp('[两兩]'), '二');
  if (RegExp(r'^\d+$').hasMatch(digits)) return int.tryParse(digits);
  const units = {'千': 1000, '百': 100, '十': 10};
  var result = 0, current = 0, limit = 10000;
  for (final c in digits.split('')) {
    final unit = units[c];
    if (unit != null) {
      if (unit >= limit) return null;
      result += (current == 0 ? 1 : current) * unit;
      current = 0;
      limit = unit;
    } else {
      final n = '零一二三四五六七八九'.indexOf(c);
      if (n < 0) return null;
      current = current * 10 + n;
    }
  }
  return result + current;
}

String _clean(String text) => cozyHalfWidth(text).trim().toLowerCase();
int? _season(Match match) => _value(match[1] ?? match[2]!);

/// Shared by online comments and same-episode line switching. File paths and
/// folder names are only inspected locally. An unknown movie label is distinct
/// from an unsafe match (special, range or inconsistent season).
class CozyEpisodeMatch {
  const CozyEpisodeMatch({this.number, this.season, this.unsafe = false});
  final int? number;
  final int? season;
  final bool unsafe;

  static const _skip = CozyEpisodeMatch(unsafe: true);

  static CozyEpisodeMatch parse(
    String label, {
    String title = '',
    String line = '',
  }) {
    final name = _clean(title);
    var text = _clean(label).replaceFirst(_extension, '');
    final seasons = <int>{};
    for (final source in [name, _clean(line), text]) {
      for (final match in _seasonMark.allMatches(source)) {
        final s = _season(match);
        if (s == null || s <= 0) return _skip;
        seasons.add(s);
      }
    }
    text = text.replaceAllMapped(_shortSeason, (match) {
      seasons.add(int.parse(match[1]!));
      return ' e';
    });
    if (seasons.length > 1 || seasons.contains(0)) return _skip;
    final season = seasons.firstOrNull;
    text = text.replaceAll(_seasonMark, ' ');
    final base = name.replaceAll(_seasonMark, '').trim();
    // Strip literal titles first, including titles containing a number.
    if (base.isNotEmpty &&
        text.startsWith(base) &&
        !RegExp(r'^\d+$').hasMatch(base)) {
      text = text.substring(base.length).trim();
    }
    if (_extra.hasMatch(text)) return _skip;
    // Strip qualified media tags before checking for ranges. In E02.4K
    // the second number is a resolution, while in E02.5 it is a split episode.
    text = text.replaceAll(_technical, ' ');
    final withoutYear = text.replaceAll(
      RegExp(r'(?<![a-z0-9])(?:19|20)\d\d(?!\d)'),
      ' ',
    );
    if (RegExp(r'\d+\s*[-~至+&、/]\s*(?:第|ep?|#)?\s*\d{1,4}(?!\d)')
            .hasMatch(withoutYear) ||
        RegExp(r'\d+\.\d{1,2}(?!\d)').hasMatch(withoutYear)) {
      return _skip;
    }
    final explicit = <int>{};
    for (final m in _episodeMark.allMatches(text)) {
      final n = _value(m[1] ?? m[2]!);
      if (n == null || n < 1 || n > 9999) return _skip;
      explicit.add(n);
    }
    if (explicit.length > 1) return _skip;
    if (explicit.isNotEmpty) {
      return CozyEpisodeMatch(number: explicit.single, season: season);
    }

    // Weak numbers are accepted only as a single separate token, after
    // removing common resolution, codec and year tags.
    text = text.replaceAll(_bareMetadata, ' ');
    final loose = RegExp(r'(?<![a-z0-9])0*([1-9]\d{0,2})(?![a-z0-9])')
        .allMatches(text)
        .map((m) => int.parse(m[1]!))
        .toSet();
    if (loose.length > 1) return _skip;
    return CozyEpisodeMatch(number: loose.firstOrNull, season: season);
  }

  /// Prefer explicit season names over a bare title for season one.
  /// Never use an unqualified title to guess a later season.
  int titleRank(String title, String candidate) {
    if (unsafe) return 0;
    final other = _clean(candidate);
    final marks = _seasonMark.allMatches(other).toList();
    if (marks.length > 1) return 0;
    final otherSeason = marks.isEmpty ? null : _season(marks.single);
    if ((season ?? 1) != (otherSeason ?? 1)) return 0;
    final base = _clean(title).replaceAll(_seasonMark, '');
    if (!cozyTitleMatches(base, other.replaceAll(_seasonMark, ''))) return 0;
    return otherSeason == season ? 2 : 1;
  }

  bool sameEpisode(CozyEpisodeMatch other) =>
      !unsafe &&
      !other.unsafe &&
      number != null &&
      number == other.number &&
      (season ?? 1) == (other.season ?? 1);

  bool matchesRow(Map row, {required bool single, bool filtered = false}) {
    if (unsafe) return false;
    final label =
        '${row['title'] ?? row['episodeTitle'] ?? row['index'] ?? ''}';
    final subtitle = '${row['long_title'] ?? ''}';
    if (_extra.hasMatch(_clean(subtitle))) return false;
    var found = parse(label);
    // Some catalogs put an episode label in the subtitle instead of the index.
    if (!found.unsafe &&
        found.number == null &&
        _episodeMark.hasMatch(_clean(subtitle))) {
      found = parse(subtitle);
    }
    if (found.unsafe ||
        (found.season != null && found.season != (season ?? 1))) {
      return false;
    }
    if (number == null) return single;
    if (found.number != null) return number == found.number;
    return filtered && single && label.isEmpty;
  }
}
