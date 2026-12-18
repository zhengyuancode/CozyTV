// Read-only media/first-segment probe; never writes source configuration.
import 'dart:io';

import 'package:cozytv/engine/media_probe.dart';
import 'package:cozytv/engine/models.dart';

Future<void> main(List<String> args) async {
  if (args.length != 1) {
    stderr.writeln('Usage: dart run tool/smoke_media.dart <media-url>');
    exitCode = 64;
    return;
  }
  final probe = CozyMediaProbe();
  try {
    await probe.check(CozyPlayback(Uri.parse(args.single)));
    stdout.writeln('媒体及首个 HLS 分片抽样可访问；未验证解码或全片');
  } catch (error) {
    stderr.writeln('$error');
    exitCode = 1;
  } finally {
    probe.close();
  }
}
