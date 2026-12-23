// Build with flutter build macos --release -t tool/smoke_script_exit.dart.
// The executable must exit normally while a nested import is still waiting.
import 'dart:async';
import 'dart:io';
import 'dart:ui' show AppExitType;

import 'package:cozytv/engine/drpy_runtime.dart';
import 'package:cozytv/engine/models.dart';
import 'package:cozytv/main.dart' show registerCozyExitHandler;
import 'package:flutter/widgets.dart';

Future<void> main() async {
  final binding = WidgetsFlutterBinding.ensureInitialized();
  registerCozyExitHandler();
  runApp(const SizedBox.shrink());
  await binding.endOfFrame;
  final waiting = Completer<void>();
  final runtime = CozyDrpyRuntime(
    request: (_, url, _) async {
      if (url.endsWith('peer.js')) {
        waiting.complete();
        return Completer<Map<String, dynamic>>().future;
      }
      return {
        'code': 200,
        'content': "import './peer.js'; export default {};",
        'headers': {},
      };
    },
  );
  final source = CozySource(
    id: 'exit-test',
    name: 'exit-test',
    type: 3,
    api: Uri.parse('https://rules.test/lib/drpy2.min.js'),
    ext: 'https://rules.test/a.js',
  );
  unawaited(
    runtime
        .call(source, 'home', [false])
        .then<void>(
          (_) => throw StateError('Unexpected response'),
          onError: (Object e) =>
              stdout.writeln('request cancelled: ${e is StateError}'),
        ),
  );
  await waiting.future;
  stdout.writeln('nested import waiting');
  await binding.exitApplication(AppExitType.cancelable);
}
