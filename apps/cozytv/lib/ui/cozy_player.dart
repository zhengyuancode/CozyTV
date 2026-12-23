import 'dart:async';

import 'package:media_kit/media_kit.dart';

import 'playback_cache.dart';

bool cozyNetworkReadFailure(String message) => RegExp(
  r'ffurl_read returned (?:0x[f]+c4|-60)|connection timed out|connection reset by peer|network is unreachable|operation timed out',
  caseSensitive: false,
).hasMatch(message);

bool quarkMediaExpired(String error) => RegExp(
  r'\bHTTP(?: error)?\s+412\b|\b412 Precondition Failed\b',
  caseSensitive: false,
).hasMatch(error);

/// Keep keyboard, gesture and timeline seeks on the same recovery path.
class CozyPlayer extends Player {
  CozyPlayer({required this.onFailure, super.platformPlayer}) {
    _errors = stream.error.listen(_handleError);
    _playing = stream.playing.listen((_) => _updateCache());
    _duration = stream.duration.listen((_) => _updateCache());
    _completed = stream.completed.listen((_) => _updateCache());
  }

  final void Function(String) onFailure;
  late final StreamSubscription<String> _errors;
  StreamSubscription<Duration>? _progress;
  Timer? _grace;
  StreamSubscription<Duration>? _buffer;
  Duration? _target;
  late final StreamSubscription<bool> _playing;
  late final StreamSubscription<bool> _completed;
  late final StreamSubscription<Duration> _duration;
  PlaybackCache? _cache;
  int _generation = 0;

  void _updateCache() {
    _cache?.update(
      paused:
          !state.playing && !state.completed && state.duration > Duration.zero,
    );
  }

  void _closeCache() {
    _generation++;
    _cache?.dispose();
    _cache = null;
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    _closeCache();
    final generation = _generation;
    final native = platform;
    final cache = native is NativePlayer ? PlaybackCache.native(native) : null;
    await cache?.prepare();
    if (_generation != generation) return;
    await super.open(playable, play: play);
    if (_generation != generation) return;
    _cache = cache;
    _updateCache();
  }

  @override
  Future<void> stop() {
    _closeCache();
    return super.stop();
  }

  // The local range reader can retry a stalled segment. mpv's default
  // five-second timeout would tear down the socket before that retry.
  bool _originalBuffer = false;
  Future<void> configureOriginalBuffer(bool enable) async {
    final native = platform;
    if (native is! NativePlayer || enable == _originalBuffer) return;
    _originalBuffer = enable;
    for (final option in {
      'network-timeout': enable ? '40' : '5',
      'cache-pause-wait': enable ? '3' : '1',
    }.entries) {
      try {
        await native.setProperty('options/${option.key}', option.value);
      } catch (_) {
        // An older player can still play with its default cache.
      }
    }
  }

  // Intercept transport controls at the common entry point for the slider,
  // gestures, keyboard shortcuts and the media_kit buttons.
  bool Function()? roomAllowsPlay;
  bool Function(Duration)? roomAllowsSeek;

  @override
  Future<void> play() async {
    if (roomAllowsPlay?.call() != false) await super.play();
  }

  @override
  Future<void> playOrPause() async {
    if (state.playing || roomAllowsPlay?.call() != false) {
      await super.playOrPause();
    }
  }

  Duration get retryPosition => _target ?? state.position;

  void resetSeek() {
    _buffer?.cancel();
    _buffer = null;
    _grace?.cancel();
    _grace = null;
    _progress?.cancel();
    _progress = null;
    _target = null;
  }

  @override
  Future<void> seek(Duration duration) async {
    if (roomAllowsSeek?.call(duration) != false) await seekLocal(duration);
  }

  Future<void> seekLocal(Duration duration) async {
    final end = state.duration;
    if (end <= Duration.zero) return;
    final target = duration < Duration.zero
        ? Duration.zero
        : duration > end
        ? end
        : duration;
    resetSeek();
    _target = target;
    _monitor(target, '跳转后长时间没有缓冲进展，请重试或降低清晰度');
    try {
      await super.seek(target);
    } catch (_) {
      if (_target == target) {
        onFailure('无法跳转到指定位置');
        resetSeek();
      }
    }
  }

  // Only time out a stalled request. New buffered media renews the window.
  void _monitor(Duration target, String message) {
    Duration? first;
    var highWater = Duration.zero;
    void arm() {
      _grace?.cancel();
      _grace = Timer(const Duration(seconds: 90), () {
        if (state.playing && !state.completed) onFailure(message);
        if (_target == target) resetSeek();
      });
    }

    arm();
    _buffer = stream.buffer.listen((value) {
      if (value > highWater) {
        highWater = value;
        arm();
      }
    });
    _progress = stream.position.listen((position) {
      if (first == null ||
          position < first! ||
          position - first! > const Duration(seconds: 2)) {
        first = position;
      }
      if (!state.buffering &&
          position - first! >= const Duration(milliseconds: 500)) {
        resetSeek();
      }
    });
  }

  void _handleError(String error) {
    if (cozyNetworkReadFailure(error)) {
      onFailure(error);
      resetSeek();
      return;
    }
    if (_target != null) {
      if (quarkMediaExpired(error) ||
          RegExp(
            r'unsupported codec|invalid data found|HTTP (403|404|410)',
            caseSensitive: false,
          ).hasMatch(error)) {
        onFailure(error);
        resetSeek();
      }
      return;
    }
    if ((state.playing || state.buffering) &&
        !state.completed &&
        RegExp(
          r'timed? ?out|connection (reset|interrupted)|network is unreachable|temporarily unavailable',
          caseSensitive: false,
        ).hasMatch(error)) {
      _target = state.position;
      _monitor(state.position, '网络长时间没有响应，请重试');
      return;
    }
    onFailure(error);
  }

  @override
  Future<void> dispose() async {
    resetSeek();
    _closeCache();
    await _playing.cancel();
    await _completed.cancel();
    await _duration.cancel();
    await _errors.cancel();
    await super.dispose();
  }
}
