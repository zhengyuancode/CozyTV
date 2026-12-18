import 'package:cozytv/engine/hls_breaks.dart';
import 'package:cozytv/engine/hls_preparer.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/ui/cozy_player.dart';
import 'package:cozytv/ui/seek_bar.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

const vod = '''#EXTM3U
#EXTINF:40.5,
main.ts
#EXT-X-CUE-OUT:15
#EXT-X-DISCONTINUITY
#EXTINF:15,
insert.ts
#EXT-X-DISCONTINUITY
#EXT-X-CUE-IN
#EXTINF:44.5,
more.ts
#EXT-X-ENDLIST
''';

Duration sec(int n) => Duration(seconds: n);

class _Backend extends PlatformPlayer {
  _Backend() : super(configuration: const PlayerConfiguration());
  final seeks = <Duration>[];
  @override
  Future<void> seek(Duration duration) async => seeks.add(duration);
  @override
  Future<void> open(Playable playable, {bool play = true}) async {}
  void tick(int seconds, {int total = 100}) {
    final changed = state.duration != sec(total);
    state = state.copyWith(position: sec(seconds), duration: sec(total));
    if (changed) durationController.add(state.duration);
    positionController.add(state.position);
  }
}

void main() {
  test('only a paired marked insert on a matching VOD gives a skip action', () {
    final cues = CozyBreaks.parse(vod);
    expect(
      cues.at(sec(41), sec(100), reset: false)?.end,
      const Duration(milliseconds: 55500),
    );
    expect(cues.at(sec(41), sec(150), reset: true), isNull);
    expect(cues.at(sec(56), sec(100), reset: false), isNull);
    for (final tag in ['#EXT-X-ENDLIST', '#EXT-X-CUE-IN', '#EXTINF:15,']) {
      expect(CozyBreaks.parse(vod.replaceAll(tag, '')).ranges, isEmpty);
    }
    final cuts = CozyBreaks.parse(vod.replaceAll(RegExp('#EXT-X-CUE-.*'), ''));
    expect(cuts.at(sec(41), sec(100), reset: false), isNull);
    expect(cuts.at(sec(40), sec(100), reset: true)?.marked, isFalse);
    expect(cuts.at(sec(32), sec(100), reset: true), isNull);
  });

  test('playback probe picks up markers in a long child playlist without extra requests', () async {
    final calls = <String>[];
    final mock = MockClient((request) async {
      calls.add(request.url.path);
      return switch (request.url.path) {
        '/master.m3u8' => http.Response(
          '#EXTM3U\n#EXT-X-STREAM-INF:BANDWIDTH=1000000\nchild.m3u8',
          200,
        ),
        '/child.m3u8' => http.Response(
          vod.replaceFirst('main.ts', 'main.ts\n#${'a' * 70000}'),
          200,
        ),
        _ => http.Response.bytes([0x47, ...List.filled(187, 0)], 206),
      };
    });
    addTearDown(mock.close);
    final preparer = CozyHlsPreparer(client: mock, readBreaks: true);
    addTearDown(preparer.close);
    final prepared = await preparer.prepare(
      CozyPlayback(Uri.parse('https://cdn.test/master.m3u8')),
    );
    expect(prepared.breaks.total, sec(100));
    expect(calls, ['/master.m3u8', '/child.m3u8', '/main.ts']);
  });

  late _Backend native;
  late CozyPlayer player;
  Future<void> mount(WidgetTester tester) async {
    native = _Backend();
    player = CozyPlayer(platformPlayer: native, onFailure: fail);
    addTearDown(player.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: ValueListenableBuilder(
            valueListenable: player.interruption,
            builder: (_, item, _) => Column(
              children: [
                CozySeekBar(
                  player: player,
                  hold: item?.pinned == true ? item : null,
                ),
                if (item != null) CozyBreakActions(player: player, item: item),
              ],
            ),
          ),
        ),
      ),
    );
  }

  testWidgets(
    'reset pins progress, recovery uses original position and automatic return releases it',
    (tester) async {
      await mount(tester);
      native.tick(64);
      await tester.pump();
      native.tick(0);
      await tester.pump();
      native.tick(6);
      await tester.pump();
      expect(find.text('回到 01:04'), findsOneWidget);
      expect(tester.widget<Slider>(find.byType(Slider)).value, .64);
      expect(player.retryPosition, sec(64));
      native.tick(65);
      await tester.pump();
      expect(player.interruption.value, isNull);
      expect(player.state.position, sec(65));
      expect(native.seeks, isEmpty);
    },
  );

  testWidgets(
    'manual forward starts from main video, intentional rewind does not trigger hold',
    (tester) async {
      await mount(tester);
      native.tick(62);
      await tester.pump();
      native.tick(1);
      await tester.pump();
      await tester.tap(find.text('从这里 +15 秒'));
      expect(native.seeks.single, sec(77));
      native.tick(77);
      native.tick(78);
      await tester.pump();
      native.tick(79);
      await tester.pump();
      await player.seek(Duration.zero);
      native.tick(0);
      await tester.pump();
      expect(player.interruption.value, isNull);
      expect(player.retryPosition, Duration.zero);
      player.resetSeek();
    },
  );

  testWidgets(
    'short independent clock is not seekable and does not replace main duration',
    (tester) async {
      await mount(tester);
      native.tick(62);
      await tester.pump();
      native.tick(1, total: 15);
      await tester.pump();
      expect(find.text('正片 01:02 · 等待恢复'), findsOneWidget);
      expect(player.state.duration, sec(100));
      expect(tester.widget<Slider>(find.byType(Slider)).onChanged, isNull);
      await player.seek(sec(70));
      expect(native.seeks, isEmpty);
      native.tick(63);
      await tester.pump();
      expect(player.interruption.value, isNull);
      native.tick(0);
      await tester.pump();
      await player.open(Media('https://cdn.test/b'));
      expect(player.interruption.value, isNull);
    },
  );

  testWidgets(
    'marked interval is selectable without reset and uses exact end',
    (tester) async {
      await mount(tester);
      await player.open(
        Media('https://cdn.test/a'),
        breaks: CozyBreaks.parse(vod),
      );
      native.tick(42);
      await tester.pump();
      expect(player.state.position, sec(42));
      await tester.tap(find.text('跳过广告'));
      expect(native.seeks.single, const Duration(milliseconds: 55500));
      player.resetSeek();
    },
  );
}
