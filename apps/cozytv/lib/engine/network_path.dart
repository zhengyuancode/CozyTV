import 'dart:async';
import 'dart:collection';
import 'dart:io';

import 'package:http/http.dart' as http;
import 'package:http/io_client.dart';

/// Numeric observations only. No URL, interface, address, account or search text.
class NetworkStats {
  static int _serial = 0;
  static int nextRequest() => ++_serial;
  static final _rows = Queue<String>();
  static final _clock = Stopwatch()..start();
  static void add(String event) {
    if (_rows.length >= 120) _rows.removeFirst();
    _rows.add('+ ${_clock.elapsedMilliseconds} ms  $event');
  }

  static String report() => [
    'CozyTV · ${Platform.operatingSystem} · 最近网络记录',
    '时间从首次记录起算。响应头耗时包含建连时间。直连也可能经过系统 VPN。',
    ..._rows,
  ].join('\n');
}

class ProxySettings {
  const ProxySettings([this.server = '', this.bypass = '']);
  final String server, bypass;

  String? get https => _proxyFor('https');

  String? _proxyFor(String scheme) {
    String? fallback;
    for (final part in server.split(RegExp(r'[;\s]+'))) {
      final pair = part.split('=');
      if (pair.length > 2 ||
          pair.length == 2 && pair.first.toLowerCase() != scheme) {
        continue;
      }
      final value = pair.last.replaceFirst(
        RegExp(r'^http://', caseSensitive: false),
        '',
      );
      final match = RegExp(
        r'^([a-zA-Z0-9._-]+|\[[0-9a-fA-F:]+\]):([0-9]{1,5})$',
      ).firstMatch(value);
      if (match == null) continue;
      final port = int.parse(match[2]!);
      if (port < 1 || port > 65535) continue;
      if (pair.length == 2) return 'PROXY $value';
      fallback ??= 'PROXY $value';
    }
    return fallback;
  }

  String route(Uri uri, {Map<String, String>? environment}) {
    final env = environment ?? Platform.environment;
    final configured = HttpClient.findProxyFromEnvironment(
      uri,
      environment: env,
    );
    final host = uri.host.toLowerCase();
    if (host == 'localhost' ||
        host.endsWith('.localhost') ||
        InternetAddress.tryParse(host)?.isLoopback == true) {
      return 'DIRECT';
    }
    if (configured != 'DIRECT' ||
        !{'https', 'http'}.contains(uri.scheme) ||
        env.containsKey('${uri.scheme}_proxy') ||
        env.containsKey('${uri.scheme.toUpperCase()}_PROXY')) {
      return configured;
    }
    final proxy = _proxyFor(uri.scheme);
    if (proxy == null) return 'DIRECT';
    final excluded = [bypass, env['no_proxy'] ?? env['NO_PROXY'] ?? ''];
    for (final pattern
        in excluded.join(';').toLowerCase().split(RegExp(r'[;,\s]+'))) {
      if (pattern.isEmpty) continue;
      if (pattern == '<local>' && !host.contains('.')) return 'DIRECT';
      if (pattern.startsWith('.') && host.endsWith(pattern)) return 'DIRECT';
      final glob = pattern.split('*').map(RegExp.escape).join('.*');
      final regex = RegExp('^$glob\$');
      if (regex.hasMatch(host) || regex.hasMatch('$host:${uri.port}')) {
        return 'DIRECT';
      }
    }
    return proxy;
  }
}

class NetworkPath {
  static final shared = NetworkPath();
  Future<ProxySettings> Function()? readProxy;
  Future<String> Function() interfaces = () async {
    final entries = [
      for (final net in await NetworkInterface.list())
        for (final address in net.addresses) '${net.name}/${address.address}',
    ]..sort();
    return entries.join(',');
  };
  ProxySettings settings = const ProxySettings();
  String _interfaces = '';
  int generation = 0;
  Future<void>? _reading;
  final _age = Stopwatch();

  Future<void> refresh({bool force = false}) {
    if (_reading != null) return _reading!;
    if (readProxy == null ||
        (!force && _age.isRunning && _age.elapsed.inSeconds < 4)) {
      return Future.value();
    }
    return _reading ??= _refresh().whenComplete(() {
      _reading = null;
      _age
        ..reset()
        ..start();
    });
  }

  Future<void> _refresh() async {
    const budget = Duration(milliseconds: 500);
    Future<T> read<T>(Future<T> Function() get, T previous) async {
      try {
        return await get().timeout(budget);
      } catch (_) {
        return previous;
      }
    }

    final (proxy, addresses) = await (
      read(readProxy!, settings),
      read(interfaces, _interfaces),
    ).wait;
    if (generation == 0 ||
        addresses != _interfaces ||
        proxy.server != settings.server ||
        proxy.bypass != settings.bypass) {
      _interfaces = addresses;
      settings = proxy;
      generation++;
      NetworkStats.add(
        '网络环境 $generation · 系统 HTTPS 代理${proxy.https == null ? "未配置" : "已配置"}',
      );
    }
  }
}

/// Rotate pools between requests. Existing downloads can drain normally.
class PathClient extends http.BaseClient {
  PathClient({
    NetworkPath? path,
    this.configure,
    this.useProxy = true,
    this.label = '搜索',
  }) : path = path ?? NetworkPath.shared;
  final NetworkPath path;
  final bool useProxy;
  final String label;
  final void Function(HttpClient)? configure;
  int _generation = -1;
  HttpClient? _native;
  IOClient? _client;
  bool _closed = false;

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    await path.refresh();
    if (_closed) throw StateError('网络请求已关闭');
    if (_generation != path.generation) {
      _native?.close(force: false);
      final client = HttpClient();
      if (useProxy) client.findProxy = path.settings.route;
      configure?.call(client);
      _native = client;
      _client = IOClient(client);
      _generation = path.generation;
    }
    final tag = '$label #${NetworkStats.nextRequest()}';
    final route = useProxy
        ? path.settings.route(request.url)
        : HttpClient.findProxyFromEnvironment(request.url);
    final clock = Stopwatch()..start();
    try {
      final response = await _client!.send(request);
      final header = clock.elapsedMilliseconds;
      NetworkStats.add(
        '$tag ${route == "DIRECT" ? "直连" : "代理"} HTTP ${response.statusCode} 响应头 $header ms',
      );
      var size = 0;
      final stream = response.stream.transform(
        StreamTransformer<List<int>, List<int>>.fromHandlers(
          handleData: (chunk, sink) {
            size += chunk.length;
            sink.add(chunk);
          },
          handleDone: (sink) {
            NetworkStats.add(
              '$tag 接收 $size B · ${clock.elapsedMilliseconds - header} ms',
            );
            sink.close();
          },
        ),
      );
      return http.StreamedResponse(
        stream,
        response.statusCode,
        headers: response.headers,
        contentLength: response.contentLength,
        request: response.request,
        isRedirect: response.isRedirect,
        persistentConnection: response.persistentConnection,
        reasonPhrase: response.reasonPhrase,
      );
    } catch (_) {
      NetworkStats.add('$tag 请求失败 ${clock.elapsedMilliseconds} ms');
      rethrow;
    }
  }

  @override
  void close() {
    _closed = true;
    _client?.close();
  }
}
