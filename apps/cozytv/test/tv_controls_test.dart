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

  testWidgets('TV remote transport, repeat and menu focus', (tester) async {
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
    for (final key in [
      LogicalKeyboardKey.arrowLeft,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.mediaPlay,
      LogicalKeyboardKey.mediaPause,
      LogicalKeyboardKey.mediaPlayPause,
      LogicalKeyboardKey.arrowUp,
    ]) {
      await tester.sendKeyEvent(key);
      await tester.pumpAndSettle();
    }
    expect(find.text('播放菜单'), findsOneWidget);
    await tester.sendKeyEvent(LogicalKeyboardKey.select);
    await tester.pumpAndSettle();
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
  });
}
