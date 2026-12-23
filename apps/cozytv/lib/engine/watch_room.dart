import 'dart:async';
import 'dart:io';
import 'dart:math';

import 'package:flutter/foundation.dart';

import 'danmaku_style.dart';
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
        p['wait'] is! bool) {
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
    );
  }
}

abstract interface class RoomSyncHost {
  int get syncRound;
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
  RoomInvitation? get invite => _listener?.invite;
  bool get relayed => _wire?.relayed ?? false;
  AutoRoom? _opening;
  final bool _relayTest;
  WatchRoom({bool relayOnlyForTest = false}) : _relayTest = relayOnlyForTest;
  final messages = <RoomMessage>[];
  int unread = 0;
  RoomFrame? remote;
  int delayMs = 0;
  int get generation => _generation;
  int guestReady = 0;
  bool guestMismatch = false;
  bool guestFollowing = false;
  bool guestBuffering = false;
  bool _manualSync = false;
  Timer? _syncCooldown;

  bool get canSync =>
      connected &&
      _syncCooldown == null &&
      (host
          ? guestFollowing && !guestMismatch && _broadcaster is RoomSyncHost
          : viewer != null && _manualSync && remote != null);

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
  bool panelOpen = false;

  void _until(int seconds, String message) {
    _timeout?.cancel();
    _timeout = Timer(Duration(seconds: seconds), () => end(message));
  }

  int _begin(bool hosting, Object? broadcaster) {
    if (active) throw StateError('房间已开启');
    phase = RoomPhase.starting;
    notice = null;
    host = hosting;
    _broadcaster = hosting ? broadcaster : null;
    _clock
      ..reset()
      ..start();
    _until(25, '连接超时，请检查网络并重新邀请');
    final id = ++_generation;
    notifyListeners();
    return id;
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

  Future<void> createAuto({required Object broadcaster}) async {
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
      _listener = null;
      _attach(wire);
      phase = RoomPhase.approval;
      code =
          wire.pairingCode ??
          Random.secure().nextInt(1000000).toString().padLeft(6, '0');
      _until(90, '等待确认超时，邀请已失效');
      wire.send({'op': 'check', if (wire.pairingCode == null) 'code': code});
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
      phase = RoomPhase.checking;
      _attach(wire);
      notifyListeners();
    } catch (_) {
      if (id == _generation) end('未能加入房间，请检查网络并让房主重新邀请');
    }
  }

  void _attach(RoomWire wire) {
    _wire = wire;
    wire.disconnected = () => end('连接已断开，聊天已清空');
    wire.receive = _receive;
  }

  void approve() {
    if (phase != RoomPhase.approval) return;
    _wire!.send({'op': 'accept'});
    if (active) _connected();
  }

  void _connected() {
    phase = RoomPhase.connected;
    code = null;
    _timeout?.cancel();
    _wire!.authenticated();
    _lastSeen = _clock.elapsedMilliseconds;
    var lastRelay = relayed;
    _pulse = Timer.periodic(const Duration(seconds: 2), (_) {
      final now = _clock.elapsedMilliseconds;
      if (now - _lastSeen > 14000) {
        end('连接中断，房间已关闭');
        return;
      }
      if (lastRelay != relayed) {
        lastRelay = relayed;
        notifyListeners();
      }
      _remoteChats = 0;
      if (_ping != null) return;
      _ping = now;
      _wire?.send({'op': 'ping', 'at': now});
    });
    notifyListeners();
  }

  void _receive(RoomPacket p) {
    final op = p['op'];
    final now = _clock.elapsedMilliseconds;
    if (!connected) {
      final check = _wire!.pairingCode ?? p['code'];
      if (phase == RoomPhase.checking &&
          op == 'check' &&
          check is String &&
          RegExp(r'^\d{6}$').hasMatch(check)) {
        code = check;
        _wire!.authenticated();
        phase = RoomPhase.waiting;
        _until(95, '对方未确认，连接已关闭');
        notifyListeners();
      } else if (phase == RoomPhase.waiting && op == 'accept') {
        _connected();
      } else {
        end('邀请验证失败');
      }
      return;
    }
    if (op == 'ping' && p['at'] is int) {
      _wire?.send({'op': 'pong', 'at': p['at']});
    } else if (op == 'pong' && _ping != null && p['at'] == _ping) {
      _lastSeen = now;
      delayMs = ((now - _ping!) ~/ 2).clamp(0, 500);
      _ping = null;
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
      remote = frame;
      notifyListeners();
    } else if (host && op == 'resync' && p['sync'] is int && p.length == 2) {
      // Ignore requests overtaken by a seek, episode change or another tap.
      if (_broadcaster case final RoomSyncHost source) {
        if (p['sync'] == source.syncRound) requestSync();
      }
    } else if (host &&
        op == 'guest' &&
        p['follow'] is bool &&
        p['wait'] is bool) {
      final ready = p['ready'] ?? 0;
      if (ready is! int || ready < 0 || ready > 2147483647) {
        end('准备状态无效，已断开');
        return;
      }
      if (p['follow'] == true && !p.containsKey('ready')) {
        end('请双方更新 CozyTV 后再一起看');
        return;
      }
      guestReady = p['follow'] && !p['wait'] ? ready : 0;
      guestMismatch = p['mismatch'] == true;

      guestFollowing = p['follow'];
      guestBuffering = p['wait'];
      notifyListeners();
    } else {
      end('收到不支持的消息，已断开');
    }
  }

  void publish(Object sender, RoomFrame frame) {
    if (connected && isBroadcaster(sender)) {
      final packet = frame.packet;
      if (sender is RoomSyncHost) packet['manual'] = true;
      _wire?.send(packet);
    }
  }

  void report(
    bool following,
    bool buffering, {
    bool mismatch = false,
    int ready = 0,
  }) {
    if (connected && !host) {
      _wire?.send({
        'op': 'guest',
        'follow': following,
        'ready': ready,
        'wait': buffering,
        if (mismatch) 'mismatch': true,
      });
    }
  }

  bool chat(String value) {
    final text = value.trim();
    final now = _clock.elapsedMilliseconds;
    if (!connected || !_clean(text, 300) || now - _lastSent < 300) return false;
    _lastSent = now;
    _wire?.send({'op': 'chat', 'text': text});
    if (!connected) return false;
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

  void end([String? reason]) {
    _generation++;
    _timeout?.cancel();
    _pulse?.cancel();
    _syncCooldown?.cancel();
    _syncCooldown = null;
    _manualSync = false;
    _clock.stop();
    _opening?.close();
    _opening = null;
    _listener?.close();
    _listener = null;
    final wire = _wire;
    _wire = null;
    wire?.disconnected = null;
    wire?.close();
    messages.clear();
    code = null;
    remote = null;
    _ping = null;
    _broadcaster = viewer = null;
    guestReady = unread = delayMs = _remoteChats = 0;
    _lastSent = -1000;
    guestMismatch = guestFollowing = guestBuffering = host = false;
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
