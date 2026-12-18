class LoginQrExpired implements Exception {
  const LoginQrExpired();

  @override
  String toString() => '二维码已过期，请重新生成';
}

/// Polls one challenge at a time. An expired challenge is replaced while the
/// dialog is active, up to three replacements per attempt.
Future<String?> waitForQrLogin<T>({
  required Future<T> Function() start,
  required Future<String?> Function(T) poll,
  required void Function(T?) showCode,
  required bool Function() active,
  required Duration lifetime,
  Duration interval = const Duration(seconds: 2),
}) async {
  for (var remaining = 3; active(); remaining--) {
    showCode(null);
    final code = await start();
    if (!active()) return null;
    showCode(code);
    final age = Stopwatch()..start();
    try {
      while (active() && age.elapsed < lifetime) {
        await Future<void>.delayed(interval);
        if (!active()) return null;
        if (age.elapsed >= lifetime) break;
        final session = await poll(code);
        if (!active()) return null;
        if (session != null) return session;
      }
    } on LoginQrExpired {
      // The provider can expire a code before the local timeout.
    }
    if (active() && remaining == 0) throw const LoginQrExpired();
  }
  return null;
}
