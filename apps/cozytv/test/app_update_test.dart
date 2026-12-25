import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/app_update.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

const _feed = '''<?xml version="1.0" encoding="UTF-8"?>
<feed xmlns="http://www.w3.org/2005/Atom" xml:lang="en-US">
  <title>Release notes from CozyTV</title>
  <entry>
    <id>tag:github.com,2008:Repository/1487254384/v0.2.0-beta.1</id>
    <link rel="alternate" type="text/html" href="https://github.com/zhengyuancode/CozyTV/releases/tag/v0.2.0-beta.1"/>
    <title>CozyTV v0.2.0-beta.1</title>
    <content type="html">&lt;h2&gt;CozyTV v0.2.0-beta.1（Build 90）&lt;/h2&gt;</content>
  </entry>
  <entry>
    <id>tag:github.com,2008:Repository/1487254384/v0.1.11</id>
    <link rel="alternate" type="text/html" href="https://github.com/zhengyuancode/CozyTV/releases/tag/v0.1.11"/>
    <title>CozyTV v0.1.11 · macOS / iPhone / iPad / Windows</title>
    <content type="html">&lt;h2&gt;CozyTV v0.1.11（Build 70）&lt;/h2&gt;&lt;h3&gt;本轮更新&lt;/h3&gt;&lt;ul&gt;&lt;li&gt;点击视频暂停&lt;/li&gt;&lt;li&gt;启动检查更新&lt;/li&gt;&lt;/ul&gt;</content>
  </entry>
  <entry>
    <id>tag:github.com,2008:Repository/1487254384/v0.1.10</id>
    <link rel="alternate" type="text/html" href="https://github.com/zhengyuancode/CozyTV/releases/tag/v0.1.10"/>
    <title>CozyTV v0.1.10 · macOS / iPhone / iPad / Windows</title>
    <content type="html">&lt;h2&gt;CozyTV v0.1.10（Build 66）&lt;/h2&gt;</content>
  </entry>
</feed>''';

void main() {
  test('parse versions and compare release tags', () {
    expect(CozyVersion.tryParse('v0.1.10'), const CozyVersion(0, 1, 10));
    expect(
      CozyVersion.tryParse('0.2.0')!.compareTo(
        CozyVersion.tryParse('0.1.10')!,
      ),
      greaterThan(0),
    );
    expect(
      CozyVersion.tryParse('v0.1.9')!.compareTo(
        CozyVersion.tryParse('v0.1.10')!,
      ),
      lessThan(0),
    );
    expect(CozyVersion.tryParse('latest'), isNull);
    expect(CozyVersion.tryParse('v0.2.0-beta.1')!.prerelease, isTrue);
  });

  test('parse release feed, notes and build while skipping prereleases', () {
    final releases = parseCozyReleases(_feed);
    expect(releases.map((r) => r.tag), ['v0.1.11', 'v0.1.10']);
    final latest = releases.first;
    expect(latest.version, const CozyVersion(0, 1, 11));
    expect(latest.build, 70);
    expect(latest.page.toString(), contains('/releases/tag/v0.1.11'));
    expect(latest.notes, contains('点击视频暂停'));
    expect(latest.notes, contains('启动检查更新'));
    expect(latest.label, 'v0.1.11（Build 70）');
    expect(releases.last.build, 66);
  });

  test('checker reports newer release and stays quiet for current version', () async {
    var requests = 0;
    final client = MockClient((request) async {
      requests++;
      expect(request.url.path, '/zhengyuancode/CozyTV/releases.atom');
      return http.Response.bytes(
        utf8.encode(_feed),
        200,
        headers: {'content-type': 'application/atom+xml; charset=utf-8'},
      );
    });
    var checker = CozyUpdateChecker(
      client: client,
      currentVersion: '0.1.10',
      currentBuild: 66,
    );
    var update = await checker.check();
    expect(update, isNotNull);
    expect(update!.release.tag, 'v0.1.11');
    expect(update.currentLabel, 'v0.1.10（Build 66）');

    checker = CozyUpdateChecker(
      client: client,
      currentVersion: '0.1.11',
      currentBuild: 70,
    );
    expect(await checker.check(), isNull);

    checker = CozyUpdateChecker(
      client: client,
      currentVersion: '0.1.11',
      currentBuild: 69,
    );
    update = await checker.check();
    expect(update!.release.tag, 'v0.1.11');
    expect(update.release.build, 70);
    expect(requests, 3);
  });

  test('checker treats HTTP errors as no update', () async {
    final checker = CozyUpdateChecker(
      client: MockClient((_) async => http.Response('', 503)),
    );
    expect(await checker.check(), isNull);
  });

  test('app version constants match pubspec.yaml', () {
    final pubspec = File('pubspec.yaml').readAsStringSync();
    final match = RegExp(
      r'^version:\s*(\d+\.\d+\.\d+)\+(\d+)\s*$',
      multiLine: true,
    ).firstMatch(pubspec);
    expect(match, isNotNull);
    expect(match!.group(1), cozyAppVersion);
    expect(int.parse(match.group(2)!), cozyAppBuild);
  });
}
