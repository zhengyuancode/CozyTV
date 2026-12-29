import 'dart:async';
import 'dart:io';

import 'package:cozytv/ui/cozy_player.dart';
import 'package:cozytv/ui/playback_cache.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:media_kit/media_kit.dart';

void main() {
  testWidgets('late speed samples cannot overwrite a paused cache', (
    tester,
  ) async {
    final speed = Completer<double>();
    final options = <String, String>{};
    final cache = PlaybackCache(
      mobile: false,
      write: (key, value) async {
        options[key] = value;
      },
      diskBytes: () => 0,
      sampleSpeed: () => speed.future,
    );
    addTearDown(cache.dispose);
    await cache.prepare();
    cache.update(paused: true);
    speed.complete(4e6);
    await tester.pump();
    expect(options['cache-secs'], '300');
  });

  for (final original in [true, false]) {
    testWidgets('idle download keeps the forward window (original=$original)', (
      tester,
    ) async {
      final options = <String, String>{};
      var speed = 4e6;
      final cache = PlaybackCache(
        mobile: false,
        write: (key, value) async {
          options[key] = value;
        },
        diskBytes: () => 0,
        sampleSpeed: () async => speed,
      );
      addTearDown(cache.dispose);
      await cache.prepare(original: original);
      await tester.pump();
      expect(options['network-timeout'], original ? '40' : '12');
      expect(options['cache-pause-wait'], original ? '3' : '2');
      expect(options['cache-secs'], '600');
      speed = 0;
      await tester.pump(const Duration(seconds: 4));
      expect(options['cache-secs'], '600');
      speed = 5e5;
      await tester.pump(const Duration(seconds: 4));
      expect(options['cache-secs'], '180');
    });
  }

  for (final mobile in [true, false]) {
    testWidgets(
      'pause extends readahead, cumulative disk budget (mobile=$mobile)',
      (tester) async {
        final options = <String, String>{};
        final budget = (mobile ? 256 : 512) << 20;
        var used = budget - 1;
        var polls = 0;
        final cache = PlaybackCache(
          mobile: mobile,
          write: (key, value) async {
            options[key] = value;
          },
          diskBytes: () {
            polls++;
            return used;
          },
        );
        await cache.prepare();
        expect(options['cache-on-disk'], 'no');
        expect(options['cache-secs'], '90');
        expect(options['demuxer-max-bytes'], '${(mobile ? 64 : 128) << 20}');
        cache.update(paused: true);
        cache.update(paused: true);
        await tester.pump(const Duration(milliseconds: 250));
        expect(polls, 1);
        expect(options['cache-secs'], '300');
        expect(options['cache-on-disk'], 'yes');
        cache.update(paused: false);
        await tester.pump(const Duration(seconds: 1));
        expect(polls, 1);
        expect(options['cache-on-disk'], 'no');
        // Playing starts at the modest adaptive tier (no speed sampler here).
        expect(options['cache-secs'], '${mobile ? 120 : 180}');
        expect(options['demuxer-max-bytes'], '${(mobile ? 96 : 192) << 20}');
        cache.update(paused: true);
        used = budget;
        await tester.pump(const Duration(milliseconds: 500));
        expect(polls, 2);
        expect(options['cache-on-disk'], 'no');
        cache.update(paused: false);
        cache.update(paused: true);
        expect(options['cache-on-disk'], 'no');
        cache.dispose();
      },
    );
  }
  testWidgets(
    'unsupported disk metrics fail closed and disposing cancels sampling',
    (tester) async {
      var calls = 0;
      for (final dispose in [false, true]) {
        final options = <String, String>{};
        final cache = PlaybackCache(
          mobile: false,
          write: (key, value) async {
            options[key] = value;
          },
          diskBytes: () {
            calls++;
            return null;
          },
        );
        await cache.prepare();
        cache.update(paused: true);
        if (dispose) cache.dispose();
        await tester.pump(const Duration(seconds: 1));
        expect(calls, 1);
        if (!dispose) expect(options['cache-on-disk'], 'no');
        cache.dispose();
      }
    },
  );

  const library = String.fromEnvironment('COZYTV_LIBMPV');
  const ffmpeg = String.fromEnvironment('COZYTV_FFMPEG');
  if (library.isEmpty || ffmpeg.isEmpty) return;
  test('real mpv keeps prefetching while paused and releases disk on stop', () async {
    final dir = await Directory.systemTemp.createTemp('cozy-cache-test-');
    addTearDown(() => dir.delete(recursive: true));
    final file = File('${dir.path}/movie.mp4');
    final result = await Process.run(ffmpeg, [
      '-v',
      'error',
      '-f',
      'lavfi',
      '-i',
      'testsrc2=size=320x180:rate=24',
      '-t',
      '120',
      '-c:v',
      'mpeg4',
      '-b:v',
      '1M',
      '-movflags',
      '+faststart',
      file.path,
    ]);
    expect(result.exitCode, 0, reason: result.stderr.toString());
    final size = await file.length();
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    var requests = 0;
    server.listen((request) async {
      requests++;
      final out = request.response;
      final range = request.headers.value('range');
      final start =
          int.tryParse(
            RegExp(r'bytes=(\d+)-').firstMatch(range ?? '')?[1] ?? '',
          ) ??
          0;
      out.headers.set('Accept-Ranges', 'bytes');
      out.headers.set('Content-Type', 'video/mp4');
      if (range != null) {
        out.statusCode = 206;
        out.headers.set('Content-Range', 'bytes $start-${size - 1}/$size');
      }
      out.contentLength = size - start;
      try {
        await for (final data in file.openRead(start)) {
          out.add(data);
          await out.flush();
          await Future<void>.delayed(const Duration(milliseconds: 120));
        }
        await out.close();
      } on IOException {
        // A seek or stop cancels the previous connection.
      }
    });
    MediaKit.ensureInitialized(libmpv: library);
    final player = CozyPlayer(onFailure: fail);
    addTearDown(player.dispose);
    final native = player.platform! as NativePlayer;
    final cache = PlaybackCache.native(native);
    await native.setProperty('vo', 'null');
    await native.setProperty('vid', 'auto');
    await native.setProperty('ao', 'null');
    await player.open(Media('http://127.0.0.1:${server.port}/movie.mp4'));
    Future<void> until(bool Function() ready) async {
      for (var i = 0; i < 100 && !ready(); i++) {
        await Future<void>.delayed(const Duration(milliseconds: 80));
      }
      if (!ready()) {
        fail(
          'p=${player.state.position} b=${player.state.buffer} '
          'disk=${cache.diskBytes()} on=${await native.getProperty("options/cache-on-disk")} '
          'max=${await native.getProperty("options/demuxer-max-bytes")} '
          'secs=${await native.getProperty("options/cache-secs")}',
        );
      }
    }

    await until(() => player.state.position.inMilliseconds > 300);
    await player.pause();
    await until(() => (cache.diskBytes() ?? 0) > 0);
    final position = player.state.position;
    final first = player.state.buffer;
    final bytes = cache.diskBytes()!;
    await until(() => player.state.buffer - first > const Duration(seconds: 3));
    expect(player.state.position, position);
    expect(cache.diskBytes(), greaterThan(bytes));
    expect(await native.getProperty('options/cache-secs'), startsWith('300'));
    // ignore: avoid_print
    print(
      'Paused at $position, cache $first -> ${player.state.buffer}, disk $bytes -> ${cache.diskBytes()} bytes',
    );
    await player.play();
    await until(() => player.state.position > position);
    expect(await native.getProperty('options/cache-on-disk'), 'no');
    expect(player.state.buffer, greaterThan(first));
    await player.seek(const Duration(seconds: 80));
    await until(
      () =>
          player.state.position.inSeconds >= 79 &&
          player.state.buffer.inSeconds >= 80,
    );
    // Simulate a high bitrate file hitting the forward RAM ceiling.
    await native.setProperty('options/demuxer-max-bytes', '524288');
    await Future<void>.delayed(const Duration(seconds: 2));
    final full = player.state.buffer;
    final earlierDisk = cache.diskBytes()!;
    // ignore: avoid_print
    print('Full at ${player.state.position}, cache $full, disk $earlierDisk');
    final before = requests;
    await player.pause();
    // Let the pending last frame reach the stream before comparing.
    await Future<void>.delayed(const Duration(milliseconds: 120));
    final pausedAt = player.state.position;
    await until(() => player.state.buffer - full > const Duration(seconds: 6));
    expect(cache.diskBytes(), greaterThan(earlierDisk));
    expect(requests, before);
    expect(player.state.position, pausedAt);
    await player.stop();
    await until(() => cache.diskBytes() == null);
    expect(player.state.buffer, Duration.zero);
  }, timeout: const Timeout(Duration(seconds: 50)));
}
