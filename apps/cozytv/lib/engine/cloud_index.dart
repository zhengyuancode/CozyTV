import 'dart:async';
import 'dart:typed_data';

import 'package:http/http.dart' as http;

enum CozyCloudProvider {
  alipan('阿里云盘', 'www.alipan.com', {
    'alipan.com',
    'www.alipan.com',
    'aliyundrive.com',
    'www.aliyundrive.com',
  }),
  quark('夸克网盘', 'pan.quark.cn', {'pan.quark.cn'}),
  uc('UC 网盘', 'drive.uc.cn', {'drive.uc.cn'}),
  baidu('百度网盘', 'pan.baidu.com', {'pan.baidu.com', 'yun.baidu.com'});

  const CozyCloudProvider(this.label, this.host, this.shareHosts);
  final String label;
  final String host;
  final Set<String> shareHosts;
}

bool _safeHttps(Uri uri) =>
    uri.scheme == 'https' && uri.userInfo.isEmpty && !uri.hasPort;

typedef CozyCloudShare = ({CozyCloudProvider provider, Uri url, String code});

CozyCloudShare? parseCozyCloudShare(String text, {String code = ''}) {
  final input = Uri.tryParse(text.trim());
  if (input == null || !_safeHttps(input)) return null;
  final provider = CozyCloudProvider.values
      .where((provider) => provider.shareHosts.contains(input.host))
      .firstOrNull;
  if (provider == null) return null;

  final parts = input.pathSegments.toList();
  if (parts.isNotEmpty && parts.last.isEmpty) parts.removeLast();
  final query = input.queryParameters;
  final String id;
  if ((parts.length == 2 ||
          (provider == CozyCloudProvider.alipan &&
              parts.length == 4 &&
              parts[2] == 'folder' &&
              RegExp(r'^[A-Za-z0-9_-]+$').hasMatch(parts[3]))) &&
      parts.first == 's') {
    id = parts[1];
  } else if (provider == CozyCloudProvider.baidu &&
      input.path == '/share/init' &&
      query['surl']?.isNotEmpty == true) {
    id = '1${query['surl']}';
  } else {
    return null;
  }
  if (!RegExp(r'^[A-Za-z0-9_-]{1,128}$').hasMatch(id)) return null;
  final supplied = query['pwd'] ?? query['passcode'] ?? code;
  final password = RegExp(r'^[A-Za-z0-9]{4}$').hasMatch(supplied)
      ? supplied
      : '';
  return (
    provider: provider,
    url: Uri.https(provider.host, '/s/$id', {
      if (password.isNotEmpty) 'pwd': password,
    }),
    code: password,
  );
}

Future<(int, List<int>)> readCloudResponse(
  http.Client client,
  String method,
  Uri uri, {
  Map<String, String> headers = const {},
  String? body,
  void Function(List<String>)? onSetCookies,
  int limit = 512 * 1024,
  Duration timeout = const Duration(seconds: 15),
}) async {
  final request = http.Request(method, uri)..followRedirects = false;
  request.headers.addAll(headers);
  if (body != null) request.body = body;
  final deadline = DateTime.now().add(timeout);
  Duration remaining() {
    final left = deadline.difference(DateTime.now());
    if (left <= Duration.zero) throw TimeoutException('网盘请求超时');
    return left;
  }

  final response = await client.send(request).timeout(remaining());
  final stream = StreamIterator(response.stream);
  final bytes = BytesBuilder(copy: false);
  try {
    while (await stream.moveNext().timeout(remaining())) {
      if (bytes.length + stream.current.length > limit) {
        throw const FormatException('网盘响应超过大小上限');
      }
      bytes.add(stream.current);
    }
  } finally {
    unawaited(stream.cancel().catchError((Object _) {}));
  }
  if (response.statusCode == 200) {
    onSetCookies?.call(response.headersSplitValues['set-cookie'] ?? const []);
  }
  return (response.statusCode, bytes.takeBytes());
}
