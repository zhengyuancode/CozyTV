import 'dart:async';

import 'package:media_kit/media_kit.dart';

import '../engine/episode_match.dart';
import '../engine/dev_log.dart';
import '../engine/watch_room.dart';
import '../engine/room_source.dart';
import 'danmaku_settings.dart';
import 'cozy_player.dart';

final watchRoom = WatchRoom();

typedef RoomMedia = ({Object id, String title, CozyEpisodeMatch match});

typedef RoomLookup = Future<void Function()?> Function(
  RoomFrame frame,
  bool Function() active,
);

class RoomPlayback implements RoomSyncHost {
  RoomPlayback(
    this.player,
    this.media, {
    WatchRoom? session,
    this.target,
    this.settings,
    this.lookup,
    this.switchEpisode,
  }) : room = session ?? watchRoom {
    if (player case final CozyPlayer local) {
      local.roomControlsTransport = () => hosting || following;
      local.roomAllowsPlay = _allowPlay;
      local.roomAllowsSeek = _allowSeek;
      local.roomAdSkip = _adSkipSeek;
    }
    // media_kit emits playing=true before mpv unpauses. Keep the verified
    // paused frame valid until the cache event for that frame clears.
    _playing = player.stream.playing.listen((_) => _playerChanged());
    // mpv can emit false on ordinary play. Debounce only actual recoveries.
    var wasBuffering = player.state.buffering;
    _buffering = player.stream.buffering.listen((value) {
      if (wasBuffering && !value && !_pausedReady) {
        _clearBuffer
          ..reset()
          ..start();
      }
      wasBuffering = value;
      _pausedReady = false;
      _playerChanged();
    });
    room.addListener(_changed);

    _changed();
  }
  final Player player;
  final RoomTarget? Function()? target;
  final CozyDanmakuSettings? settings;
  final RoomLookup? lookup;
  final Future<bool> Function(RoomFrame)? switchEpisode;
  RoomTarget? _target;

  final RoomMedia? Function() media;
  final WatchRoom room;
  Timer? _ticker;
  Object? _last, _bound;
  int _revision = 0;
  int? _following;
  RoomFrame? _seen;
  double? _originalRate;
  bool _busy = false, _disposed = false;
  // A deliberate host open (episode/line change). Pause/play errors during the
  // stop-and-open window must not tear the room down.
  bool _switching = false;
  Timer? _switchGuard;
  late final StreamSubscription<bool> _playing, _buffering;
  // The episode revision identifies media. The round identifies a single
  // transport operation within the room, even for two seeks to the same time.
  int _round = 0, _anchor = 0;
  int? _hostRevision;
  bool _holding = false, _resume = false, _moving = false;
  bool _landed = false;
  final _settle = Stopwatch();
  final _clearBuffer = Stopwatch();
  int? _openPosition;
  bool _internalSeek = false;
  bool get _seeking {
    final local = player;
    return _internalSeek || (local is CozyPlayer && local.seekInFlight);
  }

  void _showSeek(bool value) {
    if (_disposed) return;
    if (player case final CozyPlayer local) {
      local.seekLoading.value = value;
    }
  }
  bool _canRetryAdLanding = false;
  int? _beforeBreak, _beforeSeek;
  // The host skips an inserted break on its own. The guest waits at the frozen
  // programme position and is pulled over by the next round.
  bool _adSkipping = false;
  int? _adAnchor;
  final _adSince = Stopwatch();
  static const _adLimit = Duration(seconds: 45);
  (int, bool, bool, RoomWait?, int?)? _reported;
  Timer? _check;

  bool get following => _following != null;
  // A guest can pause following without leaving the room. Only the host
  // may change the shared episode or line until the session ends.
  bool get sourceLocked => inRoom && !room.host;
  int? _joined;

  bool get inRoom =>
      room.connected &&
      (room.isBroadcaster(this) || _joined == room.generation);

  RoomFrame? get current {
    if (_disposed) return null;
    final video = media();
    final state = player.state;
    final duration = state.duration.inMilliseconds;
    if (video == null || duration <= 0 || duration > 86400000) return null;
    if (video.id != _last) {
      _last = video.id;
      _target = target?.call();
      _revision++;
      // The new media is in place; later transport errors are real again.
      _switching = false;
      _switchGuard?.cancel();
      _switchGuard = null;
    }
    return RoomFrame(
      title: publicRoomTitle(video.title),
      sync: _round,
      target: _target,
      offsetMs: settings?.offsetMs,
      style: settings?.style,
      episode: video.match.number,
      season: video.match.season,
      revision: _revision,
      position: player.programmePosition.inMilliseconds.clamp(0, duration),
      duration: duration,
      rate: state.rate.clamp(0.5, 3.0),
      playing: state.playing && !state.completed,
      buffering: state.buffering,
    );
  }

  String? get mismatch {
    final a = current, b = room.remote;
    if (a == null || b == null) return '等待双方打开视频';
    if (a.target != b.target || a.title != b.title) return roomMismatch;
    if (a.episode != null && b.episode != null && a.episode != b.episode ||
        a.season != null && b.season != null && a.season != b.season) {
      return '请先选到房主正在看的剧集';
    }
    if ((a.duration - b.duration).abs() > 10000) return '两边片长相差超过 10 秒，请换相同版本';
    return null;
  }

  void follow() {
    if (!room.connected || room.host || mismatch != null || following) return;
    if (room.viewer != null) return;
    room.viewer = this;
    _joined = room.generation;
    _round = 0;
    _reported = null;
    _following = room.remote!.revision;
    _bound = _last;
    _originalRate = player.state.rate;

    _seen = null;
    settings?.followOffset(room.remote!.offsetMs, style: room.remote!.style);
    _report();
    _changed();
  }

  void unfollow({bool mismatch = false, bool unavailable = false}) {
    if (!following) return;
    if (room.viewer == this) room.viewer = null;
    _showSeek(false);
    _following = null;
    _reported = null;
    settings?.followOffset(null);
    _bound = null;
    final rate = _originalRate;
    _originalRate = null;
    if (!_disposed && rate != null && rate != player.state.rate) {
      unawaited(player.setRate(rate).catchError((Object _) {}));
    }
    room.report(false, false, mismatch: mismatch, unavailable: unavailable);
  }

  bool get hosting => room.isBroadcaster(this);

  // During an episode change mpv opens paused. Remember the user's intent
  // separately so automatic holds do not turn into manual pauses.
  void prepareOpen({required bool play, Duration? start}) {
    if (!hosting) return;
    // Duration can arrive before mpv reports the history resume position.
    _openPosition = (start ?? Duration.zero).inMilliseconds;
    _adSkipping = false;
    _adAnchor = _beforeBreak = null;
    _canRetryAdLanding = false;
    _adSince
      ..stop()
      ..reset();
    _resume = play || (_holding && _resume);
    _holding = true;
    _switching = true;
    _switchGuard?.cancel();
    _switchGuard = Timer(const Duration(seconds: 45), () {
      _switching = false;
      _switchGuard = null;
    });
    _hostRevision = null;
    _check?.cancel();
    room.clearAdNoticeForOpen();
    _hostTick();
  }

  bool _allowPlay() {
    if (following) return false;
    if (room.isBroadcaster(this) && (_holding || !room.connected)) {
      _resume = true;
      return false;
    }
    return true;
  }

  bool _allowSeek(Duration requested) {
    if (following || _adSkipping) return false;
    if (room.isBroadcaster(this)) {
      final frame = current;
      if (frame != null) {
        _prepare(frame, requested.inMilliseconds.clamp(0, frame.duration));
        _beforeSeek = frame.position;
        // Publish before the native seek: loading the host's segment may take seconds.
        _hostTick();
      }
    }
    return true;
  }

  @override
  int get syncRound => _round;

  // Let a new drag settle before offering a manual retry. Never submit
  // a repair on top of an unfinished native command.
  @override
  bool get syncAvailable =>
      !_adSkipping &&
      !_seeking &&
      (_beforeSeek == null || _settle.elapsedMilliseconds >= 2000);

  // An inserted break is skipped on the host only; the guest never seeks into a
  // break. The host works it out locally, then the next round pulls the guest
  // over from a clean programme position like joining the video again.
  bool _adSkipSeek(Duration target) {
    if (_disposed || following || (_switching && media() == null)) {
      return false;
    }
    if (!room.isBroadcaster(this) || !room.connected) return true;
    if (!_adSkipping) {
      _resume = _resume || player.state.playing;
      // A break that arrives mid-hold must not leave the host paused inside the
      // break: resume so the local skip can actually advance.
      if (_holding && !_moving && !player.state.playing) {
        _holding = false;
        unawaited(_moveHost(true));
      }
      _adSkipping = true;
      _adAnchor = player.programmePosition.inMilliseconds;
      devLog('play', 'ad break detected at ${_adAnchor}ms, skipping');
      _adSince
        ..reset()
        ..start();
      room.markAdSkipping(true);
      _hostTick();
    }
    return true;
  }

  void _adSkipOver(RoomFrame frame, int position) {
    final before = _adAnchor;
    _adSkipping = false;
    _adAnchor = null;
    _adSince
      ..stop()
      ..reset();
    // markAdSkipping synchronously re-enters _hostTick. Publish the new
    // round first so no old-round frame can send the guest back into the ad.
    _prepare(frame, position);
    _beforeBreak = before;
    _canRetryAdLanding = true;
    room.markAdSkipping(false, aligning: true);
  }

  @override
  void resync() {
    if (!hosting || _disposed) return;
    final frame = current;
    if (frame == null || _hostRevision != frame.revision) return;
    if (!syncAvailable) return;
    // Ordinary sync leaves a healthy host alone. If the room is already
    // held on a stuck frame, a manual retry must actually re-prime it.
    final repair =
        _holding &&
        !_moving &&
        !frame.playing &&
        (!_landed ||
            _bufferingNow ||
            (player.platform is NativePlayer && !_outputReady));
    final before = _beforeBreak, seek = _beforeSeek;
    _prepare(frame, _landed ? frame.position : _anchor, repair: _holding);
    _beforeBreak = before;
    _beforeSeek = seek;
    if (repair) unawaited(_seekAnchor(exact: true));
  }

  int? _repairRound;

  void _prepare(RoomFrame frame, int position, {bool repair = false}) {
    _hostRevision = frame.revision;
    // Remember the transport intent: landing holds pause the host, so without
    // this a hold that starts while the host reports "not playing" would leave
    // the room paused for good.
    if (!player.state.completed) _resume = _resume || player.state.playing;
    _round++;
    _beforeBreak = _beforeSeek = null;
    _repairRound = repair ? _round : null;
    devLog(
      'play',
      'prepare round=$_round at=${position}ms ep=${frame.episode}',
    );
    _startLanding(position);
  }

  void _startLanding(int position) {
    _landingGeneration++;
    _outputReady = false;
    _nativeWait = null;
    _pausedReady = false;
    _canRetryAdLanding = false;
    _anchor = position;
    _landed = false;
    _settle
      ..reset()
      ..start();
    _check?.cancel();
    _check = Timer(const Duration(milliseconds: 250), () {
      // The ordinary 500 ms poll can fall just before the ad seek lands.
      // Reuse this check to verify native output as soon as settling allows.
      if (_disposed) return;
      final afterAd = hosting
          ? _beforeBreak != null
          : following && room.remote?.afterAd == true;
      if (afterAd && !_landed && (!_outputReady || _bufferingNow)) {
        unawaited(_pollDecoder());
      }
      _playerChanged();
    });
  }

  // media_kit also sets buffering for core-idle. Pausing mid-seek can
  // leave that flag latched until play, even after mpv has finished seeking.
  bool _pausedReady = false;
  bool get _bufferingNow => player.state.buffering && !_pausedReady;

  int _landingGeneration = 0;
  int? _pollingGeneration;
  bool _outputReady = false;
  RoomWait? _nativeWait;

  // mpv publishes time-pos before video output has necessarily been
  // configured. A cached timestamp alone must never release the other peer.
  Future<void> _pollDecoder() async {
    final native = player.platform;
    if (native is! NativePlayer || _seeking || _adSkipping) return;
    final generation = _landingGeneration;
    if (_pollingGeneration == generation) return;
    _pollingGeneration = generation;
    final buffering = player.state.buffering;
    final paused = !player.state.playing;
    try {
      Future<String> read(String name) =>
          native.getProperty(name, waitForInitialization: false);
      final seeking = await read('seeking') != 'no';
      final caching = await read('paused-for-cache') != 'no';
      final output =
          !seeking &&
          !caching &&
          await read('vo-configured') == 'yes' &&
          (int.tryParse(await read('video-out-params/w')) ?? 0) > 0;
      final ready =
          output &&
          (paused || _pausedReady) &&
          buffering &&
          double.tryParse(await read('cache-buffering-state')) == 100;
      if (_disposed ||
          generation != _landingGeneration ||
          _seeking ||
          _adSkipping ||
          paused == player.state.playing ||
          buffering != player.state.buffering) {
        return;
      }
      _nativeWait = seeking
          ? RoomWait.seeking
          : caching
          ? RoomWait.cache
          : output
          ? null
          : RoomWait.output;
      if (ready != _pausedReady || _outputReady != output) {
        _outputReady = output;
        _pausedReady = ready;
        _playerChanged();
      }
    } catch (_) {
      // A disposed player cannot confirm readiness.
    } finally {
      if (_pollingGeneration == generation) _pollingGeneration = null;
    }
  }

  // A short false pulse between cache stalls must not restart the pair.
  bool get _decoderReady =>
      !_bufferingNow &&
      (!_clearBuffer.isRunning || _clearBuffer.elapsedMilliseconds >= 250);

  // A discontinuity may put both decoders on the same programme frame
  // outside the requested timestamp. Never use time alone as proof.
  int? get _pausedPosition {
    final state = player.state;
    if (_seeking ||
        state.playing ||
        state.completed ||
        !_decoderReady ||
        _settle.elapsedMilliseconds < 500 ||
        (player.platform is NativePlayer && !_outputReady) ||
        state.position < Duration.zero ||
        state.position > state.duration) {
      return null;
    }
    return state.position.inMilliseconds;
  }

  void _confirmSharedLanding(RoomFrame frame) {
    final before = _beforeBreak;
    final peer = room.guestLanding;
    if (_landed ||
        (before == null && _beforeSeek == null) ||
        !room.connected ||
        !room.guestFollowing ||
        peer == null ||
        peer.round != _round ||
        room.guestWait != RoomWait.position) {
      return;
    }
    final actual = _pausedPosition;
    if (actual == null ||
        peer.position > frame.duration ||
        (frame.position - actual).abs() > 120 ||
        (actual - peer.position).abs() > 120 ||
        (actual - _anchor).abs() <= 1200) {
      return;
    }
    if (before != null) {
      if (actual <= before || peer.position <= before) return;
    } else {
      // A slider seek can land at the first playable frame beyond a gap
      // without ever reporting the ad clock. Exclude history opens, stale
      // pre-seek frames, and large jumps unrelated to this target.
      bool pastGap(int at) =>
          at > _anchor + 1200 &&
          at <= _anchor + _adLimit.inMilliseconds &&
          (at - _beforeSeek!).abs() > 1200;
      if (!pastGap(actual) || !pastGap(peer.position)) return;
    }
    // Only the host selects a new target. A fresh round invalidates stale
    // acknowledgements and requires both native outputs to be checked again.
    _prepare(frame, actual);
    _beforeBreak = before;
  }

  // A seek can report completion on the ad clock or at a nearby segment.
  // Correct once against the fixed anchor, with both players still paused.
  bool get _missedAdLanding =>
      _canRetryAdLanding &&
      !_landed &&
      !_seeking &&
      !player.state.playing &&
      _decoderReady &&
      _settle.elapsedMilliseconds >= 1500 &&
      (player.state.position.inMilliseconds - _anchor).abs() > 1200;

  Future<void> _seekAnchor({required bool exact}) async {
    final position = Duration(milliseconds: _anchor);
    _internalSeek = true;
    try {
      if (player case final CozyPlayer local) {
        await local.seekLocal(position, exact: exact);
      } else {
        await player.seek(position);
      }
    } finally {
      _internalSeek = false;
    }
  }

  bool get _ready {
    final state = player.state;
    if (_seeking || !_decoderReady || state.duration <= Duration.zero) {
      return false;
    }
    if (player.platform is NativePlayer && !_outputReady) return false;
    if (_landed) return true;
    if (_settle.elapsedMilliseconds < 220) return false;
    // A cache end beyond the target says nothing about the current frame.
    // Only relax the headroom requirement, never the clock or buffering gate.
    final target = Duration(milliseconds: _anchor);
    if ((state.position - target).abs() > const Duration(milliseconds: 1200)) {
      return false;
    }
    _landed =
        state.buffer <= Duration.zero ||
        state.buffer >= state.duration ||
        state.buffer - state.position >= const Duration(milliseconds: 500) ||
        _settle.elapsedMilliseconds >= 2500;
    return _landed;
  }

  void _playerChanged() {
    if (_disposed) return;
    if (room.isBroadcaster(this)) {
      _hostTick();
    } else if (following) {
      _report();
    }
  }

  void _changed() {
    if (_disposed) return;
    if (!room.active) {
      if (_beforeSeek != null) _showSeek(false);
      _ticker?.cancel();
      _ticker = null;
      _check?.cancel();
      _seen = null;
      _hostRevision = null;
      _openPosition = null;
      _round = 0;
      _holding = _resume = false;
      _adSkipping = false;
      _adAnchor = null;
      _beforeBreak = _beforeSeek = null;
      _adSince
        ..stop()
        ..reset();
      room.markAdSkipping(false);
      unfollow();
      return;
    }
    if (room.host && !room.isBroadcaster(this)) {
      if (_beforeSeek != null) _showSeek(false);
      return;
    }
    if (!room.host && room.hostSelecting) {
      if (following) {
        unfollow();
        unawaited(player.pause().catchError((Object _) {}));
      }
      return;
    }
    _ticker ??= Timer.periodic(const Duration(milliseconds: 500), (_) {
      if (hosting || following) unawaited(_pollDecoder());
      _playerChanged();
    });
    if (room.isBroadcaster(this)) {
      _hostTick();
    } else if (following &&
        !_busy &&
        room.remote != null &&
        room.remote != _seen) {
      _seen = room.remote;
      _showSeek(_seen!.seeking);
      unawaited(_apply(_seen!));
    }
  }

  Future<void> _moveHost(bool play) async {
    _moving = true;
    try {
      if (play) {
        await player.play();
      } else {
        await player.pause();
      }
    } catch (_) {
      if (!_disposed && !_switching && room.isBroadcaster(this)) {
        room.end('无法控制播放，房间已关闭');
      }
    } finally {
      _moving = false;
      if (!_disposed && room.isBroadcaster(this)) _hostTick();
    }
  }

  final _sinceSent = Stopwatch();

  void _publish(RoomFrame frame) {
    final previous = _seen;
    _showSeek(frame.seeking);
    _seen = frame;
    if (!room.connected) return;
    // A single native play/pause can trigger several callbacks plus a guest
    // reply. Coalesce redundant updates within the wire's packet budget, but
    // always deliver transport changes immediately, including a new round.
    if (_sinceSent.isRunning &&
        _sinceSent.elapsedMilliseconds < 200 &&
        previous != null &&
        previous.sync == frame.sync &&
        previous.revision == frame.revision &&
        previous.playing == frame.playing &&
        previous.buffering == frame.buffering &&
        previous.slow == frame.slow &&
        previous.skip == frame.skip &&
        previous.seeking == frame.seeking &&
        previous.rate == frame.rate) {
      return;
    }
    _sinceSent
      ..reset()
      ..start();
    room.publish(this, frame);
  }

  void _hostTick() {
    final frame = current;
    if (frame != null && !_adSkipping) {
      if (_hostRevision != frame.revision) {
        final start = _openPosition;
        _openPosition = null;
        _prepare(frame, start?.clamp(0, frame.duration) ?? frame.position);
      } else if (player is! CozyPlayer &&
          _seen != null &&
          (frame.position - _seen!.position).abs() > 3000) {
        // Other Player implementations have no transport callback.
        _prepare(frame, frame.position);
      }
    }
    final video = frame ?? _seen;
    if (video == null) return;
    if (_adSkipping) {
      final anchor = _adAnchor;
      final escaped =
          frame != null && anchor != null && frame.position >= anchor + 700;
      if (!escaped &&
          (_adSince.elapsed < _adLimit || frame == null || !_decoderReady)) {
        // Publish a paused frame at the frozen programme position. The guest
        // stops there instead of following the break's own clock.
        _holding = false;
        final at = anchor ?? video.position;
        final frozen = RoomFrame(
          title: video.title,
          target: video.target,
          offsetMs: video.offsetMs,
          style: video.style,
          episode: video.episode,
          season: video.season,
          revision: video.revision,
          sync: _round,
          position: at,
          duration: video.duration,
          rate: video.rate,
          playing: false,
          buffering: false,
          slow: false,
          skip: true,
        );
        _publish(frozen);
        return;
      }
      // A timeout cannot prove that the host reached the advertised
      // timestamp. Actually seek there, and keep both paused until it lands.
      final at = escaped
          ? frame.position
          : ((anchor ?? video.position) + 1000).clamp(0, video.duration);
      _adSkipOver(frame, at);
    }
    if (frame != null && !_moving) _confirmSharedLanding(frame);
    if (frame != null && !_moving && _missedAdLanding) {
      _startLanding(_anchor);
      unawaited(_seekAnchor(exact: true));
    }
    final hostReady = frame != null && _ready;
    final wait =
        frame == null ||
        !room.connected ||
        !room.guestFollowing ||
        room.guestReady != _round ||
        room.guestBuffering ||
        !hostReady;
    final resumingAd =
        _beforeBreak != null &&
        !wait &&
        !video.playing &&
        (_resume || _moving) &&
        !player.state.completed;
    if (!wait) _beforeBreak = _beforeSeek = null;
    if (wait != _holding) {
      devLog(
        'play',
        'host round=$_round wait=$wait guest=${room.guestReady} '
            'buffering=${video.buffering} pos=${video.position} target=$_anchor',
      );
    }
    if (wait) {
      // Latch the "we want to play" intent; a hold that starts while the
      // player already reports paused must not leave the room paused for good.
      if (!_holding) _resume = _resume || video.playing;
      _holding = true;
      if (!_moving && frame?.playing == true) unawaited(_moveHost(false));
    } else if (_holding && !_moving) {
      _holding = false;
      if (_resume && !video.playing && !player.state.completed) {
        unawaited(_moveHost(true));
      }
      _resume = false;
    }
    final outgoing = RoomFrame(
      title: video.title,
      target: video.target,
      offsetMs: video.offsetMs,
      style: video.style,
      episode: video.episode,
      season: video.season,
      revision: video.revision,
      sync: _round,
      repair: _repairRound == _round && wait,
      seeking: _beforeSeek != null && wait,
      afterAd: _beforeBreak != null || resumingAd,
      position: !_landed ? _anchor : video.position,
      duration: video.duration,
      rate: video.rate,
      playing: !wait && video.playing,
      buffering: wait,
      // A starved decoder mid-play is the host's own network. A prepare round
      // has not landed yet, so it stays quiet; a landed hold pauses the player
      // and reports no buffering either.
      slow: _landed && _bufferingNow,
    );
    _publish(outgoing);
  }

  int? _lastGuestPosition;
  int _hostAtProgress = 0;
  int _resumedAt = 0;
  final _suspectedFreeze = Stopwatch();
  final _largeDrift = Stopwatch();
  int _driftDirection = 0;
  int _driftStartPosition = 0;
  bool _driftConfirmed = false;
  bool _clockStopped = false;
  bool _corrected = false;

  bool get needsManualSync {
    final frame = room.remote;
    return following &&
        _corrected &&
        frame != null &&
        frame.buffering &&
        !frame.playing &&
        !player.state.playing &&
        _decoderReady &&
        _needsAlignment(frame);
  }

  void _resetObservation() {
    _lastGuestPosition = null;
    _suspectedFreeze
      ..stop()
      ..reset();
  }

  void _beginObservation(RoomFrame frame) {
    _resetObservation();
    _resumedAt = player.state.position.inMilliseconds;
    _lastGuestPosition = _resumedAt;
    _hostAtProgress = frame.position;
  }

  int _estimatedDrift(RoomFrame frame) =>
      frame.position +
      (frame.playing ? (room.delayMs * frame.rate).round() : 0) -
      player.state.position.inMilliseconds;

  // Evaluate running drift only on incoming frames. A local ticker comparing
  // a moving player with an old packet must not be able to initiate a seek.
  void _observeDrift(RoomFrame frame) {
    final drift = _estimatedDrift(frame);
    if (frame.sync != _round ||
        frame.skip ||
        !frame.playing ||
        frame.buffering ||
        !_landed ||
        !_decoderReady ||
        drift.abs() <= 3000) {
      _largeDrift.stop();
      _driftConfirmed = false;
      return;
    }
    // Keep readiness revoked while the host is still receiving our hold.
    if (!player.state.playing) {
      _driftConfirmed = _driftConfirmed && _driftDirection == drift.sign;
      _largeDrift.stop();
      return;
    }
    if (!_largeDrift.isRunning || _driftDirection != drift.sign) {
      _driftDirection = drift.sign;
      _driftStartPosition = frame.position;
      _largeDrift
        ..reset()
        ..start();
      _driftConfirmed = false;
      return;
    }
    _driftConfirmed = _largeDrift.elapsedMilliseconds >= 1500 &&
        frame.position > _driftStartPosition;
  }

  // Packet arrival and decoder updates are independent. A host that just
  // caught up to the guest is not evidence of a frozen guest. Require a
  // sustained lead across distinct samples. Explicit buffering never waits
  // for this heuristic.
  static const _freezeLeadMs = 900;

  void _observeProgress(RoomFrame frame) {
    if (frame.sync != _round || frame.skip) {
      _corrected = _clockStopped = false;
      _resetObservation();
      return;
    }
    final position = player.state.position.inMilliseconds;
    final behind = frame.position - position >= _freezeLeadMs;
    if (!behind) _clockStopped = false;
    if (!frame.playing ||
        frame.buffering ||
        !_landed ||
        !_decoderReady ||
        !player.state.playing) {
      _resetObservation();
      return;
    }
    final last = _lastGuestPosition;
    if (last == null) {
      _beginObservation(frame);
      return;
    }
    if (position != last) {
      // Count playback from the actual resume point, not the seek target.
      if (position > last &&
          position - last < 3000 &&
          position - _resumedAt >= 1000) {
        _corrected = false;
      }
      _clockStopped = false;
      _resetObservation();
      _lastGuestPosition = position;
      _hostAtProgress = frame.position;
    } else if (!behind || frame.position - _hostAtProgress < _freezeLeadMs) {
      _suspectedFreeze
        ..stop()
        ..reset();
    } else if (!_suspectedFreeze.isRunning) {
      _suspectedFreeze.start();
    } else if (_suspectedFreeze.elapsedMilliseconds >= 350) {
      _clockStopped = true;
    }
  }

  bool _needsAlignment(RoomFrame frame) {
    if (!_landed || frame.skip || frame.sync != _round) return false;
    final lag = frame.position - player.state.position.inMilliseconds;
    if (_clockStopped && lag >= _freezeLeadMs) return true;
    // Once held, the stationary target is authoritative. Only a moving
    // target needs jitter filtering.
    if (!frame.playing || frame.buffering) return lag.abs() > 3000;
    return _driftConfirmed;
  }

  String? get landingDetails {
    if (localWait != RoomWait.position && room.guestWait != RoomWait.position &&
        (hosting ? _beforeBreak == null : room.remote?.afterAd != true)) {
      return null;
    }
    final peer = room.guestLanding;
    String seconds(int ms) => (ms / 1000).toStringAsFixed(3);
    return [
      '目标 ${seconds(_anchor)} 秒',
      '本机 ${seconds(player.state.position.inMilliseconds)} 秒',
      if (hosting && peer != null && peer.round == _round)
        '好友 ${seconds(peer.position)} 秒',
    ].join(' · ');
  }

  RoomWait? get localWait {
    if (_round == 0 ||
        media() == null ||
        player.state.duration <= Duration.zero) {
      return RoomWait.loading;
    }
    if (_seeking) return RoomWait.seeking;
    if (_nativeWait != null) return _nativeWait;
    if (!_decoderReady) return RoomWait.cache;
    if (needsManualSync) return RoomWait.retry;
    if (!_landed ||
        (following && room.remote != null && _needsAlignment(room.remote!))) {
      return RoomWait.position;
    }
    return null;
  }

  void _report() {
    if (!following) return;
    final frame = room.remote;
    final skipping = frame?.skip ?? false;
    final stalled = _landed && _bufferingNow && !skipping;
    final waiting =
        _round == 0 ||
        frame == null ||
        _round != frame.sync ||
        skipping ||
        media() == null ||
        !_ready ||
        _needsAlignment(frame);
    final reason = waiting && !skipping ? localWait : null;
    final actual =
        reason == RoomWait.position &&
            frame != null &&
            !frame.skip &&
            frame.sync == _round &&
            !frame.playing &&
            frame.buffering
        ? _pausedPosition
        : null;
    final status = (_round, waiting, stalled, reason, actual);
    if (_reported == status) return;
    _reported = status;
    devLog(
      'play',
      'guest round=$_round wait=$waiting stalled=$stalled '
          'pos=${player.state.position.inMilliseconds} target=$_anchor '
          'output=$_outputReady stopped=$_clockStopped corrected=$_corrected',
    );
    room.report(
      true,
      waiting,
      ready: waiting ? 0 : _round,
      slow: stalled,
      reason: reason,
      landing: actual == null ? null : (round: _round, position: actual),
    );
  }

  bool _valid(RoomFrame frame) =>
      !_disposed &&
      room.connected &&
      following &&
      room.remote?.revision == frame.revision &&
      room.remote?.sync == frame.sync &&
      media()?.id == _bound;

  Future<void> _apply(RoomFrame frame) async {
    _busy = true;
    try {
      if (frame.sync == 0) {
        room.end('请双方更新 CozyTV 后再一起看');
        return;
      }
      devLog(
        'play',
        'frame sync=${frame.sync} pos=${frame.position}ms '
            'play=${frame.playing} wait=${frame.buffering} slow=${frame.slow}',
      );
      if (_following != frame.revision) {
        await player.pause();
        if (_disposed || !following) return;
        final switchTo = switchEpisode;
        if (switchTo == null ||
            frame.target == null ||
            frame.target!.source != _target?.source ||
            frame.target!.video != _target?.video ||
            !await switchTo(frame) ||
            _disposed ||
            !following ||
            mismatch != null) {
          unfollow(mismatch: true);
          return;
        }
        _following = frame.revision;
        _bound = _last;
        frame = room.remote!;
      }
      if (current == null) return;
      if (media()?.id != _bound || mismatch != null) {
        unfollow();
        return;
      }
      if (!_valid(frame)) return;
      settings?.followOffset(frame.offsetMs, style: frame.style);
      final preparing = _round != frame.sync;
      _observeDrift(frame);
      _observeProgress(frame);
      if (!preparing || frame.skip) _report();
      final running =
          !preparing &&
          !frame.skip &&
          frame.playing &&
          !frame.buffering &&
          _ready &&
          !_needsAlignment(frame);
      if (!running && player.state.playing) await player.pause();
      if (!_valid(frame) || frame.skip) return;
      final realign =
          !preparing &&
          _needsAlignment(frame) &&
          !_corrected &&
          _ready &&
          !frame.playing &&
          frame.buffering;
      final retryAd =
          !preparing && frame.buffering && !frame.playing && _missedAdLanding;
      if (preparing || realign || retryAd) {
        _clockStopped = false;
        _corrected = realign;
        _resetObservation();
        _round = frame.sync;
        final at = frame.position.clamp(
          0,
          player.state.duration.inMilliseconds,
        );
        _startLanding(at);
        _canRetryAdLanding = preparing && frame.afterAd;
        _report();
        if ((preparing && frame.repair) ||
            (player.state.position.inMilliseconds - at).abs() > 120) {
          await _seekAnchor(exact: true);
        }
        if (!_valid(frame)) return;
        _report();
      }
      final drift = _estimatedDrift(frame);
      final trim = running && drift.abs() > 600 ? drift.sign * .04 : 0.0;
      final rate = (frame.rate * (1 + trim)).clamp(.5, 3.0);
      if (player.state.rate != rate) await player.setRate(rate);
      if (_valid(frame) &&
          running &&
          room.remote == frame &&
          _ready &&
          !player.state.playing &&
          !player.state.completed) {
        _beginObservation(frame);
        await player.platform!.play();
      }
      if (running && player.state.playing && _valid(frame)) {
        room.guestAdResumed(this, frame);
      }
    } catch (_) {
      if (!_disposed) unfollow(unavailable: true);
    } finally {
      _busy = false;
      // Consume the newest command if a seek or episode change was in flight.
      if (!_disposed && following && room.remote != _seen) _changed();
    }
  }

  void dispose() {
    if (_disposed) return;
    if (hosting || following) _showSeek(false);
    _disposed = true;
    room.removeListener(_changed);
    _check?.cancel();
    _switchGuard?.cancel();
    _switchGuard = null;
    unawaited(_playing.cancel());
    unawaited(_buffering.cancel());
    if (player case final CozyPlayer local) {
      local.roomControlsTransport = null;
      local.roomAllowsPlay = null;
      local.roomAllowsSeek = null;
      local.roomAdSkip = null;
    }

    _ticker?.cancel();
    if (room.isBroadcaster(this)) {
      scheduleMicrotask(() {
        if (room.isBroadcaster(this)) room.detachBroadcaster(this);
      });
    } else {
      unfollow();
    }
  }
}
