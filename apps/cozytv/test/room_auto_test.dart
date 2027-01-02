import 'dart:io';

import 'package:cozytv/engine/room_link.dart';
import 'package:cozytv/engine/watch_room.dart';
import 'package:cozytv/ui/room_panel.dart';
import 'package:cozytv/ui/room_playback.dart';
import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:iroh_quic/iroh_quic.dart' as quic;

Future<void> until(
  bool Function() done, {
  String stage = 'peer',
  int seconds = 13,
}) async {
  final clock = Stopwatch()..start();
  while (!done()) {
    if (clock.elapsed.inSeconds > seconds) fail('Timed out waiting for $stage');
    await Future<void>.delayed(const Duration(milliseconds: 30));
  }
}

void main() {
  test('automatic invitations omit IPs and reject arbitrary hosts, paths and noncanonical secrets', () {
    final s = 'A' * 43;
    final link = 'cozytv://room/2/usw1-1/$s#$s';
    expect(RoomInvitation.parse(link).link, link);
    expect(RoomInvitation.parse(link).reverse, isFalse);
    for (final invalid in [
      link.replaceFirst('usw1-1', 'example.org'),
      link.replaceFirst('usw1-1', '127.0.0.1'),
      link.replaceFirst('usw1-1', 'usw1-1:88'),
      link.replaceFirst('usw1-1', '../bad'),
      '${link}extra',
      link.replaceFirst('#', '?secret='),
      link.substring(0, link.length - 1),
      '${link.substring(0, link.length - 1)}B',
    ]) {
      expect(() => RoomInvitation.parse(invalid), throwsFormatException);
    }
  });
  test('Windows loads the bundled iroh library next to the executable', () {
    final source = File('lib/engine/room_auto.dart').readAsStringSync();
    expect(source, contains(r"'$base/irohdart_ffi.dll'"));
  });
  testWidgets(
    'external links need a tap before network access and cannot replace a room',
    (tester) async {
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox())),
      );
      final context = tester.element(find.byType(Scaffold));
      final token = 'A' * 43;
      final link = 'cozytv://room/2/usw1-1/$token#$token';
      await showWatchRoom(context, external: 'https://example.org');
      expect(watchRoom.panelOpen, isFalse);
      final opening = showWatchRoom(context, external: link);
      await tester.pumpAndSettle();
      expect(find.text('加入好友房间？'), findsOneWidget);
      expect(watchRoom.active, isFalse);
      expect(find.textContaining(token), findsNothing);
      await showWatchRoom(context, external: link);
      expect(find.byType(RoomPanel), findsOneWidget);
      await tester.tap(find.text('取消'));
      await tester.pumpAndSettle();
      await opening;
      expect(watchRoom.active || watchRoom.panelOpen, isFalse);
    },
  );
  const path = String.fromEnvironment('COZYTV_TEST_IROH');
  if (path.isEmpty) return;
  setUpAll(() async => quic.Iroh.init(libraryPath: path));
  for (final force in [true, false]) {
    test('Live automatic room with two endpoints, relay only=$force', () async {
      final host = WatchRoom(relayOnlyForTest: force);
      final guest = WatchRoom(relayOnlyForTest: force);
      addTearDown(host.dispose);
      addTearDown(guest.dispose);
      final owner = Object();
      await host.createAuto(broadcaster: owner);
      expect(host.invite, isA<AutoInvite>(), reason: 'Relay unavailable');
      final link = host.invite!.link;
      if (force) {
        final wrong = WatchRoom();
        addTearDown(wrong.dispose);
        final key = link.split('#').first;
        await wrong.join(AutoInvite.parse('$key#${"A" * 43}'));
        await until(() => !wrong.active);
        expect(host.phase, RoomPhase.inviting);
      }
      await guest.join(RoomInvitation.parse(link));
      expect(guest.active, isTrue, reason: guest.notice);
      await until(
        () =>
            host.phase == RoomPhase.approval &&
            host.peerVersionMatches &&
            guest.phase == RoomPhase.waiting,
      );
      expect(host.code, guest.code);
      expect(host.invite, isNull);
      expect(host.chat('test'), isFalse);
      expect(guest.remote, isNull);
      host.approve();
      await until(() => guest.connected);
      if (force) {
        expect(host.relayed, isTrue);
        expect(guest.relayed, isTrue);
      }
      host.publish(
        owner,
        const RoomFrame(
          title: 'Test',
          episode: 3,
          season: 1,
          revision: 1,
          position: 30000,
          duration: 60000,
          rate: 1.0,
          playing: true,
          buffering: false,
        ),
      );
      expect(guest.chat('ABC'), isTrue);
      await until(
        () => host.messages.isNotEmpty && guest.remote?.position == 30000,
      );
      expect(host.messages.last.text, 'ABC');
      expect(host.chat('123'), isTrue);
      await until(() => guest.messages.length == 2);
      expect(guest.messages.last.text, '123');
      if (!force) await until(() => !guest.relayed && !host.relayed);
      await Future<void>.delayed(const Duration(seconds: 3));
      expect(guest.connected && host.connected, isTrue);
      if (force) {
        for (var i = 1; i <= 36; i++) {
          guest.report(true, false, ready: i);
        }
        await until(() => host.guestReady == 36, stage: 'relay burst');
        host.dropWireForTest();
        await until(() => host.reconnecting && guest.reconnecting,
            stage: 'foreground disconnect');
        await until(() => !host.reconnecting && !guest.reconnecting,
            stage: 'foreground recovery', seconds: 40);
        expect(host.connected && guest.connected && guest.relayed, isTrue);
      }
      guest.setBackground(true);
      guest.dropWireForTest();
      expect(guest.reconnecting, isTrue);
      // The host may still see a half-open QUIC stream when the guest
      // returns. Recovery must work without waiting for its timeout.
      if (!force) {
        await until(() => host.reconnecting, stage: 'host disconnect');
      }
      guest.setBackground(false);
      await until(
        () => !host.reconnecting && !guest.reconnecting,
        stage: 'authenticated return',
        seconds: 40, // Allow a retry after an 18-second dial timeout.
      );
      expect(guest.chat('back'), isTrue);
      await until(() => host.messages.length == 3, stage: 'resumed chat');
      host.end();
      await until(() => !guest.active, stage: 'room close');
      expect(guest.messages, isEmpty);
      expect(guest.remote, isNull);
    }, timeout: const Timeout(Duration(minutes: 2)));
  }
}
