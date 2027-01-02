import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'app_update.dart';
import 'danmaku_style.dart';
import 'dev_log.dart';
import 'room_link.dart';
import 'room_source.dart';

enum RoomPhase {
  idle,
  starting,
  inviting,
  checking,
  approval,
  waiting,
  connected,
}

typedef RoomMessage = ({bool mine, String text});

bool _clean(String s, int maxLength) =>
    s.trim().isNotEmpty &&
    s.length <= maxLength &&
    !s.contains(RegExp(r'[\x00-\x1f\x7f\u202a-\u202e\u2066-\u2069]'));

const _sourcesCapability = 'room-sources-v1';
const _maxRoomSourceKeys = 400;
const _sourceChunkSize = 40;

// The exact build a room requires on both ends. A mismatch is refused during
// the pairing handshake, so a peer on another build cannot join a room and then
// behave unpredictably (different sync protocol, different UI).
const _appInfo = [cozyAppVersion, cozyAppBuild];

String _appLabel(String? version, int? build) => version == null
    ? '未知版本'
    : build == null
    ? version
    : '$version（Build $build）';

({String version, int build})? _parseAppInfo(Object? value) {
  if (value is List &&
      value.length == 2 &&
      value[0] is String &&
      (value[0] as String).length <= 24 &&
      value[1] is int &&
      value[1] >= 0 &&
      value[1] <= 2147483647) {
    return (version: value[0] as String, build: value[1] as int);
  }
  return null;
}
final _roomSourceKeyPattern = RegExp(r'^[a-f0-9]{64}$');

String publicRoomTitle(String title) {
  final text = title.trim();
  if (!_clean(text, 100) ||
      text.contains(
        RegExp(r'[/\\?=&]|\.(mkv|mp4|m3u8|mov|avi)$', caseSensitive: false),
      )) {
    return '网盘视频';
  }
  return text;
}

// Only fixed status codes cross the wire, never decoder details or media URLs.
enum RoomWait {
  loading('加载视频'),
  seeking('跳转中'),
  cache('等待缓存'),
  output('等待画面'),
  position('对齐进度'),
  retry('需要一键同步');

  const RoomWait(this.label);
  final String label;
}

class RoomFrame {
  const RoomFrame({
    required this.title,
    required this.episode,
    required this.season,
    required this.revision,
    required this.position,
    required this.duration,
    required this.rate,
    required this.playing,
    required this.buffering,
    this.slow = false,
    this.skip = false,
    this.afterAd = false,
    this.repair = false,
    this.seeking = false,
    this.sync = 0,
    this.target,
    this.offsetMs,
    this.style,
  });
  final RoomTarget? target;
  final int? offsetMs;
  final DanmakuStyle? style;
  final String title;
  final int? episode, season;
  // A new prepare round is issued only for a new playback target.
  final int sync;
  final int revision, position, duration;
  final double rate;
  final bool playing, buffering;
  // The publisher's own decoder is starved while the room is mid-play (network
  // trouble, not a prepare round), so the other side knows why it stalls.
  final bool slow;
  // The host is skipping an inserted break: the guest must wait at the frozen
  // programme position instead of following, and say so.
  final bool skip;
  // Paused alignment after a break, independent of the skip notice.
  final bool afterAd;
  // A manual retry during a shared hold also seeks an aligned decoder.
  final bool repair;
  // A user seek is distinct from an automatic drift or ad correction.
  final bool seeking;
  String get label => [
    title,
    if (season != null) '第$season季',
    if (episode != null) '第$episode集',
  ].join(' · ');

  RoomPacket get packet => {
    'op': 'state',
    't': title,
    'e': episode,
    's': season,
    'v': revision,
    'sync': sync,
    'p': position,
    'd': duration,
    'r': rate,
    'play': playing,
    'wait': buffering,
    if (slow) 'slow': true,
    if (skip) 'skip': true,
    if (afterAd) 'afterAd': true,
    if (repair) 'repair': true,
    if (seeking) 'seeking': true,
    if (target case final key?) 'match': [key.source, key.video, key.episode],
    if (offsetMs != null) 'offset': offsetMs,
    if (style != null) 'style': style!.packet,
  };

  static RoomFrame? parse(RoomPacket p) {
    bool valid(Object? v, int low, int high) =>
        v is int && v >= low && v <= high;
    final style = DanmakuStylePacket.parse(p['style']);
    if (p['style'] != null && (style == null || p['offset'] == null)) {
      return null;
    }
    final match = p['match'];
    RoomTarget? target;
    if (match != null) {
      if (match is! List ||
          match.length != 3 ||
          !match.every(
            (v) => v is String && RegExp(r'^[a-f0-9]{64}$').hasMatch(v),
          )) {
        return null;
      }
      target = (
        source: match[0] as String,
        video: match[1] as String,
        episode: match[2] as String,
      );
    }
    if ((p['offset'] != null && !valid(p['offset'], -180000, 180000)) ||
        p['t'] is! String ||
        publicRoomTitle(p['t']) != p['t'] ||
        (p['e'] != null && !valid(p['e'], 1, 9999)) ||
        (p['s'] != null && !valid(p['s'], 1, 999)) ||
        !valid(p['v'], 1, 1000000) ||
        !valid(p['sync'] ?? 0, 0, 2147483647) ||
        !valid(p['d'], 1, 86400000) ||
        !valid(p['p'], 0, p['d']) ||
        p['r'] is! num ||
        p['r'] < 0.5 ||
        p['r'] > 3 ||
        p['play'] is! bool ||
        p['wait'] is! bool ||
        (p['slow'] != null && p['slow'] is! bool) ||
        (p['seeking'] != null && p['seeking'] is! bool) ||
        (p['repair'] != null && p['repair'] is! bool) ||
        (p['afterAd'] != null && p['afterAd'] is! bool) ||
        (p['skip'] != null && p['skip'] is! bool)) {
      return null;
    }
    return RoomFrame(
      title: p['t'],
      target: target,
      offsetMs: p['offset'],
      style: style,
      episode: p['e'],
      season: p['s'],
      revision: p['v'],
      sync: p['sync'] ?? 0,
      position: p['p'],
      duration: p['d'],
      rate: (p['r'] as num).toDouble(),
      playing: p['play'],
      buffering: p['wait'],
      slow: p['slow'] == true,
      skip: p['skip'] == true,
      afterAd: p['afterAd'] == true,
      repair: p['repair'] == true,
      seeking: p['seeking'] == true,
    );
  }
}

abstract interface class RoomSyncHost {
  int get syncRound;
  bool get syncAvailable;
  void resync();
}

/// App-local, one guest only. Network direction is independent of playback
/// authority. Only the listener can approve an incoming connection.
class WatchRoom extends ChangeNotifier {
  RoomPhase phase = RoomPhase.idle;
  bool host = false;
  Object? _broadcaster;
  bool isBroadcaster(Object binding) =>
      host && identical(binding, _broadcaster);
  Object? viewer;
  bool get active => phase != RoomPhase.idle;
  bool get connected => phase == RoomPhase.connected;
  String? notice, code;
  // The peer's advertised build, compared during the pairing handshake.
  String? peerAppVersion;
  int? peerAppBuild;
  String get appLabel => _appLabel(cozyAppVersion, cozyAppBuild);
  String get peerVersionLabel => _appLabel(peerAppVersion, peerAppBuild);
  bool get peerVersionMatches =>
      peerAppVersion == cozyAppVersion && peerAppBuild == cozyAppBuild;
  RoomInvitation? get invite => _listener?.invite;
  bool get relayed => _wire?.relayed ?? false;
  AutoRoom? _opening;
  final bool _relayTest;
  final Duration heartbeatTimeout, awayGrace, pulseInterval;
  // How long the peer must stay starved before the hint appears.
  final Duration peerSlowAfter;
  WatchRoom({
    bool relayOnlyForTest = false,
    this.heartbeatTimeout = const Duration(seconds: 14),
    this.awayGrace = const Duration(minutes: 5),
    this.pulseInterval = const Duration(seconds: 2),
    this.peerSlowAfter = const Duration(seconds: 2),
  }) : _relayTest = relayOnlyForTest;
  final messages = <RoomMessage>[];
  int unread = 0;
  RoomFrame? remote;
  int delayMs = 0;
  int get generation => _generation;
  int guestReady = 0;
  bool guestMismatch = false;
  // The guest reached this title/source but its source failed a network or
  // playback check. Hosts keep this separate from a catalog mismatch so the
  // message can explain why the guest cannot enter.
  bool guestUnavailable = false;
  bool guestFollowing = false;
  bool guestBuffering = false;
  RoomWait? guestWait;
  ({int round, int position})? guestLanding;
  // The peer's own decoder is starved mid-play, i.e. its network is the reason
  // this side keeps stopping. Debounced so a normal seek buffer stays quiet.
  bool peerSlow = false;
  bool _peerSlowRaw = false;
  Timer? _slowTimer;
  // The skip command freezes the guest. The notice also covers the next
  // round while both outputs settle, without changing transport readiness.
  bool adSkipping = false;
  bool _adAligning = false;
  Timer? _adNotice;
  bool get showAdNotice => adSkipping || _adAligning || _adNotice != null;

  void _clearAdNotice() {
    adSkipping = _adAligning = false;
    _adNotice?.cancel();
    _adNotice = null;
  }

  void _updateAdNotice(bool skipping, bool aligning) {
    if ((skipping && !adSkipping) ||
        (aligning && !adSkipping && !_adAligning)) {
      _adNotice?.cancel();
      _adNotice = Timer(const Duration(milliseconds: 1500), () {
        _adNotice = null;
        if (!showAdNotice) notifyListeners();
      });
    }
    adSkipping = skipping;
    _adAligning = aligning;
  }

  void guestAdResumed(Object sender, RoomFrame frame) {
    if (!_adAligning ||
        viewer != sender ||
        remote != frame ||
        frame.skip ||
        frame.afterAd ||
        !frame.playing) {
      return;
    }
    _adAligning = false;
    if (!showAdNotice) notifyListeners();
  }

  bool _manualSync = false;
  Timer? _syncCooldown;

  // While the host is between videos the room stays connected. The guest
  // returns to the lobby and waits for the next frame.
  bool hostSelecting = false;

  // Source fingerprints are exchanged only after both ends advertise the
  // capability during the existing handshake. No source URL or name is sent.
  bool _hostSupportsSources = false;
  bool _peerSupportsSources = false;
  bool _localSourcesReady = true;
  Set<String> _localSources = <String>{};
  Set<String> _guestSources = <String>{};
  Set<String> _sharedSources = <String>{};
  bool _sharedSourcesReady = false;
  bool? _incomingShared;
  int _incomingTotal = 0, _incomingPart = 0;
  final _incomingKeys = <String>{};

  bool get peerSupportsSources =>
      host ? _peerSupportsSources : _hostSupportsSources;
  bool get peerSourcesReady => _sharedSourcesReady;
  Set<String> get sharedSourceKeys => Set.unmodifiable(_sharedSources);

  bool get guestBlocked => guestMismatch || guestUnavailable;

  bool get canSync {
    if (!connected || reconnecting || _peerAway || _syncCooldown != null) return false;
    if (!host) return viewer != null && _manualSync && remote != null;
    final source = _broadcaster;
    return guestFollowing &&
        !guestBlocked &&
        source is RoomSyncHost &&
        source.syncAvailable;
  }

  bool requestSync() {
    if (!canSync) return false;
    _syncCooldown = Timer(const Duration(seconds: 2), () {
      _syncCooldown = null;
      notifyListeners();
    });
    if (host) {
      (_broadcaster as RoomSyncHost).resync();
    } else {
      // Only identify the round we saw. The host chooses the position.
      _wire?.send({'op': 'resync', 'sync': remote!.sync});
    }
    notifyListeners();
    return true;
  }

  RoomServer? _listener;
  RoomWire? _wire;
  Timer? _timeout, _pulse;
  int _generation = 0;
  final _clock = Stopwatch();
  int _lastSeen = 0, _lastSent = -1000;
  int? _ping;
  int _remoteChats = 0;
  bool _background = false;
  bool _peerAway = false;
  int _peerAwaySince = 0;
  bool panelOpen = false;

  void _until(int seconds, String message) {
    _timeout?.cancel();
    _timeout = Timer(Duration(seconds: seconds), () => end(message));
  }

  int _begin(bool hosting, Object? broadcaster) {
    if (active) throw StateError('房间已开启');
    devLog('room', 'start as ${hosting ? 'host' : 'guest'}');
    phase = RoomPhase.starting;
    notice = null;
    peerAppVersion = null;
    peerAppBuild = null;
    host = hosting;
    _broadcaster = hosting ? broadcaster : null;
    hostSelecting = hosting && broadcaster == null;
    _resetSourceExchange();
    _clock
      ..reset()
      ..start();
    _until(25, '连接超时，请检查网络并重新邀请');
    final id = ++_generation;
    notifyListeners();
    return id;
  }

  void _resetSourceExchange() {
    _background = false;
    _peerAway = false;
    _peerAwaySince = 0;
    _hostSupportsSources = false;
    _peerSupportsSources = false;
    _guestSources = <String>{};
    _sharedSources = <String>{};
    _sharedSourcesReady = false;
    _incomingShared = null;
    _incomingTotal = _incomingPart = 0;
    _incomingKeys.clear();
  }

  bool attachBroadcaster(Object broadcaster) {
    if (!active || !host) return false;
    if (_broadcaster case final previous?
        when !identical(previous, broadcaster)) {
      detachBroadcaster(previous, lobby: false);
    }
    _broadcaster = broadcaster;
    hostSelecting = false;
    _resetGuestStatus();
    notifyListeners();
    return true;
  }

  void detachBroadcaster(Object broadcaster, {bool lobby = true}) {
    if (!isBroadcaster(broadcaster)) return;
    _broadcaster = null;
    _resetGuestStatus();
    if (lobby) {
      hostSelecting = true;
      if (connected && _peerSupportsSources) _wire?.send({'op': 'lobby'});
    }
    notifyListeners();
  }

  void _resetGuestStatus() {
    guestReady = 0;
    guestMismatch = false;
    guestUnavailable = false;
    guestFollowing = false;
    guestBuffering = false;
    guestWait = null;
    guestLanding = null;
    _clearAdNotice();
  }

  // The minimum display time applies only within the same episode.
  void clearAdNoticeForOpen() {
    if (!showAdNotice) return;
    _clearAdNotice();
    notifyListeners();
  }

  /// Host UI state. Guests update directly on receipt, even during a seek.
  void markAdSkipping(bool value, {bool aligning = false}) {
    if (adSkipping == value && _adAligning == aligning) return;
    _updateAdNotice(value, aligning);
    notifyListeners();
  }

  void setLocalSourceKeys(Iterable<String> keys, {bool ready = true}) {
    var next = keys.where(_roomSourceKeyPattern.hasMatch).toSet();
    if (next.length > _maxRoomSourceKeys) {
      next = (next.toList()..sort()).take(_maxRoomSourceKeys).toSet();
    }
    final changed =
        ready != _localSourcesReady ||
        next.length != _localSources.length ||
        !_localSources.containsAll(next);
    _localSources = next;
    _localSourcesReady = ready;
    if (!changed) return;
    if (host) {
      if (_peerSupportsSources) {
        _recomputeSharedSources();
        _sendSharedSources();
      }
      notifyListeners();
      return;
    }
    if (_sharedSourcesReady) {
      _sharedSources = <String>{};
      _sharedSourcesReady = false;
    }
    if (connected && ready) _sendLocalSources();
    notifyListeners();
  }

  bool requestRoomSources() {
    if (!connected || !host || !_peerSupportsSources) return false;
    _wire?.send({'op': 'sources', 'request': true});
    return true;
  }

  void _recomputeSharedSources() {
    _sharedSources = _localSourcesReady
        ? _localSources.intersection(_guestSources)
        : <String>{};
  }

  void _sendLocalSources() {
    if (!connected || host || !_hostSupportsSources || !_localSourcesReady) {
      return;
    }
    _sendSourceList(_localSources, shared: false);
  }

  void _sendSharedSources() {
    if (!connected || !host || !_peerSupportsSources) return;
    _sendSourceList(_sharedSources, shared: true);
  }

  void _sendSourceList(Set<String> keys, {required bool shared}) {
    final list = keys.toList()..sort();
    final total = max(1, (list.length / _sourceChunkSize).ceil());
    for (var part = 0; part < total; part++) {
      final start = part * _sourceChunkSize;
      final end = min(list.length, start + _sourceChunkSize);
      _wire?.send({
        'op': 'sources',
        'part': part,
        'total': total,
        'keys': list.sublist(start, end),
        if (shared) 'shared': true,
      });
    }
  }

  Future<void> create(
    InternetAddress address, {
    required bool hosting,
    Object? broadcaster,
    InternetAddress? advertised,
    int port = 0,
  }) async {
    final id = _begin(hosting, broadcaster);
    try {
      final server = await RoomListener.open(
        address,
        reverse: !hosting,
        advertised: advertised,
        port: port,
      );
      _offer(id, server);
    } catch (_) {
      if (id == _generation) end('无法在此地址开房，请检查网络权限或更换端口');
    }
  }

  Future<void> createAuto({Object? broadcaster}) async {
    final id = _begin(true, broadcaster);
    final server = _opening = AutoRoom(relayOnlyForTest: _relayTest);
    try {
      await server.open();
      if (id == _generation) _opening = null;
      _offer(id, server);
    } catch (_) {
      server.close();
      if (id != _generation) return;
      _opening = null;
      // A LAN can still work offline. Prefer Wi-Fi to cellular / VPN addresses.
      try {
        final all = await RoomInvite.addresses();
        if (id != _generation) return;
        final local = all.where(
          (ip) =>
              ip.type == InternetAddressType.IPv4 && !RoomInvite.isPublic(ip),
        );
        final address =
            local
                .where((ip) => ip.address.startsWith('192.168.'))
                .firstOrNull ??
            local.firstOrNull ??
            all.first;
        final direct = await RoomListener.open(address, reverse: false);
        _offer(id, direct);
      } catch (_) {
        if (id == _generation) end('暂时无法创建房间，请检查网络后重试');
      }
    }
  }

  void _offer(int id, RoomServer server) {
    if (id != _generation) {
      server.close();
      return;
    }
    _listener = server;
    phase = RoomPhase.inviting;
    _until(600, '邀请已过期，请重新创建');
    server.listen((wire) {
      if (id != _generation) {
        wire.close();
        return;
      }
      if (_listener == null) {
        if (!connected || _background) {
          wire.close();
          return;
        }
        wire.send({'op': 'resumed'});
        if (!wire.closed) _restore(wire);
        return;
      }
      _listener = null;
      _server = server;
      _attach(wire);
      phase = RoomPhase.approval;
      code =
          wire.pairingCode ??
          Random.secure().nextInt(1000000).toString().padLeft(6, '0');
      _until(90, '等待确认超时，邀请已失效');
      wire.send({
        'op': 'check',
        if (wire.pairingCode == null) 'code': code,
        'caps': const [_sourcesCapability],
        // Advertise our build so the joining side can show it; the listener
        // compares the reply below and refuses before it ever approves.
        'app': _appInfo,
      });
      // A peer that never answers with its build (an older client) must not
      // leave the confirmation screen hanging: fail fast with the reason.
      _until(15, '无法连接：没能核对好友的版本，可能是旧版本。请双方都更新后再一起看');
      devLog(
        'room',
        'peer arrived, sent check '
            '(pairing=${wire.pairingCode != null}, relayed=${wire.relayed})',
      );
      notifyListeners();
    });
    notifyListeners();
  }

  Future<void> join(RoomInvitation invitation, {Object? broadcaster}) async {
    final id = _begin(invitation.reverse, broadcaster);
    try {
      final RoomWire wire;
      if (invitation is AutoInvite) {
        final client = _opening = AutoRoom(relayOnlyForTest: _relayTest);
        wire = await client.join(invitation);
        if (id == _generation) _opening = null;
      } else {
        wire = await RoomWire.connect(invitation as RoomInvite);
      }
      if (id != _generation) {
        wire.close();
        return;
      }
      _destination = invitation;
      phase = RoomPhase.checking;
      _attach(wire);
      devLog('room', 'joined, waiting for check (relayed=${wire.relayed})');
      notifyListeners();
    } catch (error) {
      devLog('room', 'join failed: $error');
      if (id == _generation) end('未能加入房间，请检查网络并让房主重新邀请');
    }
  }

  // Only the original dialler retries. Keep the listener (and its pinned
  // identity) until the room ends, including for reverse invitations.
  RoomServer? _server;
  RoomInvitation? _destination, _resume;
  RoomWire? _candidate;
  Timer? _retry;
  int _attempt = 0;
  bool get reconnecting =>
      connected && _wire == null && (_server != null || _resume != null);
  bool get peerAway => _peerAway;

  void _lost() {
    if (connected && _wire?.protocolError == true) {
      end(_wire!.rateExceeded ? '房间消息过于频繁，已断开' : '房间消息格式异常，已断开');
      return;
    }
    if (!connected || (_server == null && _resume == null)) {
      end('连接已断开，聊天已清空');
      return;
    }
    devLog('room', 'transport lost, away=$_peerAway background=$_background '
        'silentMs=${_clock.elapsedMilliseconds - _lastSeen}');
    _wire = null;
    _ping = null;
    final elapsed = _peerAway ? _clock.elapsedMilliseconds - _peerAwaySince : 0;
    _timeout?.cancel();
    _timeout = Timer(awayGrace - Duration(milliseconds: elapsed), () {
      end('连接中断，房间已关闭');
    });
    _retryLater();
    notifyListeners();
  }

  void _retryLater() {
    if (!reconnecting || _background || _resume == null) return;
    _retry?.cancel();
    _retry = Timer(Duration(seconds: 1 << min(_attempt++, 3)), _dialAgain);
  }

  Future<void> _dialAgain() async {
    if (!reconnecting || _background || _candidate != null || _opening != null) {
      return;
    }
    final id = _generation;
    final target = _resume!;
    AutoRoom? client;
    try {
      final RoomWire wire;
      if (target is AutoInvite) {
        client = _opening = AutoRoom(relayOnlyForTest: _relayTest);
        wire = await client.join(target);
      } else {
        wire = await RoomWire.connect(target as RoomInvite);
      }
      if (id != _generation || !reconnecting || _background || wire.closed) {
        wire.close();
        if (id == _generation) _retryLater();
        return;
      }
      _candidate = wire;
      wire.disconnected = () {
        _candidate = null;
        _retryLater();
      };
      wire.receive = (packet) {
        if (packet['op'] != 'resumed' || _background) {
          wire.close();
          return;
        }
        _candidate = null;
        _restore(wire);
      };
    } catch (_) {
      client?.close();
      if (id == _generation) _retryLater();
    } finally {
      if (id == _generation) _opening = null;
    }
  }

  void _restore(RoomWire wire) {
    devLog('room', 'restored (relayed=${wire.relayed})');
    final old = _wire;
    old?.disconnected = null;
    old?.close();
    _timeout?.cancel();
    _retry?.cancel();
    _attempt = 0;
    _lastSeen = _clock.elapsedMilliseconds;
    _peerAway = false;
    _ping = null;
    delayMs = 0;
    wire.startSession();
    _attach(wire);
    if (!host) {
      _sendLocalSources();
      if (_lastReport case final report?) wire.send(report);
    }
    notifyListeners();
  }

  void _attach(RoomWire wire) {
    _wire = wire;
    wire.disconnected = _lost;
    if (wire.closed) return _lost();
    wire.receive = _receive;
  }

  void approve() {
    if (phase != RoomPhase.approval) return;
    // Never approve a peer whose build we have not verified: a mismatch is a
    // hard stop, not a warning, so an old client cannot join and misbehave.
    if (!peerVersionMatches) {
      end(
        peerAppVersion == null
            ? '无法连接：还没收到${host ? '好友' : '房主'}的版本信息。'
                  '请让双方都更新到 $appLabel 后重试'
            : _versionNotice(),
      );
      return;
    }
    _wire!.send({'op': 'accept', 'resume': _server!.enableResume()});
    if (active) _connected();
  }

  String _versionNotice() {
    final mine = host ? '房主' : '好友';
    final peer = host ? '好友' : '房主';
    return '无法连接：$peer版本 $peerVersionLabel，$mine版本 $appLabel。'
        '版本不一致，请双方更新到同一版本后再一起看';
  }

  void _connected() {
    phase = RoomPhase.connected;
    code = null;
    _timeout?.cancel();
    _wire!.startSession();
    devLog(
      'room',
      'connected (relayed=$relayed, peerRole=${host ? 'guest' : 'host'})',
    );
    _lastSeen = _clock.elapsedMilliseconds;
    var lastRelay = relayed;
    _pulse = Timer.periodic(pulseInterval, (_) {
      if (reconnecting) return;
      final now = _clock.elapsedMilliseconds;
      // A suspended app cannot answer pings. Keep the room while it is in the
      // background and let the peer use the explicit away/back signal instead
      // of the normal heartbeat deadline. If timers still run (e.g. a hidden
      // desktop window), keep refreshing the away signal.
      if (!_background) {
        if (_peerAway) {
          if (now - _peerAwaySince > awayGrace.inMilliseconds) {
            end('连接中断，房间已关闭');
            return;
          }
        } else if (now - _lastSeen > heartbeatTimeout.inMilliseconds) {
          devLog('room', 'heartbeat timeout (relayed=$relayed)');
          _wire?.close();
          return;
        }
      }
      if (lastRelay != relayed) {
        lastRelay = relayed;
        notifyListeners();
      }
      _remoteChats = 0;
      if (_ping != null) return;
      _ping = now;
      _wire?.send({
        'op': 'ping',
        'at': now,
        if (_background) 'away': true,
        // Redundant lobby signal: a one-shot `lobby` can be missed in a stall
        // or race. Old clients ignore the extra field on `ping`.
        if (host && hostSelecting) 'lobby': true,
      });
    });
    if (host && _peerSupportsSources) {
      // Reverse invitation: the guest advertised the capability in its check,
      // so prompt it once; normal rooms get the guest's list unsolicited.
      _wire?.send({'op': 'sources', 'request': true});
    } else if (!host && _hostSupportsSources) {
      _sendLocalSources();
    }
    notifyListeners();
  }

  void _receive(RoomPacket p) {
    if (_wire == null) return;
    final op = p['op'];
    final now = _clock.elapsedMilliseconds;
    if (!connected) {
      // A rejection can arrive mid-handshake too (e.g. the listener refused our
      // build). Show its reason instead of a generic "invalid invitation".
      if (op == 'bye') {
        final why = p['why'];
        _finish(
          why is String && why.isNotEmpty
              ? why
              : (host ? '好友已退出，房间已解散' : '房主已解散房间'),
          notifyPeer: false,
        );
        return;
      }
      final check = _wire!.pairingCode ?? p['code'];
      if (phase == RoomPhase.checking &&
          op == 'check' &&
          check is String &&
          RegExp(r'^\d{6}$').hasMatch(check)) {
        final caps = p['caps'];
        if (caps is List && caps.contains(_sourcesCapability)) {
          // In a reverse invitation the joining host receives the guest's
          // check, otherwise only the guest receives the host's check.
          if (host) {
            _peerSupportsSources = true;
          } else {
            _hostSupportsSources = true;
          }
        }
        code = check;
        _wire!.authenticated();
        final peer = _parseAppInfo(p['app']);
        peerAppVersion = peer?.version;
        peerAppBuild = peer?.build;
        devLog(
          'room',
          'check received, peer ${peer == null ? 'unknown' : '$peer'}',
        );
        // Advertise our build so the approving side can compare before it
        // lets us in. The listener is the gate; we only need to report.
        _wire!.send({'op': 'app', 'app': _appInfo});
        if (peer == null) {
          // An older peer cannot tell us its build, so it cannot be verified.
          end('无法连接：对方 CozyTV 版本过旧，无法核对版本。'
              '请双方都更新到 $appLabel 后再一起看');
          return;
        }
        if (!peerVersionMatches) {
          // Don't wait to be rejected: report the mismatch on both sides.
          end(_versionNotice());
          return;
        }
        phase = RoomPhase.waiting;
        _until(95, '对方未确认，连接已关闭');
        notifyListeners();
      } else if (phase == RoomPhase.approval && op == 'app') {
        final peer = _parseAppInfo(p['app']);
        peerAppVersion = peer?.version;
        peerAppBuild = peer?.build;
        devLog(
          'room',
          'app reply ${peer == null ? 'invalid' : '$peer'}, '
              'match=$peerVersionMatches',
        );
        if (!peerVersionMatches) {
          end(_versionNotice());
          return;
        }
        // The build is verified; from here it is a human confirmation again.
        _until(90, '等待确认超时，邀请已失效');
        notifyListeners();
      } else if (phase == RoomPhase.waiting && op == 'accept') {
        if (!peerVersionMatches) {
          end(_versionNotice());
          return;
        }
        final token = p['resume'];
        if (token is String && RegExp(r'^[A-Za-z0-9_-]{43}$').hasMatch(token)) {
          _resume = _destination?.withToken(token);
        }
        _connected();
      } else {
        end('邀请验证失败');
      }
      return;
    }
    // Any authenticated packet proves the peer is still present; a resumed
    // app can answer the other side's next ping without a stale timer ending
    // the room.
    _lastSeen = now;
    if (op == 'ping' && p['at'] is int) {
      final away = p['away'] == true;
      final changed = away != _peerAway;
      if (away) {
        _peerAwaySince = now;
        _peerAway = true;
      } else {
        _peerAway = false;
      }
      if (changed) {
        if (!away && _lastReport != null) _wire?.send(_lastReport!);
        notifyListeners();
      }
      // Redundant host-lobby signal carried on the heartbeat, so the guest
      // still returns to the lobby even if the one-shot `lobby` was missed.
      if (!host && p['lobby'] == true && !hostSelecting) {
        hostSelecting = true;
        remote = null;
        _manualSync = false;
        _notePeerSlow(false);
        notifyListeners();
      }
      _wire?.send({'op': 'pong', 'at': p['at']});
    } else if (op == 'pong') {
      // A stale pong (e.g. one sent just before the peer went to the
      // background) is harmless; ignore it instead of dropping the room.
      if (_ping != null && p['at'] == _ping) {
        delayMs = ((now - _ping!) ~/ 2).clamp(0, 500);
        _ping = null;
      }
    } else if (op == 'chat' &&
        p['text'] is String &&
        _clean(p['text'], 300) &&
        ++_remoteChats <= 10) {
      _append(false, p['text']);
    } else if (!host && op == 'state') {
      final frame = RoomFrame.parse(p);
      if (frame == null) {
        end('播放状态无效，已断开');
        return;
      }
      _manualSync = p['manual'] == true;
      hostSelecting = false;
      if (remote?.revision != frame.revision) _clearAdNotice();
      final resuming =
          _adAligning &&
          viewer != null &&
          frame.sync == remote?.sync &&
          frame.playing &&
          !frame.skip;
      _updateAdNotice(frame.skip, frame.afterAd || resuming);
      remote = frame;
      // The host's starved decoder is why this side stalls too; prepares and
      // holds are reported separately and do not count.
      _notePeerSlow(frame.slow);
      notifyListeners();
    } else if (op == 'sources') {
      _receiveSources(p);
    } else if (!host && op == 'lobby' && p.length == 1) {
      hostSelecting = true;
      _clearAdNotice();
      remote = null;
      _manualSync = false;
      _notePeerSlow(false);
      notifyListeners();
    } else if (host && op == 'resync' && p['sync'] is int && p.length == 2) {
      // Ignore requests overtaken by a seek, episode change or another tap.
      if (_broadcaster case final RoomSyncHost source) {
        if (p['sync'] == source.syncRound) requestSync();
      }
    } else if (op == 'bye' && (p.length == 1 || p['why'] is String)) {
      // The peer closed the room or left the app. End immediately instead of
      // waiting for the heartbeat timeout, and never echo another bye back.
      final why = p['why'];
      _finish(
        why is String && why.isNotEmpty
            ? why
            : (host ? '好友已退出，房间已解散' : '房主已解散房间'),
        notifyPeer: false,
      );
    } else if (host &&
        op == 'guest' &&
        p['follow'] is bool &&
        p['wait'] is bool) {
      final ready = p['ready'] ?? 0;
      final reason = p['reason'];
      final landing = p['landing'];
      if (landing != null &&
          (landing is! List || landing.length != 2 ||
           landing[0] is! int || landing[0] <= 0 || landing[0] > 2147483647 ||
           landing[1] is! int || landing[1] < 0 || landing[1] > 86400000)) {
        end('同步位置无效，已断开');
        return;
      }
      final mismatch = p['mismatch'], unavailable = p['unavailable'];
      if ((reason != null && (reason is! int || reason < 0 || reason >= RoomWait.values.length)) ||
          ready is! int ||
          ready < 0 ||
          ready > 2147483647 ||
          (mismatch != null && mismatch is! bool) ||
          (unavailable != null && unavailable is! bool) ||
          (p['slow'] != null && p['slow'] is! bool)) {
        end('准备状态无效，已断开');
        return;
      }
      if (p['follow'] == true && !p.containsKey('ready')) {
        end('请双方更新 CozyTV 后再一起看');
        return;
      }
      guestReady = p['follow'] ? ready : 0;
      guestMismatch = mismatch == true;
      guestUnavailable = unavailable == true;

      guestFollowing = p['follow'];
      guestBuffering = p['wait'];
      guestLanding = guestFollowing && guestBuffering && landing != null
          ? (round: landing[0] as int, position: landing[1] as int)
          : null;
      guestWait = guestBuffering && reason is int ? RoomWait.values[reason] : null;
      _notePeerSlow(p['slow'] == true);
      notifyListeners();
    } else {
      end('收到不支持的消息，已断开');
    }
  }

  void _receiveSources(RoomPacket p) {
    void invalid() => end('收到无效的片源信息，已断开');
    if (p.length == 2 && p['request'] == true) {
      if (host) {
        invalid();
        return;
      }
      // Only a peer that proved the capability sends this request, so a
      // reverse-invitation guest can now send its own list safely.
      _hostSupportsSources = true;
      _sendLocalSources();
      return;
    }
    final shared = p['shared'];
    if (shared != null && shared is! bool) {
      invalid();
      return;
    }
    final isShared = shared == true;
    // Host receives the guest's full list; guest receives the host's matching
    // subset. A packet in the wrong direction is not valid.
    if (host == isShared) {
      invalid();
      return;
    }
    final keys = p['keys'], part = p['part'], total = p['total'];
    final maxChunks = (_maxRoomSourceKeys / _sourceChunkSize).ceil();
    if (keys is! List ||
        part is! int ||
        total is! int ||
        total < 1 ||
        total > maxChunks ||
        part < 0 ||
        part >= total ||
        keys.length > _sourceChunkSize ||
        p.length != (isShared ? 5 : 4)) {
      invalid();
      return;
    }
    final chunk = <String>[];
    for (final key in keys) {
      if (key is! String ||
          !_roomSourceKeyPattern.hasMatch(key) ||
          chunk.contains(key)) {
        invalid();
        return;
      }
      chunk.add(key);
    }
    if (part == 0) {
      _incomingShared = isShared;
      _incomingTotal = total;
      _incomingPart = 0;
      _incomingKeys.clear();
    }
    if (_incomingShared != isShared ||
        _incomingTotal != total ||
        _incomingPart != part) {
      invalid();
      return;
    }
    for (final key in chunk) {
      if (!_incomingKeys.add(key) ||
          _incomingKeys.length > _maxRoomSourceKeys) {
        invalid();
        return;
      }
    }
    _incomingPart++;
    if (_incomingPart != total) return;
    final received = Set<String>.from(_incomingKeys);
    _incomingShared = null;
    _incomingTotal = _incomingPart = 0;
    _incomingKeys.clear();
    _sharedSourcesReady = true;
    if (isShared) {
      _sharedSources = received;
      notifyListeners();
      return;
    }
    _peerSupportsSources = true;
    _guestSources = received;
    _recomputeSharedSources();
    _sendSharedSources();
    notifyListeners();
  }

  void publish(Object sender, RoomFrame frame) {
    if (connected && !_peerAway && isBroadcaster(sender)) {
      final packet = frame.packet;
      if (sender is RoomSyncHost) {
        final available = sender.syncAvailable;
        if (available) packet['manual'] = true;
        if (_manualSync != available) {
          _manualSync = available;
          scheduleMicrotask(() {
            if (connected && isBroadcaster(sender)) notifyListeners();
          });
        }
      }
      _wire?.send(packet);
      if (_adAligning && !frame.afterAd && !frame.skip) {
        _adAligning = false;
        // Do not re-enter the host tick in the middle of publishing a frame.
        if (!showAdNotice) {
          scheduleMicrotask(() {
            if (connected && isBroadcaster(sender)) notifyListeners();
          });
        }
      }
    }
  }

  RoomPacket? _lastReport;
  void report(
    bool following,
    bool buffering, {
    bool mismatch = false,
    bool unavailable = false,
    int ready = 0,
    RoomWait? reason,
    ({int round, int position})? landing,
    bool slow = false,
  }) {
    if (connected && !host) {
      final packet = _lastReport = <String, dynamic>{
        'op': 'guest',
        'follow': following,
        'ready': ready,
        if (landing != null) 'landing': [landing.round, landing.position],
        if (buffering && reason != null) 'reason': reason.index,
        'wait': buffering,
        if (slow) 'slow': true,
        if (mismatch) 'mismatch': true,
        if (unavailable) 'unavailable': true,
      };
      if (!_peerAway) _wire?.send(packet);
    }
  }

  /// Latches the peer's "my decoder is starved" signal after a short delay.
  void _notePeerSlow(bool slow) {
    if (_peerSlowRaw == slow) return;
    _peerSlowRaw = slow;
    _slowTimer?.cancel();
    _slowTimer = null;
    if (!slow) {
      if (peerSlow) {
        peerSlow = false;
        notifyListeners();
      }
      return;
    }
    if (peerSlow || !connected) return;
    _slowTimer = Timer(peerSlowAfter, () {
      _slowTimer = null;
      if (!connected || !_peerSlowRaw) return;
      peerSlow = true;
      notifyListeners();
    });
  }

  bool chat(String value) {
    final text = value.trim();
    final now = _clock.elapsedMilliseconds;
    if (!connected || reconnecting ||
        !_clean(text, 300) || now - _lastSent < 300) {
      return false;
    }
    _lastSent = now;
    _wire?.send({'op': 'chat', 'text': text});
    if (!connected || reconnecting) return false;
    _append(true, text);
    return true;
  }

  void _append(bool mine, String text) {
    if (messages.length >= 80) messages.removeAt(0);
    messages.add((mine: mine, text: text));
    if (!mine) unread++;
    notifyListeners();
  }

  void markRead() {
    if (unread == 0) return;
    unread = 0;
    notifyListeners();
  }

  // Called from the app lifecycle observer. Backgrounding must not close the
  // room; tell the peer to pause the normal heartbeat deadline until resume.
  // Old peers simply ignore the extra field in the existing ping packet.
  void setBackground(bool value) {
    if (_background == value || !connected) return;
    _background = value;
    final now = _clock.elapsedMilliseconds;
    _lastSeen = now;
    _ping = null;
    if (!value && reconnecting && _resume != null) {
      _retry?.cancel();
      unawaited(_dialAgain());
    }
    _wire?.send({'op': 'ping', 'at': now, 'away': value});
    notifyListeners();
  }

  @visibleForTesting
  void dropWireForTest() => _wire!.close();

  @visibleForTesting
  void stopHeartbeatForTest() {
    _pulse?.cancel();
    _pulse = null;
  }

  void end([String? reason]) => _finish(reason, notifyPeer: true);

  void _finish(String? reason, {required bool notifyPeer}) {
    if (phase != RoomPhase.idle) {
      devLog('room', 'end: ${reason ?? 'closed'}');
    }
    _generation++;
    _timeout?.cancel();
    _pulse?.cancel();
    _syncCooldown?.cancel();
    _syncCooldown = null;
    _manualSync = false;
    _clock.stop();
    _opening?.close();
    _opening = null;
    _retry?.cancel();
    _attempt = 0;
    _candidate?.disconnected = null;
    _candidate?.close();
    _candidate = null;
    _lastReport = null;
    _destination = _resume = null;
    final server = _server;
    _server = null;
    _listener?.close();
    _listener = null;
    final wire = _wire;
    _wire = null;
    if (wire == null || wire.closed) {
      server?.close();
    } else {
      wire.disconnected = server?.close;
    }
    if (wire != null) {
      if (notifyPeer) {
        // Carry the reason only to a peer that proved it understands this
        // handshake (`app` reply seen). Old peers require a plain one-field bye.
        final structured = peerAppVersion != null;
        wire.send({
          'op': 'bye',
          if (structured && reason != null) 'why': reason,
        });
        wire.closeAfterFlush();
      } else {
        wire.close();
      }
    }
    messages.clear();
    code = null;
    remote = null;
    peerAppVersion = null;
    peerAppBuild = null;
    _ping = null;
    _broadcaster = viewer = null;
    guestWait = null;
    guestLanding = null;
    guestReady = unread = delayMs = _remoteChats = 0;
    _lastSent = -1000;
    guestMismatch = guestUnavailable = guestFollowing = guestBuffering = host =
        false;
    _clearAdNotice();
    _slowTimer?.cancel();
    _slowTimer = null;
    _peerSlowRaw = false;
    peerSlow = false;
    hostSelecting = false;
    _resetSourceExchange();
    phase = RoomPhase.idle;
    notice = reason;
    notifyListeners();
  }

  @override
  void dispose() {
    end();
    super.dispose();
  }
}
