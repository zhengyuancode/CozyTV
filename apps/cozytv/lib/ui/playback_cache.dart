import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:media_kit/ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mpv;
import 'package:media_kit/media_kit.dart';

import '../engine/network_path.dart';

/// mpv only exposes this counter in a map, not as a string property.
/// Read synchronously while the player is alive. No handle crosses an await.
({int? bytes, bool idle})? _cacheState(NativePlayer player) {
  if (player.disposed || player.ctx == nullptr) return null;
  final name = 'demuxer-cache-state'.toNativeUtf8();
  final node = calloc<mpv.mpv_node>();
  try {
    final result = player.mpv.mpv_get_property(
      player.ctx,
      name.cast(),
      mpv.mpv_format.MPV_FORMAT_NODE,
      node.cast(),
    );
    if (result < 0 || node.ref.format != mpv.mpv_format.MPV_FORMAT_NODE_MAP) {
      return null;
    }
    final map = node.ref.u.list.ref;
    int? bytes;
    var idle = false;
    var eof = false;
    for (var i = 0; i < map.num; i++) {
      final key = map.keys[i].cast<Utf8>().toDartString();
      final value = map.values[i];
      if (value.format == mpv.mpv_format.MPV_FORMAT_INT64 &&
          key == 'file-cache-bytes') {
        bytes = value.u.int64;
      } else if (value.format == mpv.mpv_format.MPV_FORMAT_FLAG) {
        if (key == 'idle') idle = value.u.flag != 0;
        if (key == 'eof') eof = value.u.flag != 0;
      }
    }
    return (bytes: bytes, idle: idle && !eof);
  } finally {
    player.mpv.mpv_free_node_contents(node);
    calloc.free(node);
    calloc.free(name);
  }
}

/// One session per open. mpv's disk cache is append-only, even across seeks.
/// Use it only to extend the forward window during a pause. Its byte count
/// includes earlier pauses, unlike the demuxer's memory limits.
class PlaybackCache {
  PlaybackCache({
    required this.write,
    required this.diskBytes,
    required this.mobile,
    this.wakeIfIdle,
    this.sampleSpeed,
  });

  factory PlaybackCache.native(
    NativePlayer player, {
    bool Function()? allowWake,
  }) => PlaybackCache(
    mobile: Platform.isIOS || Platform.isAndroid,
    diskBytes: () => _cacheState(player)?.bytes,
    wakeIfIdle: () async {
      final state = player.state;
      final ahead = state.buffer - state.position;
      if (allowWake?.call() == false ||
          player.disposed ||
          state.playing ||
          state.completed ||
          state.buffering ||
          state.position <= Duration.zero ||
          ahead <= Duration.zero ||
          ahead.inSeconds >= 299 ||
          state.buffer >= state.duration ||
          _cacheState(player)?.idle != true) {
        return;
      }
      // mpv can sleep after filling its RAM window. Re-select the same
      // frame once, without arming the user seek retry timer.
      try {
        final seekable = await player.getProperty(
          'seekable',
          waitForInitialization: false,
        );
        if (allowWake?.call() == false ||
            seekable != 'yes' ||
            player.disposed ||
            player.state.playing) {
          return;
        }
        await player.command([
          'seek',
          '0',
          'relative+exact',
        ], waitForInitialization: false);
      } catch (_) {
        // The stream may have closed or may not support seeking.
      }
    },
    write: (name, value) async {
      try {
        await player.setProperty('options/$name', value);
      } catch (_) {
        // Unsupported options must not prevent opening a video.
      }
    },
    sampleSpeed: () async {
      try {
        final value = await player.getProperty(
          'cache-speed',
          waitForInitialization: false,
        );
        final speed = double.tryParse(value);
        if (speed != null &&
            speed.isFinite &&
            speed >= 0 &&
            player.state.playing) {
          final ahead = (player.state.buffer - player.state.position).inSeconds;
          if (player.state.buffering || ahead < 10) {
            NetworkStats.add(
              '播放读取 ${(speed / 1024).round()} KiB/s · 剩余 $ahead 秒',
            );
          }
        }
        return speed;
      } catch (_) {
        return null;
      }
    },
  );

  final Future<void> Function(String, String) write;
  final int? Function() diskBytes;
  final bool mobile;
  final Future<void> Function()? wakeIfIdle;
  // Actual demuxer download rate (bytes/s), sampled while playing so a fast
  // link keeps buffering much further ahead instead of stopping at 90s.
  final Future<double?> Function()? sampleSpeed;
  int get _memory => mobile ? 64 : 128;
  int get _diskLimit => (mobile ? 256 : 512) << 20;
  bool _paused = false;
  bool _exhausted = false;
  Timer? _monitor;
  Timer? _speed;
  ({int bytes, int secs})? _tier;

  // RAM-forward tiers (MiB / ahead seconds). The desktop defaults stay modest
  // (~128-256MiB as agreed) and only climb to 512MiB on a fast link.
  static const _desktopTiers = [
    (bytes: 192, secs: 180),
    (bytes: 320, secs: 360),
    (bytes: 512, secs: 600),
  ];
  static const _mobileTiers = [
    (bytes: 96, secs: 120),
    (bytes: 160, secs: 240),
    (bytes: 256, secs: 360),
  ];

  Future<void> prepare({bool original = false}) async {
    // Allow short network stalls without reopening the whole stream. The
    // local range reader needs a longer window for its own segment retries.
    await write('network-timeout', original ? '40' : '12');
    await write('cache-pause-wait', original ? '3' : '2');
    await write('cache-on-disk', 'no');
    await write('cache-dir', Directory.systemTemp.path);
    await write('cache-unlink-files', 'immediate');
    await write('demuxer-max-back-bytes', '${16 << 20}');
    await write('demuxer-max-bytes', '${_memory << 20}');
    await write('cache-secs', '90');
    // Begin sampling the real download rate immediately so a fast first
    // minute keeps reading ahead instead of waiting for a pause.
    _startSpeed();
  }

  ({int bytes, int secs}) _tierFor(double? speed) {
    final tiers = mobile ? _mobileTiers : _desktopTiers;
    if (speed != null && speed >= 3e6) return tiers[2];
    if (speed != null && speed >= 1e6) return tiers[1];
    return tiers[0];
  }

  int _samplingGeneration = 0;

  Future<void> _adapt() async {
    final generation = _samplingGeneration;
    if (_paused) {
      _stopSpeed();
      return;
    }
    final sampler = sampleSpeed;
    if (sampler == null) return;
    final speed = await sampler();
    if (generation != _samplingGeneration) return;
    // A full forward cache stops downloading. Zero is not a measurement
    // of link capacity and should not shrink a previously filled window.
    if (_tier != null && (speed == null || speed <= 0)) return;
    final tier = _tierFor(speed);
    if (tier == _tier) return;
    _tier = tier;
    await write('demuxer-max-bytes', '${tier.bytes << 20}');
    if (generation != _samplingGeneration) return;
    await write('cache-secs', '${tier.secs}');
  }

  void _startSpeed() {
    if (sampleSpeed == null) return;
    _speed?.cancel();
    _speed = Timer.periodic(const Duration(seconds: 4), (_) => _adapt());
    unawaited(_adapt());
  }

  void _stopSpeed() {
    _samplingGeneration++;
    _speed?.cancel();
    _speed = null;
  }

  void update({required bool paused}) {
    if (paused == _paused) return;
    _paused = paused;
    _monitor?.cancel();
    if (paused && !_exhausted) {
      _stopSpeed();
      unawaited(write('cache-on-disk', 'yes'));
      // Allow room for packet metadata even if RAM was full at pause.
      unawaited(write('demuxer-max-bytes', '${(_memory + 16) << 20}'));
      var first = true;
      _monitor = Timer.periodic(const Duration(milliseconds: 250), (timer) {
        final bytes = diskBytes();
        if (first && wakeIfIdle != null && (bytes ?? 0) < _diskLimit) {
          first = false;
          unawaited(wakeIfIdle!());
          if (bytes == null) return;
        }
        if (bytes == null || bytes >= _diskLimit) {
          timer.cancel();
          _exhausted = true;
          unawaited(write('cache-on-disk', 'no'));
        }
      });
    } else {
      _stopSpeed();
      unawaited(write('cache-on-disk', 'no'));
      // Start from the modest tier, then let the measured rate widen it.
      _tier = _tierFor(null);
      unawaited(write('demuxer-max-bytes', '${_tier!.bytes << 20}'));
      unawaited(write('cache-secs', '${_tier!.secs}'));
      _startSpeed();
    }
    if (paused) unawaited(write('cache-secs', '300'));
  }

  void dispose() {
    _monitor?.cancel();
    _stopSpeed();
  }
}
