import 'dart:ui' show PointerDeviceKind;

import 'package:cozytv/ui/cozy_player.dart';
import 'package:cozytv/ui/seek_bar.dart';
// Match the fullscreen wrapper used by media_kit_video 2.0.1.
// ignore: deprecated_member_use
import 'package:flutter/material.dart' as legacy show Material;
import 'package:flutter_test/flutter_test.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

class _Backend extends PlatformPlayer {
  _Backend() : super(configuration: const PlayerConfiguration()) {
    state = state.copyWith(duration: const Duration(seconds: 100));
  }

  final calls = <Duration>[];
  @override
  Future<void> seek(Duration duration) async {
    calls.add(duration);
  }

  void buffer(Duration value) => bufferController.add(value);
  void error() => errorController.add('connection interrupted');
  void position(Duration value) {
    state = state.copyWith(position: value);
    positionController.add(value);
  }
}

void main() {
  testWidgets(
    'moving the mouse reveals a draggable slider on a fullscreen route without Scaffold',
    (tester) async {
      final backend = _Backend();
      final player = Player(platformPlayer: backend);
      addTearDown(player.dispose);
      final visible = ValueNotifier(false);
      addTearDown(visible.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (context) => TextButton(
                onPressed: () => Navigator.of(context).push(
                  PageRouteBuilder<void>(
                    pageBuilder: (_, _, _) => legacy.Material(
                      child: MouseRegion(
                        onHover: (_) => visible.value = true,
                        child: ValueListenableBuilder<bool>(
                          valueListenable: visible,
                          builder: (_, show, _) => show
                              ? Center(child: CozySeekBar(player: player))
                              : const SizedBox.expand(),
                        ),
                      ),
                    ),
                  ),
                ),
                child: const Text('全屏'),
              ),
            ),
          ),
        ),
      );
      await tester.tap(find.text('全屏'));
      await tester.pumpAndSettle();
      expect(find.byType(Slider), findsNothing);
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(1, 1));
      await mouse.moveTo(const Offset(400, 300));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      final center = tester.getCenter(find.byType(Slider));
      await mouse.down(center);
      await mouse.moveBy(const Offset(120, 0));
      await tester.pump();
      expect(backend.calls, isEmpty);
      await mouse.up();
      await mouse.removePointer();
      await tester.pumpAndSettle();
      expect(backend.calls.single.inSeconds, greaterThan(50));
      expect(tester.takeException(), isNull);
    },
  );
  testWidgets('drag only commits once on release even with position updates', (
    tester,
  ) async {
    final backend = _Backend();
    final player = Player(platformPlayer: backend);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(
          body: Center(child: CozySeekBar(player: player)),
        ),
      ),
    );
    final slider = find.byType(Slider);
    final gesture = await tester.startGesture(tester.getCenter(slider));
    for (var index = 0; index < 10; index++) {
      await gesture.moveBy(const Offset(20, 0));
      backend.position(Duration(seconds: index));
      await tester.pump(const Duration(milliseconds: 33));
      expect(backend.calls, isEmpty);
    }
    await gesture.up();
    await tester.pumpAndSettle();
    expect(backend.calls.single.inSeconds, inInclusiveRange(74, 79));
    await tester.tapAt(tester.getCenter(slider));
    await tester.pumpAndSettle();
    expect(backend.calls, hasLength(2));
    expect(backend.calls.last.inSeconds, 50);
    await player.dispose();
  });

  testWidgets(
    'jump alone does not imply recovery and retry preserves the target',
    (tester) async {
      final backend = _Backend();
      final failures = <Duration>[];
      late CozyPlayer player;
      player = CozyPlayer(
        platformPlayer: backend,
        onFailure: (_) => failures.add(player.retryPosition),
      );
      await player.seek(const Duration(seconds: 72));
      backend.error();
      await tester.pump();
      backend.state = backend.state.copyWith(playing: true, buffering: true);
      backend.position(const Duration(seconds: 5));
      backend.position(const Duration(seconds: 70));
      backend.error();
      await tester.pump();
      expect(failures, isEmpty);
      await tester.pump(const Duration(seconds: 6));
      expect(failures, isEmpty);
      await tester.pump(const Duration(seconds: 85));
      expect(failures, [const Duration(seconds: 72)]);
      addTearDown(player.dispose);
    },
  );

  testWidgets('stalled buffering triggers retry without a native error', (
    tester,
  ) async {
    final backend = _Backend();
    final failures = <String>[];
    final player = CozyPlayer(platformPlayer: backend, onFailure: failures.add);
    addTearDown(player.dispose);
    await player.seek(const Duration(seconds: 40));
    backend.state = backend.state.copyWith(playing: true, buffering: true);
    await tester.pump(const Duration(seconds: 16));
    expect(failures, isEmpty);
    backend.buffer(const Duration(seconds: 45));
    await tester.pump();
    await tester.pump(const Duration(seconds: 80));
    expect(failures, isEmpty);
    await tester.pump(const Duration(seconds: 11));
    expect(failures.single, contains('缓冲进展'));
    await player.seek(const Duration(seconds: 10));
    backend.state = backend.state.copyWith(playing: false);
    await tester.pump(const Duration(seconds: 16));
    expect(failures, hasLength(1));
  });

  testWidgets(
    'continued playback clears transient errors and changing episode cancels old timers',
    (tester) async {
      final backend = _Backend();
      final failures = <String>[];
      final player = CozyPlayer(
        platformPlayer: backend,
        onFailure: failures.add,
      );
      await player.seek(const Duration(seconds: 30));
      backend.error();
      await tester.pump();
      backend.position(const Duration(seconds: 30));
      backend.position(const Duration(seconds: 31));
      await tester.pump();
      await tester.pump(const Duration(seconds: 6));
      expect(failures, isEmpty);
      expect(player.retryPosition, const Duration(seconds: 31));
      await player.seek(const Duration(seconds: 101));
      expect(backend.calls.last, const Duration(seconds: 100));
      backend.error();
      await tester.pump();
      player.resetSeek();
      await tester.pump(const Duration(seconds: 15));
      expect(failures, isEmpty);
      backend.error();
      await tester.pump();
      expect(failures, hasLength(1));
      addTearDown(player.dispose);
    },
  );
}
