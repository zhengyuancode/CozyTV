// Network diagnostic only: never writes the application's local configuration.
import 'dart:convert';
import 'dart:io';

import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/source_checker.dart';
import 'package:cozytv/engine/source_discovery.dart';

Future<void> main(List<String> args) async {
  if (args.contains('--repositories-only')) {
    // A zero candidate budget reads manifests without probing or running sites.
    final probe = CozySourceDiscovery(maxCandidates: 0);
    try {
      final urls = cozyRepositories([cozyDefaultRepository])
          .map(Uri.parse)
          .toList();
      final report = await probe.discover(urls);
      stdout.writeln(
        jsonEncode({
          'read': report.repositoriesRead,
          'total': urls.length,
          'sites': report.repositorySites,
          'errors': report.messages.where((m) => m.contains('获取失败')).toList(),
        }),
      );
    } finally {
      probe.close();
    }
    return;
  }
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
