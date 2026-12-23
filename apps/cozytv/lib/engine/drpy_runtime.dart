import 'dart:async';
import 'dart:convert';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:cozy_js_runtime/dart_qjs.dart';
import 'package:native_synchronization/mailbox.dart';
import 'package:native_synchronization/sendable.dart';

import 'models.dart';
import 'html_parser.g.dart';
import 'script_transport.dart';

typedef CozyScriptRequest = Future<Map<String, dynamic>> Function(
  String scope,
  String url,
  Map<String, dynamic> options,
);

/// One serial JS worker, separate from UI and asynchronous network IO.
/// Old drpy2 req() stays synchronous inside the worker. The mailbox blocks only
/// that worker, while Dart networking and Flutter continue on the caller isolate.
/// No Java, Node executable, remote service or per-site Dart implementation.
class CozyDrpyRuntime {
  // Application shutdown can bypass widget disposal. A worker in box.take()
  // cannot process an isolate kill or a stop message until we wake it.
  static final _active = <CozyDrpyRuntime>{};
  static bool _exiting = false;

  static Future<void> shutdownAll() async {
    _exiting = true;
    final workers = _active.toList();
    for (final worker in workers) {
      worker.close();
    }
    await Future.wait<void>([
      for (final worker in workers) worker._exited!.future,
    ]);
  }

  CozyDrpyRuntime({
    Future<String> Function()? parserLoader,
    CozyScriptRequest? request,
    this.cpuLimit = const Duration(seconds: 8),
  }) : _parserLoader = parserLoader ?? (() async => cozyHtmlParser),
       _requestOverride = request;

  final Future<String> Function() _parserLoader;
  final CozyScriptRequest? _requestOverride;
  final Duration cpuLimit;
  final transport = CozyScriptTransport();
  final _pending = <int, Completer<Map<String, dynamic>>>{};
  final _moduleCache = <String, String>{};
  SendPort? _commands;
  Mailbox? _mailbox;
  Completer<void>? _exited;
  Object? _failure;
  Future<void>? _booting;
  Future<void> _queue = Future.value();
  bool _closed = false;
  int _next = 0;

  Future<void> _boot() => _booting ??= _start();
  Future<void> _start() async {
    final parser = await _parserLoader();
    if (_closed || _exiting) throw StateError('脚本运行环境已关闭');
    final ready = Completer<void>();
    final exited = _exited = Completer<void>();
    final mailbox = _mailbox = Mailbox();
    final inbox = ReceivePort();
    _active.add(this);
    unawaited(
      exited.future.then((_) {
        _active.remove(this);
        inbox.close();
      }),
    );
    inbox.listen((message) {
      if (message is SendPort) {
        _commands = message;
        if (_closed) message.send(null);
        ready.complete();
      } else if (message is Map && message['network'] == true) {
        unawaited(_network(message));
      } else if (message is Map && message['id'] is int) {
        final pending = _pending.remove(message['id']);
        if (message['error'] != null) {
          pending?.completeError(StateError('脚本执行失败：${message['error']}'));
        } else {
          pending?.complete(Map<String, dynamic>.from(message['value'] as Map));
        }
      } else {
        // onError emits a list; onExit emits null. Wake callers on worker death.
        final error = StateError('脚本工作线程已退出：$message');
        _failure = error;
        if (message == null && !exited.isCompleted) exited.complete();
        if (!ready.isCompleted) ready.completeError(error);
        for (final pending in _pending.values) {
          pending.completeError(error);
        }
        _pending.clear();
      }
    });
    try {
      await Isolate.spawn(
        _drpyWorker,
        (inbox.sendPort, parser, mailbox.asSendable, cpuLimit.inMilliseconds),
        onError: inbox.sendPort,
        onExit: inbox.sendPort,
      );
    } catch (_) {
      exited.complete();
      rethrow;
    }
    await ready.future;
  }

  Future<void> _network(Map message) async {
    if (_closed) return;
    Map<String, dynamic> result;
    try {
      final url = message['url'] as String;
      final scope = message['scope'] as String;
      final options = Map<String, dynamic>.from(message['options'] as Map);
      final module = message['module'] == true;
      if (module && _moduleCache.containsKey(url)) {
        result = {'content': _moduleCache[url], 'code': 200, 'headers': {}};
      } else {
        result =
            await (_requestOverride?.call(scope, url, options) ??
                    _request(scope, url, options, module: module))
                .timeout(const Duration(seconds: 22));
        if (_closed) return;
        if (module && result['code'] == 200 && result['content'] is String) {
          if (_moduleCache.length >= 16) {
            _moduleCache.remove(_moduleCache.keys.first);
          }
          _moduleCache[url] = result['content'] as String;
        }
      }
    } catch (error) {
      result = {
        'content': '',
        'code': 0,
        'headers': {'error': '$error'},
      };
    }
    if (_closed || _failure != null) return;
    try {
      _mailbox!.put(Uint8List.fromList(utf8.encode(jsonEncode(result))));
    } on StateError {
      // The worker already exited.
    }
  }

  Future<Map<String, dynamic>> _request(
    String scope,
    String url,
    Map<String, dynamic> options, {
    required bool module,
  }) async {
    final uri = Uri.parse(url);
    final parts = uri.pathSegments;
    final githubFile =
        uri.host == 'raw.githubusercontent.com' &&
        parts.length >= 4 &&
        (options['method'] ?? 'GET') == 'GET';
    final maxBytes = module ? 2 * 1024 * 1024 : 8 * 1024 * 1024;
    final limit = ((options['timeout'] as num?)?.toInt() ?? 15000).clamp(
      100,
      20000,
    );
    final deadline = DateTime.now().add(Duration(milliseconds: limit));
    try {
      final result = await transport.request(scope, url, {
        ...options,
        if (githubFile) 'timeout': limit.clamp(100, 8000),
      }, maxBytes: maxBytes);
      if (!githubFile || (result['code'] as int) < 500) return result;
    } catch (_) {
      if (!githubFile) rethrow;
    }
    if (_closed) throw StateError('脚本网络环境已关闭');
    final remaining = deadline.difference(DateTime.now()).inMilliseconds;
    if (remaining <= 0) throw TimeoutException('GitHub 脚本获取超时');
    final fallback = Uri.https(
      'api.github.com',
      '/repos/${parts[0]}/${parts[1]}/contents/${parts.skip(3).join('/')}',
      {'ref': parts[2]},
    );
    return transport.request(scope, fallback.toString(), {
      'timeout': remaining,
      'headers': {'Accept': 'application/vnd.github.raw+json'},
    }, maxBytes: maxBytes);
  }

  Future<Map<String, dynamic>> call(
    CozySource source,
    String method,
    List<Object?> args,
  ) {
    final result = Completer<Map<String, dynamic>>();
    _queue = _queue.then((_) async {
      try {
        if (_closed || _exiting) throw StateError('脚本运行环境已关闭');
        if (_failure != null) throw _failure!;
        await _boot();
        if (_closed || _exiting) throw StateError('脚本运行环境已关闭');
        final id = ++_next;
        final response = Completer<Map<String, dynamic>>();
        _pending[id] = response;
        _commands!.send({
          'id': id,
          'source': source.toJson(),
          'method': method,
          'args': args,
        });
        // Worker CPU limit bounds JS; host requests have their own wall limit.
        result.complete(await response.future);
      } catch (error, stack) {
        result.completeError(error, stack);
      }
    });
    return result.future;
  }

  void close() {
    if (_closed) return;
    _closed = true;
    _mailbox?.close();
    _commands?.send(null);
    transport.close();
    for (final pending in _pending.values) {
      pending.completeError(StateError('脚本运行环境已关闭'));
    }
    _pending.clear();
  }
}

Future<void> _drpyWorker(
  (SendPort, String, Sendable<Mailbox>, int) init,
) async {
  final (host, parser, sendableBox, cpuLimitMs) = init;
  final inbox = ReceivePort();
  host.send(inbox.sendPort);
  FlutterQjs? js;
  String? current;
  final stores = <String, Map<String, dynamic>>{};
  // The host owns this memory until worker exit AND pending IO completion.
  final box = sendableBox.materialize();
  var requests = 0;
  var deadline = DateTime.now();
  try {
    await for (final command in inbox) {
      if (command == null) break;
      try {
        requests = 0;
        deadline = DateTime.now().add(const Duration(seconds: 40));
        final source = CozySource.fromJson(
          Map<String, dynamic>.from(command['source'] as Map),
        );
        final identity = jsonEncode([
          source.api.toString(),
          source.ext,
          source.headers,
        ]);
        Map<String, dynamic> request(
          String url,
          Map<String, dynamic> options, {
          bool module = false,
        }) {
          if (++requests > 32 || DateTime.now().isAfter(deadline)) {
            throw StateError('脚本请求数量或执行时间超过上限');
          }
          options = {
            ...options,
            'timeout': ((options['timeout'] as num?)?.toInt() ?? 15000).clamp(
              100,
              deadline
                  .difference(DateTime.now())
                  .inMilliseconds
                  .clamp(100, 20000),
            ),
          };
          host.send({
            'network': true,
            'scope': identity,
            'url': url,
            'options': options,
            'module': module,
          });
          return Map<String, dynamic>.from(
            jsonDecode(utf8.decode(box.take())) as Map,
          );
        }

        if (current != identity) {
          js?.close(drainJobs: false);
          js = null;
          current = null;
          var loaded = 0;
          final engine = FlutterQjs(
            stackSize: 2 * 1024 * 1024,
            memoryLimit: 96 * 1024 * 1024,
            timeout: cpuLimitMs,
            consoleHandler: (_, _) {},
            moduleHandler: (name) {
              // dual.js falls back to its own shim when the native catvod
              // module is absent. Keep requests on CozyTV's bounded bridge.
              if (source.isJsModule && name == 'catvod') return 'export {};';
              if (++loaded > 16) throw StateError('脚本模块数量超过上限');
              final uri = Uri.parse(name);
              if (!{'http', 'https'}.contains(uri.scheme)) {
                throw StateError('模块地址无效：$name');
              }
              final response = request(name, {}, module: true);
              if (response['code'] != 200) {
                throw StateError('模块加载失败：$name (${response['code']})');
              }
              return response['content'] as String;
            },
          );
          js = engine;
          engine.setGlobal(
            '__cozyReq',
            (String url, dynamic options) => request(
              url,
              options is Map ? Map<String, dynamic>.from(options) : {},
            ),
          );
          engine.setGlobal(
            'joinUrl',
            (String base, String path) =>
                Uri.parse(base).resolve(path).toString(),
          );
          final store = stores.putIfAbsent(identity, () => {});
          engine.setGlobal(
            '__cozyGet',
            (String scope, String key) => store['$scope:$key'],
          );
          engine.setGlobal('__cozySet', (
            String scope,
            String key,
            dynamic value,
          ) {
            store['$scope:$key'] = value;
          });
          engine.setGlobal('__cozyDelete', (String scope, String key) {
            store.remove('$scope:$key');
          });
          engine.evaluate<void>(r'''
            globalThis.req = (url, options) => {
              const result = __cozyReq(String(url), options || {});
              if (options && options.buffer === 1 && Array.isArray(result.content))
                result.content = new Uint8Array(result.content).buffer;
              return result;
            };
            globalThis.local = {get: __cozyGet, set: __cozySet, delete: __cozyDelete};
            globalThis.batchFetch = items => items.map(item => req(item.url, item.options || {}));
            globalThis.getProxy = () => {throw new Error('此规则需要本地媒体代理，当前尚未接入');};
          ''');
          engine.setGlobal('key', identity);
          engine.evaluate<void>(parser, name: 'cozy-html-parser.js');
          if (source.isJsModule) {
            _moduleCall(engine, '''(async () => {
              const {default: exported} = await import(${jsonEncode(source.api.toString())});
              const legacy = globalThis.__JS_SPIDER__;
              globalThis.__cozySpider = legacy ??
                (typeof exported === 'function' ? new exported() : exported);
              if (!__cozySpider) throw new Error('脚本没有导出站点模块');
              globalThis.__cozyModern = !legacy && typeof __cozySpider.searchContent === 'function';
              if (typeof __cozySpider.init === 'function') await __cozySpider.init(${jsonEncode(source.ext)});
            })()''', deadline);
          } else {
            engine.evaluate<void>(
              'import spider from ${jsonEncode(source.api.toString())}; globalThis.__cozySpider = spider;',
              name: source.api.resolve('cozy-entry.js').toString(),
              evalFlags: JSEvalFlag.MODULE,
            );
            engine.evaluate<void>(
              '__cozySpider.init(${jsonEncode(source.ext)});',
            );
            final valid = engine.evaluate<bool>(
              'Object.keys(__cozySpider.getRule() || {}).length > 0',
            );
            if (!valid) throw StateError('规则初始化没有返回有效配置');
          }
          current = identity;
        }
        final method = command['method'] as String;
        if (!{
          'home',
          'homeVod',
          'category',
          'detail',
          'search',
          'play',
        }.contains(method)) {
          throw StateError('不支持的脚本操作');
        }
        final args = command['args'] as List;
        final invocation =
            '__cozySpider[${jsonEncode(method)}](...${jsonEncode(args)})';
        final modernMethod = const {
          'home': 'homeContent',
          'homeVod': 'homeVideoContent',
          'category': 'categoryContent',
          'detail': 'detailContent',
          'search': 'searchContent',
          'play': 'playerContent',
        }[method];
        final modernArgs = method == 'detail' ? [args] : args;
        final encoded = source.isJsModule
            ? _moduleCall(js!, '''__cozyModern
                ? __cozySpider[${jsonEncode(modernMethod)}](...${jsonEncode(modernArgs)})
                : $invocation''', deadline)
            : js!.evaluate<String>('JSON.stringify($invocation)');
        dynamic value = jsonDecode(encoded);
        if (value is String) value = jsonDecode(value);
        if (value is! Map) throw StateError('脚本返回值不是有效对象');
        host.send({
          'id': command['id'],
          'value': Map<String, dynamic>.from(value),
        });
      } catch (error) {
        current = null;
        js?.close(drainJobs: false);
        js = null;
        host.send({'id': command['id'], 'error': '$error'});
      }
    }
  } finally {
    js?.close(drainJobs: false);
    box.close();
    inbox.close();
  }
}

String _moduleCall(FlutterQjs engine, String expression, DateTime deadline) {
  engine.evaluate<void>('''
    globalThis.__cozyResult = null;
    Promise.resolve().then(() => ($expression)).then(
      value => { __cozyResult = JSON.stringify({value: JSON.stringify(value ?? null)}); },
      error => { __cozyResult = JSON.stringify({error: String(error)}); }
    ); void 0;
  ''');
  for (var jobs = 0; jobs < 4096 && DateTime.now().isBefore(deadline); jobs++) {
    if (engine.stepPendingJob() <= 0) break;
    final raw = engine.evaluate<String?>('__cozyResult');
    if (raw == null) continue;
    final result = jsonDecode(raw) as Map;
    if (result['error'] != null) throw StateError('${result['error']}');
    return result['value'] as String;
  }
  throw StateError('异步脚本未在执行预算内返回结果');
}
