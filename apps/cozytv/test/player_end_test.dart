import 'package:cozytv/ui/cozy_player.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

class _Backend extends PlatformPlayer {
  _Backend() : super(configuration: const PlayerConfiguration()) {
    state = state.copyWith(
      duration: const Duration(minutes: 40),
      playing: true,
    );
  }

  void emitPosition(Duration position) {
    state = state.copyWith(position: position);
    positionController.add(position);
  }

  final seeks = <Duration>[];

  @override
  Future<void> seek(Duration duration) async => seeks.add(duration);

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    emitPosition(const Duration(minutes: 39));
    await Future<void>.delayed(Duration.zero);
    emitPosition(Duration.zero);
  }

  void emitPause() {
    state = state.copyWith(playing: false);
    playingController.add(false);
  }
}

Future<CozyPlayer> _open(List<bool> events) async {
  final player = CozyPlayer(platformPlayer: _Backend(), onFailure: fail);
  addTearDown(player.dispose);
  final sub = player.cozyCompleted.listen(events.add);
  addTearDown(sub.cancel);
  return player;
}

void main() {
  test('episode change ignores late tail positions and re-arms ads', () async {
    final events = <bool>[];
    final player = await _open(events);
    final backend = player.platform! as _Backend;
    await player.open(const Playlist([]));
    backend.emitPosition(const Duration(minutes: 39));
    backend.emitPosition(const Duration(minutes: 39, milliseconds: 200));
    backend.emitPosition(const Duration(seconds: 1));
    await Future<void>.delayed(Duration.zero);
    expect(backend.seeks, isEmpty);
    expect(player.programmePosition, const Duration(seconds: 1));
    expect(events, isEmpty);
    for (final second in [2, 3, 60, 0]) {
      backend.emitPosition(Duration(seconds: second));
    }
    await Future<void>.delayed(Duration.zero);
    expect(backend.seeks, [const Duration(seconds: 61)]);
  });

  test('a stream that restarts before eof still reports completion', () async {
    final events = <bool>[];
    final player = await _open(events);
    final backend = player.platform! as _Backend;
    const end = Duration(minutes: 40);

    backend.emitPosition(end - const Duration(seconds: 2));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(events, isEmpty);

    // The demuxer replays the tail instead of reaching the declared end.
    backend.emitPosition(end - const Duration(seconds: 5));
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(events, [true]);
  });

  test('a clock stuck at the last seconds still reports completion', () async {
    final events = <bool>[];
    final player = await _open(events);
    final backend = player.platform! as _Backend;

    backend.emitPosition(const Duration(minutes: 39, seconds: 59));
    await Future<void>.delayed(const Duration(seconds: 4));
    expect(events, [true]);
  });

  test('pausing at the end is not a completion', () async {
    final events = <bool>[];
    final player = await _open(events);
    final backend = player.platform! as _Backend;

    backend.emitPosition(const Duration(minutes: 39, seconds: 59));
    backend.emitPause();
    await Future<void>.delayed(const Duration(seconds: 4));
    expect(events, isEmpty);
  });
}
