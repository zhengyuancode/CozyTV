import 'dart:async';
import 'dart:ffi';
import 'dart:io';

import 'package:media_kit/ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart' as mpv;
import 'package:media_kit/media_kit.dart';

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
  });

  factory PlaybackCache.native(NativePlayer player) => PlaybackCache(
    mobile: Platform.isIOS || Platform.isAndroid,
    diskBytes: () => _cacheState(player)?.bytes,
    wakeIfIdle: () async {
      final state = player.state;
      final ahead = state.buffer - state.position;
      if (player.disposed ||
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
        if (seekable != 'yes' || player.disposed || player.state.playing) {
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
  );

  final Future<void> Function(String, String) write;
  final int? Function() diskBytes;
  final bool mobile;
  final Future<void> Function()? wakeIfIdle;
  int get _memory => mobile ? 64 : 128;
  int get _diskLimit => (mobile ? 256 : 512) << 20;
  bool _paused = false;
  bool _exhausted = false;
  Timer? _monitor;

  Future<void> prepare() async {
    await write('cache-on-disk', 'no');
    await write('cache-dir', Directory.systemTemp.path);
    await write('cache-unlink-files', 'immediate');
    await write('demuxer-max-back-bytes', '${16 << 20}');
    await write('demuxer-max-bytes', '${_memory << 20}');
    await write('cache-secs', '90');
  }

  void update({required bool paused}) {
    if (paused == _paused) return;
    _paused = paused;
    _monitor?.cancel();
    if (paused && !_exhausted) {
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
      unawaited(write('cache-on-disk', 'no'));
      unawaited(write('demuxer-max-bytes', '${_memory << 20}'));
    }
    unawaited(write('cache-secs', paused ? '300' : '90'));
  }

  void dispose() => _monitor?.cancel();
}
