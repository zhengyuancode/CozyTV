/// Compare complete titles, never substrings or edit distance. Negation,
/// sequels and years remain meaningful: 不可能的爱 is not 可能的爱.
bool cozyTitleMatches(String query, String title) {
  final expected = cozyTitleKey(query);
  if (expected.isEmpty) return false;
  return expected == cozyTitleKey(title);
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
