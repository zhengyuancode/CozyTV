import 'dart:convert';

import 'package:cozytv/engine/text_encoding.dart';
import 'package:enough_convert/enough_convert.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  test('legacy meta charset variants preserve titles and poster paths', () {
    for (final meta in [
      '<meta charset=gbk>',
      '<META content="text/html; charset=GB2312" http-equiv="Content-Type">',
    ]) {
      final html = '$meta<div>可能的爱</div><img src="../封面.jpg">';
      expect(decodeCozyText(const GbkCodec().encode(html)), html);
    }
  });
  test(
    'UTF8 BOM and response charset take precedence; binary escapes stay intact',
    () {
      expect(
        decodeCozyText([
          0xef,
          0xbb,
          0xbf,
          ...utf8.encode('中文'),
        ], encoding: 'gbk'),
        '中文',
      );
      final html = '<meta charset=gbk>中文';
      expect(
        decodeCozyText(
          utf8.encode(html),
          responseContentType: 'text/html; charset=utf-8',
        ),
        html,
      );
      expect(decodeCozyText(utf8.encode('中文')), '中文');
      expect(
        decodeCozyText(
          const GbkCodec().encode('中文'),
          requestContentType: 'text/html; charset=gb2312',
        ),
        '中文',
      );
    },
  );
}
