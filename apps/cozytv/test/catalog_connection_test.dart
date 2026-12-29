import 'dart:async';
import 'dart:io';

import 'package:cozytv/engine/cloud_catalog.dart';
import 'package:flutter_test/flutter_test.dart';

class _Socket extends Fake implements SecureSocket {
  bool destroyed = false;
  @override
  void destroy() => destroyed = true;
}

void main() {
  final uri = Uri.https('catalog.test');
  final v6 = InternetAddress('2606:4700:4700::1111');
  final v4 = InternetAddress('1.1.1.1');
  testWidgets('slow IPv6 does not block IPv4 and late sockets close', (
    tester,
  ) async {
    final slow = Completer<SecureSocket>();
    final fast = _Socket();
    final calls = <InternetAddress>[];
    var cancelled = false;
    final targets = <(String, int)>[];
    final connector = CatalogConnector(
      lookup: (_) async => [
        InternetAddress.loopbackIPv4,
        v6,
        v6,
        InternetAddress('2606:4700:4700::1001'),
        v4,
      ],
      dial: (address, port, host) async {
        targets.add((host, port));
        calls.add(address);
        return address == v6
            ? ConnectionTask.fromSocket(slow.future, () => cancelled = true)
            : ConnectionTask.fromSocket(Future.value(fast), () {});
      },
    );
    final task = await connector.connect(uri, null, null);
    await tester.pump(const Duration(milliseconds: 199));
    expect(calls, [v6]);
    await tester.pump(const Duration(milliseconds: 1));
    expect(calls, [v6, v4]);
    expect(targets, [(uri.host, 443), (uri.host, 443)]);
    expect(await task.socket, same(fast));
    expect(cancelled, isTrue);
    final late = _Socket();
    slow.complete(late);
    await tester.pump();
    expect(late.destroyed, isTrue);
    expect(fast.destroyed, isFalse);
  });

  test('proxy route never attempts direct origin connections', () async {
    final proxy = await ServerSocket.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(proxy.close);
    final accepted = proxy.first;
    var direct = 0;
    final connector = CatalogConnector(
      lookup: (_) async => [v4, v6],
      dial: (address, port, host) async {
        direct++;
        throw const SocketException('unexpected direct connection');
      },
    );
    final task = await connector.connect(uri, proxy.address.address, proxy.port);
    final socket = await task.socket;
    addTearDown(socket.destroy);
    final peer = await accepted;
    addTearDown(peer.destroy);
    expect(socket.remotePort, proxy.port);
    expect(direct, 0);
  });

  test('reject private-only DNS and share only pending lookups', () async {
    var count = 0;
    final connector = CatalogConnector(
      lookup: (_) async {
        count++;
        return [
          InternetAddress.loopbackIPv4,
          InternetAddress('192.168.1.2'),
          InternetAddress('::1'),
        ];
      },
    );
    Future<void> attempt() => expectLater(
      connector.connect(uri, null, null),
      throwsA(isA<SocketException>()),
    );
    await Future.wait([attempt(), attempt()]);
    expect(count, 1);
    await attempt();
    expect(count, 2);
  });

  testWidgets(
    'failed handshake advances immediately and deduplicates addresses',
    (tester) async {
      final calls = <InternetAddress>[];
      final connector = CatalogConnector(
        lookup: (_) async => [v4, v4, v6],
        dial: (address, port, host) async {
          calls.add(address);
          throw const HandshakeException();
        },
      );
      final task = await connector.connect(uri, null, null);
      await expectLater(task.socket, throwsA(isA<HandshakeException>()));
      expect(calls, [v4, v6]);
    },
  );

  testWidgets('cancelling stops queued IPs and cancels the live attempt', (
    tester,
  ) async {
    var calls = 0;
    final slow = Completer<SecureSocket>();
    final connector = CatalogConnector(
      lookup: (_) async => [v4, v6],
      dial: (address, port, host) async {
        calls++;
        return ConnectionTask.fromSocket(
          slow.future,
          () => slow.completeError(const SocketException('cancel')),
        );
      },
    );
    final task = await connector.connect(uri, null, null);
    await tester.pump();
    final failed = expectLater(task.socket, throwsA(isA<SocketException>()));
    task.cancel();
    await failed;
    await tester.pump(const Duration(seconds: 1));
    expect(calls, 1);
    expect(slow.isCompleted, isTrue);
  });
}
