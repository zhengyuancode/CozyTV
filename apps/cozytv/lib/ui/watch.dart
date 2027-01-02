import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';

import '../engine/cozy_engine.dart';
import '../engine/models.dart';
import '../engine/room_source.dart';
import '../engine/cloud_media.dart';
import '../engine/quark_share.dart';
import '../engine/quark_vault.dart';
import '../engine/hls_preparer.dart';
import '../engine/media_probe.dart';
import 'cozy_player.dart';
import 'tv_navigation.dart';
import '../engine/watch_history.dart';
import '../engine/title_match.dart';
import 'quark_account.dart';
import '../engine/episode_match.dart';
import '../engine/dev_log.dart';
import 'buffering_indicator.dart';
import 'danmaku.dart';
import 'room_panel.dart';
import 'room_chat.dart';
import '../engine/watch_room.dart';
import 'room_playback.dart';

String qualityLabel(CozyHlsQuality quality) {
  final rate = '${(quality.bitrate / 1000000).toStringAsFixed(1)} Mbps';
  return quality.height > 0 ? '${quality.height}p · $rate' : rate;
}

String? previewWarning(Duration actual, Duration? source) {
  String clock(Duration time) {
    String two(int n) => n.toString().padLeft(2, '0');
    final hours = time.inHours > 0 ? '${time.inHours}:' : '';
    return '$hours${two(time.inMinutes % 60)}:${two(time.inSeconds % 60)}';
  }

  if (actual.inSeconds <= 0) return null;
  if (source != null) {
    if (source - actual <= const Duration(seconds: 5)) return null;
    return '分享预览仅 ${clock(actual)}，文件时长 ${clock(source)}';
  }
  if (actual > const Duration(seconds: 150)) return null;
  return '分享预览时长 ${clock(actual)}，可能只是片段';
}

// Never surface a signed URL or a local playback token in the fallback UI.
String quarkPlaybackIssue(String label, String error) {
  final http = RegExp(r'HTTP\s+(\d{3})').firstMatch(error)?[1];
  final reason = error.contains('14018')
      ? '接口不支持本次请求（14018）'
      : error.contains('21001')
      ? '文件不可用（21001）'
      : error.contains('短片段')
      ? '仍为短预览'
      : http != null
      ? '请求失败（HTTP $http）'
      : error.contains('超时')
      ? '读取超时'
      : error.contains('媒体') || error.contains('分片')
      ? '媒体校验失败'
      : '播放器未能打开视频';
  return '$label$reason';
}

class CozyWatch extends StatefulWidget {
  CozyWatch({
    super.key,
    required CozyEngine engine,
    required CozySource source,
    required this.video,
    this.sourceAction,
    this.roomStart,
    this.history,
    this.roomLookup,
    this.roomHost = false,
  }) : _roomSource = source,
       historySource = source,
       shareKey = '',
       sourceId = source.id,
       readDetail = (() => engine.detail(source, video.id)),
       resolvePlayback = ((episode) => engine.play(source, episode)),
       resumeEpisodeId = null,
       allowsAddress = null,
       resolvePreview = null,
       resolveOriginal = null,
       quark = null,
       autoPlaySingle = false,
       onUnavailable = null,
       onChangeSource = null;

  const CozyWatch.resolved({
    super.key,
    required this.video,
    this.sourceId = 'cloud',
    required this.readDetail,
    required this.resolvePlayback,
    this.resumeEpisodeId,
    this.history,
    this.historySource,
    this.shareKey = '',
    this.allowsAddress,
    this.resolvePreview,
    this.resolveOriginal,
    this.quark,
    this.autoPlaySingle = false,
    this.sourceAction,
    this.onUnavailable,
    this.onChangeSource,
  }) : _roomSource = null,
       roomStart = null,
       roomLookup = null,
       roomHost = false;

  final RoomLookup? roomLookup;
  final bool roomHost;
  final ({RoomSelection selection, int generation, RoomTarget target})?
  roomStart;

  // Resolved netdisk files are always private, even after a temporary save.
  final CozySource? _roomSource;

  final WatchEntry? history;
  final CozySource? historySource;
  final String shareKey;
  final String? resumeEpisodeId;
  final bool Function(Uri)? allowsAddress;
  final Future<CozyVideo> Function() readDetail;
  final Future<CozyPlayback> Function(CozyEpisode) resolvePlayback;
  final Future<CozyPlayback> Function(CozyEpisode)? resolvePreview;
  final Future<CozyPlayback> Function(CozyEpisode)? resolveOriginal;
  final ({CozyQuarkShare drive, QuarkShareFile Function(CozyEpisode) fileFor})?
  quark;
  final bool autoPlaySingle;
  final Widget? sourceAction;
  final void Function(Object)? onUnavailable;
  final VoidCallback? onChangeSource;
  final CozyVideo video;
  final String sourceId;
  @override
  State<CozyWatch> createState() => _CozyWatchState();
}

class _CozyWatchState extends State<CozyWatch> with WidgetsBindingObserver {
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state != AppLifecycleState.resumed) _record();
  }

  late final CozyPlayer _player;
  RoomPlayback? get _room => _danmaku.roomPlayback;
  late final VideoController _controller;
  final _scroll = ScrollController();
  final _videoKey = GlobalKey();
  Duration? _retryAt;
  CozyVideo? _detail;
  Timer? _checkpoint;
  StreamSubscription<bool>? _onPause;
  bool _recording = false;
  bool _roomWasActive = false;
  Map? _savedComments;
  void _record() {
    if (!_recording || _opening || _error != null || widget.roomStart != null) {
      return;
    }
    final source = widget.historySource;
    final episode = _currentEpisode;
    if (source == null || episode == null) return;
    final line = _detail?.lines
        .where((l) => l.episodes.contains(episode))
        .firstOrNull;
    if (line == null) return;
    final state = _player.state;
    final at = _player.programmePosition;
    final total = state.duration;
    if (total <= Duration.zero ||
        at < const Duration(seconds: 2) ||
        at > total + const Duration(seconds: 2)) {
      return;
    }
    if (_lastKind == CozyPlaybackKind.sharePreview &&
        (total.inMinutes < 4 ||
            previewWarning(total, _prepared?.media.sourceDuration) != null)) {
      return;
    }
    if (!_danmaku.loading) {
      final latest = _danmaku.snapshot();
      // Keep a previously selected episode if the provider was temporarily offline.
      if (_savedComments?['tracks'] case final List prior
          when prior.isNotEmpty && _danmaku.restoreFailed) {
        latest['tracks'] = prior;
      }
      _savedComments = latest;
    }
    final record = WatchEntry.capture(
      source: source,
      video: widget.video,
      share: widget.shareKey,
      line: line,
      episode: episode,
      position: at,
      duration: total,
      done: state.completed || total - at < const Duration(seconds: 2),
      comments: _savedComments,
    );
    unawaited(WatchHistory.change(add: record).catchError((Object _) => false));
  }

  String? _error;
  bool _proxyBlocked = false;
  String? _episode;
  bool _loading = true;
  bool _opening = false;
  String _status = '';
  final _probeClock = Stopwatch();
  int _bytesRead = 0;

  double? _requiredRate() {
    if (_probeClock.isRunning ||
        _rendition != '原画' ||
        _lastKind != CozyPlaybackKind.temporaryFile) {
      return null;
    }
    return cozyOriginalRate(
      _temporary?.originalBytes,
      _player.state.duration,
      _player.state.rate,
    );
  }

  Future<double?> _rate() async {
    if (!_probeClock.isRunning) return cozyCacheRate(_player);
    final ms = _probeClock.elapsedMilliseconds;
    if (ms < 100) return null;
    final rate = _bytesRead * 1000 / ms;
    _bytesRead = 0;
    _probeClock.reset();
    return rate;
  }

  CozyEpisode? _currentEpisode;
  Completer<void>? _ready;
  final _probe = CozyHlsPreparer();
  CozyPreparedPlayback? _prepared;
  final _danmaku = CozyDanmaku();
  List<CozyHlsQuality> _qualities = const [];
  int? _bitrate;
  bool _previewOnly = false;
  bool _reconnected = false;
  String? _rendition;
  Map<String, Uri> _choices = const {};

  final _matches = <CozyEpisode, CozyEpisodeMatch>{};
  CozyEpisodeMatch _match(CozyEpisode episode, CozyLine line) =>
      _matches.putIfAbsent(
        episode,
        () => CozyEpisodeMatch.parse(
          episode.name,
          title: widget.video.title,
          line: line.episodeContext,
        ),
      );

  bool get _sourceLocked =>
      _room?.sourceLocked == true ||
      (watchRoom.connected &&
          !watchRoom.host &&
          widget.roomStart?.generation == watchRoom.generation);

  Iterable<CozyEpisode> get _alternates sync* {
    if (_sourceLocked) return;
    final current = _currentEpisode;
    if (current == null || widget.resolvePreview != null) return;
    final lines = _detail?.lines ?? const <CozyLine>[];
    final active = lines.where((l) => l.episodes.contains(current)).firstOrNull;
    if (active == null) return;
    final key = _match(current, active);
    if (key.unsafe) return;
    for (final line in lines) {
      if (line == active) continue;
      final matches = line.episodes.where((e) {
        final other = _match(e, line);
        if (key.number == null) {
          return !other.unsafe &&
              key.season == other.season &&
              e.name == current.name;
        }
        return key.sameEpisode(other);
      });
      if (matches.length == 1 && matches.single.url != current.url) {
        yield matches.single;
      }
    }
  }

  void _switchLine(CozyEpisode episode) {
    _play(
      episode,
      retryAt: _error == null ? _player.programmePosition : _retryAt,
    );
  }

  void _switchRendition(String name) {
    _play(
      _currentEpisode!,
      rendition: name,
      previewOnly: _lastKind == CozyPlaybackKind.sharePreview ? true : null,
      switching: _error == null,
      retryAt: _error == null ? null : _retryAt,
    );
  }

  QuarkTemporaryDrive? _temporary;
  bool _transferring = false;
  String? _transferDetails;
  bool _tryingFull = false;
  bool get _preparingFull => _transferring || _tryingFull;
  bool _canPreview = false;

  CozyEpisode? _queuedEpisode;
  Future<void>? _cleaning;
  CozyPlayback? _savedMedia;
  bool _offered = false;
  StreamSubscription<bool>? _completion;
  StreamSubscription<bool>? _finished;
  bool _ended = false;
  OverlayEntry? _prompt;
  StreamSubscription<Duration>? _previewDuration;

  Future<void> _releaseTemporary() async {
    final drive = _temporary;
    _temporary = null;
    _savedMedia = null;
    if (drive != null) _cleaning = drive.close(cleanAfterPlayback: true);
    await _cleaning;
  }

  void _watchPreview(CozyPlayback media) {
    if (widget.quark == null ||
        media.kind != CozyPlaybackKind.sharePreview ||
        _previewOnly ||
        _offered) {
      return;
    }
    void check(Duration duration) {
      if (!mounted ||
          _offered ||
          _opening ||
          _error != null ||
          _prepared?.media != media ||
          previewWarning(duration, media.sourceDuration) == null) {
        return;
      }
      unawaited(_tryTransfer());
    }

    _previewDuration = _player.stream.duration.listen(check);
    check(_player.state.duration);
  }

  Future<void> _tryTransfer({
    bool manual = false,
    CozyPlayback? deferredPreview,
  }) async {
    final quark = widget.quark;
    final episode = _currentEpisode;
    if (!mounted ||
        quark == null ||
        episode == null ||
        _transferring ||
        _opening ||
        _checkingOriginal ||
        _temporary != null ||
        (!manual && _offered)) {
      return;
    }
    final session = quark.drive.session?.call();
    if (session == null || session.isEmpty) {
      ScaffoldMessenger.of(context)
          .showSnackBar(const SnackBar(content: Text('请在网盘账号中重新登录夸克，再打开分享')));
      return;
    }
    _offered = true;
    setState(() {
      _transferring = true;
      _transferDetails = null;
      _qualityNotice = null;
    });
    _danmaku.showMessage('正在准备完整视频…');
    final drive = quarkTemporaryDrive(session);
    var keep = false;
    final short =
        deferredPreview != null ||
        (_prepared?.media.kind == CozyPlaybackKind.sharePreview &&
            isQuarkExcerpt(
              _player.state.duration,
              _prepared?.media.sourceDuration,
            ));
    final previousWasFull =
        _prepared?.media.kind == CozyPlaybackKind.sharePreview &&
        _player.state.duration > Duration.zero &&
        previewWarning(
              _player.state.duration,
              _prepared?.media.sourceDuration,
            ) ==
            null;
    final hadPlayback =
        deferredPreview == null && _error == null && !_player.state.completed;
    var declined = false;
    bool active() =>
        mounted &&
        _queuedEpisode == null &&
        episode == _currentEpisode &&
        quark.drive.session?.call() == session;
    try {
      if (!await authorizeQuarkTransfer(
            context,
            drive,
            manual: manual,
            active: active,
          ) ||
          !active()) {
        declined = true;
        return;
      }
      await _cleaning;
      if (!active()) return;
      _temporary = drive;
      final media = await drive.playback(quark.drive, quark.fileFor(episode));
      if (!mounted ||
          _queuedEpisode != null ||
          episode != _currentEpisode ||
          !identical(_temporary, drive)) {
        return;
      }
      keep = true;
      _tryingFull = true;
      final playing = hadPlayback && !_player.state.completed;
      final previousLabel = _rendition;
      final paused = playing && !_player.state.playing;
      final resume = playing ? _player.programmePosition : _retryAt;
      _savedMedia = media;
      _rendition = null;
      _transferring = false;
      await _play(
        episode,
        switching: playing,
        retryAt: resume,
        previewOnly: false,
        resolvedMedia: media,
      );
      bool failed() =>
          mounted &&
          episode == _currentEpisode &&
          identical(_temporary, drive) &&
          _error != null;
      // Keep the first playback failure. The projection API is optional
      // and its own failure must not hide the cause on the primary route.
      final reasons = <String>[];
      void remember(String label) {
        if (failed()) reasons.add(quarkPlaybackIssue(label, _error!));
      }

      // If any rendition gets 412, renew once, then use only the new
      // rendition URLs. The previous loopback endpoints have been closed.
      final attempted = <String?>{};
      var renewed = false;
      while (failed()) {
        remember(_rendition ?? '首选画质');
        attempted.add(_rendition);
        if (!renewed && quarkMediaExpired(_error!)) {
          renewed = true;
          await _play(
            episode,
            retryAt: resume,
            switching: playing,
            pauseAfterOpen: paused,
            reconnect: true,
          );
          continue;
        }
        final current = _savedMedia;
        final alternative = current?.renditions.keys
            .where((label) => !attempted.contains(label))
            .firstOrNull;
        if (alternative == null || current == null) break;
        attempted.add(alternative);
        await _play(
          episode,
          retryAt: resume,
          switching: playing,
          pauseAfterOpen: paused,
          resolvedMedia: current,
          rendition: alternative,
        );
      }
      if (failed() && drive.canTryProject) {
        _rendition = null;
        await _play(
          episode,
          retryAt: resume,
          switching: playing,
          pauseAfterOpen: paused,
          projectOnly: true,
        );
        remember('备用转码');
      }
      if (failed()) {
        keep = false;
        _temporary = null;
        _savedMedia = null;
        if (playing && previousWasFull && manual) {
          await _play(
            episode,
            switching: true,
            retryAt: resume,
            previewOnly: true,
            pauseAfterOpen: paused,
            rendition: previousLabel,
          );
          if (active() && _error == null) {
            setState(() => _qualityNotice = '已保留当前画质');
          }
        } else {
          _fullUnavailable(reasons.toSet().join(' · '), short);
        }
      }
    } catch (error) {
      if (!active()) return;
      final reason =
          error is QuarkShareError ||
              error is QuarkLoginRequired ||
              error is QuarkVaultLocked
          ? error.toString()
          : '暂时无法连接夸克，请稍后重试';
      if (short || !hadPlayback) {
        await _player.stop();
        await _prepared?.close();
        _prepared = null;
        if (active()) _fullUnavailable(reason, short);
      } else {
        setState(() => _qualityNotice = reason);
      }
    } finally {
      if (!keep) {
        if (identical(_temporary, drive)) _temporary = null;
        _cleaning = drive.close(cleanAfterPlayback: true);
        await _cleaning;
      }
      if (mounted) {
        _danmaku.showMessage(null);
        final next = _queuedEpisode;
        setState(() {
          _tryingFull = false;
          _transferring = false;
          _queuedEpisode = null;
        });
        if (next != null) {
          unawaited(_play(next));
        } else if (active() && declined && deferredPreview != null) {
          unawaited(
            _play(episode, resolvedMedia: deferredPreview, previewOnly: true),
          );
        }
      }
    }
  }

  void _fullUnavailable(String details, bool short) {
    setState(() {
      _choices = const {};
      _lastKind = null;
      _rendition = null;
      _canPreview = short;
      _transferDetails = details;
      _error = details.contains('钥匙串')
          ? details
          : details.contains('登录')
          ? '请重新登录夸克后重试'
          : '此线路暂时无法播放完整视频，请重试或换线';
    });
  }

  CozyPlaybackKind? _lastKind;
  bool _checkingOriginal = false;
  bool get _canToggleOriginal =>
      widget.resolvePreview != null &&
      _lastKind != null &&
      _lastKind != CozyPlaybackKind.temporaryFile &&
      _prepared?.media.originalIssueCode != 23018;
  String? _qualityNotice;

  Future<void> _changeCloudQuality() async {
    final episode = _currentEpisode;
    if (episode == null || _opening || _checkingOriginal || _transferring) {
      return;
    }
    final toPreview = _lastKind == CozyPlaybackKind.originalFile;
    final check = widget.resolveOriginal;
    if (toPreview || check == null || _error != null) {
      return _play(
        episode,
        previewOnly: toPreview,
        switching: _error == null,
        retryAt: _error == null ? null : _retryAt,
      );
    }
    // Keep the current preview playing until a verified original is ready.
    final previous = _prepared;
    bool active() =>
        mounted &&
        !_opening &&
        _error == null &&
        episode == _currentEpisode &&
        identical(previous, _prepared);
    setState(() => _checkingOriginal = true);
    CozyPlayback verified;
    try {
      verified = await check(episode).timeout(const Duration(seconds: 45));
    } catch (error) {
      if (mounted && active()) {
        final reason = error is QuarkShareError || error is QuarkLoginRequired
            ? error.toString()
            : '原文件暂不可用';
        setState(() => _qualityNotice = '$reason，继续播放预览');
        ScaffoldMessenger.of(context)
            .showSnackBar(SnackBar(content: Text(_qualityNotice!)));
      }
      return;
    } finally {
      if (mounted) setState(() => _checkingOriginal = false);
    }
    if (active()) {
      await _play(
        episode,
        switching: true,
        previewOnly: false,
        resolvedMedia: verified,
      );
    }
  }

  void _enableRoom() {
    if (_room != null) return;
    _danmaku.roomPlayback = RoomPlayback(
      _player,
      () {
        final ep = _currentEpisode;
        if (ep == null || _opening || _error != null || _transferring) {
          return null;
        }
        final line = _danmaku.lines
            .where((l) => l.episodes.contains(ep))
            .firstOrNull;
        return (
          id: ep,
          title: widget.video.title,
          match: line == null
              ? CozyEpisodeMatch.parse(ep.name)
              : _match(ep, line),
        );
      },
      lookup: widget.roomLookup,
      settings: _danmaku.settings,
      target: () {
        final ep = _currentEpisode!;
        final line = _danmaku.lines
            .where((l) => l.episodes.contains(ep))
            .firstOrNull;
        return line == null
            ? null
            : roomTarget(widget._roomSource!, widget.video, line, ep);
      },
      switchEpisode: _switchRoomEpisode,
    );
  }

  Future<bool> _switchRoomEpisode(RoomFrame frame) async {
    final target = frame.target;
    if (!mounted || _opening || target == null || _detail == null) return false;
    final episode = roomEpisode(
      widget._roomSource!,
      widget.video,
      _detail!,
      target,
    );
    if (episode == null) {
      _notifyMismatch();
      return false;
    }
    return _playRoom(episode, target, watchRoom.generation);
  }

  void _notifyMismatch() {
    if (!mounted) return;
    watchRoom.report(false, false, mismatch: true);
    ScaffoldMessenger.of(context)
        .showSnackBar(const SnackBar(content: Text(roomMismatch)));
  }

  void _notifyUnavailable() {
    if (!mounted) return;
    watchRoom.report(false, false, unavailable: true);
  }

  void _onRoomStateChanged() {
    if (!mounted) return;
    final active = watchRoom.active;
    if (_roomWasActive &&
        !active &&
        watchRoom.notice != null &&
        !watchRoom.panelOpen) {
      final notice = watchRoom.notice!;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted || watchRoom.active) return;
        if (ModalRoute.of(context)?.isCurrent == true) {
          ScaffoldMessenger.of(context)
              .showSnackBar(SnackBar(content: Text(notice)));
        }
      });
    }
    _roomWasActive = active;
    if (watchRoom.host || !watchRoom.hostSelecting || !watchRoom.active) {
      return;
    }
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (!mounted ||
          watchRoom.host ||
          !watchRoom.hostSelecting ||
          !watchRoom.active) {
        return;
      }
      final navigator = Navigator.of(context);
      if (!navigator.canPop()) return;
      // The host went back to select. Return the guest to the home lobby even
      // if a dialog/panel is open on top of the watch page: a one-shot pop
      // would otherwise leave the guest stranded on the video.
      if (ModalRoute.of(context)?.isCurrent == true) {
        navigator.pop();
      } else {
        navigator.popUntil((route) => route.isFirst);
      }
    });
  }

  Future<bool> _playRoom(
    CozyEpisode episode,
    RoomTarget target,
    int generation,
  ) async {
    bool valid() =>
        mounted &&
        watchRoom.connected &&
        watchRoom.generation == generation &&
        watchRoom.remote?.target == target;
    if (!valid() || _opening) return false;
    await _play(
      episode,
      retryAt: Duration(milliseconds: watchRoom.remote!.position),
      pauseAfterOpen: true,
      allowFallback: false,
      roomValid: valid,
    );
    if (!valid()) return false;
    if (_error != null) {
      if (_error!.contains(roomMismatch)) {
        _notifyMismatch();
      } else {
        _notifyUnavailable();
      }
      return false;
    }
    if (_room == null || _room!.mismatch != null) {
      _notifyMismatch();
      return false;
    }
    return true;
  }

  void _disableRoom() {
    final previous = _room;
    if (previous == null) return;
    _danmaku.roomPlayback = null;
    previous.unfollow();
    previous.dispose();
  }

  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addObserver(this);
    _player = CozyPlayer(
      onFailure: (error) {
        devLog('player', 'failure: $error');
        if (_opening) {
          final ready = _ready;
          if (ready != null && !ready.isCompleted) {
            ready.completeError(StateError(error));
          }
          return;
        }
        if (!mounted || _error != null || _currentEpisode == null) return;
        if (!_reconnected &&
            (cozyNetworkReadFailure(error) ||
                (_temporary != null && quarkMediaExpired(error)))) {
          unawaited(
            _play(
              _currentEpisode!,
              retryAt: _player.retryPosition,
              bitrate: _bitrate,
              rendition: _rendition,
              reconnect: true,
            ),
          );
          return;
        }
        _record();
        _danmaku.showMessage('播放中断，请切换剧集或退出全屏重试');
        _retryAt = _player.retryPosition;
        final blocked = cozyProxyBlocked(error);
        setState(() {
          _proxyBlocked = blocked;
          _error = cozyNetworkReadFailure(error)
              ? '网络读取中断，请重试或切换线路'
              : blocked
              ? '播放中断：片源拒绝了当前网络，可能限制代理或 VPN，请关闭 VPN 后重试（${cozyPlaybackReason(error)}）'
              : '播放失败：${cozyPlaybackReason(error)}';
        });
        unawaited(_player.stop());
      },
    );
    _controller = VideoController(_player);
    _checkpoint = Timer.periodic(const Duration(seconds: 12), (_) {
      if (_player.state.playing) _record();
    });
    _onPause = _player.stream.playing.listen((playing) {
      if (!playing) _record();
    });
    if (widget.quark != null) {
      _completion = _player.stream.completed.listen((done) {
        if (done &&
            mounted &&
            !_opening &&
            _lastKind == CozyPlaybackKind.temporaryFile) {
          setState(() {
            _choices = const {};
            _rendition = null;
            _offered = false;
            _lastKind = null;
          });
          unawaited(_releaseTemporary());
        }
      });
    }
    _finished = _player.cozyCompleted.listen((done) {
      if (!mounted || done == _ended) return;
      setState(() => _ended = done);
      if (done) {
        _showPrompt();
      } else {
        _hidePrompt();
      }
    });
    _danmaku.selectEpisode = (episode) => _play(episode);
    _roomWasActive = watchRoom.active;
    watchRoom.addListener(_onRoomStateChanged);
    if (widget.roomHost &&
        widget._roomSource != null &&
        watchRoom.active &&
        watchRoom.host) {
      _enableRoom();
      final room = _room;
      if (room != null) watchRoom.attachBroadcaster(room);
    }
    _danmaku.qualities = () => [
      if (!_opening && !_transferring && _currentEpisode != null) ...[
        if (widget.quark != null && _lastKind == CozyPlaybackKind.sharePreview)
          (
            label: '临时转存播放',
            selected: false,
            choose: () => _tryTransfer(manual: true),
          ),
        if (_canToggleOriginal)
          (
            label: _lastKind == CozyPlaybackKind.originalFile
                ? '切到分享预览'
                : '尝试原文件',
            selected: false,
            choose: _changeCloudQuality,
          ),
        for (final other in _alternates)
          (
            label: '同集线路 · ${other.flag}',
            selected: false,
            choose: () => _switchLine(other),
          ),
        if (_choices.length > 1)
          for (final key in _choices.keys)
            (
              label: key,
              selected: key == _rendition,
              choose: () => _switchRendition(key),
            ),
        if (_qualities.length > 1)
          for (final q in _qualities)
            (
              label: qualityLabel(q),
              selected: q.bitrate == (_bitrate ?? _qualities.first.bitrate),
              choose: () {
                _play(_currentEpisode!, bitrate: q.bitrate, switching: true);
              },
            ),
      ],
    ];
    _load();
  }

  Future<void> _load() async {
    setState(() {
      _loading = true;
      _error = null;
      _proxyBlocked = false;
    });
    try {
      final start = widget.roomStart;
      final detail = start?.selection.detail ?? await widget.readDetail();
      if (!mounted) return;
      _matches.clear();
      _danmaku.lines = detail.lines;
      setState(() => _detail = detail);
      if (start != null) {
        WidgetsBinding.instance.addPostFrameCallback((_) async {
          if (await _playRoom(
            start.selection.episode,
            start.target,
            start.generation,
          )) {
            if (!mounted || watchRoom.generation != start.generation) return;
            _room?.follow();
            setState(() {});
          }
        });
        return;
      }
      final saved = widget.history;
      if (saved != null) {
        if (widget.shareKey.isEmpty &&
            !cozyTitleMatches(saved.title, detail.title)) {
          throw const FormatException('原影片信息已变更，请重新搜索');
        }
        final target = saved.resolve(detail.lines);
        if (target == null) {
          ScaffoldMessenger.of(context)
              .showSnackBar(const SnackBar(content: Text('原线路或剧集已变更，请重新选择')));
          return;
        }
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _currentEpisode == null) {
            _savedComments = saved.comments;
            _play(
              target,
              retryAt: saved.finished ? null : saved.position,
              restore: saved.comments,
            );
          }
        });
        return;
      }
      final resume = widget.resumeEpisodeId;

      final episode = resume != null
          ? detail.lines
                .expand((l) => l.episodes)
                .where((e) => e.playId == resume)
                .firstOrNull
          : widget.autoPlaySingle &&
                detail.lines.length == 1 &&
                detail.lines.single.episodes.length == 1
          ? detail.lines.single.episodes.single
          : null;
      if (episode != null && _currentEpisode == null) {
        WidgetsBinding.instance.addPostFrameCallback((_) {
          if (mounted && _currentEpisode == null) _play(episode);
        });
      }
    } catch (e) {
      if (mounted) {
        widget.onUnavailable?.call(e);
        final message = e is FormatException ? e.message : e.toString();
        setState(() {
          _proxyBlocked = cozyProxyBlocked(message);
          _error = _proxyBlocked
              ? '加载详情失败：片源拒绝了当前网络，可能限制代理或 VPN，请关闭 VPN 后重试（$message）'
              : '加载详情失败：${cozyPlaybackReason(message)}';
        });
      }
    } finally {
      if (mounted) setState(() => _loading = false);
    }
  }

  Future<void> _play(
    CozyEpisode episode, {
    int? bitrate,
    bool switching = false,
    Duration? retryAt,
    bool? previewOnly,
    Map? restore,
    bool reconnect = false,
    bool allowFallback = true,
    String? rendition,
    CozyPlayback? resolvedMedia,
    bool projectOnly = false,
    bool? pauseAfterOpen,
    bool Function()? roomValid,
  }) async {
    if (_opening) return;
    // Guard stale menus and automatic fallbacks as well as direct taps.
    if (_sourceLocked && roomValid == null && episode != _currentEpisode) {
      return;
    }
    if (_transferring) {
      if (episode != _currentEpisode) {
        setState(() => _queuedEpisode = episode);
        unawaited(_releaseTemporary());
      }
      return;
    }
    unawaited(_previewDuration?.cancel());
    _previewDuration = null;
    final eligible =
        allowsRoomEpisode(widget._roomSource, episode) &&
        !_danmaku.lines.any(
          (line) =>
              line.episodes.contains(episode) && isCloudLineName(line.name),
        );
    if (!eligible) _disableRoom();
    final changed = episode != _currentEpisode;
    _record();
    _recording = false;
    if (changed) _savedComments = restore;
    if (changed || (!_preparingFull && _error != null && _temporary == null)) {
      _offered = false;
      _transferDetails = null;
      _canPreview = false;
    }
    final saved = !changed ? _temporary : null;
    if (_scroll.hasClients && _scroll.offset > 0) {
      unawaited(
        _scroll.animateTo(
          0,
          duration: const Duration(milliseconds: 280),
          curve: Curves.easeOut,
        ),
      );
    }
    _qualityNotice = null;
    _reconnected = reconnect;
    if (episode != _currentEpisode) {
      _lastKind = null;
      _choices = const {};
      _rendition = null;
    }
    if (previewOnly != null && previewOnly != _previewOnly) _rendition = null;
    _rendition = rendition ?? _rendition;
    _previewOnly = previewOnly ?? (episode == _currentEpisode && _previewOnly);
    final quark = widget.quark;
    Future<CozyPlayback> resolve(CozyEpisode e) async {
      if (saved != null && quark != null) {
        if (switching && !reconnect && !projectOnly && _savedMedia != null) {
          return _savedMedia!;
        }
        _savedMedia = null;
        final refreshed = await saved.playback(
          quark.drive,
          quark.fileFor(e),
          projectOnly: projectOnly,
        );
        if (identical(saved, _temporary)) _savedMedia = refreshed;
        return refreshed;
      }
      return _previewOnly && widget.resolvePreview != null
          ? widget.resolvePreview!(e)
          : widget.resolvePlayback(e);
    }

    final resume = retryAt ?? (switching ? _player.programmePosition : null);
    _player.resetSeek();
    _retryAt = resume;
    final keepPaused = pauseAfterOpen ?? (switching && !_player.state.playing);
    _danmaku.selected = episode;
    _bytesRead = 0;
    _probeClock
      ..reset()
      ..start();
    _danmaku.sampleRate = _rate;
    _danmaku.requiredRate = _requiredRate;
    _danmaku.showOpening();
    if (changed) {
      final index = _danmaku.lines.indexWhere(
        (l) => l.episodes.contains(episode),
      );
      _danmaku.reset(
        widget.video.title,
        episode.name,
        year: widget.video.year,
        line: index < 0 ? '' : _danmaku.lines[index].episodeContext,
        scope:
            '${widget.sourceId}|${widget.video.id}|${episode.flag}|$index|${episode.url.scheme == "cozycloud" ? episode.playId : ""}',
      );
    }
    setState(() {
      _opening = true;
      _error = null;
      _proxyBlocked = false;
      _ended = false;
      _currentEpisode = episode;
      _episode = episode.url.toString();
      _status = projectOnly
          ? '正在检查备用转码…'
          : reconnect
          ? '网络读取中断，正在重新连接…'
          : '正在检查清单和视频分片…';
      if (!switching) _qualities = const [];
      _bitrate = bitrate;
    });
    _room?.prepareOpen(play: !keepPaused, start: resume);
    StreamSubscription<Duration>? position;
    var offerOnError = false;
    CozyPlayback? deferredPreview;
    try {
      await _player.stop();
      if (changed) await _releaseTemporary();
      if (!mounted) return;
      await _prepared?.close();
      _prepared = null;
      final original =
          resolvedMedia ??
          await resolve(episode).timeout(const Duration(seconds: 45));
      if (!mounted) return;
      _choices = original.renditions;
      if (!_choices.containsKey(_rendition)) {
        _rendition =
            _choices.entries
                .where((e) => e.value == original.url)
                .firstOrNull
                ?.key ??
            _choices.keys.firstOrNull;
      }
      final playback = original.rendition(_rendition);
      final shareable =
          eligible && allowsRoomMedia(original) && allowsRoomMedia(playback);
      if ((_sourceLocked && !shareable) ||
          (roomValid != null && (!shareable || !roomValid()))) {
        throw const FormatException(roomMismatch);
      }
      if (!shareable) _disableRoom();
      _lastKind = playback.kind;
      if (quark != null &&
          !_previewOnly &&
          !_offered &&
          playback.kind == CozyPlaybackKind.sharePreview &&
          quark.drive.session?.call()?.isNotEmpty == true &&
          isQuarkExcerpt(playback.previewDuration, playback.sourceDuration)) {
        // Don't start a known trailer, then tear it down a second later.
        deferredPreview = playback;
        offerOnError = true;
        return;
      }
      CozyPreparedPlayback prepared;
      try {
        // The Quark resolver already checked the signed URL, byte range,
        // file signature and size before returning the original.
        prepared =
            (playback.kind == CozyPlaybackKind.originalFile &&
                    widget.resolveOriginal != null) ||
                (playback.kind == CozyPlaybackKind.temporaryFile &&
                    _rendition == '原画')
            ? CozyPreparedPlayback(playback)
            : await _probe.prepare(
                playback,
                allowsAddress: widget.allowsAddress,
                bitrate: bitrate,
                onBytes: (n) => _bytesRead += n,
                // Keep other options visible even if this rendition is unavailable.
                onQualities: (options) {
                  if (mounted) setState(() => _qualities = options);
                },
              );
      } on TimeoutException {
        if (widget.allowsAddress != null) rethrow;
        // Discovery still requires a successful sample. During playback, let
        // the native player try the stream even if the small probe timed out.
        prepared = CozyPreparedPlayback(playback, qualities: _qualities);
      } finally {
        _probeClock.stop();
      }
      if (!mounted) {
        await prepared.close();
        return;
      }
      final enableRoom = shareable && allowsRoomMedia(prepared.media);
      if ((_sourceLocked && !enableRoom) ||
          (roomValid != null && (!enableRoom || !roomValid()))) {
        await prepared.close();
        throw const FormatException(roomMismatch);
      }
      if (!enableRoom) _disableRoom();
      _prepared = prepared;
      _bitrate = prepared.fallbackBitrate ?? bitrate;
      final localOriginal =
          _rendition == '原画' &&
          playback.kind == CozyPlaybackKind.temporaryFile &&
          prepared.media.url.host == '127.0.0.1';
      await _player.configureOriginalBuffer(localOriginal);
      final native = _player.platform;
      if (native is NativePlayer) {
        await native.setProperty(
          'options/hls-bitrate',
          _bitrate?.toString() ?? 'max',
        );
      }
      if (!mounted) return;
      if (roomValid != null && !roomValid()) {
        throw const FormatException('房间已关闭或房主已换集');
      }
      setState(() {
        _status = '正在加载视频…';
        _qualities = prepared.qualities;
      });
      final ready = _ready = Completer<void>();
      var opened = false;
      // A paused player at 00:00 cannot emit positive progress until the
      // room starts. Wait for metadata instead, then let the room check readiness.
      final roomLoad =
          roomValid != null ||
          _room?.hosting == true ||
          _room?.following == true;
      final clock = roomLoad
          ? _player.stream.duration
          : _player.stream.position;
      position = clock.listen((value) {
        if (opened && value > Duration.zero && !ready.isCompleted) {
          ready.complete();
        }
      });
      final open = _player
          .open(
            Media(
              prepared.media.url.toString(),
              httpHeaders: prepared.media.headers,
              // The follower seeks once after metadata arrives. Supplying
              // Media.start too races that seek on a slow history resume.
              start: roomValid == null ? resume : null,
            ),
            play: !roomLoad,
          )
          .timeout(const Duration(seconds: 60))
          .then((_) {
            opened = true;
            if (roomLoad &&
                _player.state.duration > Duration.zero &&
                !ready.isCompleted) {
              ready.complete();
            }
          });
      await Future.wait<void>([
        open,
        ready.future.timeout(const Duration(seconds: 90)),
      ], eagerError: true);
      if (!mounted) return;
      if (playback.kind == CozyPlaybackKind.temporaryFile &&
          isQuarkExcerpt(_player.state.duration, playback.sourceDuration)) {
        throw const QuarkShareError('转存后的画质仍只返回短片段');
      }
      _recording = true;
      if (enableRoom) _enableRoom();
      unawaited(_danmaku.mediaReady(_player));
      if (keepPaused && !roomLoad) await _player.pause();
      if (!switching) {
        unawaited(
          _danmaku.load(
            restore: restore ?? _savedComments,
            supplied: playback.danmaku,
            inline: playback.inlineDanmaku,
          ),
        );
      }
    } catch (e) {
      if (mounted &&
          allowFallback &&
          !switching &&
          e is FormatException &&
          episode.flag == 'feifan') {
        final direct = _alternates
            .where((alt) => alt.flag == 'ffm3u8')
            .firstOrNull;
        if (direct != null) {
          _opening = false;
          return await _play(direct, retryAt: resume, allowFallback: false);
        }
      }
      if (mounted &&
          !reconnect &&
          roomValid == null &&
          !projectOnly &&
          (cozyNetworkReadFailure(e.toString()) ||
              e is CozyMediaConnectionFailure ||
              (saved != null &&
                  !_tryingFull &&
                  quarkMediaExpired(e.toString())))) {
        await position?.cancel();
        position = null;
        _ready = null;
        if (!mounted) return;
        _opening = false;
        return await _play(
          episode,
          bitrate: bitrate,
          reconnect: true,
          pauseAfterOpen: keepPaused,
          switching: switching,
          retryAt: resume,
          rendition: _rendition,
        );
      }
      if (mounted) {
        offerOnError =
            widget.quark != null &&
            !switching &&
            !_previewOnly &&
            !_offered &&
            _temporary == null &&
            e is! QuarkLoginRequired &&
            e is! QuarkShareUnavailable &&
            e is! TimeoutException &&
            !cozyNetworkReadFailure(e.toString());
        widget.onUnavailable?.call(e);
        final detail = e is FormatException ? e.message : e.toString();
        final blocked = cozyProxyBlocked(detail);
        setState(() {
          _proxyBlocked = blocked;
          _error = e is TimeoutException || cozyNetworkReadFailure(detail)
              ? (_sourceLocked ? '网络读取超时，请重试或请房主换线' : '网络读取超时，请重试或切换线路')
              : blocked
              ? '无法播放：片源拒绝了当前网络，可能限制代理或 VPN，请关闭 VPN 后重试（${cozyPlaybackReason(detail)}）'
              : '无法播放：${cozyPlaybackReason(detail)}';
        });
        await _player.stop();
        await _prepared?.close();
        _prepared = null;
      }
    } finally {
      await position?.cancel();
      _ready = null;
      if (mounted) {
        _danmaku.showMessage(
          _error == null || offerOnError || _preparingFull
              ? null
              : '加载失败，请切换剧集或退出全屏重试',
        );
        setState(() => _opening = false);
        if (offerOnError) {
          unawaited(_tryTransfer(deferredPreview: deferredPreview));
        } else if (_error == null &&
            _prepared != null &&
            _previewDuration == null) {
          _watchPreview(_prepared!.media);
        }
      }
    }
  }

  @override
  void dispose() {
    _record();
    _hidePrompt();
    _recording = false;
    WidgetsBinding.instance.removeObserver(this);
    _checkpoint?.cancel();
    unawaited(_onPause?.cancel());
    unawaited(_completion?.cancel());
    unawaited(_finished?.cancel());
    unawaited(_previewDuration?.cancel());
    _scroll.dispose();
    _probe.close();
    watchRoom.removeListener(_onRoomStateChanged);
    _room?.dispose();
    _danmaku.dispose();
    if (_ready case final ready? when !ready.isCompleted) {
      ready.completeError(StateError('播放已取消'));
    }
    final prepared = _prepared;
    unawaited(
      _player.dispose().whenComplete(() async {
        await _releaseTemporary();
        await prepared?.close();
      }),
    );
    super.dispose();
  }

  void _replay() {
    _hidePrompt();
    setState(() => _ended = false);
    unawaited(
      _player
          .seek(Duration.zero)
          .then((_) => _player.play())
          .catchError((Object _) {}),
    );
  }

  // The completion prompt has to live in the root overlay: the built-in
  // fullscreen player is a route of its own, so anything painted inside the
  // page (including the video area) is hidden while fullscreen is open.
  void _showPrompt() {
    if (_prompt != null || !mounted || !_ended) return;
    final overlay = Overlay.maybeOf(context, rootOverlay: true);
    if (overlay == null) return;
    _prompt = OverlayEntry(
      builder: (ctx) => Positioned.fill(
        child: Stack(
          children: [
            const Positioned.fill(
              child: IgnorePointer(child: ColoredBox(color: Color(0x66000000))),
            ),
            Center(child: _completionCard(ctx)),
          ],
        ),
      ),
    );
    overlay.insert(_prompt!);
  }

  void _hidePrompt() {
    _prompt?.remove();
    _prompt = null;
  }

  void _dismissPrompt() {
    _hidePrompt();
    if (mounted && _ended) setState(() => _ended = false);
  }

  Widget _completionCard(BuildContext context) {
    final guest = _sourceLocked;
    // A single film has no episode list, so only replay makes sense there.
    final canPick =
        _detail?.lines.any((line) => line.episodes.isNotEmpty) == true;
    return Material(
      color: const Color(0xe61a201e),
      borderRadius: BorderRadius.circular(18),
      child: Padding(
        padding: const EdgeInsets.symmetric(horizontal: 22, vertical: 18),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Icon(Icons.playlist_play, color: Colors.white70, size: 38),
            const SizedBox(height: 10),
            Text(
              canPick ? '本集播完' : '播放结束',
              style: const TextStyle(
                color: Colors.white,
                fontSize: 17,
                fontWeight: FontWeight.w600,
              ),
            ),
            const SizedBox(height: 16),
            if (guest)
              Text(
                canPick ? '等待房主选择下一集' : '等待房主继续播放',
                style: const TextStyle(color: Colors.white60, fontSize: 13),
              )
            else
              Wrap(
                spacing: 12,
                children: [
                  if (canPick)
                    FilledButton.icon(
                      onPressed: () => _danmaku.showEpisodes(context, _player),
                      icon: const Icon(Icons.skip_next),
                      label: const Text('选下一集'),
                    ),
                  OutlinedButton.icon(
                    onPressed: _replay,
                    icon: const Icon(Icons.replay),
                    label: const Text('重新播放'),
                  ),
                ],
              ),
            TextButton(
              onPressed: _dismissPrompt,
              child: const Text(
                '关闭',
                style: TextStyle(color: Colors.white54, fontSize: 12),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _episodePlaceholder(BuildContext context) {
    final hasEpisodes =
        _detail?.lines.any((line) => line.episodes.isNotEmpty) == true;
    final locked = _sourceLocked;
    final canPick = !locked && hasEpisodes;
    final text = locked
        ? '请等待房主选择剧集'
        : hasEpisodes
        ? '请选择剧集开始播放'
        : '此影片没有可用线路';
    return ColoredBox(
      color: const Color(0xff000000),
      child: InkWell(
        autofocus: canPick && isTv(context),
        onTap: canPick ? () => _danmaku.showEpisodes(context, _player) : null,
        child: Center(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            children: [
              const Icon(Icons.playlist_play, color: Colors.white70, size: 44),
              const SizedBox(height: 12),
              Text(
                text,
                style: const TextStyle(
                  color: Colors.white,
                  fontSize: 16,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (canPick) ...[
                const SizedBox(height: 6),
                Text(
                  isTv(context) ? '按确定键选择剧集' : '点击这里选择剧集',
                  style: const TextStyle(color: Colors.white60, fontSize: 13),
                ),
              ],
            ],
          ),
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) => Scaffold(
    appBar: AppBar(
      title: Text(widget.video.title),
      actions: [
        if (_room case final room?)
          ListenableBuilder(
            listenable: watchRoom,
            builder: (_, _) => watchRoom.active
                ? RoomButton(playback: room)
                : const SizedBox.shrink(),
          ),
        if (widget.sourceAction case final action?)
          ListenableBuilder(
            listenable: watchRoom,
            builder: (_, _) => _sourceLocked ? const SizedBox.shrink() : action,
          ),
      ],
    ),
    body: _loading
        ? const Center(child: CircularProgressIndicator())
        : ListenableBuilder(
            listenable: watchRoom,
            child: Center(
              key: _videoKey,
              child: ConstrainedBox(
                constraints: BoxConstraints(
                  maxWidth: 1100,
                  maxHeight: isTv(context)
                      ? MediaQuery.sizeOf(context).height * .67
                      : double.infinity,
                ),
                child: AspectRatio(
                  aspectRatio: 16 / 9,
                  child: Stack(
                    fit: StackFit.expand,
                    children: [
                      Video(
                        controller: _controller,
                        controls: (state) => _danmaku.controls(state, _player),
                      ),
                      if (_currentEpisode == null &&
                          _error == null &&
                          !_opening &&
                          widget.roomStart == null)
                        _episodePlaceholder(context),
                      if (_opening ||
                          _error != null ||
                          (_transferring && _prepared == null))
                        ColoredBox(
                          color: const Color(0xff000000),
                          child: Center(
                            child: Column(
                              mainAxisSize: MainAxisSize.min,
                              children: [
                                if (_opening || _preparingFull)
                                  CozyBufferingIndicator(
                                    sample: _rate,
                                    requiredRate: _requiredRate,
                                  )
                                else
                                  const Icon(Icons.error_outline, size: 40),
                                const SizedBox(height: 12),
                                Text(
                                  _preparingFull
                                      ? '正在准备完整视频…'
                                      : _opening
                                      ? _status
                                      : _sourceLocked
                                      ? '当前资源无法播放，请重试或请房主换线'
                                      : _proxyBlocked
                                      ? '该片源限制了代理或 VPN，关闭 VPN 后重试'
                                      : '当前资源无法播放，请重试或换源搜索',
                                ),
                              ],
                            ),
                          ),
                        ),
                    ],
                  ),
                ),
              ),
            ),
            builder: (context, video) {
              if (_room?.inRoom == true && _error == null) {
                return Padding(
                  padding: const EdgeInsets.fromLTRB(12, 4, 12, 8),
                  child: LayoutBuilder(
                    builder: (context, box) => Column(
                      children: [
                        SizedBox(
                          height: (box.maxWidth * 9 / 16).clamp(
                            0.0,
                            (box.maxHeight - 112).clamp(
                              0.0,
                              box.maxHeight * .58,
                            ),
                          ),
                          child: video,
                        ),
                        Expanded(child: RoomChat(room: watchRoom)),
                      ],
                    ),
                  ),
                );
              }
              return ListView(
                controller: _scroll,
                padding: const EdgeInsets.all(12),
                children: [
                  video!,
                  if (_currentEpisode != null)
                    Wrap(
                      spacing: 12,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (_prepared?.fallbackBitrate != null)
                          const Text('高码率线路不可用，已自动切换'),
                        if (_error == null && !_opening)
                          _danmaku.button(active: true),
                        if (_prepared?.media.kind ==
                            CozyPlaybackKind.sharePreview)
                          const Text('网盘分享预览')
                        else if (_prepared?.media.kind ==
                            CozyPlaybackKind.originalFile)
                          Text(switch (_rendition) {
                            '挂载原画' => '网盘 · 挂载原画',
                            _ => '网盘原文件',
                          }),
                        if (_lastKind == CozyPlaybackKind.temporaryFile) ...[
                          if (_temporary?.sourcePixels case final pixels?)
                            Text('源文件 $pixels'),
                          Text(
                            _temporary?.viaMount == true && _rendition == '原画'
                                ? '夸克 · 挂载原画'
                                : '夸克 · ${_rendition ?? "已转存"}',
                          ),
                        ],
                        if (_transferring && _prepared != null)
                          Text(
                            _queuedEpisode == null
                                ? '正在准备完整视频…'
                                : '正在切换到 ${_queuedEpisode!.name}…',
                          )
                        else if (widget.quark != null &&
                            !_opening &&
                            _lastKind == CozyPlaybackKind.sharePreview &&
                            _error == null)
                          TextButton(
                            onPressed: _checkingOriginal
                                ? null
                                : () => _tryTransfer(manual: true),
                            child: const Text('临时转存播放'),
                          ),
                        if (_canToggleOriginal && !_opening && !_transferring)
                          TextButton(
                            onPressed: _checkingOriginal
                                ? null
                                : _changeCloudQuality,
                            child: Text(
                              _checkingOriginal
                                  ? '正在检查原文件…'
                                  : _lastKind == CozyPlaybackKind.originalFile
                                  ? '切到分享预览'
                                  : '尝试原文件',
                            ),
                          ),
                        if (_error == null)
                          StreamBuilder<VideoParams>(
                            stream: _player.stream.videoParams,
                            initialData: _player.state.videoParams,
                            builder: (_, frame) {
                              final width = frame.data?.w;
                              final height = frame.data?.h;
                              return Text(
                                width != null &&
                                        height != null &&
                                        width > 0 &&
                                        height > 0
                                    ? '当前 $width × $height'
                                    : '清晰度',
                              );
                            },
                          ),
                        if (_alternates.isNotEmpty)
                          PopupMenuButton<CozyEpisode>(
                            enabled: !_opening,
                            onSelected: _switchLine,
                            itemBuilder: (_) => [
                              for (final item in _alternates)
                                PopupMenuItem(
                                  value: item,
                                  child: Text('${item.flag} · ${item.name}'),
                                ),
                            ],
                            child: const Text('同集换线'),
                          ),
                        if (_choices.length > 1)
                          PopupMenuButton<String>(
                            enabled: !_opening,
                            onSelected: _switchRendition,
                            itemBuilder: (_) => [
                              for (final name in _choices.keys)
                                CheckedPopupMenuItem(
                                  value: name,
                                  checked: name == _rendition,
                                  child: Text(name),
                                ),
                            ],
                            child: Text('画质 · ${_rendition ?? "选择"}'),
                          ),
                        if (_qualities.length > 1 &&
                            _player.platform is NativePlayer)
                          PopupMenuButton<int>(
                            tooltip: '切换清晰度',
                            enabled: !_opening,
                            onSelected: (rate) => _play(
                              _currentEpisode!,
                              bitrate: rate == 0 ? null : rate,
                              switching: _error == null,
                              previewOnly:
                                  widget.resolvePreview != null &&
                                  _lastKind == CozyPlaybackKind.sharePreview,
                              retryAt: _error == null ? null : _retryAt,
                            ),
                            itemBuilder: (_) => [
                              CheckedPopupMenuItem(
                                value: 0,
                                checked: _bitrate == null,
                                child: const Text('最高码率（默认）'),
                              ),
                              for (final quality in _qualities)
                                CheckedPopupMenuItem(
                                  value: quality.bitrate,
                                  checked: _bitrate == quality.bitrate,
                                  child: Text(qualityLabel(quality)),
                                ),
                            ],
                            child: const Padding(
                              padding: EdgeInsets.symmetric(
                                horizontal: 10,
                                vertical: 12,
                              ),
                              child: Text('切换清晰度'),
                            ),
                          )
                        else if (!_opening &&
                            _error == null &&
                            _choices.length < 2 &&
                            widget.resolvePreview == null)
                          const Text('当前线路仅提供一个版本'),
                      ],
                    ),
                  if (widget.quark != null &&
                      !_opening &&
                      !_transferring &&
                      (_error != null ||
                          _prepared?.media.originalIssue != null))
                    Wrap(
                      spacing: 12,
                      crossAxisAlignment: WrapCrossAlignment.center,
                      children: [
                        if (_prepared?.media case final media?
                            when _error == null &&
                                media.kind == CozyPlaybackKind.temporaryFile)
                          TextButton.icon(
                            icon: const Icon(Icons.info_outline, size: 17),
                            label: const Text('画质说明'),
                            onPressed: () => showDialog<void>(
                              context: context,
                              builder: (context) => AlertDialog(
                                title: const Text('当前播放画质'),
                                content: Text(
                                  [
                                    '转存已成功，正在播放${_rendition ?? "转码视频"}。',
                                    if (media.originalIssueCode == 23018)
                                      '${media.originalIssue}。此限制只影响原文件读取，重新转存同一文件不会提高画质。'
                                    else
                                      '原文件暂不可用，已选择可用转码。',
                                    if (_temporary?.mountFailed == true)
                                      '备用挂载未提供可用原文件。',
                                    if (_temporary?.deniedTiers
                                        case final tiers?)
                                      '夸克未开放$tiers。可尝试其他线路。',
                                  ].join('\n\n'),
                                ),
                                actions: [
                                  TextButton(
                                    onPressed: () => Navigator.pop(context),
                                    child: const Text('知道了'),
                                  ),
                                ],
                              ),
                            ),
                          ),
                        if (!_sourceLocked &&
                            _lastKind == CozyPlaybackKind.temporaryFile &&
                            widget.onChangeSource != null)
                          TextButton(
                            onPressed: widget.onChangeSource,
                            child: const Text('返回换线'),
                          ),
                      ],
                    ),
                  if (_prepared?.media case final media?
                      when media.kind == CozyPlaybackKind.sharePreview &&
                          _error == null &&
                          !_opening &&
                          !_preparingFull)
                    StreamBuilder<Duration>(
                      stream: _player.stream.duration,
                      initialData: _player.state.duration,
                      builder: (context, snapshot) {
                        final warning = previewWarning(
                          snapshot.data ?? Duration.zero,
                          media.sourceDuration,
                        );
                        final issue =
                            _qualityNotice ??
                            (media.originalIssueCode == 23018
                                ? '原画直连受限，当前播放分享预览'
                                : media.originalIssue);
                        if (warning == null && issue == null) {
                          return const SizedBox.shrink();
                        }
                        return Wrap(
                          spacing: 12,
                          crossAxisAlignment: WrapCrossAlignment.center,
                          children: [
                            Text(
                              [
                                if (warning != null) warning,
                                if (issue != null) issue,
                              ].join(' · '),
                            ),
                            if (!_sourceLocked && widget.onChangeSource != null)
                              TextButton(
                                onPressed: widget.onChangeSource,
                                child: const Text('返回换线'),
                              ),
                          ],
                        );
                      },
                    ),
                  if (_episode == null)
                    const Padding(
                      padding: EdgeInsets.symmetric(vertical: 12),
                      child: Text('选择下方剧集开始播放。'),
                    ),
                  if (_error != null && !_preparingFull)
                    Card(
                      child: Padding(
                        padding: const EdgeInsets.all(16),
                        child: SelectableText(_error!),
                      ),
                    ),
                  if (_error != null &&
                      !_preparingFull &&
                      _transferDetails != null)
                    ExpansionTile(
                      title: const Text('播放详情'),
                      children: [
                        Padding(
                          padding: const EdgeInsets.all(12),
                          child: SelectableText(_transferDetails!),
                        ),
                      ],
                    ),
                  if (_error != null &&
                      !_preparingFull &&
                      _currentEpisode != null)
                    Wrap(
                      spacing: 12,
                      children: [
                        TextButton(
                          onPressed: _opening
                              ? null
                              : () => _play(
                                  _currentEpisode!,
                                  bitrate: _bitrate,
                                  retryAt: _retryAt,
                                ),
                          child: Text(
                            (_retryAt ?? Duration.zero) > Duration.zero
                                ? '从上次位置重试'
                                : '重试播放',
                          ),
                        ),
                        if (_canPreview)
                          TextButton(
                            onPressed: () =>
                                _play(_currentEpisode!, previewOnly: true),
                            child: const Text('仅看预览'),
                          ),
                        if (widget.quark != null &&
                            _transferDetails == null &&
                            !_transferring &&
                            _temporary == null)
                          TextButton(
                            onPressed: _opening
                                ? null
                                : () => _tryTransfer(manual: true),
                            child: const Text('临时转存播放'),
                          ),
                        if ((_retryAt ?? Duration.zero) > Duration.zero)
                          TextButton(
                            onPressed: _opening
                                ? null
                                : () => _play(
                                    _currentEpisode!,
                                    bitrate: _bitrate,
                                  ),
                            child: const Text('从头播放'),
                          ),
                        if (!_sourceLocked)
                          TextButton(
                            onPressed: _opening
                                ? null
                                : widget.onChangeSource ??
                                      () => Navigator.pop(context, true),
                            child: Text(
                              widget.onChangeSource == null ? '换源搜索' : '返回换线',
                            ),
                          ),
                      ],
                    ),
                  if (_detail == null)
                    Wrap(
                      children: [
                        TextButton(onPressed: _load, child: const Text('重试详情')),
                        if (widget.onChangeSource case final changeSource?
                            when !_sourceLocked)
                          TextButton(
                            onPressed: changeSource,
                            child: const Text('返回并换源'),
                          ),
                      ],
                    ),
                  if (_detail != null) ...[
                    Padding(
                      padding: const EdgeInsets.symmetric(vertical: 16),
                      child: Text(
                        _detail!.description.isEmpty
                            ? '暂无简介'
                            : _detail!.description,
                      ),
                    ),
                    if (_detail!.lines.isEmpty) const Text('此影片没有可用线路。请切换内容源。'),
                    if (_sourceLocked)
                      const Text('选集与线路由房主控制')
                    else if (isTv(context) && _detail!.lines.isNotEmpty)
                      OutlinedButton.icon(
                        onPressed: _opening
                            ? null
                            : () => _danmaku.showEpisodes(context, _player),
                        icon: const Icon(Icons.video_library_outlined),
                        label: const Text('选集与线路'),
                      )
                    else
                      for (final line in _detail!.lines) ...[
                        Padding(
                          padding: const EdgeInsets.symmetric(vertical: 12),
                          child: Text(
                            line.name,
                            style: Theme.of(context).textTheme.titleMedium,
                          ),
                        ),
                        Wrap(
                          spacing: 8,
                          runSpacing: 8,
                          children: line.episodes
                              .map(
                                (e) => ChoiceChip(
                                  label: Text(e.name),
                                  selected: _episode == e.url.toString(),
                                  onSelected: _opening ? null : (_) => _play(e),
                                ),
                              )
                              .toList(),
                        ),
                      ],
                  ],
                ],
              );
            },
          ),
  );
}
