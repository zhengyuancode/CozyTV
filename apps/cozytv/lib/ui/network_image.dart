import 'dart:async';
import 'dart:typed_data';
import 'dart:ui' as ui;

import 'package:flutter/foundation.dart';
import 'package:flutter/painting.dart';
import 'package:http/http.dart' as http;

/// NetworkImage appends headers to HttpClient defaults, producing a combined
/// "Dart/..., Mozilla/..." UA. IOClient uses headers.set instead, so image CDN
/// requests carry exactly the intended UA. Bytes are bounded; Flutter still
/// owns decoded image caching and codec lifecycle.
class CozyNetworkImage extends ImageProvider<CozyNetworkImage> {
  CozyNetworkImage(
    this.url, {
    Map<String, String> headers = const {},
    this.client,
  }) : headers = Map.unmodifiable(headers);
  final String url;
  final Map<String, String> headers;
  final http.Client? client;
  static final http.Client _shared = http.Client();

  @override
  Future<CozyNetworkImage> obtainKey(ImageConfiguration configuration) =>
      SynchronousFuture(this);

  @override
  ImageStreamCompleter loadImage(
    CozyNetworkImage key,
    ImageDecoderCallback decode,
  ) => MultiFrameImageStreamCompleter(
    codec: _load(decode),
    scale: 1,
    debugLabel: url,
  );

  Future<ui.Codec> _load(ImageDecoderCallback decode) async {
    try {
      final uri = Uri.parse(url);
      if (!{'http', 'https'}.contains(uri.scheme) || uri.host.isEmpty) {
        throw const FormatException('封面地址无效');
      }
      final deadline = DateTime.now().add(const Duration(seconds: 15));
      Duration remaining() {
        final left = deadline.difference(DateTime.now());
        if (left <= Duration.zero) throw TimeoutException('封面加载超时');
        return left;
      }

      final request = http.Request('GET', uri);
      request.headers.addAll(headers);
      final response = await (client ?? _shared)
          .send(request)
          .timeout(remaining());
      final stream = StreamIterator(response.stream);
      final bytes = BytesBuilder(copy: false);
      try {
        if (response.statusCode != 200) {
          throw NetworkImageLoadException(
            statusCode: response.statusCode,
            uri: uri,
          );
        }
        while (await stream.moveNext().timeout(remaining())) {
          if (bytes.length + stream.current.length > 4 * 1024 * 1024) {
            throw const FormatException('封面图片过大');
          }
          bytes.add(stream.current);
        }
      } finally {
        unawaited(stream.cancel().catchError((Object _) {}));
      }
      if (bytes.isEmpty) throw const FormatException('封面图片为空');
      return await decode(
        await ui.ImmutableBuffer.fromUint8List(bytes.takeBytes()),
      );
    } catch (_) {
      scheduleMicrotask(() => PaintingBinding.instance.imageCache.evict(this));
      rethrow;
    }
  }

  @override
  bool operator ==(Object other) =>
      other is CozyNetworkImage &&
      other.url == url &&
      mapEquals(other.headers, headers);
  @override
  int get hashCode => Object.hash(
    url,
    Object.hashAllUnordered(
      headers.entries.map((e) => Object.hash(e.key, e.value)),
    ),
  );
}
