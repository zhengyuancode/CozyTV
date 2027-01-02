import 'package:cozytv/ui/danmaku.dart';
import 'package:cozytv/engine/danmaku.dart';
import 'package:cozytv/ui/danmaku_search.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/ui/tv_episodes.dart';
import 'package:cozytv/ui/tv_controls.dart';
import 'package:cozytv/ui/tv_navigation.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

class _Backend extends PlatformPlayer {
  _Backend() : super(configuration: const PlayerConfiguration()) {
    state = state.copyWith(
      duration: const Duration(seconds: 100),
      position: const Duration(seconds: 5),
    );
  }

  final calls = <String>[];
  @override
  Future<void> seek(Duration position) async =>
      calls.add('seek ${position.inSeconds}');
  @override
  Future<void> playOrPause() async => calls.add('toggle');
  @override
  Future<void> play() async => calls.add('play');
  @override
  Future<void> pause() async => calls.add('pause');
}

void main() {
  testWidgets(
    'TV picker focuses the current page without evaluating playback settings',
    (tester) async {
      final player = Player(platformPlayer: _Backend());
      addTearDown(player.dispose);
      final episodes = List.generate(
        500,
        (i) => CozyEpisode('第${i + 1}集', Uri.https('example.org', '/$i')),
      );
      final chosen = <CozyEpisode>[];
      final controls = CozyDanmaku()
        ..lines = [CozyLine('测试', episodes)]
        ..selected = episodes[492]
        ..selectEpisode = chosen.add
        ..qualities = () => throw StateError("Unexpected quality query");
      addTearDown(controls.dispose);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TvNavigation(child: child!),
          home: Scaffold(
            body: Builder(
              builder: (context) => FilledButton(
                autofocus: true,
                onPressed: () => controls.showEpisodes(context, player),
                child: const Text('打开选集'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.text('42 / 42'), findsOneWidget);
      expect(find.byType(ChoiceChip), findsNWidgets(8));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pumpAndSettle();
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(chosen, [episodes[493]]);
      expect(find.byType(ChoiceChip), findsNothing);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );

  testWidgets(
    'TV custom comment search keeps focus and waits for OK before typing',
    (tester) async {
      final client = CozyDanmakuClient();
      addTearDown(client.close);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TvNavigation(child: child!),
          home: Scaffold(
            body: Builder(
              builder: (context) => FilledButton(
                autofocus: true,
                onPressed: () => showDialog<void>(
                  context: context,
                  builder: (_) => DanmakuSearchDialog(
                    client: client,
                    title: '剧名',
                    filter: '1',
                    positionMs: () => 0,
                    allPlatforms: true,
                    canMerge: false,
                  ),
                ),
                child: const Text('打开'),
              ),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      for (final key in [
        LogicalKeyboardKey.select,
        LogicalKeyboardKey.arrowDown,
      ]) {
        await tester.sendKeyEvent(key);
        await tester.pumpAndSettle();
      }
      expect(find.text('自定义弹幕搜索'), findsOneWidget);
      expect(tester.testTextInput.isVisible, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.select);
      await tester.pumpAndSettle();
      expect(find.byType(EditableText), findsOneWidget);
      expect(tester.testTextInput.isVisible, isTrue);
    },
  );

  testWidgets(
    '500 episodes mount only the current page and wrap to the first',
    (tester) async {
      final episodes = List.generate(
        500,
        (i) => CozyEpisode('第${i + 1}集', Uri.https('example.org', '/$i')),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: TvEpisodes(
              lines: [CozyLine('空', []), CozyLine('测试', episodes)],
              selected: episodes.last,
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      expect(find.byType(ChoiceChip), findsNWidgets(8));
      expect(find.text('第500集'), findsOneWidget);
      await tester.tap(find.text('下一页'));
      await tester.pumpAndSettle();
      expect(find.byType(ChoiceChip), findsNWidgets(12));
      expect(find.text('第1集'), findsOneWidget);
    },
  );

  testWidgets('TV remote can leave the editor and activate a button', (
    tester,
  ) async {
    var pressed = false;
    await tester.pumpWidget(
      MaterialApp(
        builder: (_, child) => TvNavigation(child: child!),
        home: Scaffold(
          body: Column(
            children: [
              const TextField(autofocus: true),
              FilledButton(
                onPressed: () => pressed = true,
                child: const Text('添加'),
              ),
            ],
          ),
        ),
      ),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pump();
    expect(pressed, isTrue);
  });

  testWidgets(
    'D-pad navigates without changing playback, select activates once',
    (tester) async {
      final backend = _Backend();
      final player = Player(platformPlayer: backend);
      addTearDown(player.dispose);
      await tester.pumpWidget(
        MaterialApp(
          builder: (_, child) => TvNavigation(child: child!),
          home: Scaffold(
            body: TvControls(
              player: player,
              title: 'Test',
              actions: {'选集': () => backend.calls.add('episode')},
              indicator: (_) => const SizedBox.shrink(),
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.select);
      await tester.sendKeyRepeatEvent(LogicalKeyboardKey.select);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.select);
      Future<void> press(LogicalKeyboardKey key) async {
        await tester.sendKeyEvent(key);
        await tester.pumpAndSettle();
      }

      expect(find.text('全屏'), findsOneWidget);
      await press(LogicalKeyboardKey.arrowLeft);
      expect(backend.calls, ['toggle']);
      await press(LogicalKeyboardKey.select);
      await press(LogicalKeyboardKey.arrowRight);
      await press(LogicalKeyboardKey.arrowRight);
      await press(LogicalKeyboardKey.select);
      await press(LogicalKeyboardKey.mediaPlay);
      await press(LogicalKeyboardKey.mediaPause);
      await press(LogicalKeyboardKey.mediaPlayPause);
      await press(LogicalKeyboardKey.arrowRight);
      await press(LogicalKeyboardKey.arrowRight);
      expect(backend.calls, isNot(contains('episode')));
      await press(LogicalKeyboardKey.select);
      await press(LogicalKeyboardKey.arrowUp);
      await press(LogicalKeyboardKey.arrowDown);
      expect(find.text('播放菜单'), findsNothing);
      expect(backend.calls, [
        'toggle',
        'seek 0',
        'seek 15',
        'play',
        'pause',
        'toggle',
        'episode',
      ]);
      await tester.pumpWidget(const SizedBox.shrink());
    },
  );
}
