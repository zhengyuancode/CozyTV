import 'dart:async';
import 'dart:io';

import 'package:cozytv/engine/episode_match.dart';
import 'package:cozytv/engine/app_update.dart';
import 'package:cozytv/engine/room_link.dart';
import 'package:cozytv/engine/watch_room.dart';
import 'package:cozytv/ui/cozy_player.dart';
import 'package:cozytv/ui/room_panel.dart';
import 'package:cozytv/ui/room_chat.dart';
import 'package:cozytv/ui/danmaku_settings.dart';
import 'package:cozytv/ui/danmaku.dart';
import 'package:cozytv/engine/room_source.dart';

import 'package:cozytv/ui/room_playback.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iroh_quic/iroh_quic.dart' as quic;
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';

Future<void> until(bool Function() done) async {
  final clock = Stopwatch()..start();
  while (!done()) {
    if (clock.elapsed > const Duration(seconds: 5)) fail('Room state timeout');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

class _SyncRoom extends WatchRoom {
  int taps = 0;
  @override
  bool get canSync => true;
  @override
  bool requestSync() {
    taps++;
    return true;
  }
}

class _InvitationRoom extends WatchRoom {
  int attempts = 0;
  @override
  Future<void> join(RoomInvitation invitation, {Object? broadcaster}) async {
    attempts++;
    phase = RoomPhase.waiting;
    code = '123456';
    notifyListeners();
  }
}

class _Backend extends PlatformPlayer {
  _Backend() : super(configuration: const PlayerConfiguration()) {
    state = state.copyWith(duration: const Duration(minutes: 40));
  }
  void buffering(bool value) {
    state = state.copyWith(buffering: value);
    bufferingController.add(value);
  }
  void position(Duration at) {
    state = state.copyWith(position: at);
    positionController.add(at);
  }

  @override
  Future<void> open(Playable playable, {bool play = true}) async {
    state = state.copyWith(position: Duration.zero, playing: play);
  }

  int seeks = 0;
  Completer<void>? seekGate;
  // When set, a seek does not move the reported clock (an inserted ad break
  // that resets the timeline near zero and never converges).
  bool stick = false;
  @override
  Future<void> seek(Duration duration) async {
    seeks++;
    if (seekGate case final gate?) await gate.future;
    if (!stick) state = state.copyWith(position: duration);
  }

  Completer<void>? playGate;
  @override
  Future<void> play() async {
    if (playGate case final gate?) await gate.future;
    state = state.copyWith(playing: true);
  }
  @override
  Future<void> pause() async => state = state.copyWith(playing: false);
  @override
  Future<void> setRate(double rate) async => state = state.copyWith(rate: rate);
}

RoomPlayback _attach(WatchRoom room, _Backend backend, int Function() episode) {
  final player = Player(platformPlayer: backend);
  addTearDown(player.dispose);
  final binding = RoomPlayback(
    player,
    () => (
      id: episode(),
      title: '故事',
      match: CozyEpisodeMatch(number: episode()),
    ),
    session: room,
  );
  addTearDown(binding.dispose);
  return binding;
}

WatchRoom session({bool relay = false}) {
  final room = WatchRoom(
    relayOnlyForTest: relay,
    // Keep the peer-slow hint responsive in tests.
    peerSlowAfter: const Duration(milliseconds: 80),
  );
  addTearDown(room.dispose);
  return room;
}

RoomInvite parsed(String text) => RoomInvite.parse(text, allowLoopback: true);

Future<void> connect(
  WatchRoom host,
  WatchRoom guest, {
  bool reverse = false,
  RoomPlayback? owner,
}) async {
  final a = reverse ? guest : host;
  final b = reverse ? host : guest;
  await a.create(
    reverse ? InternetAddress.loopbackIPv6 : InternetAddress.loopbackIPv4,
    hosting: !reverse,
    broadcaster: owner,
  );
  expect(a.phase, RoomPhase.inviting, reason: a.notice);
  final invite = parsed(a.invite!.link);
  await b.join(invite, broadcaster: owner);
  await until(
    () => a.phase == RoomPhase.approval && b.phase == RoomPhase.waiting,
  );
  expect(a.code, matches(RegExp(r'^\d{6}$')));
  expect(b.code, a.code);
  expect(a.invite, isNull);
  expect(a.chat('before'), isFalse);
  expect(b.chat('before'), isFalse);
  expect(guest.remote, isNull);
  final replay = await RoomWire.connect(invite);
  replay.receive = (_) => fail('Consumed invitation was accepted');
  await until(() => replay.closed);
  // The approving side waits until it has verified the joining side's build.
  await until(() => a.peerAppVersion != null);
  expect(a.peerVersionMatches, isTrue);
  a.approve();
  await until(() => host.connected && guest.connected);
  expect(host.host, isTrue);
  expect(guest.host, isFalse);
  await until(() => host.peerSourcesReady && guest.peerSourcesReady);
}

void main() {
  for (final reverse in [false, true]) {
    test(
      'TLS direct, approval, one-time invitation and ephemeral chat reverse=$reverse',
      () async {
        final host = session(), guest = session();
        await connect(host, guest, reverse: reverse);
        expect(host.chat('a\nb'), isFalse);
        expect(host.chat('给你看看'), isTrue);
        expect(host.chat('too fast'), isFalse);
        await until(() => guest.unread == 1);
        expect(guest.messages.single, (mine: false, text: '给你看看'));
        expect(guest.chat('好'), isTrue);
        await until(() => host.messages.length == 2);
        expect(host.messages.last.text, '好');
        guest.end();
        await until(() => !host.active);
        expect(host.notice, '好友已退出，房间已解散');
        for (final room in [host, guest]) {
          expect(room.messages, isEmpty);
          expect(room.remote, isNull);
          expect(room.unread, 0);
          expect(room.code, isNull);
        }
      },
    );
  }

  WatchRoom quickRoom() {
    final room = WatchRoom(
      heartbeatTimeout: const Duration(milliseconds: 500),
      awayGrace: const Duration(milliseconds: 900),
      pulseInterval: const Duration(milliseconds: 150),
    );
    addTearDown(room.dispose);
    return room;
  }

  for (final reverse in [false, true]) {
    test('suspended guest recovers a lost wire reverse=$reverse', () async {
      final host = session(), guest = session();
      await connect(host, guest, reverse: reverse);
      final generation = guest.generation;
      expect(host.chat('before'), isTrue);
      await until(() => guest.messages.isNotEmpty);
      guest.setBackground(true);
      guest.dropWireForTest();
      await until(() => host.reconnecting && guest.reconnecting);
      expect(host.chat('offline'), isFalse);
      guest.report(true, false, ready: 4);
      guest.setBackground(false);
      await until(() => !host.reconnecting && !guest.reconnecting);
      expect(guest.generation, generation);
      await until(() => host.guestReady == 4);
      expect(guest.chat('after'), isTrue);
      await until(() => host.messages.length == 2);
      expect(guest.messages.first.text, 'before');
      guest.end();
      await until(() => !host.active);
    });
  }

  test('foreground playback tolerates a delayed burst of valid reports', () async {
    final host = session(), guest = session();
    await connect(host, guest);
    for (var i = 1; i <= 36; i++) {
      guest.report(true, false, ready: i);
    }
    await until(() => host.guestReady == 36 || !host.active);
    expect(host.guestReady, 36, reason: host.notice);
    expect(host.reconnecting || guest.reconnecting, isFalse);
    expect(host.chat('ok'), isTrue);
    await until(() => guest.messages.isNotEmpty);
  });

  test('foreground room still rejects excessive packet floods', () async {
    final host = session(), guest = session();
    await connect(host, guest);
    for (var i = 1; i <= 200; i++) {
      guest.report(true, false, ready: i);
    }
    await until(() => !host.active);
    expect(host.notice, '房间消息过于频繁，已断开');
  });

  test('foreground transport loss recovers without a lifecycle event', () async {
    final host = session(), guest = session();
    await connect(host, guest);
    final id = guest.generation;
    host.dropWireForTest();
    await until(() => host.reconnecting && guest.reconnecting);
    await until(() => !host.reconnecting && !guest.reconnecting);
    expect(guest.generation, id);
    expect(guest.chat('ok'), isTrue);
    await until(() => host.messages.isNotEmpty);
  });

  test('returning guest follows a seek made while disconnected', () async {
    final host = session(), guest = session();
    final main = _Backend(), other = _Backend();
    final owner = _attach(host, main, () => 1);
    final viewer = _attach(guest, other, () => 1);
    await connect(host, guest, owner: owner);
    await until(() => guest.remote != null);
    viewer.follow();
    await until(() => host.guestReady > 0 && !guest.remote!.buffering);
    guest.setBackground(true);
    guest.dropWireForTest();
    await until(() => host.reconnecting);
    const target = Duration(minutes: 2);
    await main.seek(target);
    await until(() => owner.syncRound > guest.remote!.sync);
    guest.setBackground(false);
    await until(() => other.state.position == target &&
        host.guestReady == owner.syncRound && !guest.remote!.buffering);
    expect(viewer.following, isTrue);
    host.end();
  });

  test('lost wire expires if the guest never returns', () async {
    final host = quickRoom(), guest = quickRoom();
    await connect(host, guest);
    guest.setBackground(true);
    await until(() => host.peerAway);
    guest.dropWireForTest();
    await until(() => host.reconnecting);
    await until(() => !host.active && !guest.active);
    expect(host.notice, '连接中断，房间已关闭');
    expect(guest.reconnecting, isFalse);
  });

  test('switching to the background keeps the room alive', () async {
    final host = quickRoom(), guest = quickRoom();
    await connect(host, guest);
    guest.setBackground(true);
    await Future<void>.delayed(const Duration(milliseconds: 750));
    expect(host.connected, isTrue);
    expect(host.notice, isNull);
    guest.setBackground(false);
    await Future<void>.delayed(const Duration(milliseconds: 750));
    expect(host.connected, isTrue);
    expect(guest.connected, isTrue);
    host.setBackground(true);
    await Future<void>.delayed(const Duration(milliseconds: 750));
    expect(guest.connected, isTrue);
    expect(host.connected, isTrue);
    host.setBackground(false);
    await Future<void>.delayed(const Duration(milliseconds: 750));
    expect(host.connected, isTrue);
    expect(guest.connected, isTrue);
  });

  test('an abandoned backgrounded peer expires after the away grace', () async {
    final host = quickRoom(), guest = quickRoom();
    await connect(host, guest);
    guest.setBackground(true);
    guest.stopHeartbeatForTest();
    await until(() => !host.active);
    expect(host.notice, '连接中断，房间已关闭');
  });

  test('peer closing the room ends the other side immediately', () async {
    final host = session(), guest = session();
    await connect(host, guest);
    host.end();
    await until(() => !guest.active);
    expect(guest.notice, '房主已解散房间');
    expect(host.active, isFalse);
  });

  test(
    'reject non-room input, local services, invalid frames and private titles',
    () {
      final part = 'a' * 43;
      String link(String ip) => 'cozytv://host/1/$ip/4012#$part.$part';
      for (final ip in [
        '127.0.0.1',
        '::1',
        '::ffff:127.0.0.1',
        '0.0.0.0',
        '255.255.255.255',
        '169.254.169.254',
        'example.com',
        'ff02::1',
      ]) {
        expect(
          () => RoomInvite.parse(link(ip)),
          throwsFormatException,
          reason: ip,
        );
      }
      expect(
        RoomInvite.parse(link('2001:db8::a')).address.address,
        '2001:db8::a',
      );
      expect(RoomInvite.parse(link('192.168.10.1')).port, 4012);
      expect(publicRoomTitle('https://host/movie?token=abc'), '网盘视频');
      expect(publicRoomTitle('/Users/local/folder/file.mp4'), '网盘视频');
      expect(RoomFrame.parse({'op': 'state', 't': 'test', 'p': 9999}), isNull);
    },
  );

  test(
    'bad pin, wrong secret and stalled handshake cannot consume the invitation',
    () async {
      final host = session(), guest = session();
      await host.create(InternetAddress.loopbackIPv4, hosting: true);
      final invite = host.invite! as RoomInvite;
      final stalled = await Socket.connect(invite.address, invite.port);
      addTearDown(stalled.destroy);
      await guest.join(parsed(invite.link.replaceFirst(invite.pin, 'x' * 43)));
      expect(guest.active, isFalse);
      await guest.join(
        parsed("${invite.link.split('.').take(4).join('.')}.${'a' * 43}"),
      );
      await until(() => !guest.active);
      expect(host.phase, RoomPhase.inviting);
      await guest.join(invite);
      await until(() => host.phase == RoomPhase.approval);
      host.end();
      await until(() => !guest.active);
      expect(guest.connected, isFalse);
    },
  );

  for (final bad in [
    {'op': 'state'},
    {'op': 'resync', 'sync': 1, 'p': 50000},
    {'op': 'chat', 'text': '字' * 1400},
    {'op': 'open', 'url': 'file:///private'},
  ]) {
    test(
      'reject unauthorized or oversized guest packet ${bad['op']}',
      () async {
        final host = session();
        await host.create(InternetAddress.loopbackIPv4, hosting: true);
        final wire = await RoomWire.connect(host.invite! as RoomInvite);
        addTearDown(wire.close);
        wire.receive = (p) {
          if (p['op'] == 'check') {
            wire.send({
              'op': 'app',
              'app': [cozyAppVersion, cozyAppBuild],
            });
          } else if (p['op'] == 'accept') {
            wire.send(bad);
          }
        };
        await until(() => host.phase == RoomPhase.approval);
        await until(() => host.peerAppVersion != null);
        host.approve();
        await until(() => !host.active);
        expect(host.messages, isEmpty);
      },
    );
  }

  test('manual sync repairs both paused decoders at the same frame once', () async {
    final host = session(), guest = session();
    final main = _Backend(), other = _Backend();
    main.state = main.state.copyWith(playing: true, position: const Duration(minutes: 5));
    final a = _attach(host, main, () => 1);
    final b = _attach(guest, other, () => 1);
    await connect(host, guest, owner: a);
    await until(() => guest.remote != null);
    b.follow();
    await until(() => main.state.playing && other.state.playing);
    other.buffering(true);
    main.buffering(true);
    await until(() => host.guestBuffering && !main.state.playing && !other.state.playing);
    expect(host.guestWait, RoomWait.cache);
    final before = (main.seeks, other.seeks);
    expect(main.state.position, other.state.position);
    expect(host.requestSync(), isTrue);
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect((main.seeks, other.seeks), (before.$1 + 1, before.$2 + 1));
    expect(main.state.playing || other.state.playing, isFalse);
    main.buffering(false);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(main.state.playing || other.state.playing, isFalse);
    other.buffering(false);
    await until(() => main.state.playing && other.state.playing);
    expect(host.guestWait, isNull);
    expect((main.seeks, other.seeks), (before.$1 + 1, before.$2 + 1));
    host.end();
  });

  for (final byHost in [true, false]) {
    test(
      'one manual alignment to the host, initiated by host = $byHost',
      () async {
        final host = session(), guest = session();
        final main = _Backend(), other = _Backend();
        main.state = main.state.copyWith(
          position: const Duration(seconds: 10),
          playing: byHost,
        );
        final owner = _attach(host, main, () => 1);
        final viewer = _attach(guest, other, () => 1);
        await connect(host, guest, owner: owner);
        await until(() => guest.remote != null);
        expect(guest.requestSync(), isFalse);
        expect(host.requestSync(), isFalse);
        viewer.follow();
        await until(
          () =>
              host.guestReady > 0 &&
              !guest.remote!.buffering &&
              other.state.playing == byHost,
        );
        final round = host.guestReady;
        other.state = other.state.copyWith(
          position: const Duration(seconds: 3),
        );
        final requester = byHost ? host : guest;
        expect(requester.requestSync(), isTrue);
        expect(requester.requestSync(), isFalse);
        await until(
          () =>
              host.guestReady > round &&
              !guest.remote!.buffering &&
              other.state.playing == byHost,
        );
        expect(host.guestReady, round + 1);
        expect(other.state.position, main.state.position);
        expect(main.state.playing, byHost);
        expect(main.seeks, 0);
        expect(other.seeks, 2);
        host.end();
        await until(() => !guest.active);
        expect(requester.canSync, isFalse);
      },
    );
  }

  test(
    'a starved follower tells the host its network is the problem',
    () async {
      final host = session(), guest = session();
      final main = _Backend(), other = _Backend();
      main.state = main.state.copyWith(
        playing: true,
        position: const Duration(seconds: 30),
      );
      final a = _attach(host, main, () => 1);
      final b = _attach(guest, other, () => 1);
      await connect(host, guest, owner: a);
      b.follow();
      await until(
        () =>
            host.guestReady > 0 && !guest.remote!.buffering && other.state.playing,
      );
      expect(host.peerSlow, isFalse);
      other.buffering(true);
      await until(() => host.peerSlow);
      other.buffering(false);
      await until(() => !host.peerSlow);
      host.end();
    },
  );

  test('a starved host tells the guest its network is the problem', () async {
    final host = session(), guest = session();
    final main = _Backend(), other = _Backend();
    main.state = main.state.copyWith(
      playing: true,
      position: const Duration(seconds: 30),
    );
    final a = _attach(host, main, () => 1);
    final b = _attach(guest, other, () => 1);
    await connect(host, guest, owner: a);
    b.follow();
    await until(
      () =>
          host.guestReady > 0 && !guest.remote!.buffering && other.state.playing,
    );
    expect(guest.peerSlow, isFalse);
    main.buffering(true);
    await until(() => guest.peerSlow);
    await Future<void>.delayed(const Duration(milliseconds: 5500));
    expect(main.state.playing || other.state.playing, isFalse);
    main.buffering(false);
    await until(() => main.state.playing && other.state.playing);
    await until(() => !guest.peerSlow);
    host.end();
  });

  test('host catching up to the guest is not a frozen decoder', () async {
    final host = session(), guest = session();
    final main = _Backend(), other = _Backend();
    main.state = main.state.copyWith(
      playing: true,
      position: const Duration(minutes: 5),
    );
    final owner = _attach(host, main, () => 1);
    final viewer = _attach(guest, other, () => 1);
    await connect(host, guest, owner: owner);
    await until(() => guest.remote != null);
    viewer.follow();
    await until(() => main.state.playing && other.state.playing);
    final seeks = other.seeks;
    var held = false;
    guest.addListener(() {
      if (guest.remote?.buffering == true) held = true;
    });
    // One host update arrives just before the decoder publishes its sample.
    const burst = Duration(seconds: 301);
    main.position(burst);
    await until(() => guest.remote?.position == burst.inMilliseconds);
    other.position(burst);
    for (var n = 2; n <= 3; n++) {
      final at = Duration(seconds: 300 + n);
      other.position(at);
      await Future<void>.delayed(const Duration(milliseconds: 1100));
      main.position(at);
      await until(() => guest.remote?.position == at.inMilliseconds);
      await Future<void>.delayed(const Duration(milliseconds: 650));
      expect(held, isFalse);
      expect(viewer.needsManualSync, isFalse);
      expect(main.state.playing && other.state.playing, isTrue);
      expect(other.seeks, seeks);
    }
    host.end();
  });

  test('moving clocks tolerate jitter across the hard seek threshold', () async {
    final host = session(), guest = session();
    final main = _Backend(), other = _Backend();
    main.state = main.state.copyWith(
      playing: true,
      position: const Duration(minutes: 5),
    );
    final owner = _attach(host, main, () => 1);
    final viewer = _attach(guest, other, () => 1);
    await connect(host, guest, owner: owner);
    await until(() => guest.remote != null);
    viewer.follow();
    await until(() => main.state.playing && other.state.playing);
    final initial = other.seeks;
    var held = false;
    host.addListener(() {
      if (host.guestBuffering) held = true;
    });
    for (var i = 1; i <= 8; i++) {
      final at = Duration(milliseconds: 300000 + 500 * i);
      // A late sample momentarily pushes a 2.6s offset past 3s.
      other.position(at + Duration(milliseconds: i.isEven ? 3200 : 2600));
      main.position(at);
      await until(() => guest.remote?.position == at.inMilliseconds);
      expect(main.state.playing && other.state.playing, isTrue);
      expect(held, isFalse);
      expect(other.seeks, initial);
      expect(viewer.needsManualSync, isFalse);
    }
    // A consistent large offset must still trigger a single shared repair.
    for (var i = 9; i <= 16 && !held; i++) {
      final at = Duration(milliseconds: 300000 + 500 * i);
      other.position(at + const Duration(seconds: 5));
      main.position(at);
      await until(() => held || guest.remote?.position == at.inMilliseconds);
    }
    await until(() => other.seeks == initial + 1);
    await until(() => main.state.playing && other.state.playing);
    expect(held, isTrue);
    expect(other.state.position, main.state.position);
    host.end();
  });

  test('a silent frozen follower cannot repeatedly chase the host', () async {
    final host = session(), guest = session();
    final main = _Backend(), other = _Backend();
    main.state = main.state.copyWith(playing: true, position: const Duration(minutes: 5));
    final a = _attach(host, main, () => 1);
    final b = _attach(guest, other, () => 1);
    await connect(host, guest, owner: a);
    await until(() => guest.remote != null);
    b.follow();
    await until(() => main.state.playing && other.state.playing);
    final initial = other.seeks;
    for (var attempt = 1; attempt <= 2; attempt++) {
      // Only the host clock moves. Neither decoder reports buffering.
      await Future<void>.delayed(const Duration(milliseconds: 650));
      main.position(main.state.position + const Duration(seconds: 1));
      await until(() => !main.state.playing && host.guestReady == 0);
      if (attempt == 1) {
        await until(() => main.state.playing && other.state.playing);
      }
    }
    await Future<void>.delayed(const Duration(milliseconds: 1100));
    expect(other.seeks, initial + 1);
    expect(b.needsManualSync, isTrue);
    expect(main.state.playing || other.state.playing, isFalse);
    expect(host.requestSync(), isTrue);
    await until(() => main.state.playing && other.state.playing);
    expect(b.needsManualSync, isFalse);
    host.end();
  });

  test('a buffering follower is not re-seeked into a blank loop', () async {
    final host = session(), guest = session();
    final main = _Backend(), other = _Backend();
    main.state = main.state.copyWith(
      playing: true,
      position: const Duration(seconds: 30),
    );
    final a = _attach(host, main, () => 1);
    final b = _attach(guest, other, () => 1);
    await connect(host, guest, owner: a);
    b.follow();
    await until(
      () =>
          host.guestReady > 0 && !guest.remote!.buffering && other.state.playing,
    );
    final seeksBefore = other.seeks;
    // The follower falls 6s behind while its decoder is still buffering. A seek
    // here would re-blank the video and restart the buffer, so the room loops
    // "(advance, snap back)" over a black frame. It must wait instead.
    other.state = other.state.copyWith(
      position: const Duration(seconds: 24),
      buffering: true,
    );
    other.buffering(true);
    await Future<void>.delayed(const Duration(seconds: 2));
    expect(other.seeks, seeksBefore);
    // Once the buffer fills, a single realign brings it back to the host.
    other.buffering(false);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    other.buffering(true);
    expect(main.state.playing, isFalse);
    expect(other.seeks, seeksBefore);
    other.stick = true;
    other.buffering(false);
    await until(() => other.seeks > seeksBefore);
    expect(main.state.playing || other.state.playing, isFalse);
    expect(host.guestReady, 0);
    await Future<void>.delayed(const Duration(milliseconds: 1600));
    expect(other.seeks, seeksBefore + 1);
    other.position(main.state.position);
    await until(() => main.state.playing && other.state.playing);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(other.state.position, main.state.position);
    host.end();
    await until(() => !guest.active);
  });

  test(
    'host holds for matching readiness; slow guest never chases heartbeats',
    () async {
      final host = session(), guest = session();
      final main = _Backend(), other = _Backend();
      main.state = main.state.copyWith(
        playing: true,
        position: const Duration(seconds: 10),
      );
      other.state = other.state.copyWith(buffering: true);
      RoomPlayback attach(WatchRoom room, _Backend backend) {
        final player = CozyPlayer(platformPlayer: backend, onFailure: fail);
        addTearDown(player.dispose);
        final playback = RoomPlayback(
          player,
          () => (id: 1, title: '测试', match: const CozyEpisodeMatch()),
          session: room,
        );
        addTearDown(playback.dispose);
        return playback;
      }

      final a = attach(host, main), b = attach(guest, other);
      await host.create(
        InternetAddress.loopbackIPv4,
        hosting: true,
        broadcaster: a,
      );
      expect(main.state.playing, isFalse);
      await a.player.play();
      expect(main.state.playing, isFalse);
      await guest.join(host.invite!);
      await until(
        () =>
            host.phase == RoomPhase.approval &&
            guest.phase == RoomPhase.waiting,
      );
      await until(() => host.peerAppVersion != null);
      host.approve();
      await until(() => guest.remote != null);
      expect(main.state.playing, isFalse);
      b.follow();
      await until(() => other.seeks == 1 && host.guestBuffering);
      await Future<void>.delayed(const Duration(milliseconds: 550));
      expect(main.state.playing || other.state.playing, isFalse);
      other.buffering(false);
      await until(() => main.state.playing && other.state.playing);
      final initial = host.guestReady;
      expect(initial, greaterThan(0));
      // Simulate a persistent clock discrepancy well beyond the old 700ms
      // threshold for longer than the old seek cooldown.
      other.state = other.state.copyWith(position: const Duration(seconds: 7));
      await Future<void>.delayed(const Duration(milliseconds: 1850));
      expect(other.seeks, 1);
      expect(other.state.rate, greaterThan(1));
      await b.player.seek(const Duration(seconds: 5));
      expect(other.seeks, 1);
      other.state = other.state.copyWith(buffering: true);
      await a.player.seek(const Duration(seconds: 27));
      await until(() => guest.remote!.position == 27000 && other.seeks == 2);
      expect(main.state.playing || other.state.playing, isFalse);
      final previous = guest.remote!.sync;
      await a.player.seek(const Duration(seconds: 45));
      await until(() => guest.remote!.position == 45000 && other.seeks == 3);
      expect(guest.remote!.sync, greaterThan(previous));
      guest.report(true, false, ready: previous);
      await Future<void>.delayed(const Duration(milliseconds: 800));
      expect(main.state.playing || other.state.playing, isFalse);
      expect(other.seeks, 3);
      other.buffering(false);
      await until(() => main.state.playing && other.state.playing);
      expect(other.state.position, main.state.position);
      // A follower's network stall holds the host so the two stall together and
      // never drift apart; the follower must not be left to chase forever.
      other.buffering(true);
      await until(() => !main.state.playing);
      expect(other.seeks, 3);
      other.buffering(false);
      await until(() => main.state.playing && other.state.playing);
      expect(other.seeks, 3);
      await a.player.pause();
      await a.player.seek(const Duration(seconds: 53));
      await until(
        () => other.seeks == 4 && host.guestReady == guest.remote!.sync,
      );
      expect(main.state.playing || other.state.playing, isFalse);
      host.end();
      await until(() => !guest.active);
      await b.player.play();
      expect(other.state.playing, isTrue);
    },
  );

  test('episode change cancels the previous room ad skip', () async {
    final host = session(), guest = session();
    final main = _Backend()..stick = true;
    final player = CozyPlayer(platformPlayer: main, onFailure: fail);
    addTearDown(player.dispose);
    int? episode = 1;
    final owner = RoomPlayback(
      player,
      () => episode == null
          ? null
          : (
              id: episode,
              title: '故事',
              match: CozyEpisodeMatch(number: episode),
            ),
      session: host,
    );
    addTearDown(owner.dispose);
    await connect(host, guest, owner: owner);
    await until(() => guest.remote != null);
    main.position(const Duration(minutes: 39));
    main.position(Duration.zero);
    await until(() => guest.adSkipping);
    episode = null;
    owner.prepareOpen(play: true);
    expect(host.showAdNotice, isFalse);
    await player.open(const Playlist([]), play: false);
    episode = 2;
    main.position(Duration.zero);
    await until(() => guest.remote?.episode == 2);
    expect(guest.remote!.position, 0);
    expect(guest.remote!.skip, isFalse);
    expect(guest.showAdNotice, isFalse);
    host.end();
  });

  test('history resume waits for the actual clock even with cache beyond target', () async {
    final host = session(), guest = session();
    final main = _Backend(), other = _Backend();
    main.state = main.state.copyWith(
      duration: Duration.zero,
      buffer: const Duration(minutes: 5, seconds: 30),
      playing: false,
    );
    RoomPlayback attach(WatchRoom room, _Backend backend) {
      final player = CozyPlayer(platformPlayer: backend, onFailure: fail);
      addTearDown(player.dispose);
      final playback = RoomPlayback(
        player,
        () => (id: 1, title: '故事', match: const CozyEpisodeMatch()),
        session: room,
      );
      addTearDown(playback.dispose);
      return playback;
    }

    final owner = attach(host, main), viewer = attach(guest, other);
    await connect(host, guest, owner: owner);
    const resume = Duration(minutes: 5);
    owner.prepareOpen(play: true, start: resume);
    main.state = main.state.copyWith(duration: const Duration(minutes: 40));
    await until(() => guest.remote != null);
    expect(guest.remote!.position, resume.inMilliseconds);
    main.position(resume);
    other.stick = true;
    other.state = other.state.copyWith(buffer: const Duration(minutes: 6));
    viewer.follow();
    await until(() => other.seeks == 1);
    await Future<void>.delayed(const Duration(milliseconds: 3500));
    expect(host.guestReady, 0);
    expect(main.state.playing || other.state.playing, isFalse);
    expect(other.seeks, 1);
    other.position(const Duration(minutes: 5));
    await until(() => main.state.playing && other.state.playing);
    expect(viewer.following, isTrue);
    host.end();
    await until(() => !guest.active);
  });

  testWidgets('guest joining after controls mount sees the ad notice', (tester) async {
    final dm = CozyDanmaku();
    addTearDown(dm.dispose);
    final guest = session()..phase = RoomPhase.connected;
    await tester.pumpWidget(MaterialApp(home: Center(child: dm.roomStatus())));
    const notice = '正在跳过广告，请稍后…';
    expect(find.text(notice), findsNothing);
    guest.remote = const RoomFrame(
      title: '故事',
      episode: 1,
      season: null,
      revision: 1,
      sync: 2,
      position: 301000,
      duration: 2400000,
      rate: 1,
      playing: false,
      buffering: true,
      afterAd: true,
    );
    dm.roomPlayback = _attach(guest, _Backend(), () => 1);
    await tester.pump();
    expect(dm.roomPlayback!.landingDetails, isNotNull);
    expect(find.text('正在对齐播放进度，请稍后…'), findsNothing);
    guest.markAdSkipping(true);
    await tester.pump();
    expect(find.text(notice), findsOneWidget);
    guest.markAdSkipping(false);
    await tester.pump(const Duration(milliseconds: 1501));
    expect(find.text(notice), findsNothing);
    dm.roomPlayback!.dispose();
  });

  test('only the newest drag survives a pending seek and sync taps', () async {
    final host = session(), guest = session();
    final main = _Backend(), other = _Backend();
    main.state = main.state.copyWith(playing: true);
    RoomPlayback attach(WatchRoom room, _Backend backend) {
      final player = CozyPlayer(platformPlayer: backend, onFailure: fail);
      addTearDown(player.dispose);
      final playback = RoomPlayback(
        player,
        () => (id: 1, title: '故事', match: const CozyEpisodeMatch()),
        session: room,
      );
      addTearDown(playback.dispose);
      return playback;
    }
    final owner = attach(host, main), viewer = attach(guest, other);
    final a = owner.player as CozyPlayer, b = viewer.player as CozyPlayer;
    await connect(host, guest, owner: owner);
    await until(() => guest.remote != null);
    viewer.follow();
    await until(() => main.state.playing && other.state.playing);
    final firstHost = main.seekGate = Completer<void>();
    final firstGuest = other.seekGate = Completer<void>();
    final first = a.seek(const Duration(seconds: 90));
    await until(() => other.seeks == 1);
    expect(a.seekLoading.value && b.seekLoading.value, isTrue);
    final second = a.seek(const Duration(seconds: 60));
    const target = Duration(seconds: 20);
    final last = a.seek(target);
    final round = owner.syncRound;
    await until(() => guest.remote?.sync == round);
    expect(host.requestSync(), isFalse);
    expect(guest.requestSync(), isFalse);
    expect(main.seeks, 1);
    firstHost.complete();
    await Future.wait([first, second, last]);
    expect(main.seeks, 2);
    expect(main.state.position, target);
    other.buffering(true);
    firstGuest.complete();
    await until(() => other.state.position == target);
    expect(other.seeks, 2);
    await Future<void>.delayed(const Duration(milliseconds: 600));
    expect(main.state.playing || other.state.playing, isFalse);
    expect(a.seekLoading.value && b.seekLoading.value, isTrue);
    expect(host.requestSync(), isFalse);
    other.buffering(false);
    await until(() => main.state.playing && other.state.playing);
    expect(a.seekLoading.value || b.seekLoading.value, isFalse);
    expect(owner.syncRound, round);
    expect(main.state.position, target);
    expect(other.state.position, target);
    await until(() => host.canSync && guest.canSync);

    // A missed landing may be retried, but a later drag supersedes the
    // repair even if its native command is still outstanding.
    main.stick = true;
    await a.seek(const Duration(seconds: 70));
    await until(() => guest.remote?.position == 70000 && guest.canSync);
    expect(main.state.playing || other.state.playing, isFalse);
    final retry = main.seekGate = Completer<void>();
    main.stick = false;
    final count = main.seeks;
    expect(guest.requestSync(), isTrue);
    await until(() => main.seeks == count + 1);
    expect(host.requestSync(), isFalse);
    const latest = Duration(seconds: 40);
    final finalSeek = a.seek(latest);
    retry.complete();
    await finalSeek;
    await until(() => main.state.playing && other.state.playing);
    expect(main.state.position, latest);
    expect(other.state.position, latest);
    expect(a.seekLoading.value || b.seekLoading.value, isFalse);
    host.end();
  });

  test('after history playback a seek across a gap confirms both paused outputs', () async {
    final host = session(), guest = session();
    final main = _Backend(), other = _Backend();
    RoomPlayback attach(WatchRoom room, _Backend backend) {
      final player = CozyPlayer(platformPlayer: backend, onFailure: fail);
      addTearDown(player.dispose);
      final playback = RoomPlayback(
        player,
        () => (id: 1, title: '故事', match: const CozyEpisodeMatch()),
        session: room,
      );
      addTearDown(playback.dispose);
      return playback;
    }

    final owner = attach(host, main), viewer = attach(guest, other);
    await connect(host, guest, owner: owner);
    const resume = Duration(minutes: 2);
    owner.prepareOpen(play: true, start: resume);
    main.position(resume);
    await until(() => guest.remote?.position == resume.inMilliseconds);
    viewer.follow();
    await until(() => main.state.playing && other.state.playing);
    final last = owner.syncRound;
    main.stick = other.stick = true;
    await owner.player.seek(const Duration(minutes: 5));
    await until(() => guest.remote!.sync > last && !other.state.playing);
    final round = owner.syncRound;
    expect(guest.remote!.afterAd, isFalse);
    // A failed seek can leave both on the old frame.
    await Future<void>.delayed(const Duration(milliseconds: 1700));
    expect(owner.syncRound, round);
    expect(main.state.playing || other.state.playing, isFalse);
    const actual = Duration(seconds: 308);
    main.position(actual);
    other.position(const Duration(seconds: 311));
    await until(() => host.guestLanding?.position == 311000);
    expect(owner.landingDetails, contains('好友 311.000 秒'));
    expect(main.state.playing || other.state.playing, isFalse);
    other.buffering(true);
    other.position(actual);
    await until(() => host.guestWait == RoomWait.cache);
    expect(host.guestLanding, isNull);
    expect(owner.syncRound, round);
    other.buffering(false);
    await until(() => main.state.playing && other.state.playing);
    expect(owner.syncRound, round + 1);
    expect(guest.remote!.position, actual.inMilliseconds);
    host.end();
  });

  for (final scenario in [
    'normal',
    'miss',
    'same frame',
    'different frames',
    'fast skip after drag',
    'guest ready first',
  ]) {
    test('a break is skipped on the host only: $scenario', () async {
      final host = session(), guest = session();
      final main = _Backend(), other = _Backend();

      main.state = main.state.copyWith(
        position: const Duration(minutes: 5),
        playing: true,
      );
      other.state = other.state.copyWith(
        position: const Duration(minutes: 5),
        playing: true,
      );
      RoomPlayback attach(WatchRoom room, _Backend backend) {
        final player = CozyPlayer(platformPlayer: backend, onFailure: fail);
        addTearDown(player.dispose);
        final playback = RoomPlayback(
          player,
          () => (id: 1, title: '故事', match: const CozyEpisodeMatch()),
          session: room,
        );
        addTearDown(playback.dispose);
        return playback;
      }

      final owner = attach(host, main), viewer = attach(guest, other);
      await connect(host, guest, owner: owner);
      await until(() => guest.remote != null);
      var sawSkip = false;
      var staleRelease = false;
      final initialSync = guest.remote!.sync;
      guest.addListener(() {
        final frame = guest.remote;
        if (frame == null) return;
        if (frame.skip && guest.adSkipping) sawSkip = true;
        if (sawSkip && !frame.skip && frame.sync == initialSync) {
          staleRelease = true;
        }
      });
      viewer.follow();
      await until(() => other.state.playing && host.guestFollowing);
      final fast = scenario == 'fast skip after drag';
      if (fast) {
        await owner.player.seek(const Duration(seconds: 298));
        await until(() => guest.remote!.sync > initialSync && main.state.playing && other.state.playing);
      }
      main.position(const Duration(minutes: 5));
      await Future<void>.delayed(const Duration(milliseconds: 200));

      final round = guest.remote!.sync;
      final seeks = other.seeks;
      // The inserted break reports its own clock near zero.
      main.position(const Duration(seconds: 1));
      await until(() => host.adSkipping);
      expect(host.showAdNotice, isTrue);
      if (fast) {
        main.position(const Duration(seconds: 301));
        await until(() => guest.remote!.afterAd);
        expect(guest.remote!.skip, isFalse);
        expect(guest.showAdNotice, isTrue);
        await until(() => main.state.playing && other.state.playing);
        expect(host.showAdNotice, isTrue);
        await until(() => !guest.showAdNotice && !host.showAdNotice);
        host.end();
        return;
      }
      // The host announces its own skip, so the guest shows the same state even
      // though its own decoder never saw the break's zero clock.
      await until(() => guest.adSkipping && guest.remote!.skip);
      await Future<void>.delayed(const Duration(milliseconds: 600));
      expect(guest.remote!.sync, round, reason: '跳广告不应该给好友发新一轮');
      expect(other.seeks, seeks, reason: '好友不参与跳广告');
      expect(guest.remote!.position, 300000);
      expect(guest.remote!.playing, isFalse);
      expect(other.state.playing, isFalse);
      expect(main.state.playing, isTrue, reason: '房主自己跳广告不停播');

      final miss = scenario == 'miss';
      // The first follower seek completes but the decoder stays on the ad
      // clock. It must not report ready or chase a moving target.
      if (miss) {
        other.position(const Duration(seconds: 2));
        other.stick = true;
      }
      // The host's clock returns to the programme one second further on.
      main.position(const Duration(minutes: 5, seconds: 1));
      await until(() => guest.remote!.sync > round && other.seeks == seeks + 1);
      expect(sawSkip, isTrue);
      expect(staleRelease, isFalse);
      if (scenario == 'guest ready first') {
        main.buffering(true);
        await until(() => host.guestReady == owner.syncRound);
        await Future<void>.delayed(const Duration(milliseconds: 1700));
        expect(guest.adSkipping || host.adSkipping, isFalse);
        expect(guest.showAdNotice, isTrue);
        expect(host.showAdNotice, isTrue);
        expect(main.state.playing || other.state.playing, isFalse);
        final resume = other.playGate = Completer<void>();
        main.buffering(false);
        await until(() => guest.remote!.playing);
        expect(guest.showAdNotice, isTrue);
        expect(other.state.playing, isFalse);
        resume.complete();
        await until(() => main.state.playing && other.state.playing);
        await until(() => !host.showAdNotice && !guest.showAdNotice);
        expect(other.seeks, seeks + 1);
        host.end();
        return;
      }
      if (scenario == 'different frames') {
        main.stick = other.stick = true;
        main.position(const Duration(minutes: 5, seconds: 4));
        other.position(const Duration(minutes: 5, seconds: 7));
        final syncing = guest.remote!.sync;
        await until(() => host.guestLanding?.position == 307000);
        expect(owner.landingDetails, contains('好友 307.000 秒'));
        expect(guest.adSkipping, isFalse);
        await Future<void>.delayed(const Duration(milliseconds: 2700));
        expect(guest.remote!.sync, syncing);
        expect(main.state.playing || other.state.playing, isFalse);
        expect(host.guestReady, 0);
        other.buffering(true);
        other.position(const Duration(minutes: 5, seconds: 4));
        await until(() => host.guestWait == RoomWait.cache);
        expect(host.guestLanding, isNull);
        expect(main.state.playing || other.state.playing, isFalse);
        other.buffering(false);
        await until(() => main.state.playing && other.state.playing);
        expect(guest.remote!.sync, syncing + 1);
        host.end();
        return;
      }
      if (scenario == 'same frame') {
        // Both decoders settle at the next playable frame, not at the
        // intermediate time-pos the host announced during the seek.
        const actual = Duration(minutes: 5, seconds: 4);
        main.stick = other.stick = true;
        main.position(actual);
        other.position(actual);
        await until(() => main.state.playing && other.state.playing);
        expect(main.state.position, actual);
        expect(other.state.position, actual);
        expect(guest.remote!.position, actual.inMilliseconds);
        expect(guest.adSkipping, isFalse);
        host.end();
        return;
      }
      expect(guest.adSkipping, isFalse);
      expect(host.guestReady, 0);
      final hostSeeks = main.seeks;
      if (miss) {
        // The host clock also settles on the wrong segment after pausing.
        main.state = main.state.copyWith(position: const Duration(minutes: 5, seconds: 4));
        other.buffering(true);
        await Future<void>.delayed(const Duration(milliseconds: 1800));
        expect(other.seeks, seeks + 1);
        expect(guest.showAdNotice && host.showAdNotice, isTrue);
        expect(main.state.playing || other.state.playing, isFalse);
        other.stick = false;
        other.buffering(false);
      }
      await until(() => main.state.playing && other.state.playing);
      expect(main.seeks, hostSeeks + (miss ? 1 : 0));
      expect(main.state.position, other.state.position);
      expect(other.seeks, seeks + (miss ? 2 : 1));
      expect(guest.adSkipping, isFalse);
      expect(host.adSkipping, isFalse);
      expect(other.state.position, const Duration(minutes: 5, seconds: 1));
      host.end();
      await until(() => !guest.active);
    });
  }

  test('opt-in playback, seek, pause on buffering, rate and stop following on episode change', () async {
    final host = session(), guest = session();
    final main = _Backend(), other = _Backend();
    main.state = main.state.copyWith(
      position: const Duration(minutes: 5),
      playing: true,
      rate: 1.5,
    );
    var episode = 1;
    final owner = _attach(host, main, () => episode);
    _attach(host, _Backend(), () => 99);
    final viewer = _attach(guest, other, () => 1);
    await connect(host, guest, owner: owner);
    await until(() => guest.remote != null);
    expect(other.state.playing, isFalse);
    expect(other.seeks, 0);
    other.state = other.state.copyWith(duration: const Duration(minutes: 2));
    viewer.follow();
    expect(viewer.following, isFalse);
    other.state = other.state.copyWith(duration: main.state.duration);
    viewer.follow();
    await until(() => other.state.playing && host.guestFollowing);
    expect(other.state.rate, 1.5);
    expect(other.state.position, main.state.position);
    main.state = main.state.copyWith(buffering: true);
    await until(() => !other.state.playing);
    main.state = main.state.copyWith(
      buffering: false,
      position: const Duration(minutes: 10),
    );
    await until(() => other.seeks == 2);
    expect(other.state.position.inSeconds, closeTo(600, 1));
    episode = 2;
    await until(() => !viewer.following && !host.guestFollowing);
    expect(other.state.rate, 1.0);
    expect(other.state.playing, isFalse);
    expect(viewer.mismatch, isNotNull);
    expect(main.seeks, 0);
    expect(guest.remote!.episode, 2);
    owner.dispose();
    expect(owner.current, isNull);
    await until(() => host.hostSelecting && guest.hostSelecting);
    expect(host.active && guest.active, isTrue);
    expect(guest.remote, isNull);
    host.end();
    await until(() => !guest.active);
  });

  test(
    'detaching a player keeps the room waiting instead of ending it',
    () async {
      final host = session();
      final owner = _attach(host, _Backend(), () => 1);
      await host.create(
        InternetAddress.loopbackIPv4,
        hosting: true,
        broadcaster: owner,
      );
      expect(host.invite, isNotNull);
      expect(owner.current, isNotNull);
      owner.dispose();
      expect(owner.current, isNull);
      await until(() => host.hostSelecting);
      expect(host.active, isTrue);
      expect(host.invite, isNotNull);
      host.end();
      await until(() => !host.active);
    },
  );

  test(
    'switching away from a shared player disables follow and publishing',
    () async {
      final host = session(), guest = session();
      final owner = _attach(host, _Backend(), () => 1);
      final viewer = _attach(guest, _Backend(), () => 1);
      await connect(host, guest, owner: owner);
      await until(() => guest.remote != null);
      viewer.follow();
      await until(() => host.guestFollowing);
      viewer.dispose();
      viewer.follow();
      expect(viewer.following, isFalse);
      await until(() => !host.guestFollowing);
      expect(guest.connected, isTrue);
      owner.dispose();
      expect(owner.current, isNull);
      await until(() => host.hostSelecting && guest.hostSelecting);
      expect(host.active && guest.active, isTrue);
      expect(guest.remote, isNull);
      host.end();
      await until(() => !guest.active);
    },
  );

  test('verified source and episode carry player time and a temporary danmaku offset', () async {
    final host = session(), guest = session();
    final main = _Backend(), other = _Backend();
    main.state = main.state.copyWith(
      position: const Duration(minutes: 8),
      playing: true,
    );
    final a = CozyDanmakuSettings()
      ..localPlatforms = 5
      ..setOffset(1750, save: false)
      ..setVisible(false)
      ..setAutomatic(false)
      ..setOption(DanmakuOption.fontSize, 26)
      ..setOption(DanmakuOption.opacity, 35)
      ..setOption(DanmakuOption.density, 50)
      ..setOption(DanmakuOption.area, 80);
    final b = CozyDanmakuSettings()..setOffset(-500, save: false);
    addTearDown(a.dispose);
    addTearDown(b.dispose);
    var ep = 1, local = 1;
    var different = true;
    RoomPlayback bind(
      WatchRoom room,
      _Backend backend,
      CozyDanmakuSettings settings,
    ) {
      final player = Player(platformPlayer: backend);
      addTearDown(player.dispose);
      int episode() => room == host ? ep : local;
      final binding = RoomPlayback(
        player,
        () => (
          id: (episode(), different),
          title: '故事',
          match: CozyEpisodeMatch(number: episode()),
        ),
        session: room,
        settings: settings,
        target: () => (
          source: (room == guest && different ? 'c' : 'a') * 64,
          video: 'b' * 64,
          episode: episode().toString() * 64,
        ),
        switchEpisode: (frame) async {
          local = frame.episode!;
          return true;
        },
      );
      addTearDown(binding.dispose);
      return binding;
    }

    final owner = bind(host, main, a);
    final viewer = bind(guest, other, b);
    await connect(host, guest, owner: owner);
    await until(() => guest.remote != null);
    expect(viewer.mismatch, roomMismatch);
    viewer.follow();
    expect(viewer.following, isFalse);
    expect(other.seeks, 0);
    expect(
      RoomFrame.parse({...guest.remote!.packet, 'offset': 180001}),
      isNull,
    );
    expect(
      RoomFrame.parse({
        ...guest.remote!.packet,
        'match': ['https://invalid', 'a', 'b'],
      }),
      isNull,
    );
    guest.report(false, false, mismatch: true);
    await until(() => host.guestMismatch);
    expect(host.guestBlocked, isTrue);
    guest.report(false, false, unavailable: true);
    await until(() => host.guestUnavailable && !host.guestMismatch);
    expect(host.guestBlocked, isTrue);
    different = false;
    await until(() => guest.remote!.revision == 2);
    viewer.follow();
    await until(() => host.guestFollowing && other.state.playing);
    expect(host.guestMismatch || host.guestUnavailable, isFalse);
    expect(other.state.position, main.state.position);
    expect(b.offsetMs, 1750);
    expect(owner.sourceLocked, isFalse);
    expect(viewer.sourceLocked, isTrue);
    expect(b.style, a.style);
    final packet = guest.remote!.packet;
    for (final value in [-1, 101, '60', true]) {
      expect(
        RoomFrame.parse({
          ...packet,
          'style': {...a.style.packet, 'area': value},
        }),
        isNull,
      );
    }
    expect(RoomFrame.parse({...packet}..remove('style'))!.style, isNull);
    b
      ..setVisible(true)
      ..setOption(DanmakuOption.fontSize, 36)
      ..setOffset(1000);
    expect(b.style, a.style);
    expect(b.offsetMs, 1750);
    a
      ..setVisible(true)
      ..setOption(DanmakuOption.fontSize, 22);
    await until(() => b.style == a.style);
    a.setOffset(-2500, save: false);
    await until(() => b.offsetMs == -2500);
    ep = 2;
    main.state = main.state.copyWith(position: const Duration(seconds: 10));
    await until(() => local == 2 && other.state.position.inSeconds == 10);
    expect(viewer.following, isTrue);
    viewer.unfollow();
    expect(viewer.sourceLocked, isTrue);
    expect(b.offsetMs, -500);
    viewer.follow();
    expect(b.style, a.style);
    guest.end();
    expect(b.offsetMs, -500);
    expect(b.automatic, isTrue);
    expect(b[DanmakuOption.fontSize], 18);
    expect(viewer.sourceLocked, isFalse);
    expect(viewer.inRoom, isFalse);
  });

  testWidgets(
    'fullscreen collapse preserves unread until the top route expands',
    (tester) async {
      final room = session()..phase = RoomPhase.connected;
      tester.view.physicalSize = const Size(650, 320);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: RoomChat(room: room)),
        ),
      );
      final nav = Navigator.of(tester.element(find.byType(RoomChat)));
      nav.push(
        MaterialPageRoute<void>(
          builder: (_) => RoomChat(room: room, fullscreen: true),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.byTooltip('收起聊天'));
      await tester.pumpAndSettle();
      room.messages.add((mine: false, text: '新的消息'));
      room.unread = 1;
      room.chat('收到');
      await tester.pumpAndSettle();
      expect(room.unread, 1);
      expect(find.textContaining('新的消息', findRichText: true), findsNothing);
      expect(tester.widget<Badge>(find.byType(Badge)).isLabelVisible, isTrue);
      await tester.tap(find.byTooltip('展开聊天'));
      await tester.pumpAndSettle();
      expect(find.textContaining('新的消息', findRichText: true), findsOneWidget);
      expect(room.unread, 0);
      tester.view.viewInsets = const FakeViewPadding(bottom: 195);
      await tester.pumpAndSettle();
      expect(
        tester.getBottomLeft(find.byType(TextField)).dy,
        lessThanOrEqualTo(125),
      );
      expect(tester.takeException(), isNull);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('both sync controls work and preserve chat drafts', (
    tester,
  ) async {
    final room = _SyncRoom()..phase = RoomPhase.connected;
    addTearDown(room.dispose);
    for (final fullscreen in [false, true]) {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: RoomChat(room: room, fullscreen: fullscreen),
          ),
        ),
      );
      await tester.enterText(find.byType(TextField), '草稿');
      await tester.pumpAndSettle();
      await tester.tap(fullscreen ? find.byTooltip('一键同步') : find.text('一键同步'));
      await tester.pumpAndSettle();
      expect(room.taps, fullscreen ? 2 : 1);
      expect(find.text('草稿'), findsOneWidget);
      expect(room.messages, isEmpty);
      await tester.pumpWidget(const SizedBox());
    }
  });

  testWidgets(
    'fullscreen composer moves only while the actual controls are mounted',
    (tester) async {
      final room = session()..phase = RoomPhase.connected;
      final visible = ValueNotifier(false);
      addTearDown(visible.dispose);
      Future<void> draw(bool bar) async {
        await tester.pumpWidget(
          MaterialApp(
            home: Stack(
              children: [
                ValueListenableBuilder<bool>(
                  valueListenable: visible,
                  builder: (_, shown, _) => RoomChat(
                    room: room,
                    fullscreen: true,
                    controlsVisible: shown,
                  ),
                ),
                if (bar)
                  RoomBarVisibility(
                    onChanged: (value) => visible.value = value,
                    child: const SizedBox(),
                  ),
              ],
            ),
          ),
        );
        await tester.pumpAndSettle();
      }

      double bottom() => tester.getBottomLeft(find.byType(TextField)).dy;
      await draw(false);
      final low = bottom();
      final composer = find.byKey(const ValueKey('roomComposer'));
      expect(find.byTooltip('一键同步'), findsOneWidget);
      expect(tester.getSize(composer).width, lessThanOrEqualTo(210));
      expect(tester.getSize(composer).height, lessThanOrEqualTo(38));
      final bg =
          tester.widget<AnimatedContainer>(composer).decoration
              as BoxDecoration;
      expect(bg.color!.a, lessThan(.2));
      expect(low, greaterThan(580));
      await tester.enterText(find.byType(TextField), '保留草稿');
      await draw(true);
      expect(tester.getSize(composer).width, greaterThan(210));
      expect(bottom(), closeTo(low - 56, 1));
      await draw(false);
      expect(bottom(), low);
      expect(find.text('保留草稿'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('only a complete pasted automatic link initiates a connection', (
    tester,
  ) async {
    final guest = _InvitationRoom();
    addTearDown(guest.dispose);
    final playback = _attach(guest, _Backend(), () => 1);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: RoomPanel(playback: playback)),
      ),
    );
    const prefix = 'cozytv://room/2/usw1-1/';
    await tester.enterText(find.byType(TextField), prefix);
    expect(guest.attempts, 0);
    final token = 'A' * 43;
    await tester.enterText(find.byType(TextField), ' $prefix$token#$token ');
    await tester.pumpAndSettle();
    expect(guest.attempts, 1);
    expect(find.text('等待对方确认…'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  for (final match in [true, false]) {
    testWidgets(
      'approved invitation auto-checks once and opens only a matching source match=$match',
      (tester) async {
        final guest = session()
          ..phase = RoomPhase.waiting
          ..code = '123456';
        final playback = _attach(guest, _Backend(), () => 1);
        final frame = RoomFrame(
          title: '故事',
          episode: 2,
          season: null,
          revision: 1,
          position: 12345,
          duration: 2400000,
          rate: 1,
          playing: true,
          buffering: false,
          target: (source: 'a' * 64, video: 'b' * 64, episode: 'c' * 64),
          offsetMs: 750,
        );
        var calls = 0, opened = false;
        await tester.pumpWidget(const MaterialApp(home: Scaffold()));
        final route = showDialog<VoidCallback>(
          context: tester.element(find.byType(Scaffold)),
          builder: (_) => RoomPanel(
            playback: playback,
            lookup: (f, active) async {
              expect(active(), isTrue);
              expect(f.position, 12345);
              calls++;
              return match
                  ? () {
                      opened = true;
                    }
                  : null;
            },
          ),
        );
        await tester.pumpAndSettle();
        expect(calls, 0);
        guest.phase = RoomPhase.connected;
        guest.remote = frame;
        guest.chat('已加入');
        await tester.pumpAndSettle();
        expect(calls, 1);
        if (!match) {
          expect(find.text(roomMismatch), findsOneWidget);
          await tester.tap(find.byTooltip('收起'));
          await tester.pumpAndSettle();
        }
        (await route)?.call();
        expect(opened, match);
        await tester.pumpWidget(const SizedBox());
      },
    );
  }

  testWidgets(
    'host sees a prompt to switch sources when the guest cannot enter',
    (tester) async {
      final host = session()
        ..phase = RoomPhase.connected
        ..host = true
        ..guestUnavailable = true;
      final playback = _attach(host, _Backend(), () => 1);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: RoomChat(room: playback.room)),
        ),
      );
      expect(find.text('好友片源检查失败，无法进入当前片源，请换一个片源'), findsOneWidget);
      expect(find.text('换片源'), findsOneWidget);
      expect(find.text('好友片源检查失败'), findsOneWidget);
      await tester.pumpWidget(const SizedBox());
    },
  );

  testWidgets('small screen accepts plain chat and clears it when leaving', (
    tester,
  ) async {
    tester.view.physicalSize = const Size(320, 568);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final host = session()
      ..phase = RoomPhase.connected
      ..host = true;
    final playback = _attach(host, _Backend(), () => 1);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: RoomChat(room: playback.room)),
      ),
    );
    expect(find.text('一键同步'), findsOneWidget);
    await tester.enterText(find.byType(TextField), '你好');
    await tester.tap(find.byTooltip('发送'));
    await tester.pump();
    expect(host.messages.single.text, '你好');
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: RoomPanel(playback: playback)),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.byType(TextField), findsNothing);
    await tester.tap(find.text('解散房间'));
    await tester.pump();
    expect(host.messages, isEmpty);
    expect(find.text('创建双人房间'), findsOneWidget);
    await tester.pumpWidget(const SizedBox());
  });

  test(
    'exchange chunked source fingerprints and live intersection updates',
    () async {
      final host = session(), guest = session();
      String key(int id) => id.toRadixString(16).padLeft(64, '0');
      final shared = [for (var i = 0; i < 90; i++) key(i)];
      final hostOnly = key(1001), guestOnly = key(1002);
      host.setLocalSourceKeys([...shared, hostOnly]);
      guest.setLocalSourceKeys([...shared.take(70), guestOnly]);
      await connect(host, guest);
      final expected = shared.take(70).toSet();
      expect(host.sharedSourceKeys, expected);
      expect(guest.sharedSourceKeys, expected);
      expect(host.peerSupportsSources && guest.peerSupportsSources, isTrue);

      guest.setLocalSourceKeys([shared[0], guestOnly]);
      await until(() => host.sharedSourceKeys.length == 1);
      await until(() => guest.sharedSourceKeys.length == 1);
      expect(host.sharedSourceKeys, {shared[0]});
      expect(guest.sharedSourceKeys, {shared[0]});

      host.setLocalSourceKeys([hostOnly]);
      await until(() => host.sharedSourceKeys.isEmpty);
      await until(() => guest.sharedSourceKeys.isEmpty);

      final many = [for (var i = 0; i < 450; i++) key(10000 + i)];
      host.setLocalSourceKeys(many);
      guest.setLocalSourceKeys(many);
      await until(
        () =>
            host.sharedSourceKeys.length == 400 &&
            guest.sharedSourceKeys.length == 400,
      );
      expect(guest.sharedSourceKeys, host.sharedSourceKeys);
      expect(host.connected && guest.connected, isTrue);
    },
  );

  for (final bad in [
    {
      'op': 'sources',
      'part': 0,
      'total': 1,
      'keys': ['bad'],
    },
    {
      'op': 'sources',
      'part': 0,
      'total': 1,
      'keys': ['a' * 64, 'a' * 64],
    },
    {
      'op': 'sources',
      'part': 1,
      'total': 2,
      'keys': ['a' * 64],
    },
    {'op': 'sources', 'part': 0, 'total': 11, 'keys': []},
    {
      'op': 'sources',
      'part': 0,
      'total': 1,
      'keys': ['a' * 64],
      'shared': true,
    },
    {
      'op': 'sources',
      'part': 0,
      'total': 1,
      'keys': ['a' * 64],
      'extra': 1,
    },
  ]) {
    test('reject invalid source list packet $bad', () async {
      final host = session();
      await host.create(InternetAddress.loopbackIPv4, hosting: true);
      final wire = await RoomWire.connect(host.invite! as RoomInvite);
      addTearDown(wire.close);
      wire.receive = (p) {
        if (p['op'] == 'check') {
          wire.send({
            'op': 'app',
            'app': [cozyAppVersion, cozyAppBuild],
          });
        } else if (p['op'] == 'accept') {
          wire.send(bad);
        }
      };
      await until(() => host.phase == RoomPhase.approval);
      await until(() => host.peerAppVersion != null);
      host.approve();
      await until(() => !host.active);
    });
  }

  test(
    'host detach enters lobby and a new selection resumes the room',
    () async {
      final host = session(), guest = session();
      final main = _Backend(), other = _Backend();
      main.state = main.state.copyWith(
        position: const Duration(seconds: 20),
        playing: true,
      );
      var episode = 1;
      final owner = _attach(host, main, () => episode);
      final viewer = _attach(guest, other, () => 1);
      await connect(host, guest, owner: owner);
      await until(() => guest.remote != null);
      viewer.follow();
      await until(() => host.guestFollowing && other.state.playing);

      owner.dispose();
      await until(() => host.hostSelecting && guest.hostSelecting);
      expect(host.active && guest.active, isTrue);
      expect(host.connected && guest.connected, isTrue);
      expect(guest.remote, isNull);
      expect(viewer.following, isFalse);
      expect(other.state.playing, isFalse);

      episode = 2;
      final nextBackend = _Backend()
        ..state = main.state.copyWith(
          position: const Duration(seconds: 12),
          playing: true,
        );
      final next = _attach(host, nextBackend, () => episode);
      expect(host.attachBroadcaster(next), isTrue);
      await until(
        () =>
            !host.hostSelecting &&
            !guest.hostSelecting &&
            guest.remote?.episode == 2,
      );
      expect(guest.remote!.position, 12000);
      expect(host.connected && guest.connected, isTrue);

      host.end();
      await until(() => !guest.active);
      expect(host.active, isFalse);
    },
  );

  test('frames arriving before the handler is attached are replayed', () async {
    final host = session();
    await host.create(InternetAddress.loopbackIPv4, hosting: true);
    final wire = await RoomWire.connect(host.invite! as RoomInvite);
    addTearDown(wire.close);
    // The listener sends `check` the moment it accepts the socket, which can
    // beat the joining side's attach (especially on a relay). That frame used
    // to be dropped and the guest waited forever for a pairing code.
    await until(() => host.phase == RoomPhase.approval);
    await Future<void>.delayed(const Duration(milliseconds: 100));
    final seen = <String>[];
    wire.receive = (p) => seen.add('${p['op']}');
    expect(seen, contains('check'));
    expect(host.active, isTrue);
    host.end();
  });

  test('host refuses a peer that does not advertise its build', () async {
    final host = session();
    final owner = _attach(host, _Backend(), () => 1);
    await host.create(
      InternetAddress.loopbackIPv4,
      hosting: true,
      broadcaster: owner,
    );
    final wire = await RoomWire.connect(host.invite! as RoomInvite);
    addTearDown(wire.close);
    final seen = <String>[];
    wire.receive = (p) => seen.add('${p['op']}');
    await until(() => host.phase == RoomPhase.approval);
    // An old peer never replies with `app`, so its build cannot be verified.
    host.approve();
    await until(() => !host.active);
    expect(host.connected, isFalse);
    expect(host.notice, contains('版本'));
    // Nothing capability-shaped is ever sent to an unverified peer.
    expect(seen, isNot(contains('lobby')));
    expect(seen, isNot(contains('sources')));
  });

  test('host refuses a peer on a different build and tells it why', () async {
    final host = session();
    await host.create(InternetAddress.loopbackIPv4, hosting: true);
    final wire = await RoomWire.connect(host.invite! as RoomInvite);
    addTearDown(wire.close);
    String? why;
    wire.receive = (p) {
      if (p['op'] == 'check') {
        wire.send({
          'op': 'app',
          'app': ['0.0.1', 1],
        });
      } else if (p['op'] == 'bye') {
        final reason = p['why'];
        if (reason is String) why = reason;
      }
    };
    // The host approves/refuses as soon as it sees our `app`, so it can leave
    // `approval` before the first poll. Just wait for the refusal.
    await until(() => !host.active);
    expect(host.connected, isFalse);
    expect(host.notice, contains('版本不一致'));
    await until(() => why != null);
    expect(why, contains('版本不一致'));
    expect(why, contains('版本不一致'));
  });

  const library = String.fromEnvironment('COZYTV_LIBMPV');
  const ffmpeg = String.fromEnvironment('COZYTV_FFMPEG');
  if (library.isEmpty || ffmpeg.isEmpty) return;
  const transport = String.fromEnvironment('COZYTV_TEST_IROH');
  for (final (relay, dropVideo) in [
    (false, false),
    (false, true),
    if (transport.isNotEmpty) (true, false),
  ]) {
    final route = relay ? 'encrypted public relay'
        : dropVideo ? 'IPv6 with video interruptions' : 'reverse IPv6';
    test(
      'two independent mpv players follow pause, seek and resume over $route',
      () async {
        final dir = await Directory.systemTemp.createTemp('cozy-watch-test-');
        addTearDown(() => dir.delete(recursive: true));
        final path = '${dir.path}/sample.mp4';
        final result = await Process.run(ffmpeg, [
          '-v',
          'error',
          '-f',
          'lavfi',
          '-i',
          'testsrc2=size=160x90:rate=24',
          // Keep the media clock alive when the video track is disabled.
          if (dropVideo) ...['-f', 'lavfi', '-i', 'anullsrc=r=44100:cl=stereo'],
          '-t',
          '60',
          '-c:v',
          'mpeg4',
          '-g',
          '12',
          path,
        ]);
        expect(result.exitCode, 0, reason: result.stderr.toString());
        MediaKit.ensureInitialized(libmpv: library);
        final host = session(relay: relay), guest = session(relay: relay);
        final clocks = <WatchRoom, CozyDanmaku>{};
        Future<RoomPlayback> open(WatchRoom room) async {
          final player = CozyPlayer(onFailure: fail);
          addTearDown(player.dispose);
          final native = player.platform! as NativePlayer;
          await native.setProperty('vo', 'null');
          await native.setProperty('vid', 'auto');
          await native.setProperty('ao', 'null');
          await player.open(Media(path), play: false);
          await until(() => player.state.duration.inSeconds == 60);
          final clock = clocks[room] = CozyDanmaku();
          addTearDown(clock.dispose);
          await clock.mediaReady(player);
          if (room == host) clock.settings.setOffset(1250, save: false);
          final playback = RoomPlayback(
            player,
            () => (id: path, title: '测试片', match: const CozyEpisodeMatch()),
            session: room,
            settings: clock.settings,
            target: () =>
                (source: 'a' * 64, video: 'b' * 64, episode: 'c' * 64),
          );
          addTearDown(playback.dispose);
          return playback;
        }

        final a = await open(host), b = await open(guest);
        await a.player.seek(const Duration(seconds: 12));
        await until(() => clocks[host]!.positionMs >= 11900);
        if (relay) {
          await quic.Iroh.init(libraryPath: transport);
          await host.createAuto(broadcaster: a);
          expect(host.invite, isA<AutoInvite>());
          await guest.join(RoomInvitation.parse(host.invite!.link));
          await until(
            () =>
                host.phase == RoomPhase.approval &&
                guest.phase == RoomPhase.waiting,
          );
          expect(host.code, guest.code);
          await until(() => host.peerAppVersion != null);
          host.approve();
          await until(() => guest.connected);
          expect(guest.relayed && host.relayed, isTrue);
        } else {
          await connect(host, guest, owner: a, reverse: true);
        }
        await until(() => guest.remote != null);
        // A player can report the target time while video output is still
        // unavailable. Simulate that state with the real decoder.
        final guestNative = b.player.platform! as NativePlayer;
        if (dropVideo) {
          await guestNative.setProperty('vid', 'no');
          await a.player.play();
        }
        b.follow();
        if (dropVideo) {
          await until(() => b.player.state.position.inMilliseconds >= 11900);
          await Future<void>.delayed(const Duration(milliseconds: 1200));
          expect(host.guestReady, 0);
          expect(a.player.state.playing || b.player.state.playing, isFalse);
          await guestNative.setProperty('vid', 'auto');
        }
        await until(() => clocks[guest]!.positionMs >= 11900);
        int danmakuMs(WatchRoom room) =>
            clocks[room]!.positionMs - clocks[room]!.settings.offsetMs;
        expect(danmakuMs(guest), closeTo(danmakuMs(host), 200));
        if (!dropVideo) {
          await until(() => host.guestReady > 0 && !guest.remote!.buffering);
          // Reproduce media_kit retaining core-idle after a paused seek.
          // The actual native players have a frame and full cache.
          final hostNative = a.player.platform! as NativePlayer;
          for (final native in [hostNative, guestNative]) {
            native.state = native.state.copyWith(buffering: true);
          }
          await Future<void>.delayed(const Duration(milliseconds: 1200));
          await until(() => host.guestReady > 0 && !guest.remote!.buffering);
          var started = false;
          var pausedAgain = false;
          void observe() {
            if (guest.remote?.playing == true) started = true;
            if (started && guest.remote?.buffering == true) pausedAgain = true;
          }
          guest.addListener(observe);
          await a.player.play();
          await until(() => b.player.state.position.inMilliseconds > 12400);
          guest.removeListener(observe);
          expect(pausedAgain, isFalse);
        }
        await until(() => b.player.state.position.inMilliseconds > 12400);
        if (dropVideo) {
          await guestNative.setProperty('vid', 'no');
          await until(() => !a.player.state.playing && host.guestReady == 0);
          await guestNative.setProperty('vid', 'auto');
          await until(() => a.player.state.playing && b.player.state.playing);
        }

        await a.player.pause();
        await until(() => !b.player.state.playing);
        await a.player.seek(const Duration(seconds: 30));
        await until(
          () => (b.player.state.position.inMilliseconds - 30000).abs() < 300,
        );
        await until(() => !guest.remote!.buffering);
        expect(b.player.state.playing, isFalse);
        final pausedRound = host.guestReady;
        await (b.player as CozyPlayer).seekLocal(const Duration(seconds: 20));
        await until(() => clocks[guest]!.positionMs < 21000);
        expect(guest.requestSync(), isTrue);
        await until(
          () =>
              host.guestReady > pausedRound &&
              !guest.remote!.buffering &&
              (danmakuMs(guest) - danmakuMs(host)).abs() < 300,
        );
        expect(a.player.state.playing || b.player.state.playing, isFalse);
        await a.player.play();
        await until(() => b.player.state.position.inSeconds >= 31);
        final round = host.guestReady;
        await a.player.seek(const Duration(seconds: 44));
        await until(
          () => guest.remote!.sync > round && guest.remote!.buffering,
        );
        expect(guest.remote!.position, 44000);
        await until(
          () =>
              host.guestReady == guest.remote!.sync &&
              a.player.state.playing &&
              b.player.state.playing &&
              b.player.state.position.inMilliseconds > 44500,
        );

        // Simulate a follower clock falling behind without a buffering flag.
        final playingRound = guest.remote!.sync;
        await (b.player as CozyPlayer).seekLocal(const Duration(seconds: 35), exact: true);
        await until(() => host.guestReady == 0 && !a.player.state.playing);
        await until(
          () =>
              host.guestReady == playingRound &&
              a.player.state.playing &&
              b.player.state.playing &&
              b.player.state.position.inMilliseconds > 45000,
        );
        expect(guest.remote!.sync, playingRound);
        expect(
          (a.player.state.position - b.player.state.position)
              .abs()
              .inMilliseconds,
          lessThan(900),
        );
        host.end();
        await until(() => !guest.active);
        expect(b.following, isFalse);
        expect(clocks[guest]!.settings.following, isFalse);
      },
      timeout: const Timeout(Duration(minutes: 1)),
    );
  }
}
