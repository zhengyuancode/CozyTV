import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:cookie_jar/cookie_jar.dart';

import 'text_encoding.dart';
import 'network_path.dart';

/// HTTP capability exposed to rules. No filesystem, processes or platform APIs.
/// Each source gets its own cookie jar; redirects never forward credentials to
/// a different origin. Response size and whole-request time are bounded.
class CozyScriptTransport {
  HttpClient? _client;
  int _generation = -1;
  final _cookies = <String, CookieJar>{};
  bool _closed = false;

  Future<Map<String, dynamic>> request(
    String scope,
    String address,
    Map<String, dynamic> options, {
    int maxBytes = 8 * 1024 * 1024,
  }) async {
    if (_closed) throw StateError('脚本网络环境已关闭');
    final timeout = Duration(
      milliseconds: ((options['timeout'] as num?)?.toInt() ?? 15000).clamp(
        100,
        20000,
      ),
    );
    final deadline = DateTime.now().add(timeout);
    Duration remaining() {
      final left = deadline.difference(DateTime.now());
      if (left <= Duration.zero) throw TimeoutException('脚本网络请求超时');
      return left;
    }

    final path = NetworkPath.shared;
    await path.refresh();
    if (_closed) throw StateError('脚本网络环境已关闭');
    if (_generation != path.generation) {
      _client?.close(force: false);
      _client = HttpClient()
        ..connectionTimeout = const Duration(seconds: 15)
        ..findProxy = path.settings.route;
      _generation = path.generation;
    }
    var uri = Uri.parse(address);
    var method = '${options['method'] ?? 'GET'}'.toUpperCase();
    if (!{
      'GET',
      'POST',
      'PUT',
      'PATCH',
      'DELETE',
      'HEAD',
      'OPTIONS',
    }.contains(method)) {
      throw const FormatException('不支持的请求方法');
    }
    final headers = <String, String>{
      if (options['headers'] is Map)
        for (final entry in (options['headers'] as Map).entries)
          entry.key.toString().toLowerCase(): entry.value.toString(),
    };
    final data = options['data'];
    Object? body = options['body'];
    if (data is Map) {
      final fields = data.map((key, value) => MapEntry('$key', '$value'));
      if (method == 'GET') {
        uri = uri.replace(queryParameters: {...uri.queryParameters, ...fields});
      } else if (body == null) {
        if ((headers['content-type'] ?? '').contains('json')) {
          body = jsonEncode(data);
        } else {
          body = Uri(queryParameters: fields).query;
          headers.putIfAbsent(
            'content-type',
            () => 'application/x-www-form-urlencoded',
          );
        }
      }
    }
    final jar = _cookies.putIfAbsent(scope, CookieJar.new);
    HttpClientRequest? active;
    try {
      for (var hop = 0; hop <= 5; hop++) {
        if (!{'http', 'https'}.contains(uri.scheme) ||
            uri.host.isEmpty ||
            uri.userInfo.isNotEmpty) {
          throw const FormatException('脚本仅允许 HTTP/HTTPS 请求');
        }
        active = await _client!.openUrl(method, uri).timeout(remaining());
        active.followRedirects = false;
        headers.forEach((name, value) => active!.headers.set(name, value));
        if (!headers.containsKey('cookie')) {
          active.cookies.addAll(await jar.loadForRequest(uri));
        }
        if (body != null && method != 'GET' && method != 'HEAD') {
          active.add(body is List<int> ? body : utf8.encode('$body'));
        }
        final response = await active.close().timeout(remaining());
        await jar.saveFromResponse(uri, response.cookies);
        final location = response.headers.value('location');
        if (options['redirect'] != 0 &&
            location != null &&
            {301, 302, 303, 307, 308}.contains(response.statusCode)) {
          // Do not download an unbounded redirect body.
          final subscription = response.listen((_) {});
          await subscription.cancel();
          final next = uri.resolve(location);
          if (next.origin != uri.origin) {
            for (final name in [
              'authorization',
              'cookie',
              'proxy-authorization',
              'host',
            ]) {
              headers.remove(name);
            }
          }
          if (response.statusCode == 303 ||
              ({301, 302}.contains(response.statusCode) && method == 'POST')) {
            method = 'GET';
            body = null;
            headers.remove('content-type');
          }
          uri = next;
          continue;
        }
        final bytes = BytesBuilder(copy: false);
        final iterator = StreamIterator(response);
        try {
          while (await iterator.moveNext().timeout(remaining())) {
            if (bytes.length + iterator.current.length > maxBytes) {
              throw const FormatException('脚本响应超过大小上限');
            }
            bytes.add(iterator.current);
          }
        } finally {
          unawaited(iterator.cancel());
        }
        final raw = bytes.takeBytes();
        final outHeaders = <String, dynamic>{
          'status': 'HTTP/1.1 ${response.statusCode}',
        };
        response.headers.forEach(
          (name, values) => outHeaders[name] = values.join('; '),
        );
        final Object content;
        if (options['buffer'] == 1) {
          content = raw.toList();
        } else if (options['buffer'] == 2) {
          content = base64Encode(raw);
        } else {
          content = decodeCozyText(
            raw,
            encoding: options['encoding'] as String?,
            responseContentType: response.headers.value('content-type'),
            requestContentType: headers['content-type'],
          );
        }
        return {
          'content': content,
          'headers': outHeaders,
          'code': response.statusCode,
        };
      }
      throw const HttpException('脚本重定向次数过多');
    } catch (_) {
      active?.abort();
      rethrow;
    }
  }

  Future<Map<String, String>> playbackHeaders(String scope, Uri uri) async {
    final cookies = await _cookies[scope]?.loadForRequest(uri) ?? <Cookie>[];
    return {
      if (cookies.isNotEmpty)
        'Cookie': cookies.map((c) => '${c.name}=${c.value}').join('; '),
    };
  }

  void close() {
    _closed = true;
    _client?.close(force: true);
    _cookies.clear();
  }
}
