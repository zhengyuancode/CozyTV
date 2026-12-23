part of 'quark_share.dart';

/// Serve one authorized file to the native player. Its HTTP header map is
/// shared across renditions and redirects, so never put cookies in that map.
class _QuarkFileStream {
  _QuarkFileStream._(this._server, this.address, this._nativeMedia);
  final bool _nativeMedia;
  Map<String, String> get _mediaHeaders =>
      _nativeMedia ? CozyQuarkShare._driveHeaders : CozyQuarkShare._webHeaders;
  final HttpServer _server;
  final Uri address;
  final _routes = <String, ({Uri url, int depth})>{};
  final _paths = <(Uri, bool), String>{};
  final _vod = <Uri, List<int>>{};
  int _cacheBytes = 0;
  static const _maxPlaylistBytes = 4 * 1024 * 1024;

  // Ask the authenticated first-party API to issue a fresh media grant.
  // Never forward the account session to playback hosts.
  static String forMediaRequest(String session) {
    final parts = session
        .split(';')
        .map((part) => part.trim())
        .where((part) => part.isNotEmpty && !part.startsWith('__puus='));
    return parts.isEmpty ? session : parts.join('; ');
  }

  // Only accept a newly issued, applicable cookie on a media response.
  // Host-only cookies set by drive-pc are not valid for download hosts.
  static String? grantFor(Uri url, List<String> values) {
    if (url.scheme != 'https' ||
        url.hasPort ||
        url.userInfo.isNotEmpty ||
        url.hasFragment ||
        !RegExp(r'^(dl|video-play)-[a-z0-9-]+\.drive\.quark\.cn$')
            .hasMatch(url.host)) {
      return null;
    }
    for (final value in values.reversed) {
      try {
        final cookie = Cookie.fromSetCookieValue(value);
        if (cookie.name != '__puus') continue;
        final domain = cookie.domain?.toLowerCase().replaceFirst(
          RegExp(r'^\.'),
          '',
        );
        if (domain != 'quark.cn' ||
            cookie.path != '/' ||
            cookie.value.isEmpty ||
            cookie.value.contains(RegExp(r'[\s;,]')) ||
            (cookie.maxAge != null && cookie.maxAge! <= 0) ||
            cookie.expires?.isBefore(DateTime.now()) == true) {
          return null;
        }
        return '${cookie.name}=${cookie.value}';
      } on FormatException {
        continue;
      }
    }
    return null;
  }

  static Future<_QuarkFileStream> open(
    http.Client client,
    Uri url,
    String? grant, {
    ({QuarkMount mount, int size})? dav,
    int? originalSize,
    bool nativeMedia = false,
  }) async {
    if (nativeMedia) {
      if (dav != null ||
          (originalSize != null
              ? !CozyQuarkShare._isFileHost(url)
              : !allowsCloudMedia(CozyCloudProvider.quark, url))) {
        throw const FormatException('原生播放地址不可用');
      }
    } else {
      assert((dav == null) != (grant == null));
    }
    final random = Random.secure();
    final key = base64Url.encode(List.generate(24, (_) => random.nextInt(256)));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final hls = url.path.toLowerCase().endsWith('.m3u8');
    final local = Uri.http(
      '127.0.0.1:${server.port}',
      hls ? '/$key/index.m3u8' : '/$key',
    );
    final stream = _QuarkFileStream._(server, local, nativeMedia);
    stream._routes[local.path] = (url: url, depth: hls ? 1 : 0);
    server.listen(
      (req) => unawaited(stream._serve(req, client, grant, dav, originalSize)),
    );
    return stream;
  }

  // Native players follow playlist references themselves. Give them only
  // private paths for resources declared by this rendition, never a URL
  // parameter or the signed upstream URL.
  String _register(Uri parent, String ref, int depth, bool playlist) {
    final target = parent.resolve(ref);
    if (ref.isEmpty ||
        target.origin != parent.origin ||
        target.userInfo.isNotEmpty ||
        target.hasFragment ||
        target.hasPort) {
      throw const FormatException('无效的转码分片地址');
    }
    playlist |= target.path.toLowerCase().endsWith('.m3u8');
    return _paths.putIfAbsent((target, playlist), () {
      if (_routes.length >= 20000 || (playlist && depth >= 4)) {
        throw const FormatException('转码清单超出限制');
      }
      final ext = playlist
          ? '.m3u8'
          : RegExp(r'\.(ts|mp4|m4s|aac|vtt|m4a|key)$')
                    .firstMatch(target.path.toLowerCase())?[0] ??
                '.ts';
      final path = address.resolve('${_routes.length}$ext').path;
      _routes[path] = (url: target, depth: playlist ? depth + 1 : 0);
      return path;
    });
  }

  Future<List<int>> _manifest(
    Stream<List<int>> body,
    Uri url,
    int depth,
  ) async {
    final bytes = BytesBuilder(copy: false);
    await for (final chunk in body.timeout(const Duration(seconds: 15))) {
      if (bytes.length + chunk.length > _maxPlaylistBytes) {
        throw const FormatException('转码清单过大');
      }
      bytes.add(chunk);
    }
    final lines = const LineSplitter().convert(utf8.decode(bytes.takeBytes()));
    if (lines.isEmpty || lines.first.trim() != '#EXTM3U') {
      throw const FormatException('转码清单无效');
    }
    final output = StringBuffer('#EXTM3U\n');
    final uri = RegExp(r'URI="([^"]*)"');
    var variant = false;
    for (final raw in lines.skip(1)) {
      final line = raw.trim();
      if (line.isEmpty) continue;
      if (!line.startsWith('#')) {
        output.writeln(_register(url, line, depth, variant));
        variant = false;
      } else if (line.startsWith('#EXT')) {
        if (line.startsWith('#EXT-X-STREAM-INF:')) variant = true;
        final nested =
            line.startsWith('#EXT-X-MEDIA:') ||
            line.startsWith('#EXT-X-I-FRAME-STREAM-INF:') ||
            line.startsWith('#EXT-X-RENDITION-REPORT:');
        if (line.contains('URI') &&
            RegExp(
              r'URI\s*=',
              caseSensitive: false,
            ).hasMatch(line.replaceAll(uri, ''))) {
          throw const FormatException('无效的转码引用');
        }
        output.writeln(
          line.replaceAllMapped(
            uri,
            (m) => 'URI="${_register(url, m[1]!, depth, nested)}"',
          ),
        );
      }
    }
    final data = utf8.encode(output.toString());
    if (lines.contains('#EXT-X-ENDLIST') &&
        _cacheBytes + data.length <= _maxPlaylistBytes) {
      _vod[url] = data;
      _cacheBytes += data.length;
    }
    return data;
  }

  void _sendManifest(HttpRequest req, List<int> data) {
    final out = req.response;
    out.headers.set('Content-Type', 'application/vnd.apple.mpegurl');
    out.contentLength = data.length;
    if (req.method != 'HEAD') out.add(data);
  }

  _OriginalRead? _activeRead;
  int _parallelism = 3;

  // Opt-in diagnostic on this verified, private, single-player route only.
  // Count bytes delivered in order, excluding unread speculative segments.
  Future<String> compareReads() async {
    Future<String> sample(int width) async {
      final client = HttpClient()..findProxy = (_) => 'DIRECT';
      final clock = Stopwatch()..start();
      var bytes = 0;
      _parallelism = width;
      final deadline = Timer(const Duration(seconds: 20), () {
        client.close(force: true);
      });
      try {
        final request = await client.getUrl(address);
        request.followRedirects = false;
        request.headers.set('Range', 'bytes=0-');
        final response = await request.close();
        if (response.statusCode != 206) return 'HTTP ${response.statusCode}';
        await for (final chunk in response) {
          bytes += chunk.length;
          if (bytes >= 3 * 1024 * 1024) break;
        }
      } catch (_) {
        if (deadline.isActive || bytes == 0) return '读取未完成';
      } finally {
        deadline.cancel();
        _activeRead?.cancel();
        client.close(force: true);
        _parallelism = 3;
      }
      final ms = max(1, clock.elapsedMilliseconds);
      return '${(bytes / ms).round()} KB/s（${bytes ~/ 1024} KiB，$ms ms）';
    }

    final serial = await sample(1);
    final parallel = await sample(3);
    return '单路 $serial，三路 $parallel';
  }

  Future<void> _serveOriginal(
    HttpResponse out,
    http.Client client,
    Uri url,
    String? grant,
    int start,
    int size,
  ) async {
    if (start >= size) {
      out.statusCode = 416;
      out.headers.set('Content-Range', 'bytes */$size');
      return;
    }
    // This loopback URL belongs to one rendition of one player. Only
    // open-ended reads supersede playback, never HEAD or bounded probes.
    _activeRead?.cancel();
    final read = _activeRead = _OriginalRead(
      client,
      url,
      {
        ..._mediaHeaders,
        if (grant != null) 'Cookie': grant,
        'Origin': 'https://pan.quark.cn',
        'Accept-Encoding': 'identity',
      },
      size,
      _parallelism,
    );
    try {
      await read.serve(out, start);
    } finally {
      read.cancel();
      if (identical(_activeRead, read)) _activeRead = null;
    }
  }

  Future<void> _serve(
    HttpRequest req,
    http.Client client,
    String? grant,
    ({QuarkMount mount, int size})? dav,
    int? originalSize,
  ) async {
    final out = req.response;
    try {
      final route = _routes[req.uri.toString()];
      if (route == null ||
          req.headers.value('host') != address.authority ||
          req.headers['origin'] != null ||
          !const {'HEAD', 'GET'}.contains(req.method)) {
        out.statusCode = 404;
        return;
      }
      final (:url, :depth) = route;
      out.headers.set('Cache-Control', 'no-store');
      // A probe may request a prefix. Always rewrite a complete playlist,
      // whose content length and byte offsets differ from the original.
      if (depth > 0 && _vod[url] != null) {
        _sendManifest(req, _vod[url]!);
        return;
      }
      final range = depth > 0 ? null : req.headers.value('range');
      if (range != null &&
          !RegExp(r'^bytes=(?:\d+-\d*|-\d+)$').hasMatch(range)) {
        out.statusCode = 416;
        return;
      }
      if (originalSize != null &&
          originalSize > 0 &&
          dav == null &&
          depth == 0 &&
          req.method == 'GET') {
        final first = int.tryParse(
          RegExp(r'^bytes=(\d+)-$').firstMatch(range ?? '')?[1] ?? '',
        );
        if (first != null) {
          await _serveOriginal(out, client, url, grant, first, originalSize);
          return;
        }
      }
      final http.StreamedResponse upstream;
      if (dav != null) {
        upstream = await dav.mount
            ._fetch(client, req.method, url, range, dav.size)
            .timeout(const Duration(seconds: 20));
      } else {
        final request = http.Request(depth > 0 ? 'GET' : req.method, url)
          ..followRedirects = false
          ..headers.addAll({
            ..._mediaHeaders,
            if (grant != null) 'Cookie': grant,
            'Origin': 'https://pan.quark.cn',
            'Accept-Encoding': 'identity',
            if (range != null) 'Range': range,
          });
        upstream = await client
            .send(request)
            .timeout(const Duration(seconds: 20));
      }
      if ((depth > 0 && upstream.statusCode != 200) ||
          !const {200, 206}.contains(upstream.statusCode) ||
          (range != null &&
              upstream.statusCode != 206 &&
              !range.startsWith('bytes=0-'))) {
        await upstream.stream.listen((_) {}).cancel();
        out.statusCode =
            const {401, 403, 404, 412, 416}.contains(upstream.statusCode)
            ? upstream.statusCode
            : 502;
        return;
      }
      if (depth > 0) {
        _sendManifest(req, await _manifest(upstream.stream, url, depth));
        return;
      }
      out.statusCode = upstream.statusCode;
      out.headers.set('Content-Type', 'application/octet-stream');
      if (upstream.statusCode == 206 ||
          upstream.headers['accept-ranges'] == 'bytes') {
        out.headers.set('Accept-Ranges', 'bytes');
      }
      if (upstream.contentLength case final size?) out.contentLength = size;
      if (upstream.headers['content-range'] case final contentRange?) {
        out.headers.set('Content-Range', contentRange);
      }
      await out.addStream(upstream.stream.timeout(const Duration(seconds: 45)));
    } catch (_) {
      // Closing or seeking can interrupt a response. Never expose the signed
      // upstream request or headers through the native player's diagnostics.
      try {
        out.statusCode = 502;
      } catch (_) {}
    } finally {
      try {
        await out.close();
      } catch (_) {}
    }
  }

  Future<void> close() async {
    _activeRead?.cancel();
    await _server.close(force: true);
  }
}
