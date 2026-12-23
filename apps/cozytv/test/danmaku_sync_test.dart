import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/engine/danmaku_sync.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/ui/danmaku.dart';
import 'package:cozytv/ui/danmaku_overlay.dart';
import 'package:cozytv/ui/danmaku_settings.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _ClockPlayer extends PlatformPlayer {
  _ClockPlayer() : super(configuration: const PlayerConfiguration());

  void tick(int ms, {double rate = 1}) {
    final position = Duration(milliseconds: ms);
    state = state.copyWith(position: position, rate: rate);
    positionController.add(position);
  }
}

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));
  CozyTimeline reference({int edLength = 60}) => CozyTimeline.bilibili({
    'duration': 1421000,
    'skip': {
      'op': {'start': 0, 'end': 90},
      'ed': {'start': 1315, 'end': 1315 + edLength},
    },
  });
  test('online metadata comes from the selected episode only', () async {
    final client = CozyDanmakuClient(
      client: MockClient((request) async {
        if (request.url.path.endsWith('/season')) {
          return http.Response(
            '{"result":{"episodes":[{"title":"1","cid":11,"duration":123000},'
            '{"title":"2","cid":22,"duration":1421000,"skip":{"op":{"start":0,"end":90}}}]}}',
            200,
          );
        }
        if (request.url.host == 'comment.bilibili.com') {
          expect(request.url.path, contains('22'));
          return http.Response('<i><d p="1.5">ok</d></i>', 200);
        }
        return http.Response(
          '{"code":0,"data":{"result":[{"title":"Film","season_id":1}]}}',
          200,
        );
      }),
    );
    addTearDown(client.close);
    late CozyTimeline received;
    final comments = await client.online(
      'Film',
      '02.mkv',
      onTimeline: (m) => received = m,
    );
    expect(comments.single.milliseconds, 1500);
    expect(received.durationMs, 1421000);
    expect(received.introEndMs, 90000);
  });

  test('read seconds for skip marks and milliseconds for duration', () {
    final ref = reference();
    expect(ref.durationMs, 1421000);
    expect(ref.introEndMs, 90000);
    expect(ref.outroStartMs, 1315000);
    final noSkip = CozyTimeline.bilibili({
      'duration': 1421000,
      'skip': {
        'op': {'start': 0, 'end': 0},
        'ed': {'start': -10, 'end': 20},
      },
    });
    expect(noSkip.introEndMs, isNull);
    expect(noSkip.outroStartMs, isNull);
  });

  test('correct in both directions using chapter markers', () {
    for (final delta in [-4500, 3000]) {
      final video = CozyTimeline.chapters(1421000 + delta, [
        (at: 0, title: 'OP'),
        (at: 90000 + delta, title: '正片'),
        (at: 1315000 + delta, title: '片尾曲'),
      ]);
      expect(calibrateDanmaku(reference(), video).offsetMs, delta);
    }
    expect(
      calibrateDanmaku(
        reference(),
        CozyTimeline.chapters(1331000, [(at: 0, title: '正片')]),
      ).offsetMs,
      -90000,
    );
  });

  test(
    'only infer a missing intro when credits cannot explain the difference',
    () {
      const short = CozyTimeline(durationMs: 1331000);
      expect(calibrateDanmaku(reference(), short).offsetMs, -90000);
      expect(calibrateDanmaku(reference(edLength: 90), short).offsetMs, 0);
      expect(
        calibrateDanmaku(
          const CozyTimeline(durationMs: 1421000),
          short,
        ).offsetMs,
        0,
      );
      expect(
        calibrateDanmaku(
          reference(),
          const CozyTimeline(durationMs: 1315000),
        ).offsetMs,
        0,
      );
    },
  );

  test('avoid guessing when anchors conflict or duration is unrelated', () {
    for (final video in [
      const CozyTimeline(
        durationMs: 1421000,
        introEndMs: 92000,
        outroStartMs: 1305000,
      ),
      const CozyTimeline(durationMs: 920000, introEndMs: 92000),
      CozyTimeline.chapters(1419000, [(at: 3500, title: 'Chapter 1')]),
      const CozyTimeline(durationMs: 1421000, outroStartMs: 1300000),
    ]) {
      expect(calibrateDanmaku(reference(), video).offsetMs, 0);
    }
    expect(
      calibrateDanmaku(
        reference(),
        const CozyTimeline(durationMs: 1406000, outroStartMs: 1300000),
      ).offsetMs,
      -15000,
    );
  });

  test('inline offset is honored without modifying timestamps', () async {
    final source = sourceInlineDanmaku({
      'offsetMs': -1250,
      'data': [
        {'t': 2.5, 'm': 'ok'},
      ],
    });
    final dm = CozyDanmaku()..reset('Film', '02', scope: 'line');
    addTearDown(dm.dispose);
    await dm.load(inline: source);
    expect(dm.comments.single.milliseconds, 2500);
    expect(dm.settings.offsetMs, -1250);
    dm.settings.setAutomatic(false);
    expect(dm.settings.offsetMs, 0);
    dm.settings.setAutomatic(true);
    expect(dm.settings.offsetMs, -1250);
    dm.reset('Film', '03', scope: 'line');
    await dm.load(inline: '<i><d p="3">ok</d></i>');
    expect(dm.settings.offsetMs, 0);
  });

  test(
    'paused frames, forward seeks and rewind depend only on playback time',
    () {
      final schedule = DanmakuSchedule(
        [
          (milliseconds: 1000, text: 'first'),
          (milliseconds: 1001, text: 'busy'),
          (milliseconds: 12000, text: 'last'),
        ],
        lanes: 1,
        density: 100,
        width: 400,
        measure: (_) => 90,
      );
      expect(schedule.visible(999), isEmpty);
      expect(schedule.visible(1000).single.left, 400);
      final frame = schedule.visible(5500).single;
      expect(frame.left, 200);
      expect(schedule.visible(5500).single, frame);
      expect(schedule.visible(10000).single.left, 0);
      expect(schedule.visible(12024), hasLength(2));
      expect(schedule.visible(12025).single.comment.text, 'last');
      expect(schedule.visible(13000).single.comment.text, 'last');
      expect(schedule.visible(5500).single, frame);
      final burst = List.generate(10, (i) => (milliseconds: 0, text: '$i'));
      final sparse = DanmakuSchedule(
        burst,
        lanes: 10,
        density: 20,
        width: 400,
        measure: (_) => 90,
      );
      expect(sparse.visible(0), hasLength(1));
      expect(sparse.visible(800), hasLength(2));
      expect(sparse.visible(12000), isEmpty);
    },
  );

  testWidgets(
    'only current media time drives comments, even when paused or switching lines',
    (tester) async {
      final first = _ClockPlayer()..tick(82000, rate: 2);
      final next = _ClockPlayer()..tick(80000);
      final a = Player(platformPlayer: first);
      final b = Player(platformPlayer: next);
      addTearDown(a.dispose);
      addTearDown(b.dispose);
      final dm = CozyDanmaku();
      addTearDown(dm.dispose);
      await dm.mediaReady(a);
      expect(dm.positionMs, 82000);
      first.tick(85000, rate: 2);
      await tester.pump();
      expect(dm.positionMs, 85000);
      await tester.pump(const Duration(seconds: 15));
      expect(dm.positionMs, 85000);
      await dm.mediaReady(b);
      first.tick(99000);
      await tester.pump();
      expect(dm.positionMs, 80000);
      next.tick(10000, rate: 0.5);
      await tester.pump();
      expect(dm.positionMs, 10000);
      dm.reset('Film', '02');
      next.tick(11000);
      await tester.pump();
      expect(dm.positionMs, 0);
    },
  );

  test('dense short comments enter through the full nine second traversal', () {
    final comments = List.generate(
      60,
      (i) => (milliseconds: i * 500, text: '短$i'),
    );
    final schedule = DanmakuSchedule(
      comments,
      lanes: 4,
      density: 100,
      width: 500,
      measure: (_) => 60,
    );
    for (var ms = 0; ms < 15000; ms += 500) {
      final entries = schedule.visible(ms).toList();
      expect(entries.last.comment.milliseconds, ms);
      expect(entries.last.left, 500);
      if (ms == 8500) expect(entries, hasLength(18));
    }
    final before = schedule.visible(15000).toList();
    schedule.replaceComments(comments.sublist(5));
    expect(schedule.visible(15000).toList(), before);
    expect(schedule.visible(29000).last.comment.milliseconds, 29000);
    expect(schedule.visible(15000).toList(), before);
  });

  test('short and long comments never touch at entry or exit', () {
    const widths = {'short': 40.0, 'long': 320.0};
    for (final first in widths.keys) {
      final next = first == 'short' ? 'long' : 'short';
      final schedule = DanmakuSchedule(
        [(milliseconds: 0, text: first), (milliseconds: 7700, text: next)],
        lanes: 1,
        density: 100,
        width: 400,
        measure: (s) => widths[s]!,
      );
      for (var ms = 7700; ms < 9900; ms += 50) {
        final pair = schedule.visible(ms).toList();
        expect(pair, hasLength(2));
        final distance = pair.last.left - pair.first.left;
        expect(distance, closeTo(400 * 7700 / 9000, 1e-6));
        expect(distance - widths[first]!, greaterThanOrEqualTo(18));
      }
    }
  });

  test(
    'second-resolution bursts spread locally and never queue across a seek',
    () {
      final schedule = DanmakuSchedule(
        List.generate(120, (i) => (milliseconds: 1000, text: '$i')),
        lanes: 4,
        density: 100,
        width: 400,
        measure: (_) => 40,
      );
      expect(schedule.visible(999), isEmpty);
      for (var i = 0; i < 4; i++) {
        expect(schedule.visible(1000 + i * 200), hasLength(i + 1));
      }
      expect(schedule.visible(9000), hasLength(4));
      expect(schedule.visible(120000), isEmpty);
      expect(schedule.visible(1400), hasLength(3));
    },
  );

  test(
    'a burst cannot delay the next timestamp or pull future cues forward',
    () {
      final schedule = DanmakuSchedule(
        [
          (milliseconds: 1000, text: 'first'),
          (milliseconds: 1000, text: 'tie'),
          (milliseconds: 1050, text: 'next'),
          (milliseconds: 1800, text: 'later'),
        ],
        lanes: 4,
        density: 100,
        width: 400,
        measure: (_) => 40,
      );
      expect(schedule.visible(999), isEmpty);
      expect(schedule.visible(1000), hasLength(1));
      expect(schedule.visible(1049), hasLength(2));
      expect(schedule.visible(1050).last.left, 400);
      expect(schedule.visible(1799), hasLength(3));
      expect(schedule.visible(1800).last.left, 400);
      expect(schedule.visible(1049), hasLength(2));
    },
  );

  test('two hours of video time have no drift at either density', () {
    final cues = List.generate(
      721,
      (i) => (milliseconds: i * 10000, text: '$i'),
    );
    for (final density in [20, 100]) {
      final schedule = DanmakuSchedule(
        cues,
        lanes: 5,
        density: density,
        width: 400,
        measure: (_) => 40,
      );
      for (final cue in cues) {
        final t = cue.milliseconds;
        expect(
          schedule.visible(t - 1).where((e) => e.comment.milliseconds >= t),
          isEmpty,
        );
        expect(schedule.visible(t).last.left, 400);
        expect(schedule.visible(t + 4500).last.left, 200);
      }
      expect(schedule.visible(24500).last.left, 200);
    }
  });

  testWidgets('overlay can repaint, resize and seek with cached text', (
    tester,
  ) async {
    final settings = CozyDanmakuSettings();
    addTearDown(settings.dispose);
    final positions = ValueNotifier<int>(0);
    addTearDown(positions.dispose);
    final comments = List.generate(
      100,
      (i) => (milliseconds: i * 300, text: '内容$i'),
    );
    Future<void> draw(double width) async {
      await tester.pumpWidget(
        Center(
          child: SizedBox(
            width: width,
            height: 220,
            child: DanmakuOverlay(
              settings: settings,
              comments: comments,
              positionMs: positions,
            ),
          ),
        ),
      );
    }

    await draw(330);
    for (final ms in [500, 3000, 4500, 20000, 2000]) {
      positions.value = ms;
      await tester.pump();
    }
    await draw(640);
    settings.setOption(DanmakuOption.fontSize, 28);
    await draw(640);
    await tester.pumpWidget(const SizedBox.shrink());
    expect(tester.takeException(), isNull);
  });

  test(
    'manual offsets are per episode, line and provider, style is global',
    () async {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setInt('cozytv.danmaku.travel', 4);
      const key = ['private-file', 'Film', '01', 'source'];
      final first = CozyDanmakuSettings()..bind(prefs, key);
      first.setOffset(-500);
      first.setOption(DanmakuOption.fontSize, 22);
      first.setVisible(false);
      first.dispose();
      final other = CozyDanmakuSettings()..bind(prefs, key);
      addTearDown(other.dispose);
      other.calibrate(const CozyTimeline(offsetMs: 2000), const CozyTimeline());
      expect(other.offsetMs, -500);
      expect(
        prefs.getStringList('cozytv.danmaku.offsets')!.single,
        isNot(contains('private-file')),
      );
      for (final different in [
        ['private-file', 'Film', '02', 'source'],
        ['other', 'Film', '01', 'source'],
        ['private-file', 'Film', '01', 'bilibili'],
      ]) {
        other.bind(prefs, different);
        expect(other.manual, isFalse);
        expect(other.visible, isFalse);
        expect(other[DanmakuOption.fontSize], 22);
      }
      other.bind(prefs, key);
      expect(other.offsetMs, -500);
      other.setOffset(null);
      other.bind(prefs, key);
      expect(other.offsetMs, 2000);
      expect(prefs.getStringList('cozytv.danmaku.offsets'), isEmpty);
    },
  );

  testWidgets('compact player panel adjusts time and restores automatic mode', (
    tester,
  ) async {
    await tester.binding.setSurfaceSize(const Size(320, 640));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    final dm = CozyDanmaku()..reset('Film', '01');
    addTearDown(dm.dispose);
    await dm.load(inline: '{"offsetMs":1500,"comments":[{"t":1,"m":"ok"}]}');
    await tester.pumpWidget(
      MaterialApp(home: Scaffold(body: dm.button(active: true))),
    );
    await tester.tap(find.text('弹幕设置'));
    await tester.pumpAndSettle();
    expect(find.text('滚动时长'), findsNothing);
    expect(find.textContaining('滚动跟随视频进度'), findsOneWidget);
    expect(find.text('弹幕延后 1.5 秒'), findsOneWidget);
    await tester.tap(find.text('提前 0.5 秒'));
    await tester.pumpAndSettle();
    expect(dm.settings.offsetMs, 1000);
    await tester.tap(find.text('恢复自动'));
    await tester.pumpAndSettle();
    expect(dm.settings.offsetMs, 1500);
    await tester.binding.setSurfaceSize(const Size(640, 320));
    await tester.pumpAndSettle();
    dm.settings.setOption(DanmakuOption.opacity, 50);
    await tester.ensureVisible(find.text('恢复默认样式'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('恢复默认样式'));
    await tester.pumpAndSettle();
    expect(dm.settings[DanmakuOption.opacity], 100);
    expect(tester.takeException(), isNull);
  });
}
