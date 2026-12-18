import 'package:cozytv/engine/qr_login.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test(
    'provider expiration replaces the displayed code and uses the new code',
    () async {
      var generated = 0;
      final shown = <int?>[];
      final session = await waitForQrLogin(
        start: () async => ++generated,
        poll: (code) async {
          if (code == 1) throw const LoginQrExpired();
          return 'confirmed';
        },
        showCode: shown.add,
        active: () => true,
        lifetime: const Duration(minutes: 2),
        interval: Duration.zero,
      );
      expect(session, 'confirmed');
      expect(shown, [null, 1, null, 2]);
    },
  );

  test('elapsed lifetime stops after three replacements', () async {
    var generated = 0;
    await expectLater(
      waitForQrLogin<int>(
        start: () async => ++generated,
        poll: (_) async => throw StateError('expired code must not be polled'),
        showCode: (_) {},
        active: () => true,
        lifetime: Duration.zero,
      ),
      throwsA(isA<LoginQrExpired>()),
    );
    expect(generated, 4);
  });

  test(
    'closing during polling prevents replacement and discards confirmation',
    () async {
      var active = true;
      var generated = 0;
      final session = await waitForQrLogin<int>(
        start: () async => ++generated,
        poll: (_) async {
          active = false;
          return 'late-confirmation';
        },
        showCode: (_) {},
        active: () => active,
        lifetime: const Duration(minutes: 2),
        interval: Duration.zero,
      );
      expect(generated, 1);
      expect(session, isNull);
    },
  );
}
