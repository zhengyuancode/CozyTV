import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:lpinyin/lpinyin.dart';

import 'title_match.dart';

/// Only expand initials in the TV picker. Source queries and episode identity
/// still use the exact title chosen by the viewer.
List<String> tvTitles(
  String input,
  Iterable<String> local,
  List<String> remote,
) {
  final query = input.toUpperCase();
  final names = {...local, ...remote};
  if (query.isEmpty) return names.toList();
  final exact = <String>[], prefix = <String>[], other = <String>[];
  for (final title in names) {
    final key = PinyinHelper.getShortPinyin(cozyHalfWidth(title))
        .toUpperCase()
        .replaceAll(RegExp('[^A-Z0-9]'), '');
    if (key == query) {
      exact.add(title);
    } else if (key.startsWith(query)) {
      prefix.add(title);
    } else if (key.contains(query) || remote.contains(title)) {
      // The provider can also match aliases and alternative pronunciations.
      other.add(title);
    }
  }
  return [...exact, ...prefix, ...other];
}

Future<List<String>> suggestTvTitles(http.Client client, String query) async {
  if (!RegExp(r'^[A-Z0-9]{2,32}$').hasMatch(query)) return [];
  final uri = Uri.https('suggest.video.iqiyi.com', '/', {
    'key': query.toLowerCase(),
    'platform': '11',
  });
  final response = await client.get(uri).timeout(const Duration(seconds: 5));
  if (response.statusCode != 200) throw const FormatException();
  final json = jsonDecode(utf8.decode(response.bodyBytes));
  if (json is! Map || json['data'] is! List) throw const FormatException();
  return (json['data'] as List)
      .whereType<Map>()
      .map((row) => row['name'])
      .whereType<String>()
      .map((name) => name.trim())
      .where((name) => name.isNotEmpty && name.length <= 100)
      .take(12)
      .toList();
}
