import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/models.dart';
import 'package:cozytv/engine/tv_cast.dart';
import 'package:cozytv/ui/tv_cast.dart';
import 'package:cozytv/ui/watch.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xml/xml.dart';

const address = 'http://192.168.1.22:4000/upnp/description.xml';
const description = '''<root xmlns="urn:schemas-upnp-org:device-1-0">
<device><deviceType>urn:schemas-upnp-org:device:MediaRenderer:1</deviceType>
<friendlyName>客厅电视</friendlyName>
<serviceList><service><serviceType>urn:schemas-upnp-org:service:AVTransport:1</serviceType>
<controlURL>play</controlURL></service></serviceList>
</device></root>''';
final tv = TvRenderer.parse(Uri.parse(address), utf8.encode(description))!;
final movie = CozyPlayback(
  Uri.parse('https://media.test/film.m3u8?episode=1&line=2'),
  headers: const {'Cookie': 'private', 'Authorization': 'secret'},
);

class _Backend extends PlatformPlayer {
  _Backend() : super(configuration: const PlayerConfiguration()) {
    state = state.copyWith(
      playing: true,
      position: const Duration(seconds: 42),
      duration: const Duration(minutes: 30),
    );
  }
  final actions = <String>[];
  @override
  Future<void> pause() async {
    actions.add('pause');
  }

  @override
  Future<void> play() async {
    actions.add('play');
  }

  @override
  Future<void> seek(Duration position) async {
    actions.add('seek ${position.inSeconds}');
  }
}

class _FakeTV extends TvCastClient {
  _FakeTV()
    : super(
        client: MockClient((_) async => throw StateError('unexpected network')),
      );
  final log = <String>[];
  bool refuse = false;
  @override
  Future<List<TvRenderer>> discover() async => [tv];
  @override
  Future<bool> start(
    TvRenderer device,
    CozyPlayback playback,
    Duration from,
  ) async {
    log.add('start ${from.inSeconds}');
    if (refuse) throw StateError('offline');
    return true;
  }

  @override
  Future<void> pause(TvRenderer device) async {
    log.add('pause');
  }

  @override
  Future<void> play(TvRenderer device) async {
    log.add('play');
  }

  @override
  Future<Duration?> position(TvRenderer device) async =>
      const Duration(seconds: 90);
  @override
  Future<void> stop(TvRenderer device) async {
    log.add('stop');
  }
}

void main() {
  test('SSDP description and control stay on the same private TV', () {
    const ssdp = 'HTTP/1.1 200 OK\r\nLOCATION: $address\r\n\r\n';
    expect(tvLocation(ssdp, '192.168.1.22'), Uri.parse(address));
    expect(tvLocation(ssdp, '192.168.1.23'), isNull);
    expect(
      tvLocation(ssdp.replaceAll('192.168.1.22', '127.0.0.1'), '127.0.0.1'),
      isNull,
    );
    expect(tv.name, '客厅电视');
    expect(tv.control.toString(), 'http://192.168.1.22:4000/upnp/play');
    for (final other in [
      'http://example.com/play',
      'http://192.168.1.12/play',
      'file:///tmp/app',
    ]) {
      expect(
        TvRenderer.parse(
          Uri.parse(address),
          utf8.encode(description.replaceFirst('>play<', '>$other<')),
        ),
        isNull,
      );
    }
    for (final url in [
      'file:///test.m3u8',
      'http://localhost/video',
      'http://127.0.0.1/a',
      'https://user:private@example.com/',
    ]) {
      expect(canCastMedia(CozyPlayback(Uri.parse(url))), isFalse);
    }
  });

  test(
    'AVTransport escapes links, sends no account headers and reads TV clock',
    () async {
      final calls = <String>[];
      final api = TvCastClient(
        client: MockClient((req) async {
          expect(req.followRedirects, isFalse);
          if (req.method == 'GET') {
            return http.Response.bytes(utf8.encode(description), 200);
          }
          expect(req.url, tv.control);
          expect(req.headers['Cookie'], isNull);
          expect(req.headers['Authorization'], isNull);
          final action = req.headers['SOAPAction']!
              .split('#')
              .last
              .replaceAll('"', '');
          calls.add(action);
          final xml = XmlDocument.parse(req.body);
          expect(
            xml.descendantElements.any((e) => e.name.local == action),
            isTrue,
          );
          if (action == 'SetAVTransportURI') {
            expect(
              xml.findAllElements('CurrentURI').single.innerText,
              movie.url.toString(),
            );
            expect(req.body, isNot(contains('private')));
          }
          if (action == 'Seek') {
            expect(xml.findAllElements('Target').single.innerText, '01:02:03');
          }
          return http.Response(
            '<response><RelTime>00:01:30.100</RelTime></response>',
            200,
          );
        }),
      );
      addTearDown(api.close);
      final device = await api.describe(Uri.parse(address));
      expect(
        await api.start(device!, movie, const Duration(seconds: 3723)),
        isTrue,
      );
      expect(await api.position(device), const Duration(seconds: 90));
      await api.pause(tv);
      await api.stop(tv);
      expect(calls, [
        'SetAVTransportURI',
        'Play',
        'Seek',
        'GetPositionInfo',
        'Pause',
        'Stop',
      ]);
    },
  );

  test('a TV without seeking can still play from the beginning', () async {
    final calls = <String>[];
    final api = TvCastClient(
      client: MockClient((req) async {
        final action = req.headers['SOAPAction']!
            .split('#')
            .last
            .replaceAll('"', '');
        calls.add(action);
        return http.Response('', action == 'Seek' ? 500 : 200);
      }),
    );
    addTearDown(api.close);
    expect(await api.start(tv, movie, const Duration(seconds: 30)), isFalse);
    expect(calls, ['SetAVTransportURI', 'Play', 'Seek']);
  });

  testWidgets(
    'AirPlay hands off the position and resumes without sending headers',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      const channel = MethodChannel('cozytv/airplay');
      final messenger = tester.binding.defaultBinaryMessenger;
      final backend = _Backend();
      final player = Player(platformPlayer: backend);
      addTearDown(player.dispose);
      final calls = <MethodCall>[];
      messenger.setMockMethodCallHandler(channel, (call) async {
        calls.add(call);
        return 85000;
      });
      addTearDown(() => messenger.setMockMethodCallHandler(channel, null));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => TvCastDialog(
                    player: player,
                    media: movie,
                    client: _FakeTV(),
                  ),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('open'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('AirPlay'));
      await tester.pumpAndSettle();
      expect(calls.single.method, 'present');
      expect(calls.single.arguments, {
        'url': movie.url.toString(),
        'position': 42000,
      });
      expect(backend.actions, ['pause', 'seek 85', 'play']);
      expect(find.byType(TvCastDialog), findsNothing);
    },
    skip: !Platform.isMacOS && !Platform.isIOS,
  );

  testWidgets(
    'idle video area scrolls the underlying list in both directions',
    (tester) async {
      final scroll = ScrollController();
      addTearDown(scroll.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ListView(
              controller: scroll,
              children: [
                SizedBox(
                  height: 420,
                  child: CozyVideoSurface(
                    hasEpisode: false,
                    child: GestureDetector(
                      onVerticalDragUpdate: (_) =>
                          fail('inactive player consumed drag'),
                    ),
                  ),
                ),
                const SizedBox(height: 1000),
              ],
            ),
          ),
        ),
      );
      await tester.dragFrom(const Offset(200, 300), const Offset(0, -100));
      await tester.pumpAndSettle();
      final first = scroll.offset;
      expect(first, greaterThan(0));
      await tester.dragFrom(const Offset(200, 100), const Offset(0, 90));
      await tester.pumpAndSettle();
      expect(scroll.offset, lessThan(first));
    },
  );

  testWidgets('button stays hidden before a video is ready', (tester) async {
    final player = Player(platformPlayer: _Backend());
    addTearDown(player.dispose);
    for (final media in [null, movie]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TvCastButton(player: player, media: media),
          ),
        ),
      );
      expect(
        find.byTooltip('投屏'),
        media == null ? findsNothing : findsOneWidget,
      );
    }
  });

  testWidgets(
    'connection failure keeps local playback, stop returns to TV position',
    (tester) async {
      SharedPreferences.setMockInitialValues({});
      final backend = _Backend();
      final player = Player(platformPlayer: backend);
      addTearDown(player.dispose);
      final api = _FakeTV()..refuse = true;
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) =>
                      TvCastDialog(player: player, media: movie, client: api),
                ),
                child: const Text('open'),
              ),
            ),
          ),
        ),
      );
      Future<void> tap(String label) async {
        await tester.tap(find.text(label));
        await tester.pumpAndSettle();
      }

      await tap('open');
      await tap('客厅电视');
      expect(backend.actions, isEmpty);
      api.refuse = false;
      await tap('客厅电视');
      expect(backend.actions, ['pause']);
      await tap('暂停播放');
      await tap('继续播放');
      await tap('结束投屏并返回本机');
      expect(api.log, ['start 42', 'start 42', 'pause', 'play', 'stop']);
      expect(backend.actions, ['pause', 'seek 90', 'play']);
      expect(find.byType(TvCastDialog), findsNothing);
    },
  );
}
