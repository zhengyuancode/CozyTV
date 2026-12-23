part of 'quark_share.dart';

/// Keep signed links and mount credentials out of the native player.
class DriveOriginalStream {
  DriveOriginalStream._(this._stream, this._client);
  final _QuarkFileStream _stream;
  final http.Client? _client;
  Uri get address => _stream.address;
  Future<void> close() async {
    _client?.close();
    await _stream.close();
  }

  static Future<DriveOriginalStream> openUc(
    String raw,
    String batch,
    String name,
    int size, {
    http.Client? upstream,
  }) async {
    if (size <= 0) throw const FormatException();
    final mount = QuarkMount._decode(raw, uc: true);
    final file = mount._file(batch, name);
    final client = upstream ?? http.Client();
    final probe = CozyMediaProbe();
    _QuarkFileStream? stream;
    try {
      final candidate = stream = await _QuarkFileStream.open(
        client,
        file,
        null,
        dav: (mount: mount, size: size),
      );
      await probe.check(
        CozyPlayback(candidate.address),
        timeout: const Duration(seconds: 8),
        allowsAddress: (address) => address == candidate.address,
        requireFileRange: true,
        expectedSize: size,
      );
      return DriveOriginalStream._(candidate, upstream == null ? client : null);
    } catch (_) {
      if (upstream == null) client.close();
      await stream?.close();
      rethrow;
    } finally {
      probe.close();
    }
  }
}

/// Optional user-owned, read-only WebDAV view of the same drive root.
/// Never derive a mount URL or its credentials from a catalog or share.
class QuarkMount {
  QuarkMount(
    String root, {
    String user = '',
    this._password = '',
    this.uc = false,
  }) : _root = Uri.parse(root.trim()),
       _user = user.trim() {
    if ((_root.scheme != 'https' &&
            !(_root.scheme == 'http' &&
                const {'127.0.0.1', '::1'}.contains(_root.host))) ||
        _root.host.isEmpty ||
        _root.userInfo.isNotEmpty ||
        _root.hasQuery ||
        _root.hasFragment ||
        _user.contains(':') ||
        _user.isEmpty != _password.isEmpty) {
      throw const FormatException('请填写 HTTPS 挂载根地址，用户名和密码需同时填写或留空');
    }
  }

  final bool uc;
  final Uri _root;
  final String _user;
  final String _password;

  String _encode() => jsonEncode([_root.toString(), _user, _password]);
  String encodeForStorage() => _encode();
  static QuarkMount _decode(String raw, {bool uc = false}) {
    final values = (jsonDecode(raw) as List).cast<String>();
    return QuarkMount(values[0], user: values[1], password: values[2], uc: uc);
  }

  Uri _file(String batch, String name) {
    final pattern = uc
        ? RegExp(r'^CozyTV_play_[0-9a-f]{24}$')
        : QuarkTemporaryDrive._batchPattern;
    if (!pattern.hasMatch(batch) ||
        !RegExp(
          r'\.(mkv|mp4|mov|avi|m4v|webm|ts)$',
          caseSensitive: false,
        ).hasMatch(name) ||
        name.contains(RegExp(r'[/\\\x00-\x1f%]'))) {
      throw const FormatException('不支持该挂载路径');
    }
    return _root.replace(
      pathSegments: [
        ..._root.pathSegments.where((s) => s.isNotEmpty),
        if (!uc) ...['CozyTV', '临时播放'],
        batch,
        name,
      ],
    );
  }

  // A mount may serve bytes itself or redirect to a provider CDN. Never forward
  // mount credentials to the CDN or follow a redirect to another server.
  Future<http.StreamedResponse> _fetch(
    http.Client client,
    String method,
    Uri file,
    String? range,
    int size,
  ) async {
    final headers = {
      'Accept-Encoding': 'identity',
      if (range != null) 'Range': range,
    };
    final req = http.Request(method, file)
      ..followRedirects = false
      ..headers.addAll(headers);
    if (_user.isNotEmpty) {
      req.headers['Authorization'] =
          'Basic ${base64.encode(utf8.encode("$_user:$_password"))}';
    }
    var response = await client.send(req);
    if ({301, 302, 303, 307, 308}.contains(response.statusCode)) {
      await response.stream.listen((_) {}).cancel();
      final target = Uri.tryParse(response.headers['location'] ?? '');
      if (target == null ||
          (uc
              ? (!allowsCloudMedia(CozyCloudProvider.uc, target) ||
                    target.host == 'drive.uc.cn' ||
                    target.hasFragment)
              : !CozyQuarkShare._isFileHost(target))) {
        throw const FormatException('挂载返回了不支持的地址');
      }
      response = await client.send(
        http.Request(method, target)
          ..followRedirects = false
          ..headers.addAll(headers),
      );
    }
    final match = RegExp(
      r'^bytes (\d+)-(\d+)/(\d+)$',
      caseSensitive: false,
    ).firstMatch(response.headers['content-range'] ?? '');
    final total = int.tryParse(match?[3] ?? '');
    if (response.statusCode == 206
        ? total != size
        : (response.statusCode == 200 && response.contentLength != size)) {
      await response.stream.listen((_) {}).cancel();
      throw const FormatException('挂载原文件大小不匹配');
    }
    return response;
  }
}
