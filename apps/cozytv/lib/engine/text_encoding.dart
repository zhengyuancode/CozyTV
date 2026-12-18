import 'dart:convert';

import 'package:enough_convert/enough_convert.dart';

String? _charset(String? declaration) => declaration == null
    ? null
    : RegExp(
        r'''charset\s*=\s*["']?\s*([a-zA-Z0-9_-]+)''',
        caseSensitive: false,
      ).firstMatch(declaration)?.group(1);

/// drpy rules also express their encoding in the request Content-Type. Legacy
/// HTML often declares it only in a meta tag, with no HTTP response charset.
/// Sniff only the bounded ASCII-compatible header, before decoding Chinese.
String decodeCozyText(
  List<int> bytes, {
  String? encoding,
  String? responseContentType,
  String? requestContentType,
}) {
  var offset = 0;
  if (bytes.length >= 3 &&
      bytes[0] == 0xef &&
      bytes[1] == 0xbb &&
      bytes[2] == 0xbf) {
    encoding = 'utf-8';
    offset = 3;
  }
  String? meta;
  if (encoding == null &&
      _charset(responseContentType) == null &&
      _charset(requestContentType) == null) {
    final prefix = latin1
        .decode(bytes.take(8192).toList())
        .replaceAll(RegExp(r'<!--[\s\S]*?-->'), '');
    for (final tag in RegExp(
      r'<meta\b[^>]*>',
      caseSensitive: false,
    ).allMatches(prefix)) {
      meta = _charset(tag.group(0));
      if (meta != null) break;
    }
  }
  final charset =
      (encoding ??
              _charset(responseContentType) ??
              _charset(requestContentType) ??
              meta ??
              'utf-8')
          .trim()
          .toLowerCase();
  final body = offset == 0 ? bytes : bytes.sublist(offset);
  if (charset.contains('gb') || {'cp936', 'windows-936'}.contains(charset)) {
    return const GbkCodec(allowInvalid: true).decode(body);
  }
  if ({'latin1', 'iso-8859-1'}.contains(charset)) return latin1.decode(body);
  return utf8.decode(body, allowMalformed: true);
}
