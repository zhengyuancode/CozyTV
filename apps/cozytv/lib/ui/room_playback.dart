import 'dart:async';

import 'package:media_kit/media_kit.dart';

import '../engine/episode_match.dart';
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
      local.roomAllowsPlay = _allowPlay;
      local.roomAllowsSeek = _allowSeek;
    }
    _playing = player.stream.playing.listen((_) => _playerChanged());
    _buffering = player.stream.buffering.listen((_) => _playerChanged());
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
  late final StreamSubscription<bool> _playing, _buffering;
  // The episode revision identifies media. The round identifies a single
  // transport operation within the room, even for two seeks to the same time.
  int _round = 0, _anchor = 0;
  int? _hostRevision;
  bool _holding = false, _resume = false, _moving = false;
  bool _landed = false;
  final _settle = Stopwatch();
  (int, bool)? _reported;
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
  void prepareOpen({required bool play}) {
    if (!hosting) return;
    _resume = play || (_holding && _resume);
    _holding = true;
    _hostRevision = null;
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
    if (following) return false;
    if (room.isBroadcaster(this)) {
      final frame = current;
      if (frame != null) {
        _prepare(frame, requested.inMilliseconds.clamp(0, frame.duration));
        // Publish before the native seek: loading the host's segment may take seconds.
        _hostTick();
      }
    }
    return true;
  }

  @override
  int get syncRound => _round;

  @override
  void resync() {
    if (!hosting || _disposed) return;
    final frame = current;
    if (frame == null || _hostRevision != frame.revision) return;
    // A seek still in flight must keep its target, even if the decoder
    // currently reports the previous position. Never seek the host here.
    _prepare(frame, _landed ? frame.position : _anchor);
  }

  void _prepare(RoomFrame frame, int position) {
    _hostRevision = frame.revision;
    _round++;
    _startLanding(position);
  }

  void _startLanding(int position) {
    _anchor = position;
    _landed = false;
    _settle
      ..reset()
      ..start();
    _check?.cancel();
    _check = Timer(const Duration(milliseconds: 250), _playerChanged);
  }

  bool get _ready {
    final state = player.state;
    if (state.duration <= Duration.zero || state.buffering) {
      _settle.reset();
      return false;
    }
    if (_settle.elapsedMilliseconds < 220) return false;

    // When the decoder exposes a cache horizon, wait for some media after
    // the destination. Local files and some HLS variants report no horizon.
    if (!_landed &&
        state.buffer > Duration.zero &&
        state.buffer < state.duration &&
        state.buffer - state.position < const Duration(milliseconds: 500) &&
        _settle.elapsedMilliseconds < 2500) {
      return false;
    }
    if (!_landed && (state.position.inMilliseconds - _anchor).abs() <= 800) {
      _landed = true;
    }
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
      _ticker?.cancel();
      _ticker = null;
      _check?.cancel();
      _seen = null;
      _hostRevision = null;
      _round = 0;
      _holding = _resume = false;
      unfollow();
      return;
    }
    if (room.host && !room.isBroadcaster(this)) return;
    if (!room.host && room.hostSelecting) {
      if (following) {
        unfollow();
        unawaited(player.pause().catchError((Object _) {}));
      }
      return;
    }
    _ticker ??= Timer.periodic(
      const Duration(milliseconds: 500),
      (_) => _playerChanged(),
    );
    if (room.isBroadcaster(this)) {
      _hostTick();
    } else if (following &&
        !_busy &&
        room.remote != null &&
        room.remote != _seen) {
      _seen = room.remote;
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
      if (!_disposed && room.isBroadcaster(this)) room.end('无法控制播放，房间已关闭');
    } finally {
      _moving = false;
      if (!_disposed && room.isBroadcaster(this)) _hostTick();
    }
  }

  void _hostTick() {
    final frame = current;
    if (frame != null) {
      if (_hostRevision != frame.revision) {
        _prepare(frame, frame.position);
      } else if (player is! CozyPlayer &&
          _seen != null &&
          (frame.position - _seen!.position).abs() > 3000) {
        // Other Player implementations have no transport callback.
        _prepare(frame, frame.position);
      }
    }
    final video = frame ?? _seen;
    if (video == null) return;
    final wait =
        frame == null ||
        !room.connected ||
        !room.guestFollowing ||
        room.guestReady != _round ||
        !_ready;
    if (wait) {
      if (!_holding) _resume = video.playing;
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
      position: !_landed ? _anchor : video.position,
      duration: video.duration,
      rate: video.rate,
      playing: !wait && video.playing,
      buffering: wait,
    );
    _seen = outgoing;
    room.publish(this, outgoing);
  }

  void _report() {
    if (!following) return;
    final waiting =
        _round == 0 ||
        _round != room.remote?.sync ||
        media() == null ||
        !_ready;
    final status = (_round, waiting);
    if (_reported == status) return;
    _reported = status;
    room.report(true, waiting, ready: waiting ? 0 : _round);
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
      final running = !preparing && frame.playing && !frame.buffering;
      if (!running && player.state.playing) await player.pause();
      if (!_valid(frame)) return;
      if (preparing) {
        // Claim the round before awaiting I/O. No heartbeat can issue another seek.
        _round = frame.sync;
        final at = frame.position.clamp(
          0,
          player.state.duration.inMilliseconds,
        );
        _startLanding(at);
        _report();
        if ((player.state.position.inMilliseconds - at).abs() > 120) {
          final position = Duration(milliseconds: at);
          if (player case final CozyPlayer local) {
            await local.seekLocal(position);
          } else {
            await player.seek(position);
          }
        }
        if (!_valid(frame)) return;
      }
      _report();
      // Correct small network drift gradually. Never seek to a moving target.
      final drift =
          frame.position +
          (room.delayMs * frame.rate).round() -
          player.state.position.inMilliseconds;
      final trim = running && drift.abs() > 600 ? drift.sign * .04 : 0.0;
      final rate = (frame.rate * (1 + trim)).clamp(.5, 3.0);
      if (player.state.rate != rate) await player.setRate(rate);
      if (_valid(frame) &&
          running &&
          !player.state.playing &&
          !player.state.completed) {
        await player.platform!.play();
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
    _disposed = true;
    room.removeListener(_changed);
    _check?.cancel();
    unawaited(_playing.cancel());
    unawaited(_buffering.cancel());
    if (player case final CozyPlayer local) {
      local.roomAllowsPlay = null;
      local.roomAllowsSeek = null;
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
