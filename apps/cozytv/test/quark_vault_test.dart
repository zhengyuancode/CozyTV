import 'dart:async';

import 'package:cozytv/engine/quark_vault.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const key = QuarkVault.sessionKey;
  test(
    'share pending requests, cache only session and forget on logout',
    () async {
      final ids = <String>[];
      final vault = QuarkVault((id, background) async {
        ids.add(id);
        return 'session';
      });
      expect(await Future.wait([vault.read(key), vault.read(key)]), [
        'session',
        'session',
      ]);
      expect(await vault.read(key), 'session');
      await vault.read('records');
      await vault.read('records');
      vault.replaceSession(null);
      await vault.read(key);
      expect(ids, [key, 'records', 'records', key]);
    },
  );
  test('late read cannot undo a switch or logout', () async {
    final operation = Completer<String?>();
    final vault = QuarkVault((_, _) => operation.future);
    final first = vault.read(key);
    vault.replaceSession('next');
    operation.complete('previous');
    await expectLater(first, throwsA(isA<QuarkVaultLocked>()));
    expect(await vault.read(key), 'next');
  });
  test('timed out prompt is not duplicated and can complete later', () async {
    final operation = Completer<String?>();
    var calls = 0;
    final vault = QuarkVault((_, _) {
      calls++;
      return operation.future;
    }, wait: const Duration(milliseconds: 5));
    await expectLater(vault.read(key), throwsA(isA<QuarkVaultLocked>()));
    await expectLater(
      vault.read(key, background: true),
      throwsA(isA<QuarkVaultLocked>()),
    );
    final retry = vault.read(key);
    operation.complete('allowed');
    expect(await retry, 'allowed');
    expect(calls, 1);
  });
  test(
    'silent denial never falls through to a prompt and interactive retry works',
    () async {
      final modes = <bool>[];
      final vault = QuarkVault((_, silent) async {
        modes.add(silent);
        if (silent) throw const QuarkVaultLocked();
        return 'allowed';
      });
      await expectLater(
        vault.read(key, background: true),
        throwsA(isA<QuarkVaultLocked>()),
      );
      expect(modes, [true]);
      expect(await vault.read(key), 'allowed');
      expect(modes, [true, false]);
    },
  );
}
