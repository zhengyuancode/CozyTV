part of 'room_link.dart';

// Never dial an arbitrary relay URL from clipboard input. Only a short region
// label on iroh's fixed public relay domain can appear in an invitation.
class AutoInvite extends RoomInvitation {
  AutoInvite._(this._region, this._id, this._token);
  final String _region, _id;
  @override
  final String _token;
  @override
  bool get reverse => false;
  @override
  String get link => 'cozytv://room/2/$_region/$_id#$_token';

  static final _regionPattern = RegExp(r'^[a-z]{2,6}[0-9]{1,2}-[0-9]{1,2}$');
  static final _format = RegExp(
    r'^cozytv://room/2/([a-z0-9-]{4,12})/([a-zA-Z0-9_-]{43})#([a-zA-Z0-9_-]{43})$',
  );

  static AutoInvite parse(String value) {
    const bad = FormatException('请使用完整的一起看邀请，并确认双方均已更新 CozyTV');
    final m = value.length <= 150 ? _format.firstMatch(value) : null;
    if (m == null || !_regionPattern.hasMatch(m[1]!)) throw bad;
    for (final s in [m[2]!, m[3]!]) {
      if (_encode(base64Url.decode('$s=')) != s) throw bad;
    }
    return AutoInvite._(m[1]!, m[2]!, m[3]!);
  }
}

const _protocol = 'cozytv/watch/2';
Future<void>? _initializing;
Future<void> _initIroh() async {
  if (quic.Iroh.isInitialised) return;
  // Use the signed native library shipped with this application, never an
  // ambient cache or a DLL in the current directory.
  final base = File(Platform.resolvedExecutable).parent.path;
  final libraryPath = Platform.isMacOS
      ? '$base/../Frameworks/irohdart_ffi.framework/irohdart_ffi'
      : Platform.isIOS
      ? '$base/Frameworks/irohdart_ffi.framework/irohdart_ffi'
      : Platform.isWindows
      ? '$base/irohdart_ffi.dll'
      : Platform.isAndroid
      ? 'libirohdart_ffi.so'
      : null;
  try {
    await (_initializing ??= quic.Iroh.init(libraryPath: libraryPath));
  } finally {
    _initializing = null;
  }
}

Future<void> _release(quic.Endpoint endpoint) async {
  try {
    await endpoint.close();
  } catch (_) {}
}

/// Hosts keep the endpoint for authenticated returns. Diallers transfer it
/// to their wire. No persistent identity, pkarr publication, or public room directory.
class AutoRoom extends RoomServer {
  AutoRoom({this.relayOnlyForTest = false});
  final bool relayOnlyForTest;
  quic.Endpoint? _endpoint;
  bool _closed = false;
  final _pending = <RoomWire>{};
  int _connecting = 0;
  @override
  late final AutoInvite invite;

  Future<quic.Endpoint> _bind(bool hosting) async {
    await _initIroh();
    if (_closed) throw StateError('cancelled');
    final ep = await quic.Endpoint.bindWithAddressLookup(
      resolve: (_) => null,
      alpns: hosting ? [_protocol.codeUnits] : const [],
      minRelayProtocolVersion: quic.RelayProtocolVersion.v3,
    );
    if (_closed) {
      unawaited(_release(ep));
      throw StateError('cancelled');
    }
    return _endpoint = ep;
  }

  Future<void> open() async {
    final ep = await _bind(true);
    String? region;
    final status = ep.homeRelayStatus().listen((statuses) {
      for (final item in statuses) {
        if (!item.connected) continue;
        final host = Uri.parse(item.url).host;
        final label = host.split('.').first;
        if (AutoInvite._regionPattern.hasMatch(label) &&
            (host == '$label.relay.n0.iroh.link.' ||
                host == '$label.relay.n0.iroh.link')) {
          region = label;
          break;
        }
      }
    }, onError: (Object _) {});
    try {
      final clock = Stopwatch()..start();
      while (region == null && !_closed && clock.elapsed.inSeconds < 10) {
        await Future<void>.delayed(const Duration(milliseconds: 100));
      }
      if (region == null || _closed) throw StateError('no relay');
      invite = AutoInvite._(region!, _encode(ep.id.asBytes()), _secret());
      devLog('relay', 'home relay ready: $region');
    } finally {
      await status.cancel();
    }
  }

  Future<RoomWire> join(AutoInvite link) async {
    final ep = await _bind(false);
    final peer = quic.PublicKey.fromBytes(base64Url.decode('${link._id}='));
    final relay = quic.RelayUrl.parse(
      'https://${link._region}.relay.n0.iroh.link./',
    );
    final conn = await ep
        .connect(
          quic.EndpointAddr(peer, relayUrls: [relay]),
          _protocol.codeUnits,
        )
        .timeout(const Duration(seconds: 18));
    if (_closed || conn.remoteId != peer) {
      conn.close();
      throw StateError('房间身份不符');
    }
    final (send, recv) = await conn.openBi();
    if (_closed) {
      conn.close();
      throw StateError('cancelled');
    }
    final pipe = _QuicPipe(conn, send, recv, relayOnlyForTest)..owner = ep;
    _endpoint = null;
    final wire = RoomWire._auto(pipe);
    devLog(
      'relay',
      'joined ${link._region} (relayed=${wire.relayed}, '
          'paths=${conn.paths.length})',
    );
    wire.send({'op': 'join', 'token': link._token});
    return wire;
  }

  @override
  void listen(void Function(RoomWire) accept) {
    unawaited(_listen(_endpoint!, accept));
  }

  Future<void> _listen(quic.Endpoint ep, void Function(RoomWire) accept) async {
    while (!_closed) {
      try {
        final incoming = await ep.acceptIncoming();
        if (incoming == null) return;
        if (_closed || _pending.length + _connecting >= 4) {
          incoming.refuse();
          continue;
        }
        unawaited(_admit(ep, incoming, accept));
      } catch (error) {
        devLog('relay', 'accept loop error: $error');
        if (_closed || ep.isClosed) return;
        await Future<void>.delayed(const Duration(milliseconds: 250));
      }
    }
  }

  Future<void> _admit(
    quic.Endpoint ep,
    quic.Incoming incoming,
    void Function(RoomWire) accept,
  ) async {
    _connecting++;
    quic.Connection? conn;
    try {
      conn = await incoming.accept();
      if (_closed) {
        conn.close();
        return;
      }
      final (send, recv) = await conn.acceptBi().timeout(
        const Duration(seconds: 8),
      );
      if (_closed) {
        conn.close();
        return;
      }
      final pipe = _QuicPipe(conn, send, recv, relayOnlyForTest);
      final wire = RoomWire._auto(pipe);
      _pending.add(wire);
      wire.disconnected = () => _pending.remove(wire);
      wire.receive = (p) {
        if (_closed || !_admitToken(p)) {
          wire.close();
          return;
        }
        _pending.remove(wire);
        pipe.localId = ep.id.toHex();
        wire.authenticated();
        accept(wire);
      };
    } catch (error) {
      devLog('relay', 'admit failed: $error');
      conn?.close();
    } finally {
      _connecting--;
    }
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    for (final w in _pending.toList()) {
      w.close();
    }
    if (_endpoint case final ep?) unawaited(_release(ep));
    _endpoint = null;
  }
}

class _QuicPipe {
  _QuicPipe(this.connection, this.send, this.recv, this.forceRelay) {
    if (forceRelay) {
      final route = connection.paths.firstWhere((p) => p.isRelay);
      send.setAffinity(quic.StreamAffinity.sticky(route.id));
    }
  }
  final quic.Connection connection;
  final quic.SendStream send;
  final quic.RecvStream recv;
  final bool forceRelay;
  quic.Endpoint? owner;
  String? localId;
  bool writing = false;

  // Display a short fingerprint of both authenticated, per-room identities.
  // Each end computes this locally. Do not trust a comparison code from a peer.
  String get pairingCode {
    final ids = [localId ?? owner!.id.toHex(), connection.remoteId.toHex()]..sort();
    final digest = sha256
        .convert(ascii.encode([_protocol, ...ids].join('/')))
        .bytes;
    final n = ByteData.sublistView(Uint8List.fromList(digest)).getUint32(0);
    return (n % 1000000).toString().padLeft(6, '0');
  }

  bool get relayed =>
      forceRelay || connection.paths.any((p) => p.isSelected && p.isRelay);

  Future<void> read(RoomWire wire) async {
    try {
      while (!wire._closed) {
        final chunk = await recv.read(8192);
        if (chunk == null) break;
        if (!wire._closing) wire._receive(chunk);
      }
    } catch (_) {
      // Drop malformed and interrupted streams without logging payloads.
    } finally {
      wire.close();
    }
  }

  Future<void> write(Uint8List bytes, RoomWire wire) async {
    writing = true;
    try {
      await send.writeAll(bytes).timeout(const Duration(seconds: 10));
      writing = false;
      if (!wire._closed) wire._flush();
      // A frame queued behind this write still needs its own pass.
      if (wire._closing && !wire._closed && wire._out.isEmpty && !writing) {
        // writeAll only enqueues bytes. Let the peer read bye and close its
        // side before releasing the endpoint (bounded by _flushDeadline).
        await send.finish();
      }
    } catch (_) {
      wire.close();
    }
  }

  void close() {
    connection.close();
    if (owner case final ep?) unawaited(_release(ep));
    owner = null;
  }
}
