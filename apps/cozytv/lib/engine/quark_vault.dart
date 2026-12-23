import 'dart:async';

/// Keep a single pending Keychain query even if a caller leaves the screen.
/// A timeout cannot cancel a native password dialog. Never queue a second one.
class QuarkVault {
  QuarkVault(this._read, {this.wait = const Duration(seconds: 15)});

  static const sessionKey = 'cozytv.quark.session';
  final Future<String?> Function(String key, bool background) _read;
  final Duration wait;
  final _pending = <(String, bool), Future<String?>>{};
  String? _session;
  int _generation = 0;

  void replaceSession(String? value) {
    _generation++;
    _session = value;
    _pending.clear();
  }

  Future<String?> read(
    String key, {
    bool background = false,
    Duration? foregroundWait,
  }) async {
    if (key == sessionKey && _session != null) return _session;
    final id = (key, background);
    if (background && _pending.containsKey((key, false))) {
      throw const QuarkVaultLocked();
    }
    final generation = _generation;
    final request = _pending.putIfAbsent(id, () async {
      try {
        final value = await _read(key, background);
        if (generation != _generation) throw const QuarkVaultLocked();
        if (key == sessionKey && !background) _session = value;
        return value;
      } finally {
        if (generation == _generation) _pending.remove(id);
      }
    });
    return request.timeout(
      background ? const Duration(seconds: 3) : foregroundWait ?? wait,
      onTimeout: () => throw const QuarkVaultLocked(),
    );
  }
}

class QuarkVaultLocked implements Exception {
  const QuarkVaultLocked();
  @override
  String toString() => '钥匙串尚未解锁。请在系统弹窗确认后重试。';
}
