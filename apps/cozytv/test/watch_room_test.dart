import 'dart:io';

import 'package:cozytv/engine/episode_match.dart';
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

  int seeks = 0;
  @override
  Future<void> seek(Duration duration) async {
    seeks++;
    state = state.copyWith(position: duration);
  }

  @override
  Future<void> play() async => state = state.copyWith(playing: true);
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
  final room = WatchRoom(relayOnlyForTest: relay);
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
  await expectLater(RoomWire.connect(invite), throwsA(isA<SocketException>()));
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
          if (p['op'] == 'accept') wire.send(bad);
        };
        await until(() => host.phase == RoomPhase.approval);
        host.approve();
        await until(() => !host.active);
        expect(host.messages, isEmpty);
      },
    );
  }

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
      other.buffering(true);
      await until(() => !main.state.playing && !other.state.playing);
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

  testWidgets('host sees a prompt to switch sources when the guest cannot enter', (
    tester,
  ) async {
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
  });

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

  test('exchange chunked source fingerprints and live intersection updates', () async {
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

    final many = [
      for (var i = 0; i < 450; i++) key(10000 + i),
    ];
    host.setLocalSourceKeys(many);
    guest.setLocalSourceKeys(many);
    await until(() =>
        host.sharedSourceKeys.length == 400 &&
        guest.sharedSourceKeys.length == 400);
    expect(guest.sharedSourceKeys, host.sharedSourceKeys);
    expect(host.connected && guest.connected, isTrue);
  });

  for (final bad in [
    {'op': 'sources', 'part': 0, 'total': 1, 'keys': ['bad']},
    {
      'op': 'sources',
      'part': 0,
      'total': 1,
      'keys': ['a' * 64, 'a' * 64],
    },
    {'op': 'sources', 'part': 1, 'total': 2, 'keys': ['a' * 64]},
    {'op': 'sources', 'part': 0, 'total': 11, 'keys': []},
    {
      'op': 'sources',
      'part': 0,
      'total': 1,
      'keys': ['a' * 64],
      'shared': true,
    },
    {'op': 'sources', 'part': 0, 'total': 1, 'keys': ['a' * 64], 'extra': 1},
  ]) {
    test('reject invalid source list packet $bad', () async {
      final host = session();
      await host.create(InternetAddress.loopbackIPv4, hosting: true);
      final wire = await RoomWire.connect(host.invite! as RoomInvite);
      addTearDown(wire.close);
      wire.receive = (p) {
        if (p['op'] == 'accept') wire.send(bad);
      };
      await until(() => host.phase == RoomPhase.approval);
      host.approve();
      await until(() => !host.active);
    });
  }

  test('host detach enters lobby and a new selection resumes the room', () async {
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
  });

  test('new host never sends capability packets to an old client', () async {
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
    host.approve();
    await until(() => host.connected);
    seen.clear();
    host.detachBroadcaster(owner);
    await Future<void>.delayed(const Duration(milliseconds: 120));
    expect(host.connected, isTrue);
    expect(seen, isNot(contains('lobby')));
    expect(seen, isNot(contains('sources')));
    host.end();
  });

  const library = String.fromEnvironment('COZYTV_LIBMPV');
  const ffmpeg = String.fromEnvironment('COZYTV_FFMPEG');
  if (library.isEmpty || ffmpeg.isEmpty) return;
  const transport = String.fromEnvironment('COZYTV_TEST_IROH');
  for (final relay in [false, if (transport.isNotEmpty) true]) {
    final route = relay ? 'encrypted public relay' : 'reverse IPv6';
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
          host.approve();
          await until(() => guest.connected);
          expect(guest.relayed && host.relayed, isTrue);
        } else {
          await connect(host, guest, owner: a, reverse: true);
        }
        await until(() => guest.remote != null);
        b.follow();
        await until(() => clocks[guest]!.positionMs >= 11900);
        int danmakuMs(WatchRoom room) =>
            clocks[room]!.positionMs - clocks[room]!.settings.offsetMs;
        expect(danmakuMs(guest), closeTo(danmakuMs(host), 200));
        await a.player.play();
        await until(() => b.player.state.position.inMilliseconds > 12400);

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
