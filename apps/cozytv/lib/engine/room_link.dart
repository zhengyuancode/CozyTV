import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:basic_utils/basic_utils.dart' as utils;
import 'package:crypto/crypto.dart';
import 'package:iroh_quic/iroh_quic.dart' as quic;

import 'dev_log.dart';

part 'room_auto.dart';

String _encode(List<int> bytes) => base64Url.encode(bytes).replaceAll('=', '');
String _pin(List<int> der) => _encode(sha256.convert(der).bytes);
String _secret() {
  final random = Random.secure();
  return _encode(List.generate(32, (_) => random.nextInt(256)));
}

sealed class RoomInvitation {
  const RoomInvitation();
  String get link;
  String get _token;

  // Keep the originally verified endpoint and certificate pin. A peer may
  // supply only the new token, never a different destination.
  RoomInvitation withToken(String token) => switch (this) {
    final RoomInvite i => RoomInvite._(i.address, i.port, i.reverse, i.pin, token),
    final AutoInvite i => AutoInvite._(i._region, i._id, token),
  };
  bool get reverse;

  static RoomInvitation parse(String text) {
    final value = text.trim();
    if (value.startsWith('cozytv://room/')) return AutoInvite.parse(value);
    return RoomInvite.parse(value);
  }
}

abstract class RoomServer {
  bool _claimed = false;
  String? _resume;

  String enableResume() => _resume = _secret();

  bool _admitToken(RoomPacket packet) {
    final expected = _claimed ? _resume : invite._token;
    if (expected == null || packet['op'] != 'join' || packet['token'] != expected) {
      return false;
    }
    _claimed = true;
    return true;
  }

  RoomInvitation get invite;
  void listen(void Function(RoomWire) accept);
  void close();
}

class RoomInvite extends RoomInvitation {
  const RoomInvite._(
    this.address,
    this.port,
    this.reverse,
    this.pin,
    this._token,
  );
  final InternetAddress address;
  final int port;
  @override
  final bool reverse;
  final String pin;
  @override
  final String _token;

  static bool isPublic(InternetAddress address) {
    final b = address.rawAddress;
    if (b.length == 16) return b.first >> 5 == 1;
    return b[0] != 0 &&
        b[0] != 10 &&
        b[0] != 127 &&
        b[0] < 224 &&
        !(b[0] == 100 && b[1] >= 64 && b[1] <= 127) &&
        !(b[0] == 172 && b[1] >= 16 && b[1] <= 31) &&
        !(b[0] == 192 && b[1] == 168) &&
        !address.isLinkLocal;
  }

  static RoomInvite parse(String text, {bool allowLoopback = false}) {
    const invalid = FormatException('邀请格式无效，请粘贴完整的 CozyTV 邀请');
    final raw = text.trim();
    if (raw.length > 240) throw invalid;
    final match = RegExp(
      r'^cozytv://(host|guest)/1/([0-9a-fA-F:.]+)/([0-9]{4,5})#([a-zA-Z0-9_-]{43})\.([a-zA-Z0-9_-]{43})$',
    ).firstMatch(raw);
    if (match == null) throw invalid;
    final ip = InternetAddress.tryParse(match[2]!);
    final port = int.parse(match[3]!);
    if (ip == null ||
        port < 1024 ||
        port > 65535 ||
        ip.isMulticast ||
        ip.isLinkLocal ||
        (ip.isLoopback && !allowLoopback) ||
        (ip.type == InternetAddressType.IPv4 && ip.rawAddress.first >= 224) ||
        (ip.type == InternetAddressType.IPv6 &&
            !ip.isLoopback &&
            !isPublic(ip)) ||
        (ip.rawAddress.first == 0 && !ip.isLoopback)) {
      throw invalid;
    }
    return RoomInvite._(ip, port, match[1] == 'guest', match[4]!, match[5]!);
  }

  @override
  String get link =>
      'cozytv://${reverse ? "guest" : "host"}/1/${address.address}/$port#$pin.$_token';

  static Future<List<InternetAddress>> addresses() async {
    final all = await NetworkInterface.list();
    final found = <String, InternetAddress>{};
    for (final net in all) {
      for (final a in net.addresses) {
        if (a.isLoopback ||
            a.isLinkLocal ||
            a.isMulticast ||
            (a.type == InternetAddressType.IPv6 && !isPublic(a))) {
          continue;
        }
        found[a.address] = a;
      }
    }
    int rank(InternetAddress a) => !isPublic(a)
        ? 2
        : a.type == InternetAddressType.IPv6
        ? 0
        : 1;
    return found.values.toList()..sort((a, b) => rank(a).compareTo(rank(b)));
  }
}

// A fresh, in-memory certificate per invitation. Never modify the process
// trust store, write a key to disk, or ask the user to install a certificate.
typedef _Identity = ({
  String pin,
  Uint8List key,
  Uint8List cert,
  String? password,
});

_Identity _identity() {
  final pair = utils.CryptoUtils.generateEcKeyPair();
  final private = pair.privateKey as utils.ECPrivateKey;
  final csr = utils.X509Utils.generateEccCsrPem(
    {'CN': 'CozyTV'},
    private,
    pair.publicKey as utils.ECPublicKey,
  );
  final pem = utils.X509Utils.generateSelfSignedCertificate(private, csr, 1);
  final key = utils.CryptoUtils.encodeEcPrivateKeyToPem(private);
  final pin = _pin(
    base64.decode(pem.split('-----')[2].replaceAll(RegExp(r'\s'), '')),
  );
  if (Platform.isIOS) {
    final password = _secret();
    final bundle = utils.Pkcs12Utils.generatePkcs12(
      key,
      [pem],
      password: password,
      certPbe: 'PBE-SHA1-3DES',
    );
    return (pin: pin, key: bundle, cert: bundle, password: password);
  }
  return (
    pin: pin,
    key: utf8.encode(key),
    cert: utf8.encode(pem),
    password: null,
  );
}

SecurityContext _context() =>
    SecurityContext(withTrustedRoots: false)
      ..minimumTlsProtocolVersion = TlsProtocolVersion.tls1_3;

typedef RoomPacket = Map<String, dynamic>;

/// One authenticated peer. Split frames before UTF-8/JSON decoding so an
/// unterminated frame cannot allocate an unbounded line buffer.
class RoomWire {
  RoomWire(RawSecureSocket socket) : _socket = socket, _pipe = null {
    socket.setOption(SocketOption.tcpNoDelay, true);
    socket.listen(
      (event) {
        if (_closed) return;
        try {
          if (event == RawSocketEvent.read) {
            final bytes = socket.read(8192);
            if (bytes != null) _receive(bytes);
          } else if (event == RawSocketEvent.write) {
            _flush();
          } else {
            close();
          }
        } catch (_) {
          close();
        }
      },
      onError: (Object _) => close(),
      onDone: close,
    );
    _deadline = Timer(const Duration(seconds: 6), close);
  }
  RoomWire._auto(_QuicPipe pipe) : _pipe = pipe, _socket = null {
    _deadline = Timer(const Duration(seconds: 8), close);
    unawaited(pipe.read(this));
  }
  final _QuicPipe? _pipe;
  bool get relayed => _pipe?.relayed ?? false;
  String? get pairingCode => _pipe?.pairingCode;
  final RawSecureSocket? _socket;
  final _out = <int>[];

  void _flush() {
    if (_out.isEmpty) return;
    if (_pipe case final pipe?) {
      if (!pipe.writing) {
        final chunk = Uint8List.fromList(_out);
        _out.clear();
        unawaited(pipe.write(chunk, this));
      }
      return;
    }
    final written = _socket!.write(_out);
    _out.removeRange(0, written);
    if (_out.isNotEmpty) _socket.writeEventsEnabled = true;
  }

  final _line = <int>[];
  final _window = Stopwatch()..start();
  // Ordered streams deliver accumulated frames together after a stall.
  // Allow an approved session to absorb a brief backlog, while keeping
  // the sustained limit at 20 frames/s and the handshake budget small.
  static const _frameCostMs = 50;
  int _capacityMs = 1000;
  int _creditMs = 1000;
  int _previousMs = 0;

  void startSession() {
    authenticated();
    _creditMs = _capacityMs = 4000;
    _previousMs = _window.elapsedMilliseconds;
  }

  bool _consumeFrame() {
    final now = _window.elapsedMilliseconds;
    _creditMs = min(_capacityMs, _creditMs + now - _previousMs);
    _previousMs = now;
    if (_creditMs < _frameCostMs) return false;
    _creditMs -= _frameCostMs;
    return true;
  }

  Timer? _deadline;
  bool _closed = false;
  // Frames can arrive before the owner has attached its handler: the listener
  // sends `check` the moment it accepts a connection, which may beat the
  // joining side's `attach`. Dropping (or closing on) those frames left the
  // guest permanently showing "正在建立加密连接…" with no pairing code, so hold
  // a few frames and replay them once `receive` is installed.
  static const _earlyCap = 8;
  final _early = <RoomPacket>[];
  void Function(RoomPacket)? _onPacket;
  void Function(RoomPacket)? get receive => _onPacket;
  set receive(void Function(RoomPacket)? handler) {
    _onPacket = handler;
    if (handler == null || _early.isEmpty) return;
    final queued = List<RoomPacket>.of(_early);
    _early.clear();
    for (final packet in queued) {
      if (_closed) return;
      _onPacket?.call(packet);
    }
  }

  bool get closed => _closed;
  void Function()? disconnected;

  void authenticated() {
    _deadline?.cancel();
    _deadline = null;
  }

  Timer? _flushDeadline;
  bool _closing = false;

  /// Close once queued frames reach the transport. A relay stream writes
  /// asynchronously, so closing right after a final `bye` can drop it.
  void closeAfterFlush() {
    if (_closed || _closing) return;
    receive = null;
    if (_pipe == null || (_out.isEmpty && !_pipe.writing)) return close();
    _closing = true;
    _flushDeadline = Timer(const Duration(seconds: 3), close);
  }

  bool rateExceeded = false;
  bool protocolError = false;
  void _reject() {
    protocolError = true;
    close();
  }

  void _receive(Uint8List data) {
    try {
      for (final byte in data) {
        if (_closed) return;
        if (byte != 10) {
          if (_line.length >= 4096) return _reject();
          _line.add(byte);
          continue;
        }
        if (!_consumeFrame()) {
          rateExceeded = true;
          return _reject();
        }
        final packet = jsonDecode(utf8.decode(_line));
        _line.clear();
        if (packet is! RoomPacket) return _reject();
        final handler = receive;
        if (handler == null) {
          // Not attached yet: hold the frame for the handler's first flush.
          if (_early.length >= _earlyCap) return _reject();
          _early.add(packet);
          continue;
        }
        handler(packet);
      }
    } catch (_) {
      _reject();
    }
  }

  void send(RoomPacket data) {
    if (_closed) return;
    try {
      _out.addAll(utf8.encode('${jsonEncode(data)}\n'));
      if (_out.length > 32768) return close();
      _flush();
    } catch (_) {
      close();
    }
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _deadline?.cancel();
    _flushDeadline?.cancel();
    _out.clear();
    unawaited(_socket?.close());
    _pipe?.close();
    _line.clear();
    _early.clear();
    receive = null;
    disconnected?.call();
    disconnected = null;
  }

  static Future<RoomWire> connect(RoomInvite invite) async {
    bool pinned(X509Certificate cert) => _pin(cert.der) == invite.pin;
    final raw = await RawSocket.connect(
      invite.address,
      invite.port,
      timeout: const Duration(seconds: 7),
    );
    try {
      final socket = await RawSecureSocket.secure(
        raw,
        context: _context(),
        onBadCertificate: pinned,
      ).timeout(const Duration(seconds: 6));
      final cert = socket.peerCertificate;
      if (cert == null || !pinned(cert)) {
        throw const HandshakeException('房间验证失败');
      }
      return RoomWire(socket)..send({'op': 'join', 'token': invite._token});
    } catch (_) {
      unawaited(raw.close());
      rethrow;
    }
  }
}

class RoomListener extends RoomServer {
  RoomListener._(this._server, this.invite, this._tls);
  final SecurityContext _tls;
  final _handshakes = <RawSocket>{};
  final RawServerSocket _server;
  @override
  final RoomInvite invite;
  bool _closed = false;
  final _pending = <RoomWire>{};

  static Future<RoomListener> open(
    InternetAddress bind, {
    required bool reverse,
    InternetAddress? advertised,
    int port = 0,
  }) async {
    final id = await Isolate.run(_identity);
    final context = _context()
      ..usePrivateKeyBytes(id.key, password: id.password)
      ..useCertificateChainBytes(id.cert, password: id.password);
    final server = await RawServerSocket.bind(bind, port, backlog: 5);
    return RoomListener._(
      server,
      RoomInvite._(advertised ?? bind, server.port, reverse, id.pin, _secret()),
      context,
    );
  }

  @override
  void listen(void Function(RoomWire) accept) {
    _server.listen(
      (raw) async {
        if (_closed || _pending.length + _handshakes.length >= 4) {
          unawaited(raw.close());
          return;
        }
        _handshakes.add(raw);
        final RoomWire wire;
        try {
          final socket = await RawSecureSocket.secureServer(
            raw,
            _tls,
          ).timeout(const Duration(seconds: 6));
          if (_closed) {
            unawaited(socket.close());
            return;
          }
          wire = RoomWire(socket);
        } catch (_) {
          unawaited(raw.close());
          return;
        } finally {
          _handshakes.remove(raw);
        }
        _pending.add(wire);
        wire.disconnected = () => _pending.remove(wire);
        wire.receive = (p) {
          if (_closed || !_admitToken(p)) {
            wire.close();
            return;
          }
          _pending.remove(wire);
          wire.authenticated();
          accept(wire);
        };
      },
      onError: (Object _) {
        // A rejected TLS handshake should not cancel the host's invitation.
      },
    );
  }

  @override
  void close() {
    if (_closed) return;
    _closed = true;
    unawaited(_server.close());
    for (final socket in _handshakes.toList()) {
      unawaited(socket.close());
    }
    for (final entry in _pending.toList()) {
      entry.close();
    }
  }
}
