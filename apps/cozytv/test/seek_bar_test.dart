import 'dart:async';
import 'dart:ui' show PointerDeviceKind;

import 'package:cozytv/ui/cozy_player.dart';
import 'package:cozytv/ui/danmaku.dart';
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
  Completer<void>? pending;
  @override
  Future<void> seek(Duration duration) async {
    calls.add(duration);
    if (pending case final gate?) await gate.future;
  }

  void buffer(Duration value) {
    state = state.copyWith(buffer: value);
    bufferController.add(value);
  }

  void duration(Duration value) {
    state = state.copyWith(duration: value);
    durationController.add(value);
  }

  void error([String message = 'connection interrupted']) =>
      errorController.add(message);
  void position(Duration value) {
    state = state.copyWith(position: value);
    positionController.add(value);
  }
}

void main() {
  testWidgets('shared seek spins without polling download speed', (tester) async {
    final player = CozyPlayer(platformPlayer: _Backend(), onFailure: fail);
    player.roomControlsTransport = () => true;
    var samples = 0;
    final dm = CozyDanmaku()
      ..sampleRate = () async {
        samples++;
        return 2048;
      };
    addTearDown(player.dispose);
    addTearDown(dm.dispose);
    await tester.pumpWidget(MaterialApp(home: dm.seekIndicator(player)));
    player.seekLoading.value = true;
    await tester.pump();
    await tester.pump(const Duration(seconds: 3));
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.textContaining('KB/s'), findsNothing);
    expect(samples, 0);
    player.seekLoading.value = false;
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('slider stays interactive while a seek is in flight', (tester) async {
    final backend = _Backend();
    final gate = backend.pending = Completer<void>();
    final player = CozyPlayer(platformPlayer: backend, onFailure: fail);
    final dm = CozyDanmaku();
    addTearDown(player.dispose);
    addTearDown(dm.dispose);
    await tester.pumpWidget(MaterialApp(
      home: Scaffold(
        body: Stack(
          fit: StackFit.expand,
          children: [
            Center(child: CozySeekBar(player: player)),
            dm.seekIndicator(player),
          ],
        ),
      ),
    ));
    final bar = find.byType(Slider);
    final center = tester.getCenter(bar);
    for (final offset in [180.0, 0.0, -180.0]) {
      await tester.tapAt(center + Offset(offset, 0));
      await tester.pump();
      expect(tester.widget<Slider>(bar).onChanged, isNotNull);
      expect(find.byType(CircularProgressIndicator), findsOneWidget);
    }
    expect(backend.calls, hasLength(1));
    gate.complete();
    await tester.pump();
    expect(backend.calls, hasLength(2));
    expect(backend.calls.first.inSeconds, greaterThan(50));
    expect(backend.calls.last.inSeconds, lessThan(50));
    backend.position(backend.calls.last);
    await tester.pumpAndSettle();
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets('seek shows spinner and sampled speed without native buffering', (tester) async {
    final backend = _Backend();
    final player = CozyPlayer(platformPlayer: backend, onFailure: fail);
    final dm = CozyDanmaku()..sampleRate = () async => 2048;
    addTearDown(player.dispose);
    addTearDown(dm.dispose);
    await tester.pumpWidget(MaterialApp(home: dm.seekIndicator(player)));
    expect(find.byType(CircularProgressIndicator), findsNothing);
    await player.seek(const Duration(seconds: 90));
    await tester.pump();
    await tester.pump();
    expect(find.byType(CircularProgressIndicator), findsOneWidget);
    expect(find.text('↓ 2.0 KB/s'), findsOneWidget);
    await player.seek(const Duration(seconds: 20));
    backend.position(const Duration(seconds: 90));
    await tester.pump();
    expect(player.seekLoading.value, isTrue);
    backend.position(const Duration(seconds: 20));
    await tester.pump();
    await tester.pump();
    expect(backend.calls, [const Duration(seconds: 90), const Duration(seconds: 20)]);
    expect(player.adHolding, isFalse);
    expect(find.byType(CircularProgressIndicator), findsNothing);
  });

  testWidgets(
    'timeline uses absolute buffer end during pause and resets on seek and media changes',
    (tester) async {
      final backend = _Backend();
      final player = Player(platformPlayer: backend);
      addTearDown(player.dispose);
      backend.position(const Duration(seconds: 10));
      backend.buffer(const Duration(seconds: 22));
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: CozySeekBar(player: player)),
        ),
      );
      Slider slider() => tester.widget<Slider>(find.byType(Slider));
      expect(slider().value, .10);
      expect(slider().secondaryTrackValue, .22);
      expect(backend.state.playing, false);
      backend.buffer(const Duration(seconds: 48));
      await tester.pumpAndSettle();
      expect(slider().value, .10);
      expect(slider().secondaryTrackValue, .48);
      backend.position(const Duration(seconds: 65));
      await tester.pumpAndSettle();
      expect(slider().secondaryTrackValue, isNull);
      backend.buffer(const Duration(seconds: 105));
      await tester.pumpAndSettle();
      expect(slider().secondaryTrackValue, 1);
      backend.duration(Duration.zero);
      backend.buffer(Duration.zero);
      backend.position(Duration.zero);
      await tester.pumpAndSettle();
      expect(slider().secondaryTrackValue, isNull);
      expect(slider().onChanged, isNull);
      backend.duration(const Duration(seconds: 200));
      backend.buffer(const Duration(seconds: 10));
      await tester.pumpAndSettle();
      expect(slider().secondaryTrackValue, .05);
    },
  );

  testWidgets('412 during seek allows reconnect at the requested position', (
    tester,
  ) async {
    final backend = _Backend();
    late final CozyPlayer player;
    final targets = <Duration>[];
    player = CozyPlayer(
      platformPlayer: backend,
      onFailure: (error) {
        if (quarkMediaExpired(error)) targets.add(player.retryPosition);
      },
    );
    addTearDown(player.dispose);
    await player.seek(const Duration(seconds: 74));
    backend.error('HTTP error 412 Precondition Failed');
    await tester.pump();
    expect(targets, [const Duration(seconds: 74)]);
    expect(quarkMediaExpired('HTTP 412'), isTrue);
    expect(quarkMediaExpired('接口代码 1412'), isFalse);
  });

  testWidgets('ad discontinuity seeks just past the frozen programme time', (
    tester,
  ) async {
    final backend = _Backend();
    backend.duration(const Duration(seconds: 1000));
    final failures = <String>[];
    final player = CozyPlayer(platformPlayer: backend, onFailure: failures.add);
    addTearDown(player.dispose);
    backend.position(const Duration(seconds: 388));
    await tester.pump();
    expect(player.programmePosition, const Duration(seconds: 388));
    backend.position(const Duration(seconds: 1));
    await tester.pump();
    expect(backend.calls, [const Duration(seconds: 389)]);
    expect(failures, isEmpty);
  });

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
      backend.buffer(const Duration(seconds: 70));
      final mouse = await tester.createGesture(kind: PointerDeviceKind.mouse);
      await mouse.addPointer(location: const Offset(1, 1));
      await mouse.moveTo(const Offset(400, 300));
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(
        tester.widget<Slider>(find.byType(Slider)).secondaryTrackValue,
        .70,
      );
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
      backend.buffer(const Duration(seconds: 99));
      await tester.pump(const Duration(milliseconds: 33));
      expect(tester.widget<Slider>(slider).secondaryTrackValue, isNull);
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
