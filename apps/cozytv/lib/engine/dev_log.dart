import 'dart:io';

import 'package:flutter/foundation.dart';

import 'app_update.dart';

/// Diagnostics for local development builds only.
///
/// `kReleaseMode` is a compile-time constant, so release builds skip every
/// write here: no file, no console noise, nothing to leak. Debug builds (Xcode
/// ⌘R on macOS, `flutter run` elsewhere) append to a single log file that can
/// be copied from the room panel and pasted into a bug report.
const devLogging = !kReleaseMode;

File? _file;
bool _header = false;
bool _trimmed = false;
// `flutter test` is a debug run too, but its output should stay clean: the
// runner is `flutter_tester`, which no real app build uses.
final bool _testRun =
    Platform.resolvedExecutable.split(Platform.pathSeparator).last.startsWith(
      'flutter_tester',
    ) ||
    Platform.environment['FLUTTER_TEST'] == 'true';

/// The log file for this run, or null in a release build.
File? get devLogFile {
  if (!devLogging) return null;
  return _file ??= File(
    '${Directory.systemTemp.path}${Platform.pathSeparator}cozytv-dev.log',
  );
}

void devLog(String tag, String message) {
  if (!devLogging || _testRun) return;
  final stamp = DateTime.now();
  final line =
      '${stamp.toIso8601String().substring(11, 23)} [$tag] $message';
  debugPrint('CozyTV $line');
  try {
    final file = devLogFile;
    if (file == null) return;
    final buffer = StringBuffer();
    if (!_header) {
      _header = true;
      // One run per header keeps earlier sessions distinguishable.
      buffer
        ..writeln('--- ${stamp.toIso8601String()} '
            'CozyTV $cozyAppVersion (Build $cozyAppBuild) ---')
        ..writeln(
          '--- ${Platform.operatingSystem} '
          '${Platform.operatingSystemVersion} ---',
        );
    }
    buffer.writeln(line);
    // Keep one file to a few megabytes so it stays shareable.
    if (!_trimmed) {
      _trimmed = true;
      if (file.existsSync() && file.lengthSync() > 4 * 1024 * 1024) {
        file.writeAsStringSync(buffer.toString());
        return;
      }
    }
    file.writeAsStringSync(buffer.toString(), mode: FileMode.append);
  } catch (_) {
    // Diagnostics must never break playback or the room.
  }
}

/// The last [maxLines] lines, for a one-tap copy in the debug-only panel.
String devLogTail({int maxLines = 200}) {
  if (!devLogging) return '';
  try {
    final file = devLogFile;
    if (file == null || !file.existsSync()) return '';
    final lines = file.readAsLinesSync();
    if (lines.length <= maxLines) return lines.join('\n');
    return lines.sublist(lines.length - maxLines).join('\n');
  } catch (_) {
    return '';
  }
}