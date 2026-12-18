import 'dart:io';
import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:enough_convert/enough_convert.dart';
import 'package:cozytv/engine/script_transport.dart';

void main() {
  test('HTTP bridge keeps cookies per source and handles GBK, POST and size limits', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final transport = CozyScriptTransport();
    addTearDown(() async {
      transport.close();
      await server.close(force: true);
    });
    final base = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      if (request.uri.path == '/login') {
        request.response.cookies.add(Cookie('session', 'test')..path = '/');
        request.response.write('ok');
      } else if (request.uri.path == '/gbk') {
        request.response.headers.set('content-type', 'text/html; charset=gbk');
        request.response.add(const GbkCodec().encode('中文影片'));
      } else if (request.uri.path == '/legacy') {
        request.response.headers.set('content-type', 'text/html');
        request.response.add(
          const GbkCodec().encode(
            '<META http-equiv=Content-Type content="text/html; charset=gb2312"><h1>可能的爱</h1><img src="../movjpg/可能的爱.jpg">',
          ),
        );
      } else if (request.uri.path == '/rule-charset') {
        request.response.headers.set('content-type', 'text/html');
        request.response.add(const GbkCodec().encode('可能的爱'));
      } else if (request.uri.path == '/post') {
        request.response.write(await utf8.decoder.bind(request).join());
      } else if (request.uri.path == '/large') {
        request.response.write('123456789');
      } else {
        request.response.write(request.headers.value('cookie') ?? 'none');
      }
      await request.response.close();
    });
    await transport.request('a', '$base/login', {});
    expect(
      (await transport.request('a', '$base/check', {}))['content'],
      'session=test',
    );
    expect(
      (await transport.request('b', '$base/check', {}))['content'],
      'none',
    );
    expect((await transport.request('a', '$base/gbk', {}))['content'], '中文影片');
    final legacy =
        (await transport.request('a', '$base/legacy', {}))['content'] as String;
    expect(legacy, contains('<h1>可能的爱</h1>'));
    expect(legacy, contains('../movjpg/可能的爱.jpg'));
    expect(legacy, isNot(contains('\uFFFD')));
    expect(
      (await transport.request('a', '$base/rule-charset', {
        'headers': {'Content-Type': 'text/html; charset=gb2312'},
      }))['content'],
      '可能的爱',
    );
    final binary = const GbkCodec().encode('可能的爱');
    expect(
      (await transport.request('a', '$base/rule-charset', {
        'buffer': 1,
      }))['content'],
      binary,
    );
    expect(
      (await transport.request('a', '$base/rule-charset', {
        'buffer': 2,
      }))['content'],
      base64Encode(binary),
    );
    expect(
      (await transport.request('a', '$base/post', {
        'method': 'POST',
        'data': {'q': '中文'},
      }))['content'],
      'q=%E4%B8%AD%E6%96%87',
    );
    await expectLater(
      transport.request('a', '$base/large', {}, maxBytes: 4),
      throwsFormatException,
    );
  });
}
