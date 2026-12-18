import 'package:cozytv/engine/quark_login.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';

void main() {
  test(
    'QR confirmation exchanges a ticket and validates first-party cookies',
    () async {
      var polls = 0;
      final login = CozyQuarkLogin(
        MockClient((request) async {
          expect(request.followRedirects, isFalse);
          if (request.url.host == 'uop.quark.cn') {
            expect(request.url.queryParameters['client_id'], '532');
            expect(request.url.queryParameters['v'], '1.2');
            expect(request.url.queryParameters['request_id'], isNotEmpty);
            expect(request.headers['origin'], 'https://pan.quark.cn');
            expect(
              request.url.queryParameters.keys,
              unorderedEquals([
                'client_id',
                'v',
                'request_id',
                if (request.url.path.endsWith('getServiceTicketByQrcodeToken'))
                  'token',
              ]),
            );
            if (request.url.path.endsWith('getTokenForQrcodeLogin')) {
              expect(request.headers['cookie'], isNull);
              return http.Response(
                '{"status":2000000,"data":{"members":{"token":"fixture"}}}',
                200,
                headers: {'set-cookie': '_UP=challenge; Path=/; Secure'},
              );
            }
            expect(request.headers['cookie'], '_UP=challenge');
            expect(request.url.queryParameters['token'], 'fixture');
            if (++polls == 1) return http.Response('{"status":50004001}', 200);
            return http.Response(
              '{"status":2000000,"data":{"members":{"service_ticket":"fixture-ticket"}}}',
              200,
            );
          }
          expect(request.url.host, 'pan.quark.cn');
          if (request.url.queryParameters['st'] == 'fixture-ticket') {
            expect(request.headers['cookie'], isNull);
            expect(request.url.path, '/account/info');
            expect(request.url.queryParameters['lw'], 'scan');
            return http.Response(
              '{}',
              200,
              headers: {
                'set-cookie': '__pus=fixture; HttpOnly; Secure; Expires=Wed, 21 Oct 2030 07:28:00 GMT, __uid=123; Secure',
              },
            );
          }
          expect(request.headers['cookie'], '__pus=fixture; __uid=123');
          return http.Response('{"code":"OK","data":{"uid":"123"}}', 200);
        }),
      );
      addTearDown(login.close);
      final challenge = await login.start();
      expect(
        challenge.url.toString(),
        'https://su.quark.cn/4_eMHBJ?token=fixture&client_id=532'
        '&ssb=weblogin&uc_param_str='
        '&uc_biz_str=S%3Acustom%7COPT%3ASAREA%400%7COPT%3AIMMERSIVE%401'
        '%7COPT%3ABACK_BTN_STYLE%400',
      );
      expect(challenge.url.queryParameters, {
        'token': challenge.token,
        'client_id': '532',
        'ssb': 'weblogin',
        'uc_param_str': '',
        'uc_biz_str':
            'S:custom|OPT:SAREA@0|OPT:IMMERSIVE@1|OPT:BACK_BTN_STYLE@0',
      });
      expect(await login.poll(challenge.token), isNull);
      expect(await login.poll(challenge.token), '__pus=fixture; __uid=123');
    },
  );
}
