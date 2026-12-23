import 'dart:async';
import 'dart:ui' show AppExitResponse;

import 'package:cozytv/engine/drpy_runtime.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/main.dart' show registerCozyExitHandler;
import 'package:flutter_test/flutter_test.dart';

void main() {
  final binding = TestWidgetsFlutterBinding.ensureInitialized();
  test('quit wakes all nested imports before VM teardown, even with queued work', () async {
    final listener = registerCozyExitHandler();
    addTearDown(listener.dispose);
    final source = CozySource(
      id: 'test',
      name: 'test',
      type: 3,
      api: Uri.parse('https://rules.test/lib/drpy2.min.js'),
      ext: 'https://rules.test/a.js',
    );
    final blocked = [Completer<void>(), Completer<void>()];
    final lateReply = Completer<Map<String, dynamic>>();
    final failures = <Future<void>>[];
    for (final started in blocked) {
      final runtime = CozyDrpyRuntime(
        request: (_, url, _) async {
          if (url.endsWith('peer.js')) {
            started.complete();
            return lateReply.future;
          }
          return {
            'code': 200,
            'content': "import './peer.js'; export default {};",
            'headers': {},
          };
        },
      );
      addTearDown(runtime.close);
      for (var i = 0; i < 2; i++) {
        failures.add(
          expectLater(runtime.call(source, 'home', [false]), throwsStateError),
        );
      }
    }
    await Future.wait(blocked.map((c) => c.future));
    expect(await binding.handleRequestAppExit(), AppExitResponse.exit);
    // Wait for actual isolate exit, not just a cancelled caller or UI timeout.
    await CozyDrpyRuntime.shutdownAll().timeout(const Duration(seconds: 2));
    await Future.wait(failures);
    lateReply.complete({'code': 200, 'content': '', 'headers': {}});
    final lateWorker = CozyDrpyRuntime();
    addTearDown(lateWorker.close);
    await expectLater(
      lateWorker.call(source, 'home', [false]),
      throwsStateError,
    );
    expect(await binding.handleRequestAppExit(), AppExitResponse.exit);
  });
}
