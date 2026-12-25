import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'hls_breaks.dart';
import 'media_probe.dart';
import 'models.dart';

class CozyPreparedPlayback {
  CozyPreparedPlayback(
    this.media, {
    this.directory,
    this.breaks = CozyBreaks.empty,
    this.fallbackBitrate,
    this.qualities = const [],
  });
  final CozyBreaks breaks;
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
  CozyHlsPreparer({http.Client? client, this.readBreaks = false})
    : _client = client ?? http.Client(),
      _ownsClient = client == null;
  final bool readBreaks;
  final http.Client _client;
  final bool _ownsClient;
  late final _probe = CozyMediaProbe(client: _client);
  bool _closed = false;

  Future<CozyPreparedPlayback> prepare(
    CozyPlayback media, {
    Duration timeout = const Duration(seconds: 15),
    int? bitrate,
    void Function(int)? onBytes,
    void Function(List<CozyHlsQuality>)? onQualities,
  }) async {
    final elapsed = Stopwatch()..start();
    List<CozyHlsQuality> choices = const [];
    try {
      return await _prepare(
        media,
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
        timeout: timeout - elapsed.elapsed,
        onBytes: onBytes,
        bitrate: fallback,
      );
      return CozyPreparedPlayback(
        result.media,
        directory: result.directory,
        breaks: result.breaks,
        qualities: result.qualities,
        fallbackBitrate: fallback,
      );
    }
  }

  Future<CozyPreparedPlayback> _prepare(
    CozyPlayback media, {
    required Duration timeout,
    int? bitrate,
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
    var breaks = CozyBreaks.empty;
    try {
      final qualities = await _probe.check(
        media,
        timeout: remaining(),
        onBytes: onBytes,
        onPlaylist: readBreaks
            ? (text) => breaks = CozyBreaks.parse(text)
            : null,
        onResolved: media.kind == CozyPlaybackKind.stream
            ? (item) => resolved = item
            : null,
        bitrate: bitrate,
        onQualities: (options) {
          available = options;
          onQualities?.call(options);
        },
      );
      return CozyPreparedPlayback(
        resolved,
        qualities: qualities,
        breaks: breaks,
      );
    } on CozyMediaConnectionFailure catch (failure) {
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
        final repaired = rewriteCozyHls(playlist, manifest, failed.host);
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
              previewReason: media.previewReason,
              sourceDuration: media.sourceDuration,
            ),
            directory: directory,
            qualities: available,
            breaks: readBreaks ? CozyBreaks.parse(playlist) : CozyBreaks.empty,
          );
        } catch (_) {
          await directory.delete(recursive: true);
          rethrow;
        }
      } catch (_) {
        // Preserve the original actionable connection failure, never claim a
        // repair worked when the origin candidate could not be verified.
        throw failure;
      }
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
