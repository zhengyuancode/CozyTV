import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:media_kit/media_kit.dart';

import '../engine/hls_breaks.dart';

typedef CozyInterruption = ({
  Duration anchor,
  Duration total,
  CozyBreak? range,
  bool pinned,
  bool canSeek,
});

bool cozyNetworkReadFailure(String message) => RegExp(
  r'ffurl_read returned (?:0x[f]+c4|-60)|connection timed out|connection reset by peer|network is unreachable|operation timed out',
  caseSensitive: false,
).hasMatch(message);

/// Keep keyboard, gesture and timeline seeks on the same recovery path.
class CozyPlayer extends Player {
  CozyPlayer({required this.onFailure, this.reopenAt, super.platformPlayer}) {
    _errors = stream.error.listen(_handleError);
    _clock = stream.position.listen(_observe);
    _length = stream.duration.listen(_durationChanged);
    _completed = stream.completed.listen((done) {
      if (done && interruption.value?.pinned != true) _clearClock();
    });
  }

  final void Function(String) onFailure;
  final void Function(Duration)? reopenAt;
  final jumping = ValueNotifier(false);
  Timer? _verifyJump;
  late final StreamSubscription<String> _errors;
  StreamSubscription<Duration>? _progress;
  Timer? _grace;
  StreamSubscription<Duration>? _buffer;
  Duration? _target;

  late final StreamSubscription<Duration> _clock, _length;
  late final StreamSubscription<bool> _completed;
  final interruption = ValueNotifier<CozyInterruption?>(null);
  CozyBreaks _breaks = CozyBreaks.empty;
  Duration? _previous;
  Duration _total = Duration.zero;

  // Retain the original clock for relative seeks, retries and quality changes.
  // The native position stream stays raw so we can see playback resume.
  @override
  PlayerState get state {
    final raw = super.state;
    final item = interruption.value;
    if (item == null || !item.pinned) return raw;
    return raw.copyWith(position: item.anchor, duration: item.total);
  }

  void _clearClock() {
    _previous = null;
    _total = Duration.zero;
    interruption.value = null;
  }

  CozyBreak? _dismissed;
  void dismissInterruption() {
    if (jumping.value) resetSeek();
    _dismissed = interruption.value?.range;
    _clearClock();
  }

  void _durationChanged(Duration duration) {
    final item = interruption.value;
    if (item == null || !item.pinned) return;
    final canSeek = (duration - item.total).abs() <= const Duration(seconds: 2);
    if (canSeek != item.canSeek) {
      interruption.value = (
        anchor: item.anchor,
        total: item.total,
        range: item.range,
        pinned: true,
        canSeek: canSeek,
      );
    }
  }

  void _observe(Duration position) {
    final raw = super.state;
    if (position.isNegative) return;
    if (_target != null || raw.completed) {
      _previous = null;
      return;
    }
    final previous = _previous;
    _previous = position;
    final item = interruption.value;
    if (item != null && item.pinned) {
      _durationChanged(raw.duration);
      // A short insert can have its own duration. Do not mistake the
      // insert's clock reaching the same second for the main video returning.
      if (interruption.value?.canSeek != true ||
          position < item.anchor - const Duration(seconds: 2)) {
        return;
      }
    } else if (previous != null &&
        _total > previous &&
        previous - position >= const Duration(seconds: 10) &&
        position <= const Duration(seconds: 5)) {
      interruption.value = (
        anchor: previous,
        total: _total,
        range: _breaks.at(previous, _total, reset: true),
        pinned: true,
        canSeek: (raw.duration - _total).abs() <= const Duration(seconds: 2),
      );
      return;
    }
    // The duration event for an insert may precede its first position event.
    // Do not replace the movie duration with a clock shorter than its position.
    if (raw.duration > position || _total == Duration.zero) {
      _total = raw.duration;
    }
    final range = _breaks.at(position, _total, reset: false);
    if (_dismissed != range) _dismissed = null;
    interruption.value = range == null || range == _dismissed
        ? null
        : (
            anchor: range.start,
            total: _total,
            range: range,
            pinned: false,
            canSeek: true,
          );
  }

  @override
  Future<void> open(
    Playable playable, {
    bool play = true,
    CozyBreaks breaks = CozyBreaks.empty,
  }) {
    resetSeek();
    _clearClock();
    _dismissed = null;
    _breaks = breaks;
    return super.open(playable, play: play);
  }

  @override
  Future<void> stop() {
    resetSeek();
    _clearClock();
    _breaks = CozyBreaks.empty;
    return super.stop();
  }

  Duration get retryPosition => _target ?? state.position;

  void resetSeek() {
    _verifyJump?.cancel();
    _verifyJump = null;
    jumping.value = false;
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
    final item = interruption.value;
    final end = state.duration;
    if (end <= Duration.zero) return;
    final target = duration < Duration.zero
        ? Duration.zero
        : duration > end
        ? end
        : duration;
    if (item?.pinned == true && reopenAt != null) {
      // A reset can keep the same reported duration. Even then, seeking the
      // live decoder may advance only the ad. Reopen the selected episode.
      resetSeek();
      reopenAt!(target);
      return;
    }
    if (item?.canSeek == false) return;
    resetSeek();
    if (item == null) {
      _clearClock();
    } else {
      jumping.value = true;
      void verify() {
        if (_target != target || !jumping.value) return;
        if (super.state.buffering) {
          _verifyJump = Timer(const Duration(seconds: 2), verify);
          return;
        }
        _recoverJump(target);
      }

      _verifyJump = Timer(const Duration(seconds: 4), verify);
    }
    _target = target;
    _monitor(target, '跳转后长时间没有缓冲进展，请重试或降低清晰度');
    try {
      await super.seek(target);
    } catch (_) {
      if (_target == target) {
        if (jumping.value) {
          _recoverJump(target);
          return;
        }
        onFailure('无法跳转到指定位置');
        resetSeek();
      }
    }
  }

  void _recoverJump(Duration target) {
    resetSeek();
    // A fresh open is attempted only for an explicit user jump. It never
    // initiates another seek, even if the provider ignores the start offset.
    reopenAt?.call(target);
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
      if (jumping.value) {
        final item = interruption.value;
        final delta = position - target;
        if (item == null ||
            (super.state.duration - item.total).abs() >
                const Duration(seconds: 2) ||
            delta < const Duration(milliseconds: -350) ||
            delta > const Duration(seconds: 5)) {
          first = null;
          return;
        }
      }
      if (first == null ||
          position < first! ||
          position - first! > const Duration(seconds: 2)) {
        first = position;
      }
      if (!state.buffering &&
          position - first! >= const Duration(milliseconds: 500)) {
        if (jumping.value) _clearClock();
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
      if (RegExp(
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
    await _clock.cancel();
    await _length.cancel();
    await _completed.cancel();
    interruption.dispose();
    jumping.dispose();
    await _errors.cancel();
    await super.dispose();
  }
}
