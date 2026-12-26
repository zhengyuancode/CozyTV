import 'dart:convert';

import 'package:html/parser.dart' show parseFragment;
import 'package:http/http.dart' as http;
import 'package:xml/xml.dart';

// Keep in sync with the version in pubspec.yaml (covered by app_update_test).
const cozyAppVersion = '0.1.12';
const cozyAppBuild = 68;

const cozyReleaseRepository = 'zhengyuancode/CozyTV';
const cozyReleasesFeed =
    'https://github.com/zhengyuancode/CozyTV/releases.atom';

class CozyVersion implements Comparable<CozyVersion> {
  const CozyVersion(
    this.major,
    this.minor,
    this.patch, {
    this.prerelease = false,
  });
  final int major;
  final int minor;
  final int patch;
  final bool prerelease;

  static final _pattern = RegExp(
    r'^[vV]?(\d+)\.(\d+)\.(\d+)(?:-([0-9A-Za-z.-]+))?(?:\+[0-9A-Za-z.-]+)?$',
  );

  static CozyVersion? tryParse(String input) {
    final match = _pattern.firstMatch(input.trim());
    if (match == null) return null;
    return CozyVersion(
      int.parse(match[1]!),
      int.parse(match[2]!),
      int.parse(match[3]!),
      prerelease: match[4] != null,
    );
  }

  @override
  int compareTo(CozyVersion other) {
    if (major != other.major) return major.compareTo(other.major);
    if (minor != other.minor) return minor.compareTo(other.minor);
    return patch.compareTo(other.patch);
  }

  @override
  bool operator ==(Object other) =>
      other is CozyVersion &&
      other.major == major &&
      other.minor == minor &&
      other.patch == patch;

  @override
  int get hashCode => Object.hash(major, minor, patch);

  @override
  String toString() => '$major.$minor.$patch';
}

class CozyRelease {
  const CozyRelease({
    required this.tag,
    required this.title,
    required this.notes,
    required this.page,
    required this.version,
    this.build,
  });
  final String tag;
  final String title;
  final String notes;
  final Uri page;
  final CozyVersion version;
  final int? build;

  String get label => build == null ? tag : '$tag（Build $build）';
}

class CozyUpdate {
  const CozyUpdate({
    required this.release,
    required this.currentVersion,
    required this.currentBuild,
  });
  final CozyRelease release;
  final String currentVersion;
  final int currentBuild;

  String get currentLabel => 'v$currentVersion（Build $currentBuild）';
}

String cozyReleaseNotes(String html) => parseFragment(
  html.replaceAll(
    RegExp(
      r'<(?:br|/p|/h[1-6]|/li|/tr|/div|/td|/th)[^>]*>',
      caseSensitive: false,
    ),
    '\n',
  ),
).text
    ?.split('\n')
    .map((line) => line.trim())
    .where((line) => line.isNotEmpty)
    .join('\n') ??
    '';

String? _tagFrom(String? value) {
  if (value == null) return null;
  final decoded = Uri.decodeComponent(value);
  final tag = decoded.split('/').where((s) => s.isNotEmpty).lastOrNull;
  if (tag == null || !RegExp(r'^[vV]\d+\.\d+\.\d+').hasMatch(tag)) {
    return null;
  }
  return tag;
}

List<CozyRelease> parseCozyReleases(String body) {
  final document = XmlDocument.parse(body);
  final releases = <CozyRelease>[];
  for (final entry in document.findAllElements('entry')) {
    final title = entry.getElement('title')?.innerText.trim() ?? '';
    final content = entry.getElement('content')?.innerText.trim() ?? '';
    final id = entry.getElement('id')?.innerText.trim();
    String? href;
    for (final link in entry.findAllElements('link')) {
      final rel = link.getAttribute('rel') ?? 'alternate';
      if (rel != 'alternate') continue;
      href = link.getAttribute('href');
      if (href != null) break;
    }
    final tag = _tagFrom(href) ?? _tagFrom(id);
    if (tag == null || href == null) continue;
    final version = CozyVersion.tryParse(tag);
    if (version == null || version.prerelease) continue;
    final notes = cozyReleaseNotes(content);
    final build = int.tryParse(
      RegExp(
        r'\bBuild\s*(\d+)',
        caseSensitive: false,
      ).firstMatch('$title\n$notes')?.group(1) ??
          '',
    );
    final page = Uri.tryParse(href);
    if (page == null) continue;
    releases.add(
      CozyRelease(
        tag: tag,
        title: title,
        notes: notes,
        page: page,
        version: version,
        build: build,
      ),
    );
  }
  return releases;
}

bool cozyReleaseIsNewer(
  CozyRelease release, {
  required String version,
  required int build,
}) {
  final current = CozyVersion.tryParse(version);
  if (current == null) return false;
  final order = release.version.compareTo(current);
  if (order != 0) return order > 0;
  return release.build != null && release.build! > build;
}

class CozyUpdateChecker {
  CozyUpdateChecker({
    http.Client? client,
    this.currentVersion = cozyAppVersion,
    this.currentBuild = cozyAppBuild,
  }) : _client = client ?? http.Client(),
       _ownsClient = client == null;
  final http.Client _client;
  final bool _ownsClient;
  final String currentVersion;
  final int currentBuild;

  Future<CozyUpdate?> check() async {
    final response = await _client
        .get(
          Uri.parse(cozyReleasesFeed),
          headers: {
            'Accept': 'application/atom+xml, application/xml;q=0.9, */*;q=0.1',
            'User-Agent': 'CozyTV/$currentVersion',
          },
        )
        .timeout(const Duration(seconds: 12));
    if (response.statusCode != 200) return null;
    final releases = parseCozyReleases(utf8.decode(response.bodyBytes));
    CozyRelease? latest;
    for (final release in releases) {
      if (!cozyReleaseIsNewer(
        release,
        version: currentVersion,
        build: currentBuild,
      )) {
        continue;
      }
      if (latest == null ||
          release.version.compareTo(latest.version) > 0 ||
          (release.version == latest.version &&
              (release.build ?? 0) > (latest.build ?? 0))) {
        latest = release;
      }
    }
    if (latest == null) return null;
    return CozyUpdate(
      release: latest,
      currentVersion: currentVersion,
      currentBuild: currentBuild,
    );
  }

  void close() {
    if (_ownsClient) _client.close();
  }
}
