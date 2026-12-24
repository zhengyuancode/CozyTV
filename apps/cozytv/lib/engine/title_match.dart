/// Compare complete titles, never substrings or edit distance. Negation,
/// sequels and years remain meaningful: 不可能的爱 is not 可能的爱.
bool cozyTitleMatches(String query, String title) {
  final expected = cozyTitleKey(query);
  if (expected.isEmpty) return false;
  return expected == cozyTitleKey(title);
}

/// Catalogue search only. Keep episode/room identity comparisons strict.
bool cozyTitleContains(String query, String title) {
  final key = cozyTitleKey(query);
  return key.isNotEmpty && cozyTitleKey(title).contains(key);
}

bool cozyFuzzySearch(String query, String title) {
  if (cozySimilarTitle(query, title)) return true;
  final base = cozyTitleKey(title)
      .replaceFirst(RegExp(r'第[一二三四五六七八九十百0-9]+[季部]$'), '');
  return base.isNotEmpty && cozySimilarTitle(query, base);
}

String cozyHalfWidth(String value) => String.fromCharCodes(
  value.runes.map(
    (r) => r == 0x3000
        ? 0x20
        : r >= 0xff01 && r <= 0xff5e
        ? r - 0xfee0
        : r,
  ),
);

String cozyTitleKey(String value) {
  var text = cozyHalfWidth(value).trim();
  const metadata =
      r'(?:更新至(?:第)?\d+集|全\d+集|HDR10\+?|HDR|杜比视界|HEVC|H\.?26[45]|[248]k|(?:480|720|1080|2160)p|hd|bd|dvd|高清|超清|蓝光|中字|双语|原声版|完整版|未删减版|导演剪辑版|(?:国语|粤语|英语|普通话)(?:版)?)';
  const tags = '$metadata(?:[\\s.+/_-]+$metadata)*';
  final suffix = RegExp(
    '(?:\\s+$metadata|\\s*[\\[【(]\\s*$tags\\s*[\\]】)])\\s*\$',
    caseSensitive: false,
  );
  while (true) {
    final shorter = text.replaceFirst(suffix, '').trim();
    if (shorter == text || shorter.isEmpty) break;
    text = shorter;
  }
  return text.toLowerCase().replaceAll(
    RegExp(r'''[\s·•:：,，.。!！?？\-_—–《》〈〉「」『』“”‘’'"()（）\[\]【】]'''),
    '',
  );
}

/// Search suggestions only. Playback, rooms and comment matching must keep
/// using exact identities. Compare Unicode scalars, allowing one edit.
bool cozySimilarTitle(String query, String title) {
  final a = cozyTitleKey(query), b = cozyTitleKey(title);
  if (a == b || a.length > 128 || b.length > 128) return false;
  final x = a.runes.toList(), y = b.runes.toList();
  if (x.length < 3 || y.length < 3 || (x.length - y.length).abs() > 1) {
    return false;
  }
  final markers = RegExp(r'^[不非无未没]|\d+|第[一二三四五六七八九十]+[季部]');
  String signature(String s) =>
      markers.allMatches(s).map((m) => m[0]).join('/');
  if (signature(a) != signature(b)) return false;

  var i = 0;
  while (i < x.length && i < y.length && x[i] == y[i]) {
    i++;
  }
  var endX = x.length, endY = y.length;
  while (endX > i && endY > i && x[endX - 1] == y[endY - 1]) {
    endX--;
    endY--;
  }
  return (endX - i <= 1 && endY - i <= 1) ||
      (endX - i == 2 && endY - i == 2 && x[i] == y[i + 1] && x[i + 1] == y[i]);
}

/// Retry small parts of the submitted title only on already queried sources.
List<String> cozySearchFragments(String query) {
  final key = cozyTitleKey(query);
  if (!RegExp(r'^[a-z0-9\u3400-\u9fff]{3,48}$').hasMatch(key)) return [];
  final size = key.length ~/ 2;
  return {
    key.substring(0, size < 2 ? 2 : size),
    key.substring(key.length - size),
  }.toList();
}
