import 'dart:async';
import 'dart:convert';

import 'package:cozytv/engine/cozy_engine.dart';
import 'package:cozytv/engine/source_checker.dart';
import 'package:cozytv/engine/source_discovery.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  for (final early in [false, true]) {
    test('bounded parallel discovery, finish early = $early', () async {
      final first = Completer<void>();
      final both = Completer<void>();
      var downloads = 0;
      var active = 0;
      var peak = 0;
      final engine = CozyHttpEngine(
        client: MockClient((r) async {
          active++;
          if (active > peak) peak = active;
          if (r.url.host == 's0.example') await first.future;
          await Future<void>.delayed(Duration.zero);
          active--;
          return http.Response(
            jsonEncode({
              'list': [
                {
                  'vod_id': '1',
                  'vod_name': 'Test',
                  'vod_play_url': r'E1$https://media.example/a.m3u8',
                },
              ],
            }),
            200,
          );
        }),
      );
      addTearDown(engine.close);
      final service = CozySourceDiscovery(
        engine: engine,
        checker: CozySourceChecker(
          engine: engine,
          client: MockClient(
            (r) async => r.url.path.endsWith('.ts')
                ? http.Response.bytes([0x47, ...List.filled(187, 0)], 206)
                : http.Response('#EXTM3U\n#EXTINF:2,\nclip.ts', 206),
          ),
        ),
        client: MockClient((r) async {
          if (++downloads == 2) both.complete();
          await both.future;
          return http.Response(
            jsonEncode({
              'sites': List.generate(
                12,
                (i) => {
                  'type': 1,
                  'api': 'https://s$i.example/${r.url.pathSegments.last}',
                },
              ),
            }),
            200,
          );
        }),
      );
      addTearDown(service.close);
      final progress = <int>[];
      final report = await service
          .discover(
            [
              for (var i = 0; i < 2; i++)
                Uri.parse(
                  'https://raw.githubusercontent.com/test/repo/main/$i.json',
                ),
            ],
            onProgress: (_, count, total) {
              if (total == 0 || count == 0) return;
              progress.add(count);
              if (count == 1) {
                if (early) {
                  service.finishEarly();
                } else {
                  first.complete();
                }
              }
            },
          )
          .timeout(const Duration(seconds: 5));
      if (early) first.complete();
      expect(report.cancelled, isFalse);
      // Six sources in flight; a source may have its category lookup and its
      // media sample open at the same time, so the socket bound is twelve.
      expect(peak, lessThanOrEqualTo(12));
      expect(report.accepted.length, early ? 1 : 24);
      expect(report.skipped, early ? 23 : 0);
      expect(progress, List.generate(report.accepted.length, (i) => i + 1));
      if (!early) {
        expect(
          report.accepted.first.api.toString(),
          'https://s0.example/0.json',
        );
        expect(
          report.accepted.last.api.toString(),
          'https://s11.example/1.json',
        );
      }
    });
  }
}
