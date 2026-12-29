import 'dart:async';
import 'dart:convert';

import 'package:html/parser.dart' show parse;
import 'package:http/http.dart' as http;

import 'models.dart';

class CozyMediaConnectionFailure implements Exception {
  const CozyMediaConnectionFailure(this.resource, this.manifest, this.message);
  final Uri resource;
  final Uri? manifest;
  final String message;
  @override
  String toString() => message;
}

/// Check actual bytes, including a first HLS segment, without downloading a
/// movie. A reachable manifest alone does not prove its CDN can be reached.
class CozyMediaProbe {
  CozyMediaProbe({http.Client? client})
    : _client = client ?? http.Client(),
      _ownsClient = client == null;
  final http.Client _client;
  final bool _ownsClient;
  bool _closed = false;

  Future<List<CozyHlsQuality>> check(
    CozyPlayback playback, {
    Duration timeout = const Duration(seconds: 10),
    bool Function(Uri)? allowsAddress,
    int? bitrate,
    void Function(CozyPlayback)? onResolved,
    String Function(Uri, String)? inspectManifest,
    void Function(int)? onBytes,
    bool requireFileRange = false,
    int? expectedSize,
    Future<bool> Function(List<Uri>)? checkMirrors,
    Future<void>? abort,
    bool verifySegment = false,
    void Function(List<CozyHlsQuality>)? onQualities,
  }) async {
    final deadline = DateTime.now().add(timeout);
    Duration remaining() {
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) throw TimeoutException('播放资源检测超时');
      return left;
    }

    var uri = playback.url;
    var headers = Map<String, String>.from(playback.headers);
    var playlist = false;
    Uri? manifest;
    final visited = <String>{};
    var qualities = const <CozyHlsQuality>[];
    for (var depth = 0; depth < 6; depth++) {
      if (!visited.add(uri.toString())) throw const FormatException('视频清单循环引用');
      List<int>? bytes;
      for (var redirect = 0; redirect <= 5; redirect++) {
        final stage = playlist ? '视频分片或子清单' : '播放地址';
        if (_closed) throw StateError('播放检测已取消');
        if (!{'http', 'https'}.contains(uri.scheme) ||
            uri.host.isEmpty ||
            allowsAddress?.call(uri) == false) {
          throw const FormatException('播放资源地址无效');
        }
        final request = http.AbortableRequest('GET', uri, abortTrigger: abort)
          ..followRedirects = false;
        request.headers.addAll(headers);
        final inspect =
            verifySegment ||
            (onResolved != null && !requireFileRange && allowsAddress == null);
        final fullPlaylist =
            inspect &&
            inspectManifest != null &&
            uri.path.toLowerCase().endsWith('.m3u8');
        request.headers['Range'] = fullPlaylist
            ? 'bytes=0-524287'
            : inspect && !playlist
            ? 'bytes=0-65535'
            : 'bytes=0-4095';
        http.StreamedResponse response;
        try {
          response = await _client.send(request).timeout(remaining());
        } on TimeoutException {
          rethrow;
        } catch (error) {
          throw CozyMediaConnectionFailure(
            uri,
            manifest,
            '$stage无法连接（${uri.host}）：$error',
          );
        }
        final stream = StreamIterator(response.stream);
        try {
          final location = response.headers['location'];
          if ({301, 302, 303, 307, 308}.contains(response.statusCode) &&
              location != null) {
            final next = uri.resolve(location);
            if (next.origin != uri.origin) {
              headers.removeWhere(
                (name, _) => {
                  'authorization',
                  'cookie',
                  'proxy-authorization',
                  'host',
                }.contains(name.toLowerCase()),
              );
            }
            uri = next;
            continue;
          }
          if (response.statusCode != 200 && response.statusCode != 206) {
            throw StateError(
              '$stage暂不可用（${uri.host}，HTTP ${response.statusCode}）',
            );
          }
          int? rangeLength;
          if (requireFileRange) {
            final range = RegExp(
              r'^bytes 0-([0-9]+)/([0-9]+)$',
              caseSensitive: false,
            ).firstMatch(response.headers['content-range'] ?? '');
            final total = int.tryParse(range?.group(2) ?? '');
            final last = int.tryParse(range?.group(1) ?? '');
            if (response.statusCode != 206 ||
                total == null ||
                last == null ||
                total <= last ||
                last > 4095 ||
                last < 7 ||
                (expectedSize != null &&
                    expectedSize > 0 &&
                    total != expectedSize)) {
              throw const FormatException('原文件未返回有效的分段数据');
            }
            rangeLength = last + 1;
          }
          bytes = <int>[];
          var limit = 4096;
          while (bytes.length < limit &&
              await stream.moveNext().timeout(remaining())) {
            if (inspect && (!playlist || fullPlaylist) && bytes.length < 32) {
              final prefix = utf8.decode([
                ...bytes,
                ...stream.current.take(32),
              ], allowMalformed: true).trimLeft();
              if (prefix.startsWith('<') ||
                  prefix.startsWith('{') ||
                  prefix.startsWith('#EXTM3U')) {
                limit = fullPlaylist && prefix.startsWith('#EXTM3U')
                    ? 524288
                    : 65536;
              }
            }
            onBytes?.call(stream.current.length);
            bytes.addAll(stream.current.take(limit - bytes.length));
          }
          if (rangeLength != null && bytes.length != rangeLength) {
            throw const FormatException('原文件分段不完整');
          }
          break;
        } finally {
          unawaited(stream.cancel().catchError((Object _) {}));
        }
      }
      if (bytes == null) throw const FormatException('播放资源重定向次数过多');
      final text = utf8
          .decode(bytes, allowMalformed: true)
          .replaceFirst('\uFEFF', '')
          .trimLeft();
      if (!playlist &&
          onResolved != null &&
          !requireFileRange &&
          allowsAddress == null &&
          (text.startsWith('<') || text.startsWith('{'))) {
        final address = _playerAddress(text, uri);
        if (address == null) {
          throw const FormatException('线路返回了网页或接口提示，未找到可验证的视频地址');
        }
        if (address.origin != uri.origin) headers.clear();
        headers.putIfAbsent('Referer', () => '${uri.origin}/');
        onResolved(
          CozyPlayback(
            address,
            headers: Map.of(headers),
            kind: playback.kind,
            danmaku: playback.danmaku,
            inlineDanmaku: playback.inlineDanmaku,
          ),
        );
        uri = address;
        continue;
      }
      if (text.startsWith('#EXTM3U')) {
        if (requireFileRange) throw const FormatException('返回的是播放清单');
        final variants = _videoVariants(text);
        if (qualities.isEmpty && variants.isNotEmpty) {
          qualities = _qualityOptions(variants);
          if (qualities.isNotEmpty) onQualities?.call(qualities);
        }
        manifest = uri;
        final listing = inspectManifest?.call(uri, text) ?? text;
        final entries = const LineSplitter()
            .convert(listing)
            .map((s) => s.trim())
            .where((s) => s.isNotEmpty && !s.startsWith('#'));
        if (entries.isEmpty) throw const FormatException('视频清单没有可检查的分片');
        // Probe the same rendition that will be played. Repairing the first
        // child unconditionally can lock playback to a low quality playlist.
        _Variant? preferred;
        for (final variant in variants) {
          if (bitrate != null && variant.bitrate > bitrate) continue;
          if (preferred == null || variant.bitrate > preferred.bitrate) {
            preferred = variant;
          }
        }
        final next = uri.resolve(preferred?.address ?? entries.first);
        if (depth == 0 &&
            preferred != null &&
            checkMirrors != null &&
            !RegExp(
              r'#EXT-X-(MEDIA:|SESSION-|DEFINE:|CONTENT-STEERING:|I-FRAME)',
            ).hasMatch(text)) {
          final candidates = <Uri>[];
          for (final variant in variants) {
            if (variant.attributes != preferred.attributes) continue;
            final candidate = Uri.tryParse(variant.address);
            if (candidate == null) continue;
            final target = uri.resolveUri(candidate);
            if (target.scheme != 'https' ||
                target.userInfo.isNotEmpty ||
                target.hasPort ||
                !target.host.contains('.') ||
                target.host.endsWith('.local') ||
                target.host.endsWith('.localhost') ||
                !RegExp(r'\.[a-z]{2,63}$').hasMatch(target.host) ||
                candidates.any((item) => item.host == target.host)) {
              continue;
            }
            candidates.add(target);
            if (candidates.length == 2) break;
          }
          if (candidates.length == 2 &&
              candidates.first == next &&
              await checkMirrors(candidates)) {
            return qualities;
          }
        }
        if (next.origin != uri.origin) {
          headers.removeWhere(
            (name, _) => {
              'authorization',
              'cookie',
              'proxy-authorization',
              'host',
            }.contains(name.toLowerCase()),
          );
        }
        uri = next;
        playlist = true;
        continue;
      }
      if (playlist && hasCozyTransportPackets(bytes)) return qualities;
      if (bytes.isEmpty ||
          text.startsWith('<') ||
          text.startsWith('{') ||
          (bytes.length >= 3 &&
              bytes[0] == 0xff &&
              bytes[1] == 0xd8 &&
              bytes[2] == 0xff) ||
          (bytes.length >= 4 &&
              bytes[0] == 0x89 &&
              ascii.decode(bytes.sublist(1, 4), allowInvalid: true) == 'PNG')) {
        throw FormatException('${playlist ? '视频分片' : '播放地址'}没有返回可播放的媒体内容');
      }
      final box = bytes.length >= 8
          ? ascii.decode(bytes.sublist(4, 8), allowInvalid: true)
          : '';
      final ebml =
          bytes.length >= 4 &&
          bytes[0] == 0x1a &&
          bytes[1] == 0x45 &&
          bytes[2] == 0xdf &&
          bytes[3] == 0xa3;
      if (verifySegment &&
          (!playlist || !{'ftyp', 'styp', 'moof'}.contains(box))) {
        throw const FormatException('备用线路未返回可验证的视频分片');
      }
      if (playlist ||
          ebml ||
          {'ftyp', 'styp', 'moof'}.contains(box) ||
          (requireFileRange
              ? hasCozyTransportPackets(bytes)
              : bytes.first == 0x47)) {
        return qualities;
      }
      throw const FormatException('未识别出可播放的媒体内容');
    }
    throw const FormatException('视频清单嵌套层级过多');
  }

  void close() {
    _closed = true;
    if (_ownsClient) _client.close();
  }
}

bool hasCozyTransportPackets(List<int> bytes) {
  // Five consecutive sync bytes at 188-byte intervals; a JPEG signature alone
  // is not enough. Bound scanning to the small sample, do not strip data.
  for (var offset = 0; offset + 188 * 4 < bytes.length; offset++) {
    if (List.generate(
      5,
      (i) => bytes[offset + i * 188],
    ).every((b) => b == 0x47)) {
      return true;
    }
  }
  return false;
}

typedef CozyHlsQuality = ({int height, int bitrate});

typedef _Variant = ({
  int height,
  int bitrate,
  String address,
  String attributes,
});

List<_Variant> _videoVariants(String manifest) {
  final variants = <_Variant>[];
  final unspecified = <_Variant>[];
  const prefix = '#EXT-X-STREAM-INF:';
  if (!manifest.contains(prefix)) return variants;
  final resolution = RegExp(
    r'(?:^|,)\s*RESOLUTION\s*=\s*[0-9]+[xX]([0-9]+)\s*(?:,|$)',
  );
  final bitrate = RegExp(r'(?:^|,)\s*BANDWIDTH\s*=\s*([0-9]+)\s*(?:,|$)');
  String? attributes;
  for (final line in const LineSplitter().convert(manifest)) {
    final tag = line.trim();
    if (tag.startsWith(prefix)) {
      attributes = tag.substring(prefix.length);
      continue;
    }
    if (attributes == null || tag.isEmpty || tag.startsWith('#')) continue;
    final height = int.tryParse(
      resolution.firstMatch(attributes)?.group(1) ?? '',
    );
    final rate = int.tryParse(bitrate.firstMatch(attributes)?.group(1) ?? '');
    final videoCodec = RegExp(
      r'\b(avc1|avc3|hev1|hvc1|av01|vp09|dvh1|dvhe)\.',
      caseSensitive: false,
    ).hasMatch(attributes);
    final hasCodecs = RegExp(r'(?:^|,)\s*CODECS\s*=').hasMatch(attributes);
    final identity = attributes;
    attributes = null;
    if (rate == null || rate <= 0 || rate > 2147483647) {
      continue;
    }
    if ((height ?? 0) <= 0 && !videoCodec) {
      if (!hasCodecs && rate >= 400000) {
        unspecified.add((
          height: 0,
          bitrate: rate,
          address: tag,
          attributes: identity,
        ));
      }
      continue;
    }
    variants.add((
      height: height ?? 0,
      bitrate: rate,
      address: tag,
      attributes: identity,
    ));
  }
  // Some masters expose BANDWIDTH only. Never infer a resolution from it.
  if (variants.isEmpty &&
      unspecified.map((v) => v.bitrate).toSet().length > 1) {
    return unspecified;
  }
  return variants;
}

List<CozyHlsQuality> parseCozyHlsQualities(String manifest) =>
    _qualityOptions(_videoVariants(manifest));

List<CozyHlsQuality> _qualityOptions(List<_Variant> variants) {
  final qualities = <int, CozyHlsQuality>{};
  for (final variant in variants) {
    final height = variant.height == 0 ? -variant.bitrate : variant.height;
    if ((qualities[height]?.bitrate ?? 0) < variant.bitrate) {
      qualities[height] = (height: variant.height, bitrate: variant.bitrate);
    }
  }
  return qualities.values.toList()..sort(
    (a, b) => b.height == a.height
        ? b.bitrate.compareTo(a.bitrate)
        : b.height.compareTo(a.height),
  );
}

// Read only declarative media fields. No page scripts, iframes or external
// parsers run here. The selected candidate must pass the same byte checks.
Uri? _playerAddress(String body, Uri base) {
  Uri? resolve(Object? value) {
    if (value is! String || value.isEmpty || value.length > 8192) return null;
    final raw = value.trim().replaceAll(r'\/', '/').replaceAll('&amp;', '&');
    final ref = Uri.tryParse(raw);
    if (ref == null) return null;
    final url = base.resolveUri(ref);
    if (!{'https', 'http'}.contains(url.scheme) ||
        url.userInfo.isNotEmpty ||
        url.host.isEmpty ||
        url == base ||
        url.host == 'localhost' ||
        url.host.contains(':') ||
        RegExp(r'^\d+(\.\d+)*$').hasMatch(url.host)) {
      return null;
    }
    return url;
  }

  if (body.startsWith('{')) {
    final json = jsonDecode(body);
    if (json is! Map ||
        (json['code'] != null &&
            !{0, 1, 200, '0', '1', '200'}.contains(json['code']))) {
      return null;
    }
    final data = json['data'];
    return resolve(json['url']) ?? (data is Map ? resolve(data['url']) : null);
  }
  final document = parse(body);
  for (final node in document.querySelectorAll(
    'video[src], video source[src]',
  )) {
    final address = resolve(node.attributes['src']);
    if (address != null) return address;
  }
  final field = RegExp(
    r'''(?:^|[\s,{])["']?(?:url|src|file|video_url|playUrl)["']?\s*[:=]\s*["']([^"'\s]+)["']''',
    caseSensitive: false,
  );
  for (final script in document.querySelectorAll('script:not([src])')) {
    for (final match in field.allMatches(script.text).take(12)) {
      final address = resolve(match[1]);
      if (address != null &&
          RegExp(
            r'\.(m3u8|mp4|mkv|webm)$',
            caseSensitive: false,
          ).hasMatch(address.path)) {
        return address;
      }
    }
  }
  return null;
}
