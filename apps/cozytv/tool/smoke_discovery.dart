// Network diagnostic only: never writes the application's local configuration.
import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/source_checker.dart';
import 'package:cozytv/engine/source_discovery.dart';

Future<void> main(List<String> args) async {
  final engine = CozyHttpEngine();
  final discovery = CozySourceDiscovery(
    engine: engine,
    checker: CozySourceChecker(
      engine: engine,
      timeout: Duration(seconds: args.contains('--standard') ? 10 : 3),
      budget: Duration(seconds: args.contains('--standard') ? 45 : 6),
    ),
  );
  try {
    final report = await discovery.discover([
      Uri.parse(
        args.contains('--checked')
            ? cozyCheckedRepository
            : cozyDefaultRepository,
      ),
    ], onProgress: (message, completed, total) => stdout.writeln(message));
    stdout.writeln(
      jsonEncode({
        'candidates': report.candidates,
        'accepted': report.accepted.map((s) => s.name).toList(),
        'duplicates': report.duplicates,
        'skipped': report.skipped,
        'notAdapted': report.notAdapted,
        'messages': report.messages,
      }),
    );
  } finally {
    discovery.close();
    engine.close();
  }
}
