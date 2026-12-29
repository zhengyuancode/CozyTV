import 'dart:async';

import 'package:flutter/foundation.dart'
    show TargetPlatform, ValueNotifier, defaultTargetPlatform;
import 'package:media_kit/media_kit.dart';

import '../engine/dev_log.dart';
import '../engine/network_path.dart';
import 'playback_cache.dart';

bool cozyNetworkReadFailure(String message) => RegExp(
  r'ffurl_read returned|connection timed out|connection reset by peer|network is unreachable|operation timed out',
  caseSensitive: false,
).hasMatch(message);

bool quarkMediaExpired(String error) => RegExp(
  r'\bHTTP(?: error)?\s+412\b|\b412 Precondition Failed\b',
  caseSensitive: false,
).hasMatch(error);

/// A source that answers HTTP 403, or drops the TLS handshake, is filtering the
/// caller's address. Behind a system proxy or VPN the request leaves from the
/// tunnel, so the very source that plays on a direct connection refuses it.
bool cozyProxyBlocked(String message) => RegExp(
  r'\bHTTP(?: error)?\s*403\b|\b403 Forbidden\b|HandshakeException|Connection terminated during handshake',
  caseSensitive: false,
).hasMatch(message);

/// `StateError('')` renders as a bare `Bad state:`, which tells the user
/// nothing. Name the missing piece instead.
String cozyPlaybackReason(String detail) {
  final trimmed = detail.trim();
  return trimmed == 'Bad state:' || trimmed == 'Bad state'
      ? '片源没有返回可用的播放地址'
      : detail;
}

// Some VOD discontinuities report the ad's clock near zero. Hold the last
// programme timestamp until it returns, or a bounded grace period expires.
class ProgrammeClock {
  Duration? _anchor;
  final _wait = Stopwatch();

  /// True while an inserted break reports its own clock near zero. The last
  /// programme timestamp is held so the timeline and danmaku do not jump back.
  bool get holding => _wait.isRunning;

  void reset() {
    _anchor = null;
    _wait
      ..stop()
      ..reset();
  }

  /// Pin the timeline while this player skips a break. The clock keeps
  /// reporting the programme position until the decoder is back on it, so a
  /// seek into the break never leaks the break's own zero-based clock.
  void holdAt(Duration position) {
    _anchor = position;
    _wait
      ..reset()
      ..start();
  }

  Duration update(Duration raw) {
    final last = _anchor;
    if (last == null) {
      _anchor = raw;
      return raw;
    }
    if (_wait.isRunning) {
      // Leave the hold as soon as the clock returns to the programme timeline,
      // or after a bounded grace so a broken stream cannot pin it forever.
      if (raw + const Duration(seconds: 2) >= last ||
          _wait.elapsed >= const Duration(seconds: 90)) {
        _wait
          ..stop()
          ..reset();
        _anchor = raw;
        return raw;
      }
      return last;
    }
    if (last >= const Duration(seconds: 12) &&
        raw + const Duration(seconds: 5) < last) {
      _wait.start();
      return last;
    }
    _anchor = raw;
    return raw;
  }
}

extension PlaybackProgress on Player {
  Stream<Duration> get programmePositions => this is CozyPlayer
      ? (this as CozyPlayer)._positions.stream
      : stream.position;
  Duration get programmePosition => this is CozyPlayer
      ? (this as CozyPlayer)._lastPosition ?? state.position
      : state.position;
}

/// Keep keyboard, gesture and timeline seeks on the same recovery path.
class CozyPlayer extends Player {
  CozyPlayer({required this.onFailure, super.platformPlayer}) {
    _errors = stream.error.listen(_handleError);
    _positionEvents = stream.position.listen((raw) {
      if (!_acceptPositions) return;
      // Native stop/open can deliver a final timestamp from the old file.
      // Wait for forward motion on the new timeline before detecting jumps.
      if (_starting) {
        final first = _startupSample;
        if (first == null ||
            raw < first ||
            raw - first > const Duration(seconds: 3)) {
          _startupSample = raw;
        }
        if (raw - _startupSample! < const Duration(seconds: 1)) {
          if ((raw - _startupTarget).abs() <= const Duration(seconds: 2)) {
            _lastPosition = raw;
            _positions.add(raw);
          }
          return;
        }
        _starting = false;
      }
      // A previous seek can publish its final position after a newer
      // backward seek was submitted. The requested landing is not an ad.
      final expected = _expectedLanding;
      if (expected != null && (raw - expected).abs().inMilliseconds <= 1200) {
        _expectedLanding = null;
        _clock.reset();
        _clearEnd();
      }
      _checkEnd(raw);
      final wasHolding = _clock.holding;
      final held = _clock.update(raw);
      _lastPosition = held;
      _positions.add(held);
      if (!wasHolding && _clock.holding) _skipAdBreak(held);
      if (wasHolding && !_clock.holding) {
        final anchor = _pendingAudioRefresh;
        _pendingAudioRefresh = null;
        // A hold can also expire while the ad is still playing.
        if (anchor != null && raw + const Duration(seconds: 2) >= anchor) {
          unawaited(_refreshAudioOutput());
        }
      }
    });
    _bufferEvents = stream.buffering.listen((buffering) {
      if (!_acceptPositions) return;
      if (buffering) {
        _stall.start();
      } else if (_stall.isRunning) {
        final elapsed = _stall.elapsedMilliseconds;
        _stall
          ..stop()
          ..reset();
        if (elapsed < 500) return;
        final ahead = (state.buffer - state.position).inMilliseconds;
        NetworkStats.add('播放缓冲 $elapsed ms · 剩余 $ahead ms · 倍速 ${state.rate}');
        devLog(
          'buffer',
          'wait=${elapsed}ms ahead=${ahead}ms '
              'starting=$_starting seek=${_target != null} rate=${state.rate}',
        );
      }
    });
    _playing = stream.playing.listen((_) => _updateCache());
    _duration = stream.duration.listen((_) => _updateCache());
    _completed = stream.completed.listen((ended) {
      if (ended && _acceptPositions) {
        _clock.reset();
        _markEnd();
      }
      _updateCache();
    });
    // A stalled demuxer stops emitting positions, so the end detector needs its
    // own tick to notice a clock that never arrives at the declared end.
    _endTick = Timer.periodic(const Duration(seconds: 1), (_) {
      if (_acceptPositions && !_starting && state.playing) {
        _checkEnd(state.position);
      }
    });
  }

  final _stall = Stopwatch();
  StreamSubscription<bool>? _bufferEvents;
  bool _acceptPositions = true;
  bool _starting = false;
  Duration? _startupSample;
  Duration _startupTarget = Duration.zero;
  final _clock = ProgrammeClock();
  final _positions = StreamController<Duration>.broadcast();
  final _ended = StreamController<bool>.broadcast();
  bool _endFlag = false;
  final _tail = Stopwatch();
  Timer? _endTick;
  Duration _tailMark = Duration.zero;
  Duration? _lastRaw;
  // Some sources never reach their declared end: a playlist without an end
  // marker, or a stream that restarts a moment before the end. mpv then never
  // reports eof and the last seconds replay forever, so completion needs its
  // own detector.
  static const _endWindow = Duration(seconds: 3);

  /// Completion that also covers streams which never report `eof`.
  Stream<bool> get cozyCompleted => _ended.stream;

  void _markEnd() {
    _tail
      ..stop()
      ..reset();
    if (_endFlag) return;
    _endFlag = true;
    _ended.add(true);
  }

  void _clearEnd() {
    _tail
      ..stop()
      ..reset();
    _tailMark = Duration.zero;
    _lastRaw = null;
    if (!_endFlag) return;
    _endFlag = false;
    _ended.add(false);
  }

  void _checkEnd(Duration raw) {
    final total = state.duration;
    if (total <= Duration.zero) return;
    final previous = _lastRaw;
    _lastRaw = raw;
    // The clock jumps back from the end: the file is over even though the
    // demuxer keeps waiting or replays its tail.
    if (previous != null &&
        previous >= total - _endWindow &&
        raw + const Duration(seconds: 2) < previous) {
      _markEnd();
      return;
    }
    if (raw < total - _endWindow) {
      _tail
        ..stop()
        ..reset();
      _tailMark = raw;
      return;
    }
    // Inside the last seconds only a finished file leaves the clock stuck, so
    // wait for progress to stop. Buffering gets more patience than a frozen
    // clock, and a pause is never treated as the end.
    if (!state.playing) {
      _tail
        ..stop()
        ..reset();
      return;
    }
    if (raw > _tailMark + const Duration(milliseconds: 500)) {
      _tailMark = raw;
      _tail
        ..reset()
        ..start();
      return;
    }
    if (!_tail.isRunning) {
      _tail
        ..reset()
        ..start();
    }
    final patience = state.buffering
        ? const Duration(seconds: 8)
        : const Duration(seconds: 3);
    if (_tail.elapsed >= patience) _markEnd();
  }

  late final StreamSubscription<Duration> _positionEvents;
  Duration? _lastPosition;
  // Wait for programme timestamps, since a seek can land in another ad.
  Duration? _pendingAudioRefresh;

  Future<void> _refreshAudioOutput() async {
    final native = platform;
    if (native is! NativePlayer) return;
    devLog(
      'play',
      'post-ad audio refresh: ${state.audioParams}, rate=${state.rate}',
    );
    try {
      await native.command(['ao-reload']);
    } catch (_) {
      // This internal mpv command is optional. Keep playback running.
      devLog('play', 'post-ad audio refresh unavailable');
    }
  }

  DateTime? _lastAdSkip;
  Duration? _adAnchor;
  int _adTry = 0;
  Timer? _adRetry;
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
    _acceptPositions = false;
    _stall
      ..stop()
      ..reset();
    _startupSample = null;
    _seekSerial++;
    resetSeek();
    seekLoading.value = false;
    _clock.reset();
    _lastPosition = null;
    _pendingAudioRefresh = null;
    _lastAdSkip = null;
    _adAnchor = null;
    _adTry = 0;
    _adRetry?.cancel();
    _adRetry = null;
    _clearEnd();
    _generation++;
    _cache?.dispose();
    _cache = null;
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    _closeCache();
    final generation = _generation;
    final native = platform;
    final cache = native is NativePlayer
        ? PlaybackCache.native(
            native,
            allowWake: () => roomControlsTransport?.call() != true,
          )
        : null;
    try {
      await cache?.prepare(original: _originalBuffer);
      if (_generation != generation) return;
      await super.open(playable, play: play);
      if (_generation != generation) return;
      _cache = cache;
    } finally {
      if (_cache != cache) cache?.dispose();
    }
    _startupTarget = playable is Media
        ? playable.start ?? Duration.zero
        : Duration.zero;
    _lastPosition = _startupTarget;
    _starting = true;
    _acceptPositions = true;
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
    _originalBuffer = enable;
  }

  // Intercept transport controls at the common entry point for the slider,
  // gestures, keyboard shortcuts and the media_kit buttons.
  bool Function()? roomControlsTransport;
  bool Function()? roomAllowsPlay;
  bool Function(Duration)? roomAllowsSeek;
  // Skipping an inserted break is decided separately: a room skips it on the
  // host only and re-syncs the guest afterwards.
  bool Function(Duration)? roomAdSkip;

  /// True while the programme clock is pinned inside an inserted break.
  bool get adHolding => _clock.holding;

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

  // A room holds both decoders paused during a seek, even if neither
  // player emits a native buffering event. The room owns that whole hold.
  final seekLoading = ValueNotifier(false);
  int _seekSerial = 0;
  Future<void>? _nativeSeek;
  bool get seekInFlight => _nativeSeek != null;
  Duration? _soloSeek;
  Duration? _expectedLanding;
  StreamSubscription<bool>? _soloBuffering;

  void _finishSoloSeek() {
    if (_soloSeek == null) return;
    _soloSeek = null;
    _soloBuffering?.cancel();
    _soloBuffering = null;
    seekLoading.value = false;
  }

  Duration get retryPosition => _target ?? programmePosition;

  void resetSeek() {
    _expectedLanding = null;
    _finishSoloSeek();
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
    if (roomAllowsSeek?.call(duration) == false) return;
    await seekLocal(duration, solo: roomControlsTransport?.call() != true);
  }

  Future<void> seekLocal(
    Duration duration, {
    bool solo = false,
    bool quiet = false,
    bool exact = false,
    Duration? adBreak,
  }) async {
    final end = state.duration;
    if (end <= Duration.zero) return;
    final target = duration < Duration.zero
        ? Duration.zero
        : duration > end
        ? end
        : duration;
    final serial = ++_seekSerial;
    resetSeek();
    if (solo) {
      _soloSeek = target;
      seekLoading.value = true;
      _soloBuffering = stream.buffering.listen((buffering) {
        if (serial == _seekSerial &&
            !buffering &&
            !seekInFlight &&
            (state.position - target).abs().inMilliseconds <= 1200) {
          _finishSoloSeek();
        }
      });
    }
    if (adBreak == null) {
      _pendingAudioRefresh = null;
      if (_starting) {
        _startupTarget = target;
        _startupSample = null;
      }
      _expectedLanding = target;
      _adRetry?.cancel();
      _adRetry = null;
    }
    // A native command cannot be cancelled. While it completes, replace
    // queued destinations instead of starting multiple native seeks.
    final previous = _nativeSeek;
    if (previous != null) await previous;
    if (serial != _seekSerial) return;
    final done = Completer<void>();
    _nativeSeek = done.future;
    _clearEnd();
    if (adBreak != null) {
      // Skipping an inserted break keeps the programme timeline pinned; only a
      // real seek (user or episode change) may drop it.
      if (defaultTargetPlatform == TargetPlatform.windows) {
        _pendingAudioRefresh = adBreak;
      }
      _clock.holdAt(adBreak);
      _lastPosition = adBreak;
    } else {
      _clock.reset();
      _lastPosition = null;
    }
    _target = target;
    _monitor(target, '跳转后长时间没有缓冲进展，请重试或降低清晰度');
    try {
      final native = platform;
      if (exact && native is NativePlayer) {
        await native.command([
          'seek',
          '${target.inMilliseconds / 1000}',
          'absolute+exact',
        ]);
      } else {
        await super.seek(target);
      }
    } catch (_) {
      if (serial == _seekSerial && _target == target) {
        _pendingAudioRefresh = null;
        if (!quiet) onFailure('无法跳转到指定位置');
        resetSeek();
      }
    } finally {
      _nativeSeek = null;
      done.complete();
      if (serial == _seekSerial &&
          !state.buffering &&
          (state.position - target).abs().inMilliseconds <= 1200) {
        _finishSoloSeek();
      }
    }
  }

  // An inserted break reports its own clock near zero. Re-enter the programme
  // one second past the frozen timeline position instead of playing the break
  // or letting a relative seek restart from the break's zero. Some breaks are
  // longer than one second, so a retry steps further until the clock returns
  // to the programme. The retry is bounded and never loops forever: an
  // unseekable break simply plays out.
  static const _adSteps = [
    Duration(seconds: 1),
    Duration(seconds: 3),
    Duration(seconds: 8),
    Duration(seconds: 20),
    Duration(seconds: 45),
  ];

  void _skipAdBreak(Duration frozen) {
    final now = DateTime.now();
    final previous = _lastAdSkip;
    if (previous != null &&
        now.difference(previous) < const Duration(seconds: 2)) {
      return;
    }
    final step = _adStepFor(frozen);
    if (step == null) return;
    final target = frozen + step;
    // A clock frozen at the very end means the file ended, not an inserted
    // break. Seeking the tail again would replay it forever.
    if (state.duration > Duration.zero &&
        target >= state.duration - _endWindow) {
      _markEnd();
      return;
    }
    if (roomAdSkip?.call(target) == false) return;
    _lastAdSkip = now;
    unawaited(seekLocal(target, quiet: true, adBreak: frozen));
    // A break longer than this step keeps the clock pinned, so no new hold
    // transition arrives. Retry on a timer; the step grows until it escapes or
    // the attempts run out and the break simply plays through.
    _adRetry?.cancel();
    _adRetry = Timer(const Duration(milliseconds: 2200), () {
      _adRetry = null;
      final held = _lastPosition;
      if (_clock.holding && held != null) _skipAdBreak(held);
    });
  }

  // The same frozen programme position means the previous step landed inside
  // the break: step further. Real programme progress resets the step. Null
  // means every step was tried and the break has to play out.
  Duration? _adStepFor(Duration frozen) {
    final anchor = _adAnchor;
    if (anchor == null ||
        (frozen - anchor).abs() > const Duration(seconds: 3)) {
      _adAnchor = frozen;
      _adTry = 0;
    }
    if (_adTry >= _adSteps.length) return null;
    return _adSteps[_adTry++];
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
      if (!seekInFlight &&
          !state.buffering &&
          _soloSeek == target &&
          (position - target).abs().inMilliseconds <= 1200) {
        _finishSoloSeek();
      }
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
    _endTick?.cancel();
    _endTick = null;
    _adRetry?.cancel();
    _adRetry = null;
    _closeCache();
    await _positionEvents.cancel();
    unawaited(_positions.close());
    unawaited(_ended.close());
    await _bufferEvents?.cancel();
    await _playing.cancel();
    await _completed.cancel();
    await _duration.cancel();
    await _errors.cancel();
    seekLoading.dispose();
    await super.dispose();
  }
}
