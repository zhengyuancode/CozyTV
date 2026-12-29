import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'media_probe.dart';
import 'network_path.dart';
import 'models.dart';

class CozyPreparedPlayback {
  CozyPreparedPlayback(
    this.media, {
    this.directory,
    this.fallbackBitrate,
    this.qualities = const [],
  });
  final int? fallbackBitrate;
  final CozyPlayback media;
  final Directory? directory;
  final List<CozyHlsQuality> qualities;
  bool get repaired => directory != null;
  Future<void> close() async {
    final dir = directory;
    if (dir != null && await dir.exists()) await dir.delete(recursive: true);
  }
}

/// Conservative repair: only a failed sibling CDN host, the identical resource
/// path on the manifest origin, and confirmed MPEG-TS packets qualify. No DNS
/// changes, unrelated mirror guesses or external service. Keep a temporary VOD
/// manifest only; media segments stream directly from the original publisher.
class CozyHlsPreparer {
  CozyHlsPreparer({http.Client? client, this.filterAds = true})
    : _client = client ?? PathClient(useProxy: false, label: '播放探测'),
      _ownsClient = client == null;
  final http.Client _client;
  final bool _ownsClient;
  final bool filterAds;
  late final _probe = CozyMediaProbe(client: _client);
  bool _closed = false;

  Future<CozyPreparedPlayback> prepare(
    CozyPlayback media, {
    Duration timeout = const Duration(seconds: 15),
    int? bitrate,
    bool Function(Uri)? allowsAddress,
    void Function(int)? onBytes,
    void Function(List<CozyHlsQuality>)? onQualities,
  }) async {
    final elapsed = Stopwatch()..start();
    List<CozyHlsQuality> choices = const [];
    try {
      return await _prepare(
        media,
        allowsAddress: allowsAddress,
        timeout: timeout,
        onBytes: onBytes,
        bitrate: bitrate,
        onQualities: (items) {
          choices = items;
          onQualities?.call(items);
        },
      );
    } catch (error) {
      // Only an automatic selection may fall back. Never override a manual choice.
      if (_closed ||
          bitrate != null ||
          choices.length < 2 ||
          elapsed.elapsed >= timeout ||
          error is TimeoutException) {
        rethrow;
      }
      final rates = choices.map((q) => q.bitrate).toSet().toList()..sort();
      if (rates.length < 2) rethrow;
      final fallback = rates[rates.length - 2];
      final result = await _prepare(
        media,
        allowsAddress: allowsAddress,
        timeout: timeout - elapsed.elapsed,
        onBytes: onBytes,
        bitrate: fallback,
      );
      return CozyPreparedPlayback(
        result.media,
        directory: result.directory,
        qualities: result.qualities,
        fallbackBitrate: fallback,
      );
    }
  }

  Future<CozyPreparedPlayback> _prepare(
    CozyPlayback media, {
    required Duration timeout,
    int? bitrate,
    bool Function(Uri)? allowsAddress,
    void Function(int)? onBytes,
    void Function(List<CozyHlsQuality>)? onQualities,
  }) async {
    final deadline = DateTime.now().add(timeout);
    Duration remaining() {
      final time = deadline.difference(DateTime.now());
      if (time <= Duration.zero) throw TimeoutException('播放线路兼容检测超时');
      return time;
    }

    var available = const <CozyHlsQuality>[];
    var resolved = media;
    String? filtered;
    bool standalone = true;
    try {
      final qualities = await _probe.check(
        media,
        checkMirrors:
            allowsAddress != null ||
                media.kind != CozyPlaybackKind.stream ||
                media.headers.isNotEmpty ||
                media.url.scheme != 'https'
            ? null
            : (urls) async {
                if (_closed || resolved.headers.isNotEmpty) return false;
                final winner = await _raceMirrors(urls, remaining(), onBytes);
                if (winner == null) return false;
                resolved = CozyPlayback(
                  winner.url,
                  danmaku: media.danmaku,
                  inlineDanmaku: media.inlineDanmaku,
                  sourceDuration: media.sourceDuration,
                  previewDuration: media.previewDuration,
                  renditions: media.renditions,
                  originalIssue: media.originalIssue,
                  originalIssueCode: media.originalIssueCode,
                );
                filtered = winner.filtered;
                return true;
              },
        inspectManifest: !filterAds
            ? null
            : (uri, text) {
                if (text.contains('#EXT-X-MEDIA:')) standalone = false;
                if (!standalone ||
                    allowsAddress != null ||
                    media.kind != CozyPlaybackKind.stream ||
                    media.headers.keys.any(
                      (k) => [
                        'cookie',
                        'authorization',
                        'proxy-authorization',
                      ].contains(k.toLowerCase()),
                    )) {
                  return text;
                }
                final cleaned = withoutCueAds(text);
                if (cleaned == null) return text;
                filtered = rewriteCozyHls(cleaned, uri, '');
                return cleaned;
              },
        allowsAddress: allowsAddress,
        timeout: remaining(),
        onBytes: onBytes,
        onResolved: media.kind == CozyPlaybackKind.stream
            ? (item) => resolved = item
            : null,
        bitrate: bitrate,
        onQualities: (options) {
          available = options;
          onQualities?.call(options);
        },
      );
      if (filtered != null) {
        try {
          return await _local(filtered!, resolved, qualities);
        } on FileSystemException {
          // Read-only or full temporary storage: retain the remote stream.
        }
      }
      return CozyPreparedPlayback(resolved, qualities: qualities);
    } on CozyMediaConnectionFailure catch (failure) {
      if (allowsAddress != null) rethrow;
      final manifest = failure.manifest;
      final failed = failure.resource;
      if (manifest == null || !canMirrorHlsHost(manifest, failed)) rethrow;
      final candidate = mirrorHlsUri(failed, manifest);
      try {
        final sample = await _read(
          candidate,
          resolved.headers,
          remaining(),
          4096,
          range: true,
        );
        if (!hasCozyTransportPackets(sample)) {
          throw const FormatException('同源地址不是可验证的视频分片');
        }
        final bytes = await _read(
          manifest,
          resolved.headers,
          remaining(),
          1024 * 1024,
        );
        final playlist = utf8
            .decode(bytes)
            .replaceFirst('\uFEFF', '')
            .trimLeft();
        if (!playlist.startsWith('#EXTM3U') ||
            !playlist.contains('#EXT-X-ENDLIST') ||
            playlist.contains('#EXT-X-STREAM-INF')) {
          throw const FormatException('仅支持修复可完整读取的点播分片清单');
        }
        final repaired = rewriteCozyHls(
          filterAds ? (withoutCueAds(playlist) ?? playlist) : playlist,
          manifest,
          failed.host,
        );
        return await _local(repaired, resolved, available);
      } catch (_) {
        throw failure;
      }
    }
  }

  // Only compare equivalent renditions explicitly listed by the publisher.
  // Start a second sample only when the first has stalled or failed.
  Future<({Uri url, String? filtered})?> _raceMirrors(
    List<Uri> urls,
    Duration timeout,
    void Function(int)? onBytes,
  ) async {
    final done = Completer<({Uri url, String? filtered})?>();
    final abort = Completer<void>();
    final clock = Stopwatch()..start();
    var started = 0;
    var failed = 0;
    Future<void> probe() async {
      if (done.isCompleted || started >= urls.length || _closed) return;
      final index = started++;
      final url = urls[index];
      String? filtered;
      try {
        await _probe.check(
          CozyPlayback(url),
          timeout: timeout - clock.elapsed,
          abort: abort.future,
          verifySegment: true,
          allowsAddress: (uri) =>
              !done.isCompleted &&
              uri.scheme == 'https' &&
              uri.userInfo.isEmpty,
          onBytes: (n) {
            if (!done.isCompleted) onBytes?.call(n);
          },
          inspectManifest: (uri, text) {
            if (!text.contains('#EXTINF:') ||
                text.contains('#EXT-X-STREAM-INF:')) {
              throw const FormatException('需要独立的媒体清单');
            }
            final cleaned = filterAds ? withoutCueAds(text) : null;
            if (cleaned == null) return text;
            filtered = rewriteCozyHls(cleaned, uri, '');
            return cleaned;
          },
        );
        if (!done.isCompleted) {
          NetworkStats.add(
            '同画质线路 ${index + 1} 首分片验证 ${clock.elapsedMilliseconds} ms',
          );
          done.complete((url: url, filtered: filtered));
        }
      } catch (_) {
        if (done.isCompleted) return;
        if (++failed == urls.length || _closed) {
          done.complete(null);
        } else {
          unawaited(probe());
        }
      }
    }

    final delayed = Timer(const Duration(milliseconds: 300), probe);
    unawaited(probe());
    try {
      return await done.future.timeout(timeout);
    } finally {
      delayed.cancel();
      if (!done.isCompleted) done.complete(null);
      abort.complete();
    }
  }

  Future<CozyPreparedPlayback> _local(
    String repaired,
    CozyPlayback resolved,
    List<CozyHlsQuality> available,
  ) async {
    final media = resolved;
    if (_closed) throw StateError('播放准备已取消');
    final directory = await Directory.systemTemp.createTemp('cozytv-hls-');
    try {
      final file = File('${directory.path}/index.m3u8');
      await file.writeAsString(repaired, flush: true);
      if (_closed) throw StateError('播放准备已取消');
      return CozyPreparedPlayback(
        CozyPlayback(
          file.uri,
          headers: resolved.headers,
          danmaku: media.danmaku,
          inlineDanmaku: media.inlineDanmaku,
          kind: media.kind,
          sourceDuration: media.sourceDuration,
          originalIssue: media.originalIssue,
          originalIssueCode: media.originalIssueCode,
        ),
        directory: directory,
        qualities: available,
      );
    } catch (_) {
      await directory.delete(recursive: true);
      rethrow;
    }
  }

  Future<List<int>> _read(
    Uri uri,
    Map<String, String> headers,
    Duration timeout,
    int maxBytes, {
    bool range = false,
  }) async {
    final request = http.Request('GET', uri)..followRedirects = false;
    request.headers.addAll(headers);
    if (range) request.headers['Range'] = 'bytes=0-${maxBytes - 1}';
    final deadline = DateTime.now().add(timeout);
    Duration remaining() {
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) throw TimeoutException('同源资源检测超时');
      return left;
    }

    final response = await _client.send(request).timeout(remaining());
    final stream = StreamIterator(response.stream);
    final bytes = <int>[];
    try {
      if (response.statusCode != 200 && response.statusCode != 206) {
        throw StateError('同源资源不可访问');
      }
      while (await stream.moveNext().timeout(remaining())) {
        if (!range && bytes.length + stream.current.length > maxBytes) {
          throw const FormatException('播放清单过大');
        }
        bytes.addAll(stream.current.take(maxBytes - bytes.length));
        if (range && bytes.length >= maxBytes) break;
      }
    } finally {
      unawaited(stream.cancel().catchError((Object _) {}));
    }
    return bytes;
  }

  void close() {
    _closed = true;
    _probe.close();
    if (_ownsClient) _client.close();
  }
}

// Never infer ads from a discontinuity alone: codec switches and chapter
// boundaries use it too. Only strip complete, explicitly bounded breaks.
String? withoutCueAds(String manifest) {
  if (!manifest.contains('#EXT-X-CUE-OUT') ||
      !manifest.trimRight().endsWith('#EXT-X-ENDLIST') ||
      RegExp(
        r'#EXT-X-(KEY|MAP|BYTERANGE|STREAM-INF|I-FRAMES-ONLY|DEFINE|MEDIA:)|URI=',
      ).hasMatch(manifest)) {
    return null;
  }
  final lines = <String>[];
  bool inside = false;
  int kept = 0, removed = 0;
  double seconds = 0;
  for (final row in const LineSplitter().convert(manifest)) {
    final line = row.trim();
    if (line == '#EXT-X-CUE-OUT' || line.startsWith('#EXT-X-CUE-OUT:')) {
      if (inside) return null;
      inside = true;
      seconds = 0;
      continue;
    }
    if (line == '#EXT-X-CUE-IN' || line.startsWith('#EXT-X-CUE-IN:')) {
      if (!inside || seconds <= 0 || seconds > 180) return null;
      inside = false;
      continue;
    }
    if (inside) {
      if (line.startsWith('#EXTINF:')) {
        final d = double.tryParse(line.substring(8).split(',').first);
        if (d == null || !d.isFinite || d <= 0) return null;
        seconds += d;
      }
      if (line.isNotEmpty && !line.startsWith('#')) removed++;
      continue;
    }
    if (line.isNotEmpty && !line.startsWith('#')) kept++;
    if (line == '#EXT-X-DISCONTINUITY' && lines.lastOrNull?.trim() == line) {
      continue;
    }
    lines.add(row);
  }
  if (inside || kept == 0 || removed == 0) return null;
  return '${lines.join('\n')}\n';
}

bool canMirrorHlsHost(Uri manifest, Uri resource) {
  final labels = manifest.host.split('.');
  if (labels.length < 3 || labels.every((s) => int.tryParse(s) != null)) {
    return false;
  }
  final parent = labels.skip(1).join('.');
  return resource.scheme == manifest.scheme &&
      resource.port == manifest.port &&
      resource.host != manifest.host &&
      resource.host.endsWith('.$parent');
}

Uri mirrorHlsUri(Uri resource, Uri manifest) => manifest.replace(
  path: resource.path,
  query: resource.hasQuery ? resource.query : '',
  fragment: '',
);

String rewriteCozyHls(String text, Uri base, String failedHost) {
  String address(String value) {
    final original = base.resolve(value);
    if (!{'http', 'https'}.contains(original.scheme)) {
      throw const FormatException('清单包含不支持的资源协议');
    }
    return (original.host == failedHost
            ? mirrorHlsUri(original, base)
            : original)
        .toString();
  }

  final lines = const LineSplitter()
      .convert(text)
      .map((line) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) return '';
        if (!trimmed.startsWith('#')) return address(trimmed);
        return line.replaceAllMapped(
          RegExp(r'URI="([^"]+)"'),
          (m) => 'URI="${address(m.group(1)!)}"',
        );
      })
      .join('\n');
  return '$lines\n';
}
