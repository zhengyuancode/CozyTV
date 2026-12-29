import 'package:cozytv/ui/cozy_player.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

class _Events extends PlatformPlayer {
  _Events() : super(configuration: const PlayerConfiguration());
  void position(int seconds) {
    state = state.copyWith(position: Duration(seconds: seconds));
    positionController.add(state.position);
  }
}

class _Backend extends Fake implements NativePlayer {
  final events = _Events();
  @override
  PlayerState get state => events.state;
  @override
  PlayerStream get stream => events.stream;
  @override
  Future<void> dispose({bool synchronized = true}) => events.dispose();

  _Backend() {
    events.state = state.copyWith(duration: const Duration(minutes: 20));
  }

  final commands = <List<String>>[];
  final seeks = <Duration>[];

  @override
  Future<void> command(
    List<String> command, {
    bool waitForInitialization = true,
  }) async {
    commands.add(command);
  }

  @override
  Future<void> seek(Duration duration, {bool synchronized = true}) async {
    seeks.add(duration);
  }

  void position(int seconds) => events.position(seconds);
}

void main() {
  for (final platform in [TargetPlatform.windows, TargetPlatform.macOS]) {
    test(
      'ad retries refresh output once on Windows only ($platform)',
      () async {
        debugDefaultTargetPlatformOverride = platform;
        final backend = _Backend();
        final player = CozyPlayer(platformPlayer: backend, onFailure: fail);
        try {
          backend.position(60);
          backend.position(0);
          await Future<void>.delayed(Duration.zero);
          await Future<void>.delayed(const Duration(milliseconds: 2300));
          expect(backend.commands, isEmpty);
          expect(backend.seeks.map((s) => s.inSeconds), [61, 63]);
          backend.position(63);
          backend.position(64);
          await Future<void>.delayed(Duration.zero);
          expect(
            backend.commands,
            platform == TargetPlatform.windows
                ? [
                    ['ao-reload'],
                  ]
                : [],
          );
          backend.commands.clear();
          await player.seek(const Duration(seconds: 40));
          backend.position(40);
          await Future<void>.delayed(Duration.zero);
          expect(player.adHolding, isFalse);
          await player.seekLocal(
            const Duration(seconds: 41),
            adBreak: const Duration(seconds: 40),
          );
          expect(player.adHolding, isTrue);
          backend.position(0);
          await Future<void>.delayed(Duration.zero);
          await player.seek(const Duration(seconds: 80));
          backend.position(80);
          await Future<void>.delayed(Duration.zero);
          expect(backend.commands, isEmpty);
        } finally {
          debugDefaultTargetPlatformOverride = null;
          await player.dispose();
        }
      },
    );
  }
}
